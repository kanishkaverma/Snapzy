//
//  ThumbnailGenerator.swift
//  Snapzy
//
//  Efficient thumbnail generation from image and video files
//

import AppKit
import AVFoundation
import Foundation
import ImageIO
import os.log

private let logger = Logger(subsystem: "Snapzy", category: "ThumbnailGenerator")

/// Result of thumbnail generation containing optional thumbnail and duration
struct ThumbnailResult {
  let thumbnail: NSImage?
  let duration: TimeInterval?
}

/// Utility for generating thumbnails from image and video files
enum ThumbnailGenerator {

  private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

  private static func isVideoFile(_ url: URL) -> Bool {
    videoExtensions.contains(url.pathExtension.lowercased())
  }

  /// Generate thumbnail from image or video URL
  /// - Parameters:
  ///   - url: Source file URL (image or video)
  ///   - maxSize: Maximum dimension for thumbnail
  /// - Returns: ThumbnailResult with thumbnail and optional duration (for videos)
  static func generate(from url: URL, maxSize: CGFloat = 200) async -> ThumbnailResult {
    let scopedAccess = await MainActor.run {
      SandboxFileAccessManager.shared.beginAccessingURL(url)
    }
    defer { scopedAccess.stop() }

    if isVideoFile(url) {
      return await generateFromVideo(url: url, maxSize: maxSize)
    } else {
      let thumbnail = await generateFromImage(url: url, maxSize: maxSize)
      return ThumbnailResult(thumbnail: thumbnail, duration: nil)
    }
  }

  /// Generate thumbnail from image file (backward compatible)
  static func generateImageThumbnail(from url: URL, maxSize: CGFloat = 200) async -> NSImage? {
    return await generateFromImage(url: url, maxSize: maxSize)
  }

  private static func normalizeRetinaLogicalSizeIfNeeded(_ image: NSImage) -> NSImage {
    guard let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 else {
      return image
    }

    let currentSize = image.size
    let pixelWidth = CGFloat(rep.pixelsWide)
    let pixelHeight = CGFloat(rep.pixelsHigh)
    let scaleFactor = NSScreen.main?.backingScaleFactor ?? 1.0
    guard scaleFactor > 1 else { return image }

    let isUnscaledLogicalSize =
      abs(currentSize.width - pixelWidth) < 0.5 &&
      abs(currentSize.height - pixelHeight) < 0.5
    guard isUnscaledLogicalSize else { return image }

    image.size = NSSize(
      width: pixelWidth / scaleFactor,
      height: pixelHeight / scaleFactor
    )
    return image
  }

  /// Generate a simple placeholder thumbnail for failed loads
  static func placeholderThumbnail(size: CGFloat = 200) -> NSImage {
    let thumbSize = NSSize(width: size, height: size)
    let image = NSImage(size: thumbSize)
    image.lockFocus()
    NSColor.systemGray.withAlphaComponent(0.3).setFill()
    NSBezierPath(roundedRect: NSRect(origin: .zero, size: thumbSize), xRadius: 8, yRadius: 8).fill()
    let iconRect = NSRect(x: size * 0.3, y: size * 0.3, width: size * 0.4, height: size * 0.4)
    NSColor.systemGray.withAlphaComponent(0.5).setFill()
    NSBezierPath(ovalIn: iconRect).fill()
    image.unlockFocus()
    return image
  }

  // MARK: - Private Methods

  private static func generateFromImage(url: URL, maxSize: CGFloat) async -> NSImage? {
    guard maxSize.isFinite, maxSize > 0 else { return nil }

    // Retry with backoff: 0ms, 100ms, 300ms
    let delays: [UInt64] = [0, 100, 300]

    for (attempt, delayMs) in delays.enumerated() {
      if delayMs > 0 {
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
      }

      guard FileManager.default.fileExists(atPath: url.path) else {
        logger.warning("File not found on attempt \(attempt + 1): \(url.lastPathComponent)")
        continue
      }

      if let thumbnail = downsampleImage(at: url, maxSize: maxSize) {
        return thumbnail
      }

      // Keep AppKit's format support for sources ImageIO cannot decode.
      if let image = NSImage(contentsOf: url) {
        let normalizedImage = normalizeRetinaLogicalSizeIfNeeded(image)
        let originalSize = normalizedImage.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }

        let scale: CGFloat
        if originalSize.width > originalSize.height {
          scale = min(maxSize / originalSize.width, 1.0)
        } else {
          scale = min(maxSize / originalSize.height, 1.0)
        }

        if scale >= 1.0 { return normalizedImage }

        let newSize = CGSize(
          width: originalSize.width * scale,
          height: originalSize.height * scale
        )

        let thumbnail = NSImage(size: newSize)
        thumbnail.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        normalizedImage.draw(
          in: NSRect(origin: .zero, size: newSize),
          from: NSRect(origin: .zero, size: originalSize),
          operation: .copy,
          fraction: 1.0
        )
        thumbnail.unlockFocus()
        return thumbnail
      }

      logger.warning("NSImage load failed on attempt \(attempt + 1): \(url.lastPathComponent)")
    }

