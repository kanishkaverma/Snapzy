//
//  AppIdentityManager.swift
//  Snapzy
//
//  Tracks bundle identity health for permission-sensitive release builds.
//

import Combine
import Foundation
import Security

nonisolated enum AppBundleIdentity {
  static let releaseIdentifier = "com.trongduong.snapzy"
  static let debugIdentifier = "com.trongduong.snapzy.debug"

  #if DEBUG
  static let isDebugBuild = true
  #else
  static let isDebugBuild = false
  #endif

  nonisolated static let expected = isDebugBuild ? debugIdentifier : releaseIdentifier

  static func matches(_ identifier: String?, debugBuild: Bool = isDebugBuild) -> Bool {
    // Local development builds may retain the normal app identity and signing
    // certificate to preserve existing macOS capture permissions across rebuilds.
    // Release builds still require the release identity; arbitrary IDs are rejected.
    identifier == releaseIdentifier || (debugBuild && identifier == debugIdentifier)
  }
}

enum AppIdentityIssue: Equatable, Hashable {
  case unexpectedBundleIdentifier(String?)
  case invalidBundleSignature
  case outsideApplications(URL)
  case quarantined

  var description: String {
    switch self {
    case .unexpectedBundleIdentifier(let bundleIdentifier):
      let currentIdentifier = bundleIdentifier ?? "missing"
      return L10n.AppIdentity.unexpectedBundleIdentifier(currentIdentifier)
    case .invalidBundleSignature:
      return L10n.AppIdentity.invalidSignature
    case .outsideApplications(let bundleURL):
      return L10n.AppIdentity.outsideApplications(bundleURL.path)
    case .quarantined:
      return L10n.AppIdentity.quarantined
    }
  }
}

struct AppIdentityHealth: Equatable {
  let bundleURL: URL
  let issues: [AppIdentityIssue]

  var isHealthy: Bool {
    issues.isEmpty
  }

  var summary: String {
    if issues.isEmpty {
      return L10n.AppIdentity.healthy
    }

    return issues.map(\.description).joined(separator: " ")
  }
}

/// Cheap fingerprint of the bundle on disk. Strict signature validation costs
/// hundreds of milliseconds, so its result is reused until the executable that
/// actually carries the signature changes (reinstall, `brew upgrade --cask`).
nonisolated struct AppBundleSignature: Equatable, Codable {
  let path: String
  let modificationTime: TimeInterval
  let size: Int64
}

private nonisolated struct CachedBundleValidation: Codable {
  let signature: AppBundleSignature
  let isValid: Bool
}

@MainActor
final class AppIdentityManager: ObservableObject {
  static let shared = AppIdentityManager()

  @Published private(set) var health = AppIdentityHealth(
    bundleURL: Bundle.main.bundleURL,
    issues: []
  )

  private static let validationCacheKey = "appIdentity.validatedBundleCache"

  private var evaluatedSignature: AppBundleSignature?
  private var pendingValidationSignature: AppBundleSignature?
  private var validationTask: Task<Void, Never>?

  private init() {
    // Perform instant metadata checks synchronously; reuse persisted signature validation
    // when the executable fingerprint (path, mtime, size) is unchanged, otherwise validate off-main.
    let bundleURL = Bundle.main.bundleURL.standardizedFileURL
    let currentSignature = Self.signature(for: bundleURL)
    var issues = Self.evaluateFast(bundleURL: bundleURL).issues

    #if !DEBUG
    if let currentSignature,
       let cached = Self.loadCachedValidation(),
       cached.signature == currentSignature {
      if !cached.isValid {
        issues.append(.invalidBundleSignature)
      }
      health = AppIdentityHealth(bundleURL: bundleURL, issues: issues)
      evaluatedSignature = currentSignature
      return
    }
    #endif

    health = AppIdentityHealth(bundleURL: bundleURL, issues: issues)
    scheduleInitialValidationIfNeeded()
  }

  /// Schedules background bundle signature validation once if not yet evaluated for the current binary.
  func scheduleInitialValidationIfNeeded() {
    let bundleURL = Bundle.main.bundleURL.standardizedFileURL
    let signature = Self.signature(for: bundleURL)
    guard Self.needsRevalidation(previous: evaluatedSignature, current: signature),
          validationTask == nil else {
      return
    }
    pendingValidationSignature = signature
    validationTask = Task { [weak self] in
      await self?.refreshAsync(force: false)
    }
  }

  /// Non-blocking bundle health revalidation; runs `SecStaticCodeCheckValidity` off the main thread.
  func refreshAsync(force: Bool = false) async {
    let bundleURL = Bundle.main.bundleURL.standardizedFileURL
    let signature = Self.signature(for: bundleURL)
    guard force || Self.needsRevalidation(previous: evaluatedSignature, current: signature) else {
      pendingValidationSignature = nil
      validationTask = nil
      return
    }

    pendingValidationSignature = signature
    let startedAt = Date()
    var issues = Self.evaluateFast(bundleURL: bundleURL).issues

    #if !DEBUG
    let isSignatureValid = await Task.detached(priority: .utility) {
      Self.hasValidBundleSignature(bundleURL)
    }.value
    if !isSignatureValid {
      issues.append(.invalidBundleSignature)
    }
    if let signature {
      Self.saveCachedValidation(CachedBundleValidation(signature: signature, isValid: isSignatureValid))
    }
    #endif

    health = AppIdentityHealth(bundleURL: bundleURL, issues: issues)
    evaluatedSignature = signature
    pendingValidationSignature = nil
    validationTask = nil
    DiagnosticLogger.shared.log(.info, .system, "App identity revalidated", context: [
      "duration_ms": "\(Int(Date().timeIntervalSince(startedAt) * 1000))",
      "forced": "\(force)",
      "issues": "\(health.issues.count)",
    ])
  }

