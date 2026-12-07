//
//  SystemWallpaperManager.swift
//  Snapzy
//
//  Service to load bundled default wallpapers and cache wallpaper previews
//

import AppKit
import Combine
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

class SystemWallpaperManager: ObservableObject {
  static let shared = SystemWallpaperManager()

  @Published var defaultWallpapers: [WallpaperItem] = []
  @Published var customWallpapers: [WallpaperItem] = []
  @Published var isLoading = false
  @Published var accessDenied = false

  // MARK: - Thumbnail Cache (Performance Optimization)

  private let thumbnailCache = NSCache<NSURL, NSImage>()
  private let thumbnailSize: CGFloat = 96  // 48pt grid item @2x retina
  private var loadingURLs = Set<URL>()
  private var pendingThumbnailCompletions: [URL: [(NSImage?) -> Void]] = [:]
  private let cacheQueue = DispatchQueue(label: "wallpaper.thumbnail.cache", qos: .userInitiated)
  /// Serial decode queue prevents 12 huge progressive JPEGs from decoding simultaneously.
  private let thumbnailDecodeQueue = DispatchQueue(label: "wallpaper.thumbnail.decode", qos: .utility)
  private let diskThumbnailCacheDirectory: URL? = {
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
      return nil
    }
    let dir = caches
      .appendingPathComponent("Snapzy", isDirectory: true)
      .appendingPathComponent("WallpaperThumbnails", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }()

  // MARK: - Preview Cache (Canvas Display Optimization)

  private let previewCache = NSCache<NSURL, NSImage>()
  private var loadingPreviewURLs = Set<URL>()
  private var pendingPreviewCompletions: [URL: [(NSImage?) -> Void]] = [:]

  /// Preview size from config (default 2048px for retina 1024pt)
  private var previewSize: CGFloat { WallpaperQualityConfig.maxResolution }

  private let bundledWallpaperSubdirectories = [
    "Wallpapers",
    "Resources/Wallpapers",
  ]
  private let customWallpaperBookmarkKey = PreferencesKeys.customWallpaperBookmarks
  private var customWallpaperBookmarkEntries: [CustomWallpaperBookmarkEntry] = []

  private let bundledDefaultWallpapers: [BundledWallpaperResource] = [
    BundledWallpaperResource(fileName: "default-abstract-blue.jpg", displayName: "Abstract Blue"),
    BundledWallpaperResource(fileName: "default-abstract-amber.jpg", displayName: "Abstract Amber"),
    BundledWallpaperResource(fileName: "default-abstract-cyan.jpg", displayName: "Abstract Cyan"),
    BundledWallpaperResource(fileName: "default-abstract-magenta.jpg", displayName: "Abstract Magenta"),
    BundledWallpaperResource(fileName: "default-abstract-violet.jpg", displayName: "Abstract Violet"),
    BundledWallpaperResource(fileName: "default-helios-dark.jpg", displayName: "Helios Dark"),
    BundledWallpaperResource(fileName: "default-macbook-pro-blue.jpg", displayName: "MacBook Pro Blue"),
    BundledWallpaperResource(fileName: "default-macbook-pro-m3.jpg", displayName: "MacBook Pro M3"),
    BundledWallpaperResource(fileName: "default-macintosh-dark.jpg", displayName: "Macintosh Dark"),
    BundledWallpaperResource(fileName: "default-macintosh-light.jpg", displayName: "Macintosh Light"),
    BundledWallpaperResource(fileName: "default-tahoe-dark.jpg", displayName: "Tahoe Dark"),
    BundledWallpaperResource(fileName: "default-tahoe-light.jpg", displayName: "Tahoe Light"),
  ]

  private struct BundledWallpaperResource {
    let fileName: String
    let displayName: String

    var resourceName: String {
      (fileName as NSString).deletingPathExtension
    }

    var fileExtension: String {
      (fileName as NSString).pathExtension
    }
  }

  private struct CustomWallpaperBookmarkEntry: Codable, Equatable {
    let bookmarkData: Data
  }

  struct WallpaperItem: Identifiable, Hashable {
    var id: URL { fullImageURL }
    let fullImageURL: URL
    let thumbnailURL: URL?
    let name: String

    func hash(into hasher: inout Hasher) {
      hasher.combine(fullImageURL)
    }

    static func == (lhs: WallpaperItem, rhs: WallpaperItem) -> Bool {
      lhs.fullImageURL == rhs.fullImageURL
    }
  }