    logger.error("Thumbnail generation failed after \(delays.count) attempts: \(url.lastPathComponent)")
    return nil
  }

  /// Decode at preview resolution rather than retaining a full-size bitmap just
  /// to draw a small Quick Access card. Preserve the existing logical/Retina size.
  private static func downsampleImage(at url: URL, maxSize: CGFloat) -> NSImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [
      kCGImageSourceShouldCache: false
    ] as CFDictionary),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
    else { return nil }

    let pixelWidth = CGFloat(width.doubleValue)
    let pixelHeight = CGFloat(height.doubleValue)
    guard pixelWidth > 0, pixelHeight > 0 else { return nil }
    let screenScale = NSScreen.main?.backingScaleFactor ?? 1.0
    let dpiX = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
    let dpiY = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 72
    var logicalSize = CGSize(
      width: pixelWidth * 72 / (dpiX.isFinite && dpiX > 0 ? dpiX : 72),
      height: pixelHeight * 72 / (dpiY.isFinite && dpiY > 0 ? dpiY : 72)
    )
    if screenScale > 1,
       abs(logicalSize.width - pixelWidth) < 0.5,
       abs(logicalSize.height - pixelHeight) < 0.5 {
      logicalSize.width /= screenScale
      logicalSize.height /= screenScale
    }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let swapsAxes = (5...8).contains(orientation)
    let orientedPixels = swapsAxes
      ? CGSize(width: pixelHeight, height: pixelWidth)
      : CGSize(width: pixelWidth, height: pixelHeight)
    if swapsAxes {
      logicalSize = CGSize(width: logicalSize.height, height: logicalSize.width)
    }
    guard logicalSize.width.isFinite, logicalSize.height.isFinite else { return nil }
    let scale = min(maxSize / max(logicalSize.width, logicalSize.height), 1)
    let size = CGSize(width: logicalSize.width * scale, height: logicalSize.height * scale)
    // ImageIO scales uniformly in pixel space. With non-square DPI, request
    // enough pixels on both axes so neither falls below the screen's density.
    let decodeScale = min(1, max(
      size.width / orientedPixels.width,
      size.height / orientedPixels.height
    ) * screenScale)
    let pixelLimit = max(1, ceil(max(pixelWidth, pixelHeight) * decodeScale))
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: pixelLimit
    ] as CFDictionary) else { return nil }

    return NSImage(cgImage: image, size: size)
  }

  private static func generateFromVideo(url: URL, maxSize: CGFloat) async -> ThumbnailResult {
    let asset = AVURLAsset(url: url)

    // Get duration
    let duration: TimeInterval?
    do {
      let cmDuration = try await asset.load(.duration)
      duration = CMTimeGetSeconds(cmDuration)
    } catch {
      duration = nil
    }

    // Generate thumbnail from first frame
    let imageGenerator = AVAssetImageGenerator(asset: asset)
    imageGenerator.appliesPreferredTrackTransform = true
    imageGenerator.maximumSize = CGSize(width: maxSize * 2, height: maxSize * 2)

    let time = CMTimeMakeWithSeconds(0, preferredTimescale: 600)

    do {
      let (cgImage, _) = try await imageGenerator.image(at: time)
      let nsImage = NSImage(cgImage: cgImage, size: NSZeroSize)
      let scaledThumbnail = scaleImage(nsImage, maxSize: maxSize)
      return ThumbnailResult(thumbnail: scaledThumbnail, duration: duration)
    } catch {
      logger.error("Failed to generate video thumbnail: \(error.localizedDescription)")
      return ThumbnailResult(thumbnail: nil, duration: duration)
    }
  }

  private static func scaleImage(_ image: NSImage, maxSize: CGFloat) -> NSImage {
    let normalizedImage = normalizeRetinaLogicalSizeIfNeeded(image)
    let originalSize = normalizedImage.size
    guard originalSize.width > 0, originalSize.height > 0 else { return image }

    let scale: CGFloat
    if originalSize.width > originalSize.height {
      scale = min(maxSize / originalSize.width, 1.0)
    } else {
      scale = min(maxSize / originalSize.height, 1.0)
    }

    if scale >= 1.0 { return normalizedImage }

    let newSize = CGSize(
      width: originalSize.width * scale,
      height: originalSize.height * scale
    )

    let thumbnail = NSImage(size: newSize)
    thumbnail.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    normalizedImage.draw(
      in: NSRect(origin: .zero, size: newSize),
      from: NSRect(origin: .zero, size: originalSize),
      operation: .copy,
      fraction: 1.0
    )
    thumbnail.unlockFocus()

    return thumbnail
  }
}
