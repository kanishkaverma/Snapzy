// Compiles alongside the unchanged production ThumbnailGenerator. The sandbox
// shim only replaces bookmark access; decoding, retries and rendering are real.
// The runner also makes the app's default MainActor isolation explicit for CLT.
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

final class ProbeAccess: Sendable { func stop() {} }
@MainActor
final class SandboxFileAccessManager {
  static let shared = SandboxFileAccessManager()
  func beginAccessingURL(_ url: URL) -> ProbeAccess { ProbeAccess() }
}

@main
struct ThumbnailProbe {
  static func fixture(_ url: URL, width: Int, height: Int, type: CFString,
                      properties: [CFString: Any] = [:], transparent: Bool = false) {
    let context = CGContext(data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for (rect, color) in [
      (CGRect(x: 0, y: 0, width: width / 2, height: height), NSColor.red),
      (CGRect(x: width / 2, y: 0, width: width / 2, height: height), NSColor.blue)
    ] {
      if transparent && rect.origin.x > 0 { continue }
      context.setFillColor(color.cgColor)
      context.fill(rect)
    }
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
  }

  @MainActor
  static func main() async {
    _ = NSApplication.shared
    let args = CommandLine.arguments
    let directory = URL(fileURLWithPath: args[2], isDirectory: true)
    if args[1] == "--fixtures" {
      fixture(directory.appendingPathComponent("large.jpg"), width: 6000, height: 4000, type: UTType.jpeg.identifier as CFString)
      fixture(directory.appendingPathComponent("large.png"), width: 6000, height: 4000, type: UTType.png.identifier as CFString)
      fixture(directory.appendingPathComponent("wide.png"), width: 16000, height: 2000, type: UTType.png.identifier as CFString)
      fixture(directory.appendingPathComponent("small.png"), width: 80, height: 40, type: UTType.png.identifier as CFString)
      fixture(directory.appendingPathComponent("sample.tiff"), width: 800, height: 400, type: UTType.tiff.identifier as CFString)
      fixture(directory.appendingPathComponent("sample.gif"), width: 800, height: 400, type: UTType.gif.identifier as CFString)
      fixture(directory.appendingPathComponent("transparent.png"), width: 800, height: 400, type: UTType.png.identifier as CFString, transparent: true)
      fixture(directory.appendingPathComponent("retina.png"), width: 800, height: 400, type: UTType.png.identifier as CFString,
        properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])
      fixture(directory.appendingPathComponent("anisotropic.tiff"), width: 800, height: 400, type: UTType.tiff.identifier as CFString,
        properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 72])
      fixture(directory.appendingPathComponent("rotated.jpg"), width: 800, height: 400, type: UTType.jpeg.identifier as CFString,
        properties: [kCGImagePropertyOrientation: 6])
      for orientation in 1...8 {
        fixture(directory.appendingPathComponent("orientation-\(orientation).jpg"), width: 800, height: 400,
          type: UTType.jpeg.identifier as CFString, properties: [kCGImagePropertyOrientation: orientation])
      }
      var box = CGRect(x: 0, y: 0, width: 800, height: 400)
      let pdf = CGContext(directory.appendingPathComponent("vector.pdf") as CFURL, mediaBox: &box, nil)!
      pdf.beginPDFPage(nil)
      pdf.setFillColor(NSColor.red.cgColor)
      pdf.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
      pdf.setFillColor(NSColor.blue.cgColor)
      pdf.fill(CGRect(x: 400, y: 0, width: 400, height: 400))
      pdf.endPDFPage()
      pdf.closePDF()
      return
    }
    if args[1] == "--functional" {
      await functionalChecks(directory)
      return
    }
    let name = args[3]
    let url = directory.appendingPathComponent(name)
    let iterationsIndex = args.firstIndex(of: "--iterations")
    let iterations = iterationsIndex.map { Int(args[$0 + 1])! } ?? 1
    precondition(iterations > 0)
    let start = DispatchTime.now().uptimeNanoseconds
    var checksum = 0
    for _ in 0..<iterations {
      guard let image = await ThumbnailGenerator.generateImageThumbnail(from: url),
            let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fatalError("Missing thumbnail for \(name)")
      }
      precondition(image.size.width > 0 && image.size.height > 0)
      precondition(max(image.size.width, image.size.height) <= 200.01, "Logical size exceeds request")
      let expectedAspect: CGFloat = name == "wide.png" ? 8 : (name.hasPrefix("large") ? 1.5 : 2)
      precondition(abs(image.size.width / image.size.height - expectedAspect) < 0.03, "Aspect ratio changed")
      // Render through AppKit, not just metadata: catches blank/incorrect decodes.
      let context = CGContext(data: nil, width: 40, height: 20,
        bitsPerComponent: 8, bytesPerRow: 160, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.draw(cg, in: CGRect(x: 0, y: 0, width: 40, height: 20))
      let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
      let left = 10 * 160 + 5 * 4
      let right = 10 * 160 + 35 * 4
      precondition(pixels[left] > 200 && pixels[left + 2] < 30 && pixels[left + 3] > 250, "Left half must remain red")
      precondition(pixels[right + 2] > 200 && pixels[right] < 30 && pixels[right + 3] > 250, "Right half must remain blue")
      checksum += cg.width + cg.height
    }
    if args.contains("--edge-cases") {
      let missing = await ThumbnailGenerator.generateImageThumbnail(from: directory.appendingPathComponent("missing.png"))
      precondition(missing == nil)
      let corrupt = directory.appendingPathComponent("corrupt.png")
      try! Data("not an image".utf8).write(to: corrupt)
      let invalid = await ThumbnailGenerator.generateImageThumbnail(from: corrupt)
      precondition(invalid == nil)
    }
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    let peakMiB = Double(usage.ru_maxrss) / 1_048_576
    let budgetIndex = args.firstIndex(of: "--max-rss-mib")
    let withinBudget = budgetIndex.map { peakMiB < Double(args[$0 + 1])! } ?? true
    print(String(format: "case=%@ iterations=%d wall_ms=%.3f process_cpu_s=%.6f peak_rss_mib=%.3f checksum=%d result=%@", name, iterations, elapsed, cpu, peakMiB, checksum, withinBudget ? "PASS" : "FAIL"))
    if !withinBudget {
      FileHandle.standardError.write(Data("FAIL: Peak thumbnail memory exceeds budget: \(peakMiB) MiB\n".utf8))
      exit(1)
    }
  }

  @MainActor
  static func functionalChecks(_ directory: URL) async {
    for (name, aspect) in [("transparent.png", 2.0), ("retina.png", 2.0),
                           ("anisotropic.tiff", 1.0), ("rotated.jpg", 0.5), ("vector.pdf", 2.0)] {
      let image = await ThumbnailGenerator.generateImageThumbnail(from: directory.appendingPathComponent(name))
      guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fatalError("Cannot render \(name)")
      }
      let actualAspect = image.size.width / image.size.height
      guard abs(actualAspect - aspect) < 0.03 else {
        fatalError("\(name): aspect \(actualAspect), expected \(aspect)")
      }
      precondition(max(image.size.width, image.size.height) <= 200.01)
      let bitmap = NSBitmapImageRep(cgImage: cg)
      let density = NSScreen.main?.backingScaleFactor ?? 1
      precondition(CGFloat(cg.width) >= floor(image.size.width * density))
      precondition(CGFloat(cg.height) >= floor(image.size.height * density))
      if name == "transparent.png" {
        precondition(bitmap.colorAt(x: cg.width * 3 / 4, y: cg.height / 2)!.alphaComponent < 0.01)
        precondition(bitmap.colorAt(x: cg.width / 4, y: cg.height / 2)!.redComponent > 0.9)
      }
      if name == "rotated.jpg" {
        precondition(bitmap.colorAt(x: cg.width / 2, y: cg.height / 4)!.redComponent > 0.9, "EXIF rotation must keep red at top")
        precondition(bitmap.colorAt(x: cg.width / 2, y: cg.height * 3 / 4)!.blueComponent > 0.9, "EXIF rotation must keep blue at bottom")
      }
      print("functional=\(name) logical=\(image.size) pixels=\(cg.width)x\(cg.height) result=PASS")
    }
    for orientation in 1...8 {
      let image = await ThumbnailGenerator.generateImageThumbnail(from: directory.appendingPathComponent("orientation-\(orientation).jpg"))!
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
      let bitmap = NSBitmapImageRep(cgImage: cg)
      let swapsAxes = orientation >= 5
      let first = bitmap.colorAt(x: swapsAxes ? cg.width / 2 : cg.width / 4,
                                y: swapsAxes ? cg.height / 4 : cg.height / 2)!
      let second = bitmap.colorAt(x: swapsAxes ? cg.width / 2 : cg.width * 3 / 4,
                                 y: swapsAxes ? cg.height * 3 / 4 : cg.height / 2)!
      let redFirst = [1, 4, 5, 6].contains(orientation)
      precondition((redFirst ? first.redComponent : first.blueComponent) > 0.9)
      precondition((redFirst ? second.blueComponent : second.redComponent) > 0.9)
      precondition(abs(image.size.width / image.size.height - (swapsAxes ? 0.5 : 2)) < 0.01)
    }
    print("functional=all-eight-exif-orientations result=PASS")
    let small = await ThumbnailGenerator.generateImageThumbnail(from: directory.appendingPathComponent("small.png"), maxSize: 500)
    let screenScale = NSScreen.main?.backingScaleFactor ?? 1
    precondition(small?.size == CGSize(width: 80 / screenScale, height: 40 / screenScale), "Small images must not upscale")
    if !CommandLine.arguments.contains("--legacy") {
      for invalid in [CGFloat.zero, -1, .infinity, .nan] {
        let image = await ThumbnailGenerator.generateImageThumbnail(from: directory.appendingPathComponent("small.png"), maxSize: invalid)
        precondition(image == nil, "Reject invalid preview dimensions")
      }
    }
    // Exercise the public routing API as well as its backwards-compatible wrapper.
    let routed = await ThumbnailGenerator.generate(from: directory.appendingPathComponent("small.png"))
    precondition(routed.thumbnail != nil && routed.duration == nil)
    let delayedURL = directory.appendingPathComponent("delayed.png")
    let writer = Task {
      try! await Task.sleep(nanoseconds: 50_000_000)
      try! FileManager.default.copyItem(at: directory.appendingPathComponent("small.png"), to: delayedURL)
    }
    let retried = await ThumbnailGenerator.generateImageThumbnail(from: delayedURL)
    await writer.value
    precondition(retried != nil, "The existing retry must recover when a capture file appears late")
    print("functional=small-no-upscale,routing,delayed-file-retry result=PASS")
    if !CommandLine.arguments.contains("--legacy") {
      print("functional=invalid-size result=PASS")
    }
  }
}