  /// Re-reads the bundle health. Without `force`, an unchanged bundle (or one already
  /// validating asynchronously) is served without blocking the main thread.
  func refresh(force: Bool = false) {
    let bundleURL = Bundle.main.bundleURL.standardizedFileURL
    let signature = Self.signature(for: bundleURL)
    if !force {
      if !Self.needsRevalidation(previous: evaluatedSignature, current: signature) {
        return
      }
      if validationTask != nil, let signature, pendingValidationSignature == signature {
        return
      }
    }

    let startedAt = Date()
    let evaluated = Self.evaluate(bundleURL: bundleURL)
    health = evaluated
    evaluatedSignature = signature
    #if !DEBUG
    if let signature {
      let isValid = !evaluated.issues.contains(.invalidBundleSignature)
      Self.saveCachedValidation(CachedBundleValidation(signature: signature, isValid: isValid))
    }
    #endif
    DiagnosticLogger.shared.log(.info, .system, "App identity revalidated", context: [
      "duration_ms": "\(Int(Date().timeIntervalSince(startedAt) * 1000))",
      "forced": "\(force)",
      "issues": "\(health.issues.count)",
    ])
  }

  private static func loadCachedValidation() -> CachedBundleValidation? {
    guard let data = UserDefaults.standard.data(forKey: validationCacheKey) else { return nil }
    return try? JSONDecoder().decode(CachedBundleValidation.self, from: data)
  }

  private static func saveCachedValidation(_ cached: CachedBundleValidation) {
    if let data = try? JSONEncoder().encode(cached) {
      UserDefaults.standard.set(data, forKey: validationCacheKey)
    }
  }

  nonisolated static func needsRevalidation(
    previous: AppBundleSignature?,
    current: AppBundleSignature?
  ) -> Bool {
    // An unreadable bundle means the fingerprint cannot prove anything, so keep
    // validating instead of trusting a stale result.
    guard let previous, let current else { return true }
    return previous != current
  }

  nonisolated static func signature(for bundleURL: URL) -> AppBundleSignature? {
    guard let executableURL = Bundle(url: bundleURL)?.executableURL else { return nil }
    let values = try? executableURL.resourceValues(forKeys: [
      .contentModificationDateKey,
      .fileSizeKey,
    ])
    guard let modificationDate = values?.contentModificationDate, let fileSize = values?.fileSize else {
      return nil
    }

    return AppBundleSignature(
      path: executableURL.path,
      modificationTime: modificationDate.timeIntervalSince1970,
      size: Int64(fileSize)
    )
  }

  private static func evaluateFast(
    bundleURL: URL = Bundle.main.bundleURL.standardizedFileURL
  ) -> AppIdentityHealth {
    var issues: [AppIdentityIssue] = []
    let quarantined = isQuarantined(bundleURL)

    if !AppBundleIdentity.matches(Bundle.main.bundleIdentifier) {
      issues.append(.unexpectedBundleIdentifier(Bundle.main.bundleIdentifier))
    }

    // Quarantine flag check: Only flag as an issue if the app is running from
    // outside standard Applications folders. Homebrew Cask upgrades (`brew upgrade`)
    // use command-line `mv`/`cp` which preserves the quarantine xattr even after
    // the app is placed in /Applications. Since the app is Apple Notarized, macOS
    // Gatekeeper handles the quarantine-to-clearance flow automatically on first
    // launch. Flagging quarantine inside /Applications would be a false positive
    // that blocks permissions after every Cask upgrade (see issue #337).
    if quarantined {
      let homePath = NSHomeDirectory()
      let isInsideApplications =
        bundleURL.path.hasPrefix("/Applications/")
        || bundleURL.path.hasPrefix("\(homePath)/Applications/")
      if !isInsideApplications {
        issues.append(.outsideApplications(bundleURL))
        issues.append(.quarantined)
      }
    }

    return AppIdentityHealth(bundleURL: bundleURL, issues: issues)
  }

  private static func evaluate(
    bundleURL: URL = Bundle.main.bundleURL.standardizedFileURL
  ) -> AppIdentityHealth {
    var issues = evaluateFast(bundleURL: bundleURL).issues

    // Skip strict signature validation in debug builds — Xcode uses ad-hoc
    // signing which always fails kSecCSStrictValidate, blocking the entire
    // permission flow during development.
    #if !DEBUG
    if !hasValidBundleSignature(bundleURL) {
      issues.append(.invalidBundleSignature)
    }
    #endif

    return AppIdentityHealth(bundleURL: bundleURL, issues: issues)
  }

  private static func isQuarantined(_ bundleURL: URL) -> Bool {
    let values = try? bundleURL.resourceValues(forKeys: [.quarantinePropertiesKey])
    return values?.quarantineProperties != nil
  }

  private nonisolated static func hasValidBundleSignature(_ bundleURL: URL) -> Bool {
    var staticCode: SecStaticCode?
    let createStatus = SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode)
    guard createStatus == errSecSuccess, let staticCode else {
      return false
    }

    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    let verifyStatus = SecStaticCodeCheckValidity(staticCode, flags, nil)
    return verifyStatus == errSecSuccess
  }
}
