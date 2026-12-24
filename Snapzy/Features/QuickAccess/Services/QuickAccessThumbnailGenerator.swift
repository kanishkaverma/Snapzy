//
//  ThumbnailGenerator.swift
//  Snapzy
//
//  Efficient thumbnail generation from image and video files
//

import AppKit
import AVFoundation
import CoreGraphics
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
    // Retry with backoff: 0ms, 100ms, 300ms
    let delays: [UInt64] = [0, 100, 300]
    let backingScale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }

    for (attempt, delayMs) in delays.enumerated() {
      if delayMs > 0 {
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
      }

      guard FileManager.default.fileExists(atPath: url.path) else {
        logger.warning("File not found on attempt \(attempt + 1): \(url.lastPathComponent)")
        continue
      }

      if let thumbnail = downsampleImageWithImageIO(at: url, maxSize: maxSize, backingScale: backingScale) {
        return thumbnail
      }

      logger.warning("ImageIO thumbnail load failed on attempt \(attempt + 1): \(url.lastPathComponent)")
    }

    logger.error("Thumbnail generation failed after \(delays.count) attempts: \(url.lastPathComponent)")
    return nil
  }

  /// Downsample directly via ImageIO without decoding the full-resolution bitmap into RAM.
  private static func downsampleImageWithImageIO(
    at url: URL,
    maxSize: CGFloat,
    backingScale: CGFloat
  ) -> NSImage? {
    autoreleasepool {
      let sourceOptions: [CFString: Any] = [
        kCGImageSourceShouldCache: false
      ]
      guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
        return nil
      }

      var sourcePixelWidth: CGFloat = 0
      var sourcePixelHeight: CGFloat = 0
      var fileScaleFactor: CGFloat?

      if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] {
        var pw = (properties[kCGImagePropertyPixelWidth] as? CGFloat)
          ?? (properties[kCGImagePropertyPixelWidth] as? NSNumber).map { CGFloat($0.doubleValue) }
          ?? 0
        var ph = (properties[kCGImagePropertyPixelHeight] as? CGFloat)
          ?? (properties[kCGImagePropertyPixelHeight] as? NSNumber).map { CGFloat($0.doubleValue) }
          ?? 0

        // EXIF orientations 5..8 swap width and height after transform.
        if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           orientation >= 5 && orientation <= 8 {
          swap(&pw, &ph)
        }
        sourcePixelWidth = pw
        sourcePixelHeight = ph

        if let dpiW = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
           let dpiH = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue,
           dpiW > 0, dpiH > 0 {
          let scale = max(dpiW, dpiH) / 72.0
          if scale.isFinite && scale > 0 {
            fileScaleFactor = CGFloat(scale)
          }
        }
      }

      let effectiveDisplayScale = max(backingScale, 1.0)
      let logicalScale = max(fileScaleFactor ?? effectiveDisplayScale, 1.0)
      let sourceMaxPixel = max(sourcePixelWidth, sourcePixelHeight)

      let requestedMaxPixels: Int
      if sourceMaxPixel > 0 {
        let logicalW = sourcePixelWidth / logicalScale
        let logicalH = sourcePixelHeight / logicalScale
        let fitScale = min(maxSize / max(logicalW, logicalH), 1.0)
        let targetLogicalMax = max(logicalW, logicalH) * fitScale
        let targetPixels = ceil(targetLogicalMax * effectiveDisplayScale)
        requestedMaxPixels = max(1, Int(min(targetPixels, sourceMaxPixel)))
      } else {
        requestedMaxPixels = max(1, Int(ceil(maxSize * effectiveDisplayScale)))
      }

      let downsampleOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: requestedMaxPixels
      ]

      guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
        imageSource,
        0,
        downsampleOptions as CFDictionary
      ) else {
        return nil
      }

      let logicalSize: NSSize
      if sourcePixelWidth > 0, sourcePixelHeight > 0 {
        let logicalW = sourcePixelWidth / logicalScale
        let logicalH = sourcePixelHeight / logicalScale
        let fitScale = min(maxSize / max(logicalW, logicalH), 1.0)
        logicalSize = NSSize(width: logicalW * fitScale, height: logicalH * fitScale)
      } else {
        let cgW = CGFloat(cgImage.width)
        let cgH = CGFloat(cgImage.height)
        let fitScale = min(maxSize / max(cgW, cgH), 1.0)
        logicalSize = NSSize(width: cgW * fitScale, height: cgH * fitScale)
      }

      return NSImage(cgImage: cgImage, size: logicalSize)
    }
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
      let backingScale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }
      let logicalW = CGFloat(cgImage.width) / max(backingScale, 1.0)
      let logicalH = CGFloat(cgImage.height) / max(backingScale, 1.0)
      let fitScale = min(maxSize / max(logicalW, logicalH, 1.0), 1.0)
      let logicalSize = NSSize(width: logicalW * fitScale, height: logicalH * fitScale)
      return ThumbnailResult(thumbnail: NSImage(cgImage: cgImage, size: logicalSize), duration: duration)
    } catch {
      logger.error("Failed to generate video thumbnail: \(error.localizedDescription)")
      return ThumbnailResult(thumbnail: nil, duration: duration)
    }
  }
}
