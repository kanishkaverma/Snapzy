//
//  PreferencesQuickAccessPreviewThumbnail.swift
//  Snapzy
//
//  Screenshot-like thumbnail used by the Quick Access settings preview.
//

import AppKit
import Foundation
import ImageIO
import SwiftUI

struct QuickAccessSettingsPreviewThumbnail: View {
  let width: CGFloat
  let height: CGFloat

  @Environment(\.colorScheme) private var colorScheme

  @MainActor private static var cachedLightWallpaperImage: NSImage?
  @MainActor private static var cachedDarkWallpaperImage: NSImage?
  @MainActor private static var didAttemptLightLoad = false
  @MainActor private static var didAttemptDarkLoad = false

  @MainActor
  static func clearCache() {
    cachedLightWallpaperImage = nil
    cachedDarkWallpaperImage = nil
    didAttemptLightLoad = false
    didAttemptDarkLoad = false
  }

  @MainActor
  private static func loadBundledWallpaper(named resourceName: String) -> NSImage? {
    let candidates = [
      Bundle.main.url(forResource: resourceName, withExtension: "jpg", subdirectory: "Wallpapers"),
      Bundle.main.url(forResource: resourceName, withExtension: "jpg", subdirectory: "Resources/Wallpapers"),
      Bundle.main.url(forResource: resourceName, withExtension: "jpg"),
    ]
    for url in candidates.compactMap({ $0 }) {
      if let downsampled = downsampledThumbnail(from: url, maxPixelSize: 480) {
        return downsampled
      }
    }
    return nil
  }

  private static func downsampledThumbnail(from url: URL, maxPixelSize: Int) -> NSImage? {
    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
      return nil
    }
    let thumbOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
      return nil
    }
    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
  }

  @MainActor
  private static func lightWallpaper() -> NSImage? {
    if !didAttemptLightLoad {
      didAttemptLightLoad = true
      cachedLightWallpaperImage = loadBundledWallpaper(named: "default-tahoe-light")
    }
    return cachedLightWallpaperImage
  }

  @MainActor
  private static func darkWallpaper() -> NSImage? {
    if !didAttemptDarkLoad {
      didAttemptDarkLoad = true
      cachedDarkWallpaperImage = loadBundledWallpaper(named: "default-tahoe-dark")
    }
    return cachedDarkWallpaperImage
  }

  private var previewWallpaperImage: NSImage? {
    switch colorScheme {
    case .dark:
      return Self.darkWallpaper() ?? Self.lightWallpaper()
    case .light:
      return Self.lightWallpaper() ?? Self.darkWallpaper()
    @unknown default:
      return Self.lightWallpaper() ?? Self.darkWallpaper()
    }
  }

  var body: some View {
    ZStack {
      wallpaperBackground

      LinearGradient(
        colors: [
          Color.black.opacity(0.04),
          Color.black.opacity(0.22),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )
    }
    .frame(width: width, height: height)
    .clipped()
  }

  @ViewBuilder
  private var wallpaperBackground: some View {
    if let image = previewWallpaperImage {
      Image(nsImage: image)
        .resizable()
        .scaledToFill()
        .frame(width: width, height: height)
        .clipped()
    } else {
      fallbackWallpaperGradient
    }
  }

  private var fallbackWallpaperGradient: some View {
    ZStack {
      LinearGradient(
        colors: fallbackGradientColors,
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )

      RoundedRectangle(cornerRadius: height * 0.7)
        .fill(
          LinearGradient(
            colors: [
              Color(red: 0.82, green: 0.72, blue: 1.0).opacity(0.52),
              Color(red: 0.14, green: 0.54, blue: 1.0).opacity(0.18),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .frame(width: width * 0.78, height: height * 1.34)
        .rotationEffect(.degrees(-24))
        .offset(x: width * 0.28, y: -height * 0.08)
        .blur(radius: 5)
    }
  }

  private var fallbackGradientColors: [Color] {
    switch colorScheme {
    case .dark:
      return [
        Color(red: 0.02, green: 0.03, blue: 0.24),
        Color(red: 0.04, green: 0.26, blue: 0.78),
        Color(red: 0.58, green: 0.42, blue: 0.94),
      ]
    case .light:
      return [
        Color(red: 0.68, green: 0.84, blue: 0.98),
        Color(red: 0.88, green: 0.94, blue: 0.98),
        Color(red: 0.78, green: 0.74, blue: 0.96),
      ]
    @unknown default:
      return [
        Color(red: 0.68, green: 0.84, blue: 0.98),
        Color(red: 0.88, green: 0.94, blue: 0.98),
        Color(red: 0.78, green: 0.74, blue: 0.96),
      ]
    }
  }
}