  private init() {
    // Configure cache limits (explicit byte costs passed on insert so totalCostLimit is enforced)
    thumbnailCache.countLimit = 48
    thumbnailCache.totalCostLimit = 8 * 1024 * 1024  // 8MB max (96px thumbs ~36KB each)

    // Preview cache: keep only recently used canvas wallpapers (~8-16MB each at 2048px)
    previewCache.countLimit = 4
    previewCache.totalCostLimit = 32 * 1024 * 1024  // 32MB max

    loadCustomWallpapers()
  }

  /// Evict large canvas wallpaper previews when no editor windows remain open.
  func clearPreviewCache() {
    previewCache.removeAllObjects()
  }

  /// Estimate decoded RGBA byte size for NSCache cost accounting.
  nonisolated private static func decodedByteCost(for cgImage: CGImage) -> Int {
    max(cgImage.bytesPerRow * cgImage.height, 1)
  }

  /// Synchronously downsample a wallpaper image on disk via ImageIO without decoding full-res.
  nonisolated static func downsampledImage(from url: URL, maxPixelSize: CGFloat) -> NSImage? {
    autoreleasepool {
      let didStartAccessing = url.startAccessingSecurityScopedResource()
      defer {
        if didStartAccessing {
          url.stopAccessingSecurityScopedResource()
        }
      }

      let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
      guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
        return nil
      }

      var effectiveMaxSize = max(maxPixelSize, 1)
      if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
         let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
         let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
         width > 0, height > 0 {
        effectiveMaxSize = min(effectiveMaxSize, CGFloat(max(width, height)))
      }

      let downsampleOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: effectiveMaxSize
      ]

      guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
        imageSource,
        0,
        downsampleOptions as CFDictionary
      ) else {
        return nil
      }

      return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
  }

  // MARK: - Custom Wallpaper Persistence

  @discardableResult
  func addCustomWallpaper(_ url: URL) -> WallpaperItem? {
    let normalizedURL = url.standardizedFileURL

    if let existing = customWallpapers.first(where: { $0.fullImageURL.standardizedFileURL == normalizedURL }) {
      return existing
    }

    let didStartAccessing = url.startAccessingSecurityScopedResource()
    defer {
      if didStartAccessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    guard FileManager.default.fileExists(atPath: normalizedURL.path) else {
      return nil
    }

    do {
      let bookmarkData = try url.bookmarkData(
        options: .withSecurityScope,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
      var isStale = false
      let scopedURL = (try? URL(
        resolvingBookmarkData: bookmarkData,
        options: [.withSecurityScope],
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
      ).standardizedFileURL) ?? normalizedURL
      let item = WallpaperItem(
        fullImageURL: scopedURL,
        thumbnailURL: nil,
        name: wallpaperName(for: scopedURL)
      )

      customWallpaperBookmarkEntries.append(CustomWallpaperBookmarkEntry(bookmarkData: bookmarkData))
      customWallpapers.append(item)
      saveCustomWallpaperBookmarks()
      preloadThumbnails(for: [item])
      return item
    } catch {
      return nil
    }
  }

  func removeCustomWallpaper(_ item: WallpaperItem) {
    guard let index = customWallpapers.firstIndex(of: item) else {
      return
    }

    let url = item.fullImageURL
    customWallpapers.remove(at: index)
    if customWallpaperBookmarkEntries.indices.contains(index) {
      customWallpaperBookmarkEntries.remove(at: index)
    }

    thumbnailCache.removeObject(forKey: url as NSURL)
    previewCache.removeObject(forKey: url as NSURL)
    saveCustomWallpaperBookmarks()
  }

  private func loadCustomWallpapers() {
    guard let data = UserDefaults.standard.data(forKey: customWallpaperBookmarkKey),
          let decodedEntries = try? JSONDecoder().decode([CustomWallpaperBookmarkEntry].self, from: data) else {
      return
    }

    var resolvedEntries: [CustomWallpaperBookmarkEntry] = []
    var resolvedWallpapers: [WallpaperItem] = []
    var seenURLs = Set<URL>()

    for entry in decodedEntries {
      var isStale = false

      guard let resolvedURL = try? URL(
        resolvingBookmarkData: entry.bookmarkData,
        options: [.withSecurityScope],
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
      ).standardizedFileURL else {
        continue
      }

      guard seenURLs.insert(resolvedURL).inserted else {
        continue
      }

      let fileExists = withSecurityScopedAccess(to: resolvedURL) {
        FileManager.default.fileExists(atPath: resolvedURL.path)
      }

      guard fileExists else {
        continue
      }

      var bookmarkEntry = entry
      if isStale,
         let refreshedBookmarkData = try? withSecurityScopedAccess(to: resolvedURL, {
           try resolvedURL.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
           )
         }) {
        bookmarkEntry = CustomWallpaperBookmarkEntry(bookmarkData: refreshedBookmarkData)
      }

      resolvedEntries.append(bookmarkEntry)
      resolvedWallpapers.append(
        WallpaperItem(
          fullImageURL: resolvedURL,
          thumbnailURL: nil,
          name: wallpaperName(for: resolvedURL)
        )
      )
    }

    customWallpaperBookmarkEntries = resolvedEntries
    customWallpapers = resolvedWallpapers

    if resolvedEntries != decodedEntries {
      saveCustomWallpaperBookmarks()
    }
  }

  private func saveCustomWallpaperBookmarks() {
    guard !customWallpaperBookmarkEntries.isEmpty else {
      UserDefaults.standard.removeObject(forKey: customWallpaperBookmarkKey)
      return
    }

    if let data = try? JSONEncoder().encode(customWallpaperBookmarkEntries) {
      UserDefaults.standard.set(data, forKey: customWallpaperBookmarkKey)
    }
  }

  private func wallpaperName(for url: URL) -> String {
    url.deletingPathExtension().lastPathComponent
  }

  private func withSecurityScopedAccess<T>(to url: URL, _ operation: () throws -> T) rethrows -> T {
    let didStartAccessing = url.startAccessingSecurityScopedResource()
    defer {
      if didStartAccessing {
        url.stopAccessingSecurityScopedResource()
      }
    }
    return try operation()
  }

  // MARK: - Cached Thumbnail Access

  /// Get cached thumbnail or nil if not yet loaded
  func cachedThumbnail(for url: URL) -> NSImage? {
    thumbnailCache.object(forKey: url as NSURL)
  }

  /// Load and cache thumbnail with downsampling (async, non-blocking)
  func loadThumbnail(for item: WallpaperItem, completion: @escaping (NSImage?) -> Void) {
    let url = item.thumbnailURL ?? item.fullImageURL

    // Check cache first
    if let cached = thumbnailCache.object(forKey: url as NSURL) {
      completion(cached)
      return
    }

    // Prevent duplicate loads while preserving every caller's callback.
    var shouldStartLoad = false
    cacheQueue.sync {
      if loadingURLs.contains(url) {
        pendingThumbnailCompletions[url, default: []].append(completion)
      } else {
        loadingURLs.insert(url)
        pendingThumbnailCompletions[url] = [completion]
        shouldStartLoad = true
      }
    }

    guard shouldStartLoad else {
      return
    }

    // Load and downsample sequentially on dedicated background queue (with disk thumbnail cache)
    thumbnailDecodeQueue.async { [weak self] in
      guard let self = self else { return }

      let result = self.loadOrCreateDiskCachedThumbnail(from: url)
      let thumbnail = result?.image

      if let result {
        self.thumbnailCache.setObject(result.image, forKey: url as NSURL, cost: result.cost)
      }

      let completions: [(NSImage?) -> Void] = self.cacheQueue.sync {
        let completions = self.pendingThumbnailCompletions.removeValue(forKey: url) ?? []
        _ = self.loadingURLs.remove(url)
        return completions
      }

      DispatchQueue.main.async {
        completions.forEach { $0(thumbnail) }
      }
    }
  }

  /// Read tiny 96px JPEG thumbnail from disk cache if valid, else downsample once and persist it.
  /// Avoids decoding multi-MB progressive bundled wallpaper JPEGs on every app session.
  private func loadOrCreateDiskCachedThumbnail(from url: URL) -> (image: NSImage, cost: Int)? {
    let diskCacheURL = diskThumbnailURL(for: url)
    if let diskCacheURL,
       FileManager.default.fileExists(atPath: diskCacheURL.path),
       let cached = decodeCachedThumbnail(at: diskCacheURL) {
      return cached
    }

    guard let generated = createDownsampledImageWithCost(from: url, maxSize: thumbnailSize) else {
      return nil
    }

    if let diskCacheURL,
       let cgImage = generated.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      writeDiskThumbnail(cgImage, to: diskCacheURL)
    }
    return generated
  }

  private func diskThumbnailURL(for sourceURL: URL) -> URL? {
    guard let dir = diskThumbnailCacheDirectory else { return nil }
    let fileSize: Int64 = withSecurityScopedAccess(to: sourceURL) {
      let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
      return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
    let keyInput = "\(sourceURL.standardizedFileURL.path)|\(fileSize)|\(Int(thumbnailSize))"
    let digest = SHA256.hash(data: Data(keyInput.utf8))
    let hash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    return dir.appendingPathComponent("\(hash).jpg")
  }

  private func decodeCachedThumbnail(at url: URL) -> (image: NSImage, cost: Int)? {
    autoreleasepool {
      let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
      guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
            let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return nil
      }
      let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
      return (image, Self.decodedByteCost(for: cgImage))
    }
  }

  private func writeDiskThumbnail(_ cgImage: CGImage, to url: URL) {
    autoreleasepool {
      guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.jpeg.identifier as CFString,
        1,
        nil
      ) else { return }
      let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
      CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
      _ = CGImageDestinationFinalize(destination)
    }
  }

  /// Create downsampled image using ImageIO (memory efficient) with exact decoded byte cost.
  private func createDownsampledImageWithCost(from url: URL, maxSize: CGFloat) -> (image: NSImage, cost: Int)? {
    return autoreleasepool {
      withSecurityScopedAccess(to: url) {
        let options: [CFString: Any] = [
          kCGImageSourceShouldCache: false
        ]

        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
          return nil
        }

        // Get source image dimensions to avoid requesting thumbnail larger than source
        // This prevents "kCGImageSourceThumbnailMaxPixelSize is larger than image-dimension" warnings
        var effectiveMaxSize = maxSize
        if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat {
          let sourceMaxDimension = max(width, height)
          effectiveMaxSize = min(maxSize, sourceMaxDimension)
        }

        let downsampleOptions: [CFString: Any] = [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: effectiveMaxSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions as CFDictionary) else {
          return nil
        }

        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return (image, Self.decodedByteCost(for: cgImage))
      }
    }
  }

  // MARK: - Preview Image Loading (Canvas Display)

  /// Load preview-sized image for canvas display (2048px max dimension)
  /// Uses ImageIO downsampling for memory efficiency (~4MB vs 50MB+ full-res)
  func loadPreviewImage(for url: URL, completion: @escaping (NSImage?) -> Void) {
    // Check cache first
    if let cached = previewCache.object(forKey: url as NSURL) {
      completion(cached)
      return
    }

    var shouldStartLoad = false
    cacheQueue.sync {
      if loadingPreviewURLs.contains(url) {
        pendingPreviewCompletions[url, default: []].append(completion)
      } else {
        loadingPreviewURLs.insert(url)
        pendingPreviewCompletions[url] = [completion]
        shouldStartLoad = true
      }
    }

    guard shouldStartLoad else { return }

    // Load and downsample on background thread
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }

      let result = self.createDownsampledImageWithCost(from: url, maxSize: self.previewSize)
      let preview = result?.image

      if let result {
        self.previewCache.setObject(result.image, forKey: url as NSURL, cost: result.cost)
      }

      let completions: [(NSImage?) -> Void] = self.cacheQueue.sync {
        let completions = self.pendingPreviewCompletions.removeValue(forKey: url) ?? []
        _ = self.loadingPreviewURLs.remove(url)
        return completions
      }

      DispatchQueue.main.async {
        completions.forEach { $0(preview) }
      }
    }
  }

  /// Preload visible thumbnails (call when view appears)
  func preloadThumbnails(for items: [WallpaperItem]) {
    for item in items.prefix(12) {  // Keep preloading lightweight while covering bundled defaults
      loadThumbnail(for: item) { _ in }
    }
  }

  @MainActor
  func loadDefaultWallpapers() async {
    guard !isLoading else { return }
    guard defaultWallpapers.isEmpty else { return }  // Only load once
    isLoading = true
    accessDenied = false

    let wallpapers = enumerateBundledDefaultWallpapers()
    defaultWallpapers = wallpapers
    accessDenied = wallpapers.isEmpty
    isLoading = false
  }

  private func enumerateBundledDefaultWallpapers() -> [WallpaperItem] {
    bundledDefaultWallpapers.compactMap { resource in
      guard let url = resolveBundledWallpaperURL(resource) else {
        return nil
      }

      return WallpaperItem(
        fullImageURL: url,
        thumbnailURL: nil,
        name: resource.displayName
      )
    }
  }

  private func resolveBundledWallpaperURL(_ resource: BundledWallpaperResource) -> URL? {
    let fm = FileManager.default

    for subdirectory in bundledWallpaperSubdirectories {
      if let url = Bundle.main.url(
        forResource: resource.resourceName,
        withExtension: resource.fileExtension,
        subdirectory: subdirectory
      ) {
        return url
      }

      if let url = Bundle.main.resourceURL?
        .appendingPathComponent(subdirectory)
        .appendingPathComponent(resource.fileName),
        fm.fileExists(atPath: url.path) {
        return url
      }
    }

    if let url = Bundle.main.url(
      forResource: resource.resourceName,
      withExtension: resource.fileExtension
    ) {
      return url
    }

    if let url = Bundle.main.resourceURL?
      .appendingPathComponent(resource.fileName),
      fm.fileExists(atPath: url.path) {
      return url
    }

    return nil
  }
}
