//
//  LogCleanupScheduler.swift
//  Snapzy
//
//  Deletes diagnostic daily log files after the configured retention period.
//

import Foundation

final class LogCleanupScheduler {
  static let shared = LogCleanupScheduler()
  static let defaultRetentionDays = 3
  static let retentionDaysRange = 1...30

  private let cleanupInterval: TimeInterval = 30 * 60 // 30 minutes
  private let cleanupTolerance: TimeInterval = 5 * 60 // Allow macOS timer coalescing / App Nap
  private var timer: Timer?

  private nonisolated static let dateFormatterLock = NSLock()
  private nonisolated static let logFileDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.isLenient = false
    return formatter
  }()

  private init() {}

  var retentionDays: Int {
    let defaults = UserDefaults.standard
    let storedValue = defaults.object(forKey: PreferencesKeys.diagnosticsRetentionDays) as? Int
      ?? Self.defaultRetentionDays
    return min(max(storedValue, Self.retentionDaysRange.lowerBound), Self.retentionDaysRange.upperBound)
  }

  // MARK: - Scheduling

  func start() {
    // Defer initial cleanup slightly so cold launch I/O stays lean
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.0) { [weak self] in
      self?.deleteOldFiles()
    }

    // Schedule periodic cleanup with generous tolerance for timer coalescing
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.timer?.invalidate()
      let timer = Timer.scheduledTimer(
        withTimeInterval: self.cleanupInterval,
        repeats: true
      ) { [weak self] _ in
        self?.performCleanup()
      }
      timer.tolerance = self.cleanupTolerance
      self.timer = timer
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
  }

  func performCleanupNow() {
    performCleanup()
  }

  // MARK: - Cleanup Logic

  private func performCleanup() {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self else { return }
      self.deleteOldFiles()
    }
  }

  /// Delete daily log files older than the configured retention window.
  private func deleteOldFiles() {
    let logger = DiagnosticLogger.shared
    let logDir = logger.logDirectoryURL
    let fm = FileManager.default

    guard let files = try? fm.contentsOfDirectory(atPath: logDir.path) else { return }

    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let earliestKeptDay = calendar.date(
      byAdding: .day,
      value: -(retentionDays - 1),
      to: today
    ) ?? today

    for file in files {
      guard let fileDay = Self.date(fromLogFileName: file), fileDay < earliestKeptDay else { continue }
      let filePath = logDir.appendingPathComponent(file)
      try? fm.removeItem(at: filePath)
    }

    deleteFiles(in: logger.unalignedScrollingFramesDirectoryURL, modifiedBefore: earliestKeptDay)
  }

  /// Frame dumps are screen content, so they never outlive the logs.
  private func deleteFiles(in directory: URL, modifiedBefore cutoff: Date) {
    let fm = FileManager.default
    guard
      let files = try? fm.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles]
      )
    else { return }

    for file in files {
      let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      guard let modified, modified < cutoff else { continue }
      try? fm.removeItem(at: file)
    }
  }

  private static func date(fromLogFileName fileName: String) -> Date? {
    guard fileName.hasPrefix("snapzy_"), fileName.hasSuffix(".txt") else { return nil }

    let start = fileName.index(fileName.startIndex, offsetBy: "snapzy_".count)
    let end = fileName.index(fileName.endIndex, offsetBy: -".txt".count)
    guard start < end else { return nil }

    let dateString = String(fileName[start..<end])
    Self.dateFormatterLock.lock()
    defer { Self.dateFormatterLock.unlock() }
    Self.logFileDateFormatter.timeZone = Calendar.current.timeZone
    return Self.logFileDateFormatter.date(from: dateString).map { Calendar.current.startOfDay(for: $0) }
  }
}
