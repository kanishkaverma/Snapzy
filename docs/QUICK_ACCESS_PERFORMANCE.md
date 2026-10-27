# Quick Access thumbnail CPU and memory experiment

## Scope

Optimize the image branch of `ThumbnailGenerator` without changing video generation,
file-access ownership, or the capture retry schedule. The measured cause was decoding
full-size PNGs into `NSImage` before drawing a preview-sized image. ImageIO can decode
a thumbnail without retaining that full-size AppKit bitmap.

The fast path now requests the pixels needed for the current screen density directly
from ImageIO. It preserves logical size, DPI, EXIF orientation and alpha, and retains
the original AppKit path for formats ImageIO does not support (tested with PDF).

## Reproduce on macOS

Command Line Tools, Python 3 and a GUI login session are sufficient for the standalone
probe; no screen-recording permission or full Xcode is needed.

```bash
# Current code: one thumbnail per fresh process, plus functional checks.
scripts/run-quick-access-performance-probe.sh --max-rss-mib 100

# Original production source, same fixtures, compiler, isolation and assertions.
scripts/run-quick-access-performance-probe.sh --baseline-ref 5de92163 --iterations 1

# Red-capable gate: the original large PNG exceeds this budget (exit 1).
scripts/run-quick-access-performance-probe.sh --baseline-ref 5de92163 --max-rss-mib 100

# Optional stress case: five back-to-back calls without a UI run-loop drain.
scripts/run-quick-access-performance-probe.sh --iterations 5 --max-rss-mib 100
```

The script compiles the real production file with `-O` in Swift 6 language mode. It
makes the app's `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor` explicit on the enum in a
temporary copy, allowing Swift 6.1 CLT to reproduce that isolation. The only service
stub is sandbox bookmark access; the probe reads its own temporary fixtures. ImageIO,
AppKit, decoding, routing, retries, rendering, and thumbnail sizing are real. Source
hashes identify the production file before the actor annotation. Generated files and
binaries are removed on exit.

The input generator runs in a separate process so fixture allocation is not counted
in decoder peak RSS. Each image case then runs in a fresh process. `wall_ms` measures
the thumbnail calls and rendered checks; `process_cpu_s` and `peak_rss_mib` come from
`getrusage` and include process/framework startup. These are **not whole-app idle
CPU percentages, a recording benchmark, or app-wide resident-memory measurements**.
The final missing/corrupt-file case also includes the intentional retry sleeps.

## Results on `air`

Apple M1, 16 GiB RAM, macOS 15.7.5, Swift 6.1.2, Retina scale 2. Three sequential
baseline/candidate pairs, same machine and synthetic two-color fixtures; medians
below. Single-thumbnail results avoid accumulated autoreleased AppKit bitmaps in
a no-run-loop burst. Variance, real screenshot entropy, screen density and OS decoder
versions can change the absolute numbers.

| Input | CPU seconds before → after | Peak RSS MiB before → after | Wall ms before → after |
| --- | --- | --- | --- |
| JPEG, 6000×4000 | 0.02914 → 0.02418 | 26.52 → 17.28 | 29.03 → 9.82 |
| PNG, 6000×4000 | 0.13026 → 0.07756 | 115.53 → 24.55 | 117.00 → 63.96 |
| PNG, 16000×2000 | 0.16656 → 0.09435 | 144.89 → 32.16 | 153.03 → 80.61 |
| PNG, 80×40 | 0.01620 → 0.01530 | 19.70 → 14.61 | 2.85 → 1.47 |
| TIFF, 800×400 | 0.01941 → 0.01666 | 24.38 → 17.95 | 6.19 → 3.03 |
| GIF, 800×400 | 0.02082 → 0.01838 | 22.73 → 16.63 | 7.62 → 4.52 |

For the large PNGs, this is about **40–43% less process CPU** and **78–79% lower
peak process RSS** for one thumbnail. This does not imply those percentages apply
to the entire app.

Five-call stress results also improved for PNG: 24 MP CPU 0.58988 → 0.33625 s,
wide PNG 0.77861 → 0.42038 s. Peak RSS was 494.16 → 28.20 MiB and
639.06 → 35.52 MiB respectively. These larger memory deltas include accumulation
of autoreleased baseline bitmaps without a normal app event-loop drain; do not use
them as a claim about steady-state app memory. The burst JPEG CPU result was a
tradeoff: 0.05356 → 0.05937 s, despite faster wall time and lower peak RSS.

Raw runs, including checksums and all assertions, are in
[`benchmarks/quick-access-thumbnail-air.txt`](benchmarks/quick-access-thumbnail-air.txt).
The seventh measurement in each raw run includes missing/corrupt-file retry checks,
not just successful decode work.

## Hill-climbing decisions

1. **Keep:** decode at thumbnail resolution and construct `NSImage` from those
   pixels, avoiding full-size AppKit decode/redraw. The 100 MiB gate fails on the
   original source and passes on the optimized source.
2. **Reject:** an additional autorelease pool around the ImageIO helper. Three
   trial runs showed no consistent CPU/RSS benefit; it is not in the patch.
3. **Correct before accepting:** a simple longest-logical-edge pixel cap reduced
   density on the short pixel axis of non-square-DPI images. Compute the decode
   scale from both oriented pixel axes instead. The density assertion now checks
   this case as well as ordinary Retina images.

## Functional checks actually run

- Rendered red/blue regions, nonempty output, bounded logical size, and aspect ratio
  for JPEG, PNG, very wide PNG, small PNG, TIFF and GIF.
- Alpha preservation for transparent PNG.
- Retina/DPI logical sizing, non-square DPI, and adequate pixel density on both axes.
- All eight EXIF orientations, with assertions on rendered color positions as well
  as dimensions (not just metadata checks).
- PDF fallback through AppKit.
- No upscaling of small images.
- Public image/video routing API's image branch and its backwards-compatible wrapper.
- A file appearing after the first attempt succeeds via the existing retry.
- Missing and corrupt images return nil after the existing retry schedule.
- Invalid/non-finite preview sizes return nil (new safety guard; skipped for baseline).

These are rendered-output regression checks, not byte-identical resampling checks.
Photographic sharpness, interpolation edges and wide-gamut color fidelity have not
been visually approved; the two decoder paths need not produce identical pixels.

## Verification limits and remaining app smoke test

On this machine, `swift build --package-path Packages/SnapzyCLIKit` passes.
`swift test --package-path Packages/SnapzyCLIKit` is blocked by `no such module
'XCTest'`. A full Snapzy build/test is blocked because only Command Line Tools are
installed, not Xcode. The existing video-editor probe also requires a newer compiler
flag (`-default-isolation`) than this CLT supports. No full-app success is claimed.

With full Xcode installed, run:

```bash
xcodebuild test -project Snapzy.xcodeproj -scheme Snapzy \
  -configuration Debug -destination 'platform=macOS,arch=arm64'
scripts/build_and_run.sh
```

Then verify a real fullscreen/area capture's Quick Access card, dragging/copying,
opening/pinning, an imported transparent/high-DPI/rotated image, a GIF and a video
thumbnail with duration, and normal screen-recording start/stop. Measure actual idle,
capture and recording CPU/RSS separately before making app-wide performance claims.
