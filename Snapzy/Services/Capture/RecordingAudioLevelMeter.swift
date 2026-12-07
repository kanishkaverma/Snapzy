//
//  RecordingAudioLevelMeter.swift
//  Snapzy
//
//  Publishes a smoothed, normalized 0...1 audio level derived read-only from the
//  live recording CMSampleBuffers (system audio + microphone). Used by the
//  recording status bar to drive an ambient waveform. Metering never mutates the
//  buffers, so it has zero effect on the AVAssetWriter recording path.
//

import Accelerate
import AVFoundation
import Combine
import CoreFoundation
import CoreMedia
import Foundation

nonisolated enum AudioLevelSource {
  case system
  case microphone
}

/// Thread-safe audio-level meter. `ingest(_:source:)` is safe to call from the
/// `nonisolated` capture delegate queues; only the final `level` publish hops to main.
nonisolated final class RecordingAudioLevelMeter: ObservableObject, @unchecked Sendable {
  /// Smoothed, normalized level in `0...1`, published on the main thread ~30Hz.
  @MainActor @Published private(set) var level: Float = 0

  private let queue = DispatchQueue(label: "com.trongduong.snapzy.recording.audiolevel", qos: .userInteractive)
  private let enabledLock = NSLock()
  private var _isEnabled = true

  // Per-source most-recent RMS (guarded by `queue`).
  private var systemRMS: Float = 0
  private var micRMS: Float = 0
  private var smoothed: Float = 0
  private var isFrozen = false
  private var lastPublish: CFAbsoluteTime = 0
  private var lastPublishedValue: Float = -1

  // Tunables — voice-reactive envelope.
  private let attack: Float = 0.5 // fast rise → snappy response to loud speech
  private let decay: Float = 0.08 // slow fall → soft, ocean-like settle
  private let noiseFloorDB: Float = -50 // gate room hiss below this → clean silence
  private let minDB: Float = -54 // low end of usable window (whisper territory)
  private let maxDB: Float = -6 // loud speech saturates near here → tall peaks
  private let silenceKnee: Float = 0.12 // below this normalized level → still 0 (room tone)
  private var publishInterval: CFAbsoluteTime {
    if NSClassFromString("XCTestCase") != nil {
      return 0
    }
    return 1.0 / 25.0
  }

  /// Enable or disable live metering. Defaults to `true`; `ScreenRecordingManager` disables it
  /// when no waveform UI is active (mic off / GIF / headless) to avoid per-buffer RMS work.
  func setEnabled(_ enabled: Bool) {
    enabledLock.withLock { _isEnabled = enabled }
  }

  // MARK: - Ingest

  /// Compute RMS off the caller's queue (zero-copy, read-only) then update state serially.
  func ingest(_ sampleBuffer: CMSampleBuffer, source: AudioLevelSource) {
    let enabled = enabledLock.withLock { _isEnabled }
    guard enabled, let rms = Self.rms(from: sampleBuffer) else { return }
    queue.async { [weak self] in
      guard let self, !self.isFrozen else { return }
      switch source {
      case .system: systemRMS = rms
      case .microphone: micRMS = rms
      }
      recompute()
    }
  }

  // MARK: - Lifecycle

  /// Hold the current level (called on pause) — stops decaying to 0.
  func freeze() {
    queue.async { [weak self] in self?.isFrozen = true }
  }

  /// Resume metering (called on resume).
  func unfreeze() {
    queue.async { [weak self] in self?.isFrozen = false }
  }

  /// Zero everything (called on stop/cleanup).
  func reset() {
    enabledLock.withLock { _isEnabled = true }
    queue.async { [weak self] in
      guard let self else { return }
      systemRMS = 0
      micRMS = 0
      smoothed = 0
      isFrozen = false
      lastPublish = 0
      lastPublishedValue = -1
      publish(0)
    }
  }

  // MARK: - Private

  private func recompute() {
    let combined = max(systemRMS, micRMS)
    let blend = combined > smoothed ? attack : decay
    smoothed = smoothed * (1 - blend) + combined * blend

    // Gate room hiss below the noise floor to a clean 0, then map the usable
    // window (minDB…maxDB) to 0…1 so whispers read low and loud speech saturates.
    let db = 20 * log10(max(smoothed, 1e-7))
    let gated = db < noiseFloorDB ? minDB : db
    let mapped = max(0, min(1, (gated - minDB) / (maxDB - minDB)))

    // Soft low-end knee: collapse residual room tone (below `silenceKnee`) to a
    // clean 0 so the wave stays still when the user isn't speaking, then rescale
    // the remainder to a full 0…1 so real sound clearly lifts it above rest.
    let norm = mapped <= silenceKnee ? 0 : (mapped - silenceKnee) / (1 - silenceKnee)

    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastPublish >= publishInterval else { return }
    // Suppress redundant main-thread publishes when level hasn't changed meaningfully (e.g. silence).
    if lastPublishedValue >= 0, abs(norm - lastPublishedValue) < 0.005, (norm == 0) == (lastPublishedValue == 0) {
      return
    }
    lastPublish = now
    lastPublishedValue = norm
    publish(norm)
  }

  private func publish(_ value: Float) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.level != value else { return }
      self.level = value
    }
  }

  /// Root-mean-square amplitude across every sample/channel of a PCM audio buffer.
  /// Reads directly from the sample buffer's retained `CMBlockBuffer` (zero heap copy)
  /// and accelerates Float32 buffers with vDSP.
  private static func rms(from sampleBuffer: CMSampleBuffer) -> Float? {
    guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
          let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
      return nil
    }
    let frames = CMSampleBufferGetNumSamples(sampleBuffer)
    guard frames > 0 else { return nil }

    let asbd = asbdPtr.pointee
    let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
    let bits = asbd.mBitsPerChannel

    // Determine AudioBufferList size needed (usually 1 buffer interleaved or 2 buffers non-interleaved).
    var bufferListSizeNeeded = 0
    let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer,
      bufferListSizeNeededOut: &bufferListSizeNeeded,
      bufferListOut: nil,
      bufferListSize: 0,
      blockBufferAllocator: nil,
      blockBufferMemoryAllocator: nil,
      flags: 0,
      blockBufferOut: nil
    )
    guard (probeStatus == noErr || probeStatus == kCMSampleBufferError_BufferHasNoSampleSizes),
          bufferListSizeNeeded > 0 else {
      return nil
    }

    let rawBuffer = UnsafeMutableRawPointer.allocate(
      byteCount: bufferListSizeNeeded,
      alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawBuffer.deallocate() }
    let ablPointer = rawBuffer.bindMemory(to: AudioBufferList.self, capacity: 1)

    var retainedBlockBuffer: CMBlockBuffer?
    let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer,
      bufferListSizeNeededOut: nil,
      bufferListOut: ablPointer,
      bufferListSize: bufferListSizeNeeded,
      blockBufferAllocator: kCFAllocatorDefault,
      blockBufferMemoryAllocator: kCFAllocatorDefault,
      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
      blockBufferOut: &retainedBlockBuffer
    )
    guard status == noErr else { return nil }

    return withExtendedLifetime(retainedBlockBuffer) {
      let buffers = UnsafeMutableAudioBufferListPointer(ablPointer)
      var sumSquares: Double = 0
      var total = 0

      for buffer in buffers {
        guard let data = buffer.mData else { continue }
        let byteCount = Int(buffer.mDataByteSize)
        if isFloat, bits == 32 {
          let count = byteCount / MemoryLayout<Float>.size
          guard count > 0 else { continue }
          let ptr = data.assumingMemoryBound(to: Float.self)
          var bufferSumSq: Float = 0
          vDSP_svesq(ptr, 1, &bufferSumSq, vDSP_Length(count))
          sumSquares += Double(bufferSumSq)
          total += count
        } else if !isFloat, bits == 16 {
          let count = byteCount / MemoryLayout<Int16>.size
          let ptr = data.assumingMemoryBound(to: Int16.self)
          let invScale = 1.0 / Double(Int16.max)
          var intSumSq: Double = 0
          for i in 0 ..< count {
            let s = Double(ptr[i]) * invScale
            intSumSq += s * s
          }
          sumSquares += intSumSq
          total += count
        } else if !isFloat, bits == 32 {
          let count = byteCount / MemoryLayout<Int32>.size
          let ptr = data.assumingMemoryBound(to: Int32.self)
          let invScale = 1.0 / Double(Int32.max)
          var intSumSq: Double = 0
          for i in 0 ..< count {
            let s = Double(ptr[i]) * invScale
            intSumSq += s * s
          }
          sumSquares += intSumSq
          total += count
        }
      }

      guard total > 0 else { return nil }
      return Float((sumSquares / Double(total)).squareRoot())
    }
  }

  func flushQueueForTesting() {
    queue.sync {}
  }
}
