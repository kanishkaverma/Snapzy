//
//  VideoEditorAnimatedGIFView.swift
//  Snapzy
//
//  NSViewRepresentable wrapper for displaying animated GIFs
//  Uses NSImageView with animates=true for native macOS GIF playback
//

import AppKit
import SwiftUI

/// Displays an animated GIF using native NSImageView
struct AnimatedGIFView: NSViewRepresentable {
  let url: URL

  final class Coordinator {
    var loadedURL: URL?
  }

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeNSView(context: Context) -> NSImageView {
    let imageView = NSImageView()
    imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.animates = true
    imageView.isEditable = false
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

    if let image = NSImage(contentsOf: url) {
      imageView.image = image
      context.coordinator.loadedURL = url
    }

    return imageView
  }

  func updateNSView(_ nsView: NSImageView, context: Context) {
    // Only re-load from disk when the URL actually changes.
    guard context.coordinator.loadedURL != url else { return }
    if let image = NSImage(contentsOf: url) {
      nsView.image = image
      nsView.animates = true
      context.coordinator.loadedURL = url
    }
  }

  static func dismantleNSView(_ nsView: NSImageView, coordinator: Coordinator) {
    nsView.animates = false
    nsView.image = nil
    coordinator.loadedURL = nil
  }
}
