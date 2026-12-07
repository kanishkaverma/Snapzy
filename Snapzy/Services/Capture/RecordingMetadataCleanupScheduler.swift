//
//  RecordingMetadataCleanupScheduler.swift
//  Snapzy
//
//  Periodically prunes orphaned recording metadata entries.
//

import Foundation
import os.log

private let recordingMetadataCleanupLogger = Logger(
  subsystem: "Snapzy",
  category: "RecordingMetadataCleanup"
)

@MainActor
final class RecordingMetadataCleanupScheduler {
  static let shared = RecordingMetadataCleanupScheduler()

  private let cleanupInterval: TimeInterval = 30 * 60 // 30 minutes
  private let initialCleanupDelay: Duration = .seconds(12)
  private var timer: Timer?
  private var initialCleanupTask: Task<Void, Never>?

  private init() {}

  func start() {
    initialCleanupTask?.cancel()
    initialCleanupTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: self?.initialCleanupDelay ?? .seconds(12))
      } catch {
        return
      }
      self?.performCleanup()
    }

    timer?.invalidate()
    let scheduled = Timer.scheduledTimer(withTimeInterval: cleanupInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.performCleanup()
      }
    }
    scheduled.tolerance = 5 * 60
    timer = scheduled
  }

  func stop() {
    initialCleanupTask?.cancel()
    initialCleanupTask = nil
    timer?.invalidate()
    timer = nil
  }

  private func performCleanup() {
    do {
      try RecordingMetadataStore.performOrphanCleanup()
    } catch {
      recordingMetadataCleanupLogger.error(
        "Failed to prune orphaned recording metadata: \(error.localizedDescription, privacy: .public)"
      )
    }
  }
}
