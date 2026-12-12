import Cocoa

private var toolKindKey: UInt8 = 0

/// Result of an off-main PNG save (encode/write).
private enum SaveOutcome {
    case success
    case failure(String)
}

/// Tools that carry a dash style. One definition: the canvas and the toolbar each had their own copy,
/// so adding a kind would have made "can set dashes" and "shows the dash control" disagree.
private let outlineKinds: Set<AnnotationShape.Kind> = [.rect, .ellipse, .arrow, .line]

/// Tools whose annotations carry a stroke width (and show the width popup).
private let strokeWidthKinds: Set<AnnotationShape.Kind> =
    [.rect, .ellipse, .arrow, .line, .highlighter]

/// Fluorescent-marker ink strength. Kept this high because the highlighter is drawn with a
/// multiply blend: dark content stays dark and legible instead of being washed out, so the
/// ink can be vivid without destroying whatever is underneath it. With source-over this
/// value would have to stay near 0.5 to keep text readable (see the ink comment in renderShape).
private let highlighterAlpha: CGFloat = 0.85

// MARK: - Highlighter marker tuning

/// How much wider the wet edge is than the core of the stroke. Real felt-tip ink wicks a
/// little past the tip's footprint.
///
/// Width of the soft edge, in document pixels, and how far the density-carrying passes stop short
/// of the ends. Both are *absolute*, not fractions of the nib: ink wicks into paper over a
/// fibre-scale distance, so a 240 px highlighter should not have a 30 px soft edge. Making them
/// fixed also pins the pass count — with the falloff always the same width, the same number of
/// passes always gives the same step size, so nothing has to grow with the nib (the count used to
/// climb to 40 passes for thick strokes purely to stop the steps resolving).
private let highlighterEdgeWidth: CGFloat = 3.5
private let highlighterEndFade: CGFloat = 3.0
private let highlighterPassCount = 18
/// The density the outermost pass falls to. That pass's own outline cuts it off square, so its
/// density *is* the size of the step at the edge; it is kept matched to the step between passes.
private let highlighterDensityDrop: CGFloat = 0.955

/// Cross-section density profile of the marker as (halfWidth, density) pairs — halfWidths are in
/// document pixels from the centreline. A felt tip lays down a plateau in the middle and a falloff
/// of fixed width at the edge; the passes are spaced evenly across that falloff and their densities
/// solved into per-pass alphas (see `highlighterPassAlphas`).
private func highlighterProfile(for width: CGFloat) -> [(halfWidth: CGFloat, density: CGFloat)] {
    let outer = width / 2
    let inner = max(outer * 0.15, outer - highlighterEdgeWidth)
    return (0..<highlighterPassCount).map { i in
        let t = CGFloat(i) / CGFloat(highlighterPassCount - 1)
        return (halfWidth: inner + (outer - inner) * t, density: 1 - highlighterDensityDrop * t)
    }
}
/// How far the ink boundary wanders sideways, as a fraction of the stroke width, and over what
/// distance. A geometrically perfect edge is the clearest giveaway that a stroke is synthetic —
/// ink follows the paper's fibres, so the boundary should be slightly uneven. The wobble is
/// low-frequency (period ~10 px) so it reads as wicking rather than as raggedness.
private let highlighterCombAmplitude: CGFloat = 0.02
private let highlighterCombPeriod: CGFloat = 10

/// Peak strength of the paper grain, i.e. how much of the ink the roughest speckle may thin
/// out (0 = flat ink, 1 = grain can erase the ink completely).
///
/// Capped by the density budget rather than by taste: the grain is applied by removing ink, so
/// it drags the mean density down by roughly half this value, and the passes that build the
/// cross-section cannot exceed alpha 1 to compensate. At 0.42 the mean loss (~0.22) exceeded
/// `highlighterAlpha`'s remaining headroom (0.15), so the profile saturated and the marker
/// silently plateaued at ~0.78 no matter what the knob said.
private let highlighterGrainStrength: CGFloat = 0.26
/// Exponential smoothing applied to the incoming pointer while drawing freehand. Most of the
/// visible smoothing actually comes from rendering the samples as a Catmull-Rom curve rather
/// than a polyline: over the same samples, edge jaggedness measures ~7 px as a polyline, ~1.3 px
/// through the spline, and ~1.0 px through the spline over these smoothed samples. Set to 1 to
/// disable the filter entirely if the slight trailing lag is unwelcome.
private let highlighterSmoothing: CGFloat = 0.4

/// Deterministic RNG so the grain tile is identical on every run — the live canvas, the
/// exported PNG and the verification harness all see exactly the same texture.
private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0) }
}

/// Seamless value noise. The lattice indices wrap, so the tile can be drawn with
/// `byTiling: true` without visible seams where one copy meets the next.
private func periodicValueNoise(size: Int, lattice: Int, seed: UInt64) -> [Double] {
    var rng = SplitMix64(state: seed)
    let l = max(2, lattice)
    var grid = [Double](repeating: 1, count: l * l)
    for i in grid.indices { grid[i] = rng.unit() }
    @inline(__always) func g(_ x: Int, _ y: Int) -> Double {
        grid[((y % l) + l) % l * l + (((x % l) + l) % l)]
    }

    var out = [Double](repeating: 1, count: size * size)
    let cells = Double(l)
    let n = Double(size)
    for y in 0..<size {
        let fy = Double(y) / n * cells
        let y0 = Int(fy), ty = fy - Double(y0)
        let sy = ty * ty * (3 - 2 * ty)             // smoothstep, so no lattice creases
        for x in 0..<size {
            let fx = Double(x) / n * cells
            let x0 = Int(fx), tx = fx - Double(x0)
            let sx = tx * tx * (3 - 2 * tx)
            let a = g(x0, y0) + (g(x0 + 1, y0) - g(x0, y0)) * sx
            let b = g(x0, y0 + 1) + (g(x0 + 1, y0 + 1) - g(x0, y0 + 1)) * sx
            out[y * size + x] = a + (b - a) * sy
        }
    }
    return out
}

/// Rescales to 0…1 so octaves with different variance (a box blur shrinks it) mix evenly.
private func normalized(_ a: [Double]) -> [Double] {
    guard let lo = a.min(), let hi = a.max(), hi > lo else { return a.map { _ in 0.5 } }
    return a.map { ($0 - lo) / (hi - lo) }
}

/// Box blur over a torus, so the tile still seams correctly after blurring.
private func torusBlur(_ src: [Double], size: Int) -> [Double] {
    var out = [Double](repeating: 0, count: size * size)
    for y in 0..<size {
        for x in 0..<size {
            var sum = 0.0
            for dy in -1...1 {
                for dx in -1...1 {
                    sum += src[((y + dy + size) % size) * size + ((x + dx + size) % size)]
                }
            }
            out[y * size + x] = sum / 9
        }
    }
    return out
}

/// The paper grain used to thin the highlighter's ink unevenly. Three octaves, because real
/// paper does not have a single feature size: per-pixel speckle, ~3 px fibre clumps, and a
/// slow ~16 px mottle. Only the alpha channel is meaningful — drawn with `.destinationOut`.
///
/// Note the fine octave is plain white noise and the mottle uses a deliberately coarse lattice:
/// value noise whose lattice is close to the pixel pitch aliases into visible streaks.
private struct GrainTile {
    let image: CGImage
    /// Mean of the tile's alpha. The grain only ever *removes* ink, so the core has to be
    /// drawn denser to compensate or the marker would come out weaker than `highlighterAlpha`.
    let meanAlpha: CGFloat
}

private func makeHighlighterGrainTile(size: Int) -> GrainTile? {
    let count = size * size
    var rng = SplitMix64(state: 0xC0FF_EE01_5EED)
    let speckle = (0..<count).map { _ in rng.unit() }
    let fibre = normalized(torusBlur(speckle, size: size))
    let mottle = normalized(periodicValueNoise(size: size, lattice: max(4, size / 16),
                                               seed: 0xB29F_1E33))
    let fine = normalized(speckle)

    var pixels = [UInt8](repeating: 0, count: count * 4)
    var alphaSum = 0.0
    for i in 0..<count {
        var v = fine[i] * 0.25 + fibre[i] * 0.35 + mottle[i] * 0.40
        v = min(max((v - 0.5) * 1.7 + 0.5, 0), 1)     // push contrast around mid-grey
        let a = v * highlighterGrainStrength
        alphaSum += a
        let byte = UInt8((a * 255).rounded())
        let o = i * 4
        // Premultiplied white: R=G=B=A keeps the bitmap valid. Only alpha is consumed, so
        // the tile works as a per-pixel knockout mask for the ink drawn into the layer.
        pixels[o] = byte; pixels[o + 1] = byte; pixels[o + 2] = byte; pixels[o + 3] = byte
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                              provider: provider, decode: nil,
                              shouldInterpolate: true, intent: .defaultIntent) else { return nil }
    return GrainTile(image: image, meanAlpha: CGFloat(alphaSum / Double(count)))
}

/// Built once, on first use.
private let highlighterGrain: GrainTile? = makeHighlighterGrainTile(size: 256)

/// Adds `pts` to `path` as a smooth curve through every sample (Catmull-Rom converted to
/// cubic Béziers). A two-point stroke stays an exact straight line, so the default
/// horizontal swipe renders byte-identically to before freehand existed.
private func addSmoothStroke(_ pts: [CGPoint], to path: CGMutablePath) {
    guard pts.count >= 2 else { return }
    path.move(to: pts[0])
    guard pts.count > 2 else { path.addLine(to: pts[1]); return }
    let last = pts.count - 1
    for i in 0..<last {
        let p1 = pts[i], p2 = pts[i + 1]
        // End segments get a one-sided tangent instead of the Catmull-Rom one. The interior
        // formula reads a sample from the far side of the endpoint, so when the final segment is
        // much shorter than its neighbours — which is exactly what trimming a band for the end fade
        // produces — the control point lands beyond the endpoint and the curve overshoots past it.
        // Keeping both controls inside the segment makes an overshoot impossible.
        let p0 = i > 0 ? pts[i - 1] : p1
        let p3 = i + 2 <= last ? pts[i + 2] : p2
        let c1 = i == 0
            ? CGPoint(x: p1.x + (p2.x - p1.x) / 3, y: p1.y + (p2.y - p1.y) / 3)
            : CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
        let c2 = i == last - 1
            ? CGPoint(x: p2.x - (p2.x - p1.x) / 3, y: p2.y - (p2.y - p1.y) / 3)
            : CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
        path.addCurve(to: p2, control1: c1, control2: c2)
    }
}

/// Resamples a polyline to evenly spaced points. The stroker's cost is driven by the number of
/// curve segments it has to flatten, and each band pass pays that cost again — freehand capture
/// records a sample every ~3 screen points, which is far denser than a smooth highlight needs
/// (a long drag reached 2300 segments and made an 11-pass render 5× slower than it had to be).
/// Spacing is tied to the stroke width, and capped so a very long drag cannot blow the budget.
private func resampledStroke(_ pts: [CGPoint], spacing: CGFloat) -> [CGPoint] {
    guard pts.count >= 2 else { return pts }
    var arc: [CGFloat] = [0]
    for i in 1..<pts.count {
        arc.append(arc[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
    }
    let total = arc[arc.count - 1]
    guard total > spacing else { return pts }
    let step = max(spacing, total / 500)
    var out: [CGPoint] = [pts[0]]
    var target = step
    var seg = 1
    while target < total && seg < arc.count {
        while seg < arc.count - 1 && arc[seg] < target { seg += 1 }
        let len = arc[seg] - arc[seg - 1]
        let t = len > 0 ? (target - arc[seg - 1]) / len : 0
        out.append(CGPoint(x: pts[seg - 1].x + (pts[seg].x - pts[seg - 1].x) * t,
                           y: pts[seg - 1].y + (pts[seg].y - pts[seg - 1].y) * t))
        target += step
    }
    // The endpoint is exact, but appending it unconditionally can leave a final segment a fraction
    // of a step long. That matters: a very short final segment turns any sideways displacement of
    // the previous sample into a large *angle*, and a butt cap rotated by a large angle sticks out
    // by up to half the nib along the path. Replacing the previous sample keeps the endpoint exact
    // and the final segment at least half a step long.
    let endpoint = pts[pts.count - 1]
    if let lastEmitted = out.last {
        let gap = hypot(endpoint.x - lastEmitted.x, endpoint.y - lastEmitted.y)
        if gap > 0.01 {
            if gap < step * 0.5, out.count >= 2 { out[out.count - 1] = endpoint } else { out.append(endpoint) }
        }
    } else {
        out.append(endpoint)
    }
    return out
}

/// Cuts `distance` off both ends of a polyline, interpolating the new endpoints. Returns an
/// empty array when the stroke is too short to leave anything behind.
private func trimmedStroke(_ pts: [CGPoint], by distance: CGFloat) -> [CGPoint] {
    guard distance > 0.01, pts.count >= 2 else { return pts }
    var arc: [CGFloat] = [0]
    for i in 1..<pts.count {
        arc.append(arc[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
    }
    let total = arc[arc.count - 1]
    guard total > 2 * distance else { return [] }
    func point(at s: CGFloat) -> CGPoint {
        var i = 1
        while i < arc.count - 1 && arc[i] < s { i += 1 }
        let seg = arc[i] - arc[i - 1]
        let t = seg > 0 ? (s - arc[i - 1]) / seg : 0
        return CGPoint(x: pts[i - 1].x + (pts[i].x - pts[i - 1].x) * t,
                       y: pts[i - 1].y + (pts[i].y - pts[i - 1].y) * t)
    }
    var out = [point(at: distance)]
    for i in 1..<(pts.count - 1) where arc[i] > distance && arc[i] < total - distance {
        out.append(pts[i])
    }
    out.append(point(at: total - distance))
    return out.count >= 2 ? out : []
}

/// Nudges each sample sideways by a small, smooth pseudo-random amount so the ink boundary is
/// slightly uneven instead of a perfect offset curve. Deterministic (an integer hash, not
/// randomness), so the live canvas and the export agree exactly.
private func combedStroke(_ pts: [CGPoint], amplitude: CGFloat, period: CGFloat) -> [CGPoint] {
    guard amplitude > 0.01, pts.count >= 3 else { return pts }
    // The wobble has to be sampled smoothly, and its slope bounded. At a period of 10 px against a
    // sample spacing of 30 px the "wobble" is aliased into an unrelated offset per sample — a jagged
    // displacement rather than an undulation — and a displacement of 2.4 px over a short segment
    // rotates that segment enough to swing the butt cap. Both the period and the amplitude are
    // therefore tied to the local spacing.
    var spacing = CGFloat.greatestFiniteMagnitude
    for i in 1..<pts.count { spacing = min(spacing, hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)) }
    let period = max(period, spacing * 4)
    let amplitude = min(amplitude, spacing * 0.12)
    // smooth 1-D value noise from a cheap integer hash
    func noise(_ t: Double) -> Double {
        let i = Int(t.rounded(.down)), f = t - Double(i)
        func hash(_ n: Int) -> Double {
            var h = UInt64(bitPattern: Int64(n)) &* 0x9E37_79B9_7F4A_7C15
            h = (h ^ (h >> 30)) &* 0xBF58_476D_1CE4_E5B9
            h ^= h >> 27
            return Double(h & 0xFFFF) / 65535.0
        }
        let a = hash(i), b = hash(i + 1)
        let u = f * f * (3 - 2 * f)
        return a + (b - a) * u
    }
    var out = pts
    var arc: CGFloat = 0
    for i in 1..<(pts.count - 1) {
        arc += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        let dx = pts[i + 1].x - pts[i - 1].x, dy = pts[i + 1].y - pts[i - 1].y
        let len = hypot(dx, dy)
        guard len > 0 else { continue }
        // perpendicular to the local tangent
        let nx = -dy / len, ny = dx / len
        // Faded to nothing at both ends. The endpoints themselves cannot move, so any wobble on
        // the last sample tilts the butt cap — and on a wide nib a tilted cap over its full width
        // is exactly what reads as a pointed or rounded head.
        let fade = min(1, min(CGFloat(i), CGFloat(pts.count - 1 - i)) / 6)
        let s = (noise(Double(arc / period)) + noise(Double(arc / period) + 7.3) - 1.0)
                * Double(amplitude) * Double(fade)
        out[i] = CGPoint(x: pts[i].x + nx * CGFloat(s), y: pts[i].y + ny * CGFloat(s))
    }
    return out
}

/// Drops a stalled run of samples from the end of a freehand path. When the pointer dwells the
/// samples bunch up and wander, and stroking that tangle round-joins a blob half a nib wide out
/// past where the drag actually stopped — the round head that appears when a stroke is held at
/// the end.
///
/// The stall is detected as *lack of progress along the direction of travel*, not as distance from
/// the last sample: a long dwell accumulates into a random walk that outruns any fixed distance
/// tolerance, and cutting inside that walk leaves the centreline pointing sideways, so the stroke
/// ends with a kink (and its own round join) instead of a square cut. Progress is monotone along a
/// real stroke, so this keeps the shape and removes only the wandering tail.
private func prunedTail(_ pts: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
    guard pts.count >= 6, tolerance > 0.01 else { return pts }
    let start = pts[0], last = pts[pts.count - 1]
    let span = hypot(last.x - start.x, last.y - start.y)
    guard span > tolerance else { return pts }
    let heading = CGPoint(x: (last.x - start.x) / span, y: (last.y - start.y) / span)
    let progress = pts.map { ($0.x - start.x) * heading.x + ($0.y - start.y) * heading.y }
    guard let reachIndex = progress.indices.max(by: { progress[$0] < progress[$1] }),
          reachIndex > 0 else { return pts }
    let reach = progress[reachIndex]
    var cut = reachIndex
    while cut > 1, progress[cut - 1] > reach - tolerance { cut -= 1 }
    guard cut < reachIndex else { return pts }        // nothing stalled
    // End where the travel stopped, extended along the travel line as far as the furthest sample,
    // so the tremor neither shortens the stroke nor tilts its cap.
    let reachPoint = pts[reachIndex]
    let line = hypot(reachPoint.x - start.x, reachPoint.y - start.y)
    guard line > 0.001 else { return Array(pts[0..<cut]) }
    let unit = CGPoint(x: (reachPoint.x - start.x) / line, y: (reachPoint.y - start.y) / line)
    let anchor = pts[cut - 1]
    let extend = max(0, reach - progress[cut - 1])
    var out = Array(pts[0..<cut])
    out.append(CGPoint(x: anchor.x + unit.x * extend, y: anchor.y + unit.y * extend))
    // Cap alignment: walk the end back until the last segment runs along the direction of travel.
    // A butt cap is perpendicular to its segment, so a segment pointing sideways rotates the cap
    // by up to 90 degrees — and a rotated butt cap of width 2 x halfWidth reaches half the nib
    // *along* the path. That is the blob that appears at the end of a dwell. Removing the samples
    // before the endpoint shifts nothing: the stroke still ends on the reach.
    var end = out.count - 1
    while end >= 2, out.count >= 3 {
        let a = out[end - 1], b = out[end]
        let len = hypot(b.x - a.x, b.y - a.y)
        if len < 0.001 { out.remove(at: end - 1); end -= 1; continue }
        let alignment = ((b.x - a.x) / len) * unit.x + ((b.y - a.y) / len) * unit.y
        if alignment > 0.87 { break }              // within ~30 degrees of the heading
        out.remove(at: end - 1)
        end -= 1
    }
    return out.count >= 2 ? out : pts
}

/// Prunes both ends: a pause at the start bunches samples the same way.
private func prunedEnds(_ pts: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
    let tail = prunedTail(pts, tolerance: tolerance)
    return prunedTail(tail.reversed(), tolerance: tolerance).reversed()
}

/// Tiles `image` at its natural pixel size, anchored to the document origin so overlapping
/// strokes share one sheet of paper.
///
/// `CGContext.draw(_:in:byTiling:)` cannot be used here: it scales the image to fill the
/// rectangle before tiling, and because that rectangle is the stroke's bounding box (long and
/// thin) it stretched the grain ~4.5× along the stroke, which showed up as horizontal combing
/// through the ink. Placing the tiles by hand fixes the aspect and keeps the grain square.
private func drawTiled(_ image: CGImage, in bounds: CGRect, into cg: CGContext) {
    let side = CGFloat(image.width)
    guard side > 0 else { return }
    var y = (bounds.minY / side).rounded(.down) * side
    while y < bounds.maxY {
        var x = (bounds.minX / side).rounded(.down) * side
        while x < bounds.maxX {
            cg.draw(image, in: CGRect(x: x, y: y, width: side, height: side))
            x += side
        }
        y += side
    }
}

/// Auto continuous-corner radius for a rounded rectangle (a fraction of its shorter side).
/// How far the rounded-rectangle corners slide from "constant stroke width" towards "equal inner
/// and outer radius", 0...1. See the .rect case in renderShape; 0.25 halves the radius mismatch
/// for only 10% thicker corners. Values above ~0.5 make the corners visibly fat.
/// The document is expressed in points at half the picture's pixel size, so annotations are authored
/// against a 2x-aware ruler. Named once: it used to be a bare `/ 2` in three places plus an
/// `exportScale` that happened to divide out to the same number.
private let annotationPixelsPerPoint: CGFloat = 2

/// Minimum editor width: the toolbar is ~570 pt wide in both languages, so 400 pt clipped it.
let minEditorWindowWidth: CGFloat = 620

private let cornerBalance: CGFloat = 0.25

/// The picture's own outline inside an already-decorated document, as an image mask taken from
/// its alpha channel: the picture is opaque, its drop shadow is not.
///
/// Needed only for an image that arrived with corners and shadow baked in (a native window
/// screenshot). Deriving the outline from the padding layout instead was wrong for exactly those
/// images — they were not produced by `windowWithShadow`, so their padding does not follow our
/// arithmetic, and the fill landed offset from the picture.
private enum PictureShape {
    // Keyed on identity *and* geometry: a released CGImage's address can be reused by the next one,
    // and an identity-only key would then hand back the previous document's mask.
    private static var cache: (id: ObjectIdentifier, w: Int, h: Int, mask: CGImage?)? = nil

    /// Full resolution; nil when the image is fully opaque, in which case the document already *is*
    /// the picture and no clip is needed.
    static func mask(of image: CGImage) -> CGImage? {
        let id = ObjectIdentifier(image)
        if let c = cache, c.id == id, c.w == image.width, c.h == image.height { return c.mask }
        let built = build(image)
        cache = (id, image.width, image.height, built)
        return built
    }

    private static func build(_ image: CGImage) -> CGImage? {
        // Full resolution. A half-scale mask put its boundary within a couple of pixels of the true
        // edge, and eroding it to keep the error off the shadow left a one-pixel undimmed rim around
        // the picture — visible as a light line against the window. At full resolution the threshold
        // boundary is the picture's own edge, so no erosion is needed and there is no rim.
        let w = max(1, image.width), h = max(1, image.height)
        // Read the alpha channel out of an RGBA copy. Drawing the image into a grey context would
        // give luminance instead, which is the picture's *colour* scaled by its alpha — a mid-grey
        // picture would then never cross the opacity threshold.
        guard let src = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        // The backing memory is not guaranteed to be zeroed.
        src.clear(CGRect(x: 0, y: 0, width: w, height: h))
        src.interpolationQuality = .none
        src.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let srcData = src.data else { return nil }
        let alpha = srcData.assumingMemoryBound(to: UInt8.self)

        // Take the picture as its fully opaque region — unambiguous, since the drop shadow never
        // reaches full opacity (it peaks around 143/255 under the window) — and then *dilate* it by
        // a couple of pixels.
        //
        // The dilation is what covers the picture's anti-aliased edge. Thresholding at "fully
        // opaque" and stopping there leaves that edge undimmed, and how wide it looks depends on the
        // angle: one pixel across a straight edge, but a horizontal scan crossing a corner arc sees
        // 15-20, so the fringe along each arc broke where the arc met the straight edge and the
        // corner looked sheared. Growing the region outward instead puts the dim's boundary just
        // outside the picture's own edge, where it falls on shadow that is already dark and a pixel
        // or two wide, so it is not visible.
        // The mask carries the picture's own anti-aliasing instead of cutting it off at a threshold.
        // A threshold — at any level — puts a one-pixel staircase on the boundary, and on a curved
        // edge that staircase is exactly the jagged, broken-looking seam being fixed. So: coverage is
        // the pixel's own alpha, taken only within one pixel of the opaque core.
        //
        // Restricting it to that band matters. The shadow underneath the window is denser (about
        // 143/255) than the picture's edge (about 70), so alpha cannot separate them globally; but
        // within a pixel of the core the only non-picture pixels are the shadow's first ring at about
        // 25/255, which this dims by 10% — invisible on an already dark pixel — while the picture's
        // edge pixels get exactly their own coverage.
        // Everything here is a single pass over the pixels: this runs when the editor opens, and an
        // 8-megapixel capture made the first version take 100 ms, which is a visible hitch. The row
        // mirror is folded into the final write and the intermediate copy is gone, which halved both
        // the time and the peak allocation; the resulting mask is byte-identical.
        var base = [UInt8](repeating: 255, count: w * h)
        base.withUnsafeMutableBufferPointer { out in
            for i in 0..<(w * h) where alpha[i * 4 + 3] >= 250 { out[i] = 0 }
        }
        /// Separable dilation, radius 1: "is a fully opaque pixel within one step?".
        func dilate(_ src: [UInt8]) -> [UInt8] {
            var hor = [UInt8](repeating: 255, count: w * h)
            src.withUnsafeBufferPointer { s in
                hor.withUnsafeMutableBufferPointer { out in
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w {
                            var v = s[row + x]
                            if x > 0 { v = min(v, s[row + x - 1]) }
                            if x + 1 < w { v = min(v, s[row + x + 1]) }
                            out[row + x] = v
                        }
                    }
                }
            }
            var res = [UInt8](repeating: 255, count: w * h)
            hor.withUnsafeBufferPointer { hr in
                res.withUnsafeMutableBufferPointer { out in
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w {
                            var v = hr[row + x]
                            if y > 0 { v = min(v, hr[row - w + x]) }
                            if y + 1 < h { v = min(v, hr[row + w + x]) }
                            out[row + x] = v
                        }
                    }
                }
            }
            return res
        }
        // Distance from the opaque core, in one-pixel steps, capped at 2. band1 holds only 0/255, so
        // it can be fed to the second dilation directly — the copy that used to sit here was identical.
        let band1 = dilate(base)
        let band2 = dilate(band1)

        // The eye reads a half-covered edge pixel closer to the covered side, so linear coverage
        // looks a touch thin along bright edges; a gentle gamma compensates. Tabulated because a
        // pow() per pixel is most of the cost.
        let bias: [UInt8] = (0...255).map { v in
            let c = Double(v) / 255
            return UInt8(max(0, min(255, (1 - pow(c, 0.85)) * 255)))
        }

        var mask = [UInt8](repeating: 255, count: w * h)
        var anyOpaque = false
        band1.withUnsafeBufferPointer { b1 in
            band2.withUnsafeBufferPointer { b2 in
                mask.withUnsafeMutableBufferPointer { out in
                    for y in 0..<h {
                        // The mask is consumed in the document's flipped space (y down), while the
                        // alpha buffer was read bottom-up from an unflipped context. Written as-is it
                        // lands mirrored, and a window capture's shadow padding is asymmetric, so the
                        // clip would shift off the picture. Write each row mirrored instead of
                        // swapping afterwards.
                        let dst = (h - 1 - y) * w
                        let src = y * w
                        for x in 0..<w {
                            // The weight falls off with distance instead of stopping at the band's
                            // edge: a hard cut there left a step where the picture's coverage was
                            // still a few percent — most visible at a corner, where a continuous
                            // corner's ramp is shallow and wide.
                            let weight: Double
                            if b1[src + x] == 0 { weight = 1 } else if b2[src + x] == 0 { weight = 0.5 } else { continue }
                            let coverage = min(Double(alpha[(src + x) * 4 + 3]) / 255.0, weight)
                            guard coverage > 0.002 else { continue }
                            out[dst + x] = bias[Int(coverage * 255)]
                            anyOpaque = true
                        }
                    }
                }
            }
        }
        guard anyOpaque else { return nil }
        guard let provider = CGDataProvider(data: Data(mask) as CFData) else { return nil }
        return CGImage(maskWidth: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: w, provider: provider, decode: nil,
                       shouldInterpolate: true)
    }
}

/// The document being annotated, so `renderShape` can tell the picture from its shadow padding.
/// Set by the canvas (live) and by the export path; there is only ever one editor open at a time.
private var currentDocumentImage: CGImage?
private var currentDocumentSize: CGSize = .zero
/// True when the document the editor works on is a *finished* image — i.e. it already has the
/// drop shadow's transparent padding baked in (an import that came with one). Captures are raw, so
/// their document is the picture itself and no content rect is needed.
private var currentDocumentIsDecorated = false

/// Annotation corners: 20% of the shorter side, at least 4 pt. Deliberately rounder than a screenshot's
/// 6.6% — a drawn box is much smaller than a capture, and 6.6% of it is nearly a right angle.
private func continuousRadius(for r: CGRect) -> CGFloat {
    // Same 28 pt ceiling as a capture's corner: beyond it the curve stops reading as a rounded box.
    SquirclePath.radius(in: r, ratio: 0.2, minimum: 12, maximum: ImageProcessor.maxCornerRadiusPt)
}

/// The box a text annotation occupies, used by the selection indicator, single-click hit testing and
/// double-click editing. Three separate expressions had drifted apart (one ignored the text height,
/// another padded by 8 more points), so the same shape reported three different rectangles.
private func textShapeBounds(_ shape: AnnotationShape) -> CGRect {
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: shape.fontSize)]
    let size = NSAttributedString(string: shape.text, attributes: attrs).size()
    return CGRect(x: shape.start.x - 4, y: shape.start.y - 4,
                  width: max(size.width + 8, 20),
                  height: max(size.height + 8, shape.fontSize + 6))
}

/// Draws one annotation into the *current* NSGraphicsContext, in document (view)
/// coordinates. Shared by the live canvas and the export renderer.
private func renderShape(_ shape: AnnotationShape) {
    let color = shape.color.withAlphaComponent(shape.color.alphaComponent * shape.opacity)
    switch shape.kind {
    case .rect:
        // The two corners of a stroked rounded rectangle cannot both match the nominal radius
        // *and* keep the ring a constant width: equal radii force the corner band to grow by up to
        // sqrt(2). The two knobs are independent, though — the offsets set the straight-edge
        // width, the radii only shape the arcs — so `cornerBalance` slides between them:
        //   0 = concentric offsets, radii differ by the stroke width, corner band exactly w
        //   1 = equal radii, corner band 1.41 w (fat corners)
        // 0.25 halves the radius mismatch while thickening the corner by only 10%.
        let r = shape.rect
        let w = shape.strokeWidth
        let nominal = continuousRadius(for: r)
        let t = cornerBalance
        let rOut = nominal + w / 2 * (1 - t)
        let rIn = max(0, nominal - w / 2 * (1 - t))
        let inner = r.insetBy(dx: w / 2, dy: w / 2)
        if !shape.dashed, inner.width > 0, inner.height > 0,
           let cg = NSGraphicsContext.current?.cgContext {
            let ring = CGMutablePath()
            ring.addPath(SquirclePath.cgPath(in: r.insetBy(dx: -w / 2, dy: -w / 2),
                                             radius: rOut, exponent: ImageProcessor.cornerExponent))
            ring.addPath(SquirclePath.cgPath(in: inner, radius: rIn, exponent: ImageProcessor.cornerExponent))
            color.setFill()
            cg.saveGState()
            cg.addPath(ring)
            cg.fillPath(using: .evenOdd)
            cg.restoreGState()
        } else {
            // Dashes cannot be expressed as a filled ring, so they stroke; the radius is
            // compensated so the *outer* corner lands where the ring's would.
            let radius = max(0, rOut - w / 2)
            let outline = SquirclePath.cgPath(in: r, radius: radius, exponent: ImageProcessor.cornerExponent)
            if shape.dashed, let cg = NSGraphicsContext.current?.cgContext {
                // Anchored at the middle of each corner arc. SquirclePath's parameter is not arc
                // length: its k = 0.5 sits almost on the straight edge (u = 0.5 r, v = 0.027 r), not
                // at the visual corner. The point where u = v is k = 0.5^(1/n), which with the
                // squircle exponent used for the corner is about 0.82 of the way along its samples
                // (with n = 5; it moves with the exponent, hence the shared constant).
                let points = polyline(of: outline)
                let perCorner = points.count / 4
                let steps = max(1, perCorner - 1)
                let midK = pow(0.5, 1.0 / ImageProcessor.cornerExponent)
                let midStep = Int((Double(steps) * midK).rounded())
                let anchors = (0..<4).map { $0 * perCorner + midStep }
                strokeDashedOutline(points, anchors: anchors, dash: 8, period: 14,
                                    lineWidth: w, color: color, into: cg)
            } else {
                // NSBezierPath(cgPath:) is macOS 14+; the project targets 13, so the solid path is
                // built the way it always was.
                let path = SquirclePath.path(in: r, radius: radius, exponent: ImageProcessor.cornerExponent)
                path.lineWidth = w
                color.setStroke()
                path.stroke()
            }
        }
    case .ellipse:
        let ellipse = shape.rect
        if shape.dashed, let cg = NSGraphicsContext.current?.cgContext,
           ellipse.width > 1, ellipse.height > 1 {
            // Anchored at the two ends of the major axis — the ellipse's vertices — which is where
            // a gap is most conspicuous.
            let steps = 240
            let cx = ellipse.midX, cy = ellipse.midY
            let a = ellipse.width / 2, b = ellipse.height / 2
            var points: [CGPoint] = []
            points.reserveCapacity(steps)
            for i in 0..<steps {
                let t = 2 * Double.pi * Double(i) / Double(steps)
                points.append(CGPoint(x: cx + a * CGFloat(cos(t)), y: cy + b * CGFloat(sin(t))))
            }
            let horizontal = a >= b
            // Index of angle 0 and of angle π (or π/2 and 3π/2) in the sampled sequence.
            let anchors = horizontal ? [0, steps / 2] : [steps / 4, 3 * steps / 4]
            strokeDashedOutline(points, anchors: anchors, dash: 8, period: 14,
                                lineWidth: shape.strokeWidth, color: color, into: cg)
        } else {
            let path = NSBezierPath(ovalIn: ellipse)
            path.lineWidth = shape.strokeWidth
            color.setStroke()
            path.stroke()
        }
    case .line, .arrow:
        let path = NSBezierPath()
        path.move(to: shape.start)
        path.line(to: shape.end)
        path.lineWidth = shape.strokeWidth
        path.lineCapStyle = .round
        color.setStroke()
        if shape.dashed { path.setLineDash([8, 6], count: 2, phase: 0) }
        path.stroke()
        if shape.kind == .arrow {
            drawArrowHead(from: shape.start, to: shape.end,
                          width: shape.strokeWidth, color: color, dashed: shape.dashed)
        }
    case .highlighter:
        drawHighlighter(shape, color: color)
    case .text:
        if !shape.text.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: shape.fontSize),
                .foregroundColor: color]
            NSAttributedString(string: shape.text, attributes: attrs).draw(at: shape.start)
        }
    case .number:
        drawNumberBadge(shape)
    case .mosaic:
        // Mosaic is an opaque solid fill in the chosen color (default black).
        shape.color.withAlphaComponent(1).setFill()
        NSBezierPath(rect: shape.rect).fill()
    case .spotlight:
        // Dim the picture everywhere except the selection — fill the document minus the selection
        // with the even-odd rule, so the selection keeps its original pixels.
        //
        // The outer boundary is the *document* edge, deliberately square. A raw capture's document
        // is the picture, and its corners are rounded later, when the file is finished; a rounded
        // boundary drawn here could never coincide with those corners (the finished radius is
        // max(minCornerRadiusPx, radiusRatio x shorter side), not the annotation radius) and it left lit slivers
        // inside them. Letting the finish step do the rounding makes the two coincide exactly, and
        // the shadow is added outside afterwards, so it is never dimmed.
        //
        // A document that is *already* decorated — a native window screenshot opened via import —
        // is the exception: its picture sits inside baked-in shadow padding, so the fill is clipped
        // to the picture's real outline, taken from its alpha channel.
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let document = CGRect(origin: .zero, size: currentDocumentSize)
        guard !document.isEmpty, document.width < .greatestFiniteMagnitude else { return }
        let mask = CGMutablePath()
        mask.addRect(document)
        mask.addPath(SquirclePath.cgPath(in: shape.rect,
                                        radius: continuousRadius(for: shape.rect),
                                        exponent: ImageProcessor.cornerExponent))
        cg.saveGState()
        if currentDocumentIsDecorated, let picture = currentDocumentImage,
           let pictureMask = PictureShape.mask(of: picture) {
            cg.clip(to: document, mask: pictureMask)
        }
        cg.addPath(mask)
        cg.setFillColor(NSColor.black.withAlphaComponent(shape.opacity).cgColor)
        cg.fillPath(using: .evenOdd)
        cg.restoreGState()
    }
}

/// Inverts `highlighterProfile` into one alpha per pass. The passes are drawn source-over into
/// a single transparency layer, so densities accumulate as `1 - ∏(1 - alphaᵢ)`; solving that
/// from the outside in gives each pass's alpha in closed form — and guarantees the centre
/// lands on `peak` exactly rather than approximately.
private func highlighterPassAlphas(_ profile: [(halfWidth: CGFloat, density: CGFloat)],
                                   peak: CGFloat) -> [CGFloat] {
    var alphas = [CGFloat](repeating: 0, count: profile.count)
    var outside: CGFloat = 0            // density already laid down further out
    for i in stride(from: profile.count - 1, through: 0, by: -1) {
        let target = min(profile[i].density * peak, 1)
        alphas[i] = outside >= 1 ? 0 : max(0, 1 - (1 - target) / (1 - outside))
        outside = max(outside, target)
    }
    return alphas
}

/// Draws the highlighter as marker ink rather than as a translucent bar: a cross-section that
/// ramps from full density in the middle to nothing at the edge, with paper grain thinning the
/// ink unevenly. One multiply composite onto the paper, so dark content underneath stays dark
/// and legible. Both the live canvas and the export renderer call this, so the saved PNG
/// matches the screen exactly.
private func drawHighlighter(_ shape: AnnotationShape, color: NSColor) {
    guard let cg = NSGraphicsContext.current?.cgContext else {
        // No CG context (not expected): fall back to a plain polyline stroke.
        let fallback = shape.strokePoints
        let path = NSBezierPath()
        path.move(to: fallback[0])
        for p in fallback.dropFirst() { path.line(to: p) }
        path.lineWidth = shape.strokeWidth
        path.lineCapStyle = .butt
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
        return
    }

    let stalled = max(1, shape.strokeWidth * 0.35)
    let pts = resampledStroke(prunedEnds(shape.strokePoints, tolerance: stalled),
                              spacing: max(4, shape.strokeWidth * 0.25))
    // A perfectly clean boundary gives the stroke away as synthetic, so the samples are nudged
    // sideways by a small smooth wobble that the passes carry into the visible edge.
    let combed = combedStroke(pts, amplitude: max(0.35, shape.strokeWidth * highlighterCombAmplitude),
                              period: highlighterCombPeriod)

    // The grain only ever removes ink, so aim the profile correspondingly higher — otherwise a
    // textured stroke would read lighter than the same stroke without grain.
    let grainMean = highlighterGrain?.meanAlpha ?? 0
    let peak = min(color.alphaComponent / max(1 - grainMean, 0.01), 1)
    let profile = highlighterProfile(for: shape.strokeWidth)
    let alphas = highlighterPassAlphas(profile, peak: peak)
    let path = CGMutablePath()
    addSmoothStroke(combed, to: path)

    // Bounds the transparency layer's buffer (and the tiled grain draw) to the stroke.
    let bounds = shape.rect.insetBy(dx: -shape.strokeWidth, dy: -shape.strokeWidth)

    cg.saveGState()
    cg.setBlendMode(.multiply)          // governs how the finished layer meets the paper
    cg.clip(to: bounds)
    cg.beginTransparencyLayer(auxiliaryInfo: nil)
    cg.setBlendMode(.normal)            // inside, the passes must accumulate, not multiply
    cg.setLineCap(.butt)
    // .bevel, deliberately. At a vertex the two other joins each add material beyond the union of
    // the two segments, and on a wide nib that material is what shows up as a blob at the end of a
    // stroke: .round fills a disc of the full half-width, and .miter spikes out by up to
    // half-width / sin(θ/2) — nearly a full nib at a right-angled corner, which the end of a dwell
    // produces when the wandering samples meet the run to the endpoint. Bevel adds nothing: it cuts
    // the corner flat between the two segments. For the near-straight bends of a normal stroke all
    // three are identical, so this only shows up where it was causing damage.
    cg.setLineJoin(.bevel)
    // Widest (and faintest) pass first, narrowing down to the full-density core. All passes
    // share one path: every pass ends on the same butt cut, which is what a swipe of a felt tip
    // actually does (the ink stops where the nib lifts). Trimming only the faint passes instead
    // leaves the dense narrow ones sticking out past them as a little spear at each end.
    let faintest = profile[profile.count - 1].density
    let endFade = highlighterEndFade
    for i in profile.indices.reversed() where alphas[i] > 0.001 {
        // Denser passes stop further short, so the density ramps down over the last `endFade`
        // regardless of which pass is which. Trimming the *faint* passes instead (an earlier
        // attempt) does the opposite: it leaves the dense narrow ones sticking out as a spear.
        let density = profile[i].density
        let trim = endFade * (density - faintest) / max(1 - faintest, 0.01)
        let bandPts = trim > 0.01 ? trimmedStroke(combed, by: trim) : combed
        guard bandPts.count >= 2 else { continue }
        let bandPath = CGMutablePath()
        addSmoothStroke(bandPts, to: bandPath)
        cg.setStrokeColor(color.withAlphaComponent(alphas[i]).cgColor)
        cg.setLineWidth(max(1, profile[i].halfWidth * 2))
        cg.addPath(bandPath)
        cg.strokePath()
    }
    // The grain has to be knocked into the ink as a whole, which is exactly why the ink is
    // built in a layer: once alpha has been composited onto the paper there is no way to thin
    // just part of it.
    if let grain = highlighterGrain {
        cg.setBlendMode(.destinationOut)
        drawTiled(grain.image, in: bounds, into: cg)
    }
    cg.endTransparencyLayer()
    cg.restoreGState()
}

/// Strokes a closed polyline as dashes, tiling each stretch between anchors independently so that
/// every anchor carries a dash and nothing is left to the luck of where the pattern happens to
/// start.
///
/// Within a segment of length L the period is `L / round(L / period)`, and the dash pattern is
/// stroked with a phase of half a dash. That puts exactly half a dash at each end of the segment,
/// so the two halves meeting at an anchor make one whole dash there — and the pattern still tiles
/// the stretch exactly, leaving no doubled gap and no dash butting into another.
///
/// `anchors` are indices into `points`; consecutive anchors define a segment, wrapping around.
private func strokeDashedOutline(_ points: [CGPoint], anchors: [Int],
                                 dash: CGFloat, period: CGFloat,
                                 lineWidth: CGFloat, color: NSColor, into cg: CGContext) {
    guard points.count >= 4, anchors.count >= 2, period > 1 else { return }
    let sorted = anchors.map { max(0, min(points.count - 1, $0)) }.sorted()
    func length(_ a: Int, _ b: Int) -> CGFloat {
        var total: CGFloat = 0
        var i = a
        while i != b {
            let next = (i + 1) % points.count
            total += hypot(points[next].x - points[i].x, points[next].y - points[i].y)
            i = next
        }
        return total
    }
    cg.saveGState()
    cg.setLineWidth(lineWidth)
    cg.setLineCap(.butt)
    cg.setStrokeColor(color.cgColor)
    for k in sorted.indices {
        let from = sorted[k]
        let to = sorted[(k + 1) % sorted.count]
        let span = length(from, to)
        guard span > 0.5 else { continue }
        // How many periods fit, then redistribute them so the span is filled exactly.
        let n = max(1, (span / period).rounded())
        let p = span / n
        let d = min(dash, p * 0.6)            // a dash can never swallow its own gap
        let path = CGMutablePath()
        path.move(to: points[from])
        var i = from
        while i != to {
            let next = (i + 1) % points.count
            path.addLine(to: points[next])
            i = next
        }
        cg.addPath(path)
        cg.setLineDash(phase: d / 2, lengths: [d, p - d])
        cg.strokePath()
    }
    cg.setLineDash(phase: 0, lengths: [])
    cg.restoreGState()
}

/// The polyline of a CGPath, in order.
private func polyline(of path: CGPath) -> [CGPoint] {
    var pts: [CGPoint] = []
    path.applyWithBlock { element in
        let e = element.pointee
        switch e.type {
        case .moveToPoint, .addLineToPoint: pts.append(e.points[0])
        default: break                      // the squircle path is line segments only
        }
    }
    return pts
}

/// Arrowhead: two non-filled arms from the tip sweeping back at 45° each (90° total); each
/// arm's length (tip → arm end) = 2/5 of the shaft. Round caps; dashed follows the arrow.
private func drawArrowHead(from a: CGPoint, to b: CGPoint, width: CGFloat, color: NSColor,
                           dashed: Bool) {
    let len = max(4, hypot(b.x - a.x, b.y - a.y) * 0.4)   // 2/5 of the shaft
    let base = atan2(a.y - b.y, a.x - b.x)
    for ang in [base + CGFloat.pi / 4, base - CGFloat.pi / 4] {   // ±45° → 90° total
        let end = CGPoint(x: b.x + len * cos(ang), y: b.y + len * sin(ang))
        let p = NSBezierPath(); p.move(to: b); p.line(to: end)
        p.lineWidth = width; p.lineCapStyle = .round
        if dashed { p.setLineDash([8, 6], count: 2, phase: 0) }
        color.setStroke(); p.stroke()
    }
}

/// Solid opaque number badge (circle + white number), on screen and when exported.
private func drawNumberBadge(_ shape: AnnotationShape) {
    let size = shape.fontSize * 1.4
    let radius = size / 2
    let center = shape.start
    let rect = NSRect(x: center.x - radius, y: center.y - radius,
                      width: size, height: size)
    shape.color.setFill()
    NSBezierPath(ovalIn: rect).fill()
    let text = "\(shape.number)"
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: shape.fontSize * 0.7),
        .foregroundColor: NSColor.white]
    let str = NSAttributedString(string: text, attributes: attrs)
    let sz = str.size()
    str.draw(at: NSPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2))
}

/// Retains the active annotation editor so it isn't released while its window is open.
final class AnnotationHolder {
    static let shared = AnnotationHolder()
    private init() {}
    var active: AnnotationEditorController?
}

/// A vector annotation shape drawn on the canvas.
struct AnnotationShape {    /// Re-expresses the shape after its picture has turned 90° counter-clockwise: a point (x, y)
    /// lands at (y, oldDocumentWidth − x). Text and number badges keep their upright orientation —
    /// only their anchor moves — so labels stay readable after the turn.
    func rotatedLeft(oldDocumentWidth w: CGFloat) -> AnnotationShape {
        var s = self
        s.start = CGPoint(x: start.y, y: w - start.x)
        s.end = CGPoint(x: end.y, y: w - end.x)
        s.points = points.map { CGPoint(x: $0.y, y: w - $0.x) }
        return s
    }

    enum Kind {
        case rect, ellipse, arrow, line, highlighter, text, number, mosaic, spotlight
    }
    var kind: Kind
    var start: CGPoint
    var end: CGPoint
    var color: NSColor = .yellow
    var strokeWidth: CGFloat = 2
    var opacity: CGFloat = 1
    var fontSize: CGFloat = 18
    var text: String = ""
    var dashed = false
    var number: Int = 1
    /// Captured freehand path for the highlighter. Empty means "no path": the renderer and the
    /// hit test then fall back to the straight start→end chord. That is what every other kind
    /// relies on, and what a highlighter reduced to a single click ends up with.
    var points: [CGPoint] = []

    /// The polyline the stroke tools draw: the freehand path when one was captured,
    /// otherwise the start→end chord. Always has at least two entries.
    var strokePoints: [CGPoint] {
        points.count >= 2 ? points : [start, end]
    }

    /// Bounding box in document coordinates. A freehand stroke can bow away from the
    /// start→end chord, so every captured point contributes.
    var rect: CGRect {
        var minX = min(start.x, end.x), maxX = max(start.x, end.x)
        var minY = min(start.y, end.y), maxY = max(start.y, end.y)
        for p in points {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// The annotation editor: toolbar (top) + scrollable canvas (bottom).
@MainActor
final class AnnotationEditorController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let canvas: AnnotationCanvasView
    private let toolbar: ToolbarView
    /// The picture in its current orientation, and the document size in points. Both live on the
    /// canvas, which is what rotates them — the editor only reads them when saving.
    private var image: CGImage { canvas.currentImage }
    private var docSize: CGSize { canvas.documentSize }
    private let fileURL: URL?
    /// Imported images: saving overwrites the source file, and closing without saving must
    /// NOT overwrite it with the un-annotated capture.
    private let isImported: Bool
    /// Whether the file still has to be given its corners and shadow on the way out. True for
    /// captures (the editor works on the raw picture); false for an import that already carries
    /// them, so it is not decorated twice.
    private let needsFinishing: Bool
    /// Corner radius used when this document is finished. Full-screen captures use a tighter
    /// curve than region/window ones, so it has to travel with the capture rather than be a
    /// constant at the point of writing.
    private let radiusRatio: CGFloat
    private var didSave = false
    private var isSaving = false
    private var rawLandingQueued = false
    private var exportScale: CGFloat { annotationPixelsPerPoint }
    private var keyMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private weak var scrollView: NSScrollView?

    /// Fits the document to the viewport — but only while the user has not chosen a zoom of their
    /// own. A window resize used to snap a 3x zoom back to "fit" mid-edit.
    private var lastFitMagnification: CGFloat = 0

    private func relayoutImage() {
        guard let sv = scrollView else { return }
        let cs = sv.contentSize
        guard cs.width > 1, cs.height > 1 else { return }
        let fit = min(cs.width / docSize.width, cs.height / docSize.height)
        let isStillAutoFit = lastFitMagnification == 0
            || abs(sv.magnification - lastFitMagnification) < 0.001
        if isStillAutoFit { sv.magnification = fit }
        lastFitMagnification = fit
    }

    init?(image: CGImage, fileURL: URL?, isImported: Bool = false,
          needsFinishing: Bool = true,
          radiusRatio: CGFloat = ImageProcessor.cornerRadiusRatio) {
        self.fileURL = fileURL
        self.isImported = isImported
        self.needsFinishing = needsFinishing
        self.radiusRatio = radiusRatio
        let initialSize = CGSize(width: CGFloat(image.width) / annotationPixelsPerPoint,
                                 height: CGFloat(image.height) / annotationPixelsPerPoint)

        canvas = AnnotationCanvasView(image: image, docSize: initialSize)
        currentDocumentIsDecorated = !needsFinishing
        toolbar = ToolbarView()

        let screenUnderMouse = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        let screenSize = (screenUnderMouse ?? NSScreen.main)?.frame.size ?? NSSize(width: 1440, height: 900)
        // The toolbar's natural width is ~570 pt in either language; the old 400 pt minimum let it clip,
        // which is exactly the "text does not fit" case the English strings would make worse.
        let contentRect = NSRect(x: 0, y: 0,
                                 width: max(minEditorWindowWidth, screenSize.width * 2 / 3),
                                 height: max(300, screenSize.height * 2 / 3))
        window = NSWindow(contentRect: contentRect,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = L10n.s("标注编辑", "Annotate")
        window.minSize = NSSize(width: minEditorWindowWidth, height: 300)
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self
    }

    /// Brings an already-open editor to the front (used instead of opening a second one).
    func bringToFront() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Applies corners and shadow when this document still needs them. Every write goes through
    /// here, so the "decorate or not" decision exists once.
    private func writtenImage(_ source: CGImage) -> CGImage {
        needsFinishing ? ImageProcessor.finished(source, radiusRatio: radiusRatio) : source
    }

    /// Lands the un-annotated capture when the editor is closed — or the app quits — without saving.
    /// Two callers used to hold verbatim copies of this; one of them had already drifted.
    ///
    /// No clipboard write: it already holds this capture's product from the moment the screenshot
    /// was taken, and writing again would clobber whatever the user has copied since.
    private func landUnannotatedCapture() {
        guard !isImported, !didSave, !isSaving, !rawLandingQueued, let url = fileURL else { return }
        rawLandingQueued = true
        let snapshot = writtenImage(image)
        CaptureWriter.schedule { [weak self] in
            do {
                try CapturePipeline.write(image: snapshot, to: url)
            } catch {
                NSLog("[Capit] 未能落盘未标注的截图：\(error.localizedDescription)")
                // The user closed the editor without saving; this write was the only way the capture
                // reached the disk, so failing quietly would lose it without a word.
                await MainActor.run {
                    self?.presentSaveFailure(message: L10n.s("未能保存截图：", "Could not save the capture: ") + error.localizedDescription)
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        toolbar.detachColorPanelTarget()
        // If the user closed without ever saving, land the (un-annotated) capture.
        landUnannotatedCapture()
        NSApp.setActivationPolicy(.accessory)
        AnnotationHolder.shared.active = nil
        // Resume the idle auto-quit countdown now that no editor is open.
        IdleAutoQuit.shared.resume()
    }

    /// Called just before the app quits: queues the capture so a quit during editing
    /// doesn't lose it, and the app can wait for the write via `CaptureWriter`.
    func ensureCapturedBeforeQuit() {
        landUnannotatedCapture()
    }

    func present() {
        AnnotationHolder.shared.active = self
        // Pause the idle auto-quit while the editor is open so a long annotation session is
        // never terminated mid-edit (which would land only the raw image).
        IdleAutoQuit.shared.pause()
        let content = NSView()
        content.addSubview(toolbar)

        let scroll = NSScrollView()
        let clip = CenteringClipView()
        scroll.contentView = clip
        clip.documentView = canvas
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        content.addSubview(scroll)

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: content.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 44),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        toolbar.onSelectTool = { [weak self] tool in
            guard let self else { return }
            self.canvas.commitTextEditor()
            self.canvas.selectTool(tool)
        }
        toolbar.onColor = { [weak self] color in self?.canvas.setCurrentColor(color) }
        toolbar.onPanelColorSeed = { [weak self] in self?.canvas.strokeColor ?? NSColor.black }
        toolbar.onWidth = { [weak self] w in self?.canvas.setCurrentWidth(w) }
        toolbar.onFontSize = { [weak self] s in self?.canvas.setLiveTextSize(s) }
        toolbar.onLineStyle = { [weak self] dashed in self?.canvas.setLineDashed(dashed) }
        toolbar.onSpotlightOpacity = { [weak self] v in self?.canvas.setSpotlightOpacity(v) }
        toolbar.onSpotlightOpacityEnd = { [weak self] in self?.canvas.endSpotlightOpacityEdit() }
        toolbar.onSave = { [weak self] in self?.save() }
        toolbar.onRotate = { [weak self] in self?.canvas.rotateLeft90() }
        // The document changed shape: re-fit, but never touch the window itself, so the editor does
        // not jump under the cursor.
        canvas.onDocumentGeometryChanged = { [weak self] in self?.relayoutImage() }
        canvas.onCurrentWidthChanged = { [weak self] width in self?.toolbar.setWidthDisplay(width) }
        canvas.onActiveTool = { [weak self] kind in
            guard let self else { return }
            guard let kind else { self.toolbar.setNoTool(); return }
            self.toolbar.setActiveTool(kind,
                                       lineDashed: self.canvas.effectiveLineDashed)
            // Selecting an existing spotlight adopts its opacity, so the slider has to follow.
            self.toolbar.setSpotlightOpacityDisplay(self.canvas.spotlightOpacity)
        }

        window.contentView = content
        window.center()
        // Open with NO tool selected — a stray click must not drop an annotation.
        toolbar.setNoTool()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let cmd = event.modifierFlags.contains(.command)
            let shift = event.modifierFlags.contains(.shift)
            let editingText = NSApp.keyWindow?.firstResponder is NSText
            switch event.keyCode {
            case 1 where cmd:            // Cmd+S
                self.save(); return nil
            case 15 where cmd && !editingText:      // Cmd+R
                self.canvas.rotateLeft90(); return nil
            case 6 where cmd && !editingText:
                if shift { self.canvas.requestRedo() } else { self.canvas.requestUndo() }
                return nil
            case 51, 117:
                if !editingText { self.canvas.requestDelete(); return nil }
                return event
            case 123, 124, 125, 126:      // ← → ↓ ↑ move the selected annotation
                guard !editingText, NSApp.keyWindow === self.window,
                      self.canvas.hasSelection else { return event }
                let step: CGFloat = shift ? 10 : 1
                let dx: CGFloat = (event.keyCode == 123) ? -step : (event.keyCode == 124 ? step : 0)
                let dy: CGFloat = (event.keyCode == 125) ? step : (event.keyCode == 126 ? -step : 0)
                self.canvas.nudgeSelected(dx: dx, dy: dy)
                return nil
            default:
                return event
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let scroll = content.subviews.compactMap({ $0 as? NSScrollView }).first else { return }
            self.scrollView = scroll
            scroll.allowsMagnification = true
            scroll.minMagnification = 0.1
            scroll.maxMagnification = 8
            self.relayoutImage()
        }

        let c = NotificationCenter.default
        let q = OperationQueue.main
        // `addObserver`'s block is not main-actor isolated even when the queue is the main one, so the
        // hop is made explicit rather than assumed.
        observers.append(c.addObserver(forName: NSWindow.didResizeNotification,
                                       object: window, queue: q) { [weak self] _ in
            Task { @MainActor in self?.relayoutImage() }
        })
        observers.append(c.addObserver(forName: NSWindow.didEndLiveResizeNotification,
                                       object: window, queue: q) { [weak self] _ in
            Task { @MainActor in self?.relayoutImage() }
        })
        // The highlighter's caret is a ruler in screen space, so it has to be rebuilt when the zoom
        // changes — otherwise a 16 pt nib shows a caret five times too tall at fit-zoom.
        // Same reason, and filtered to this document's scroll view: `boundsDidChange` fires for every
        // view in the app, and rebuilding cursor rects on all of them would be pointless work.
        for name in [NSScrollView.didEndLiveMagnifyNotification, NSView.boundsDidChangeNotification] {
            observers.append(c.addObserver(forName: name, object: nil, queue: q) { [weak self] note in
                Task { @MainActor in
                    guard let self, let sv = self.scrollView else { return }
                    let fromScroller = (note.object as? NSScrollView) === sv
                        || (note.object as? NSView) === sv.contentView
                    guard fromScroller else { return }
                    self.canvas.invalidateCursorRectsForZoom()
                }
            })
        }
    }

    /// Overlays the shapes and writes a new PNG.
    private func save() {
        guard !isSaving else { return }
        canvas.commitTextEditor()
        let w = image.width, h = image.height
        // The document size is published once, by the canvas, in *points* — the space annotations
        // are drawn in. It must not be overwritten with the pixel size here: the export CTM scales
        // points to pixels, so a pixel-sized document makes the spotlight's fill and its picture
        // mask twice too large, which offset the dim in the saved file only (the live canvas kept
        // the correct value, which is why it looked right on screen).
        currentDocumentImage = image
        let bytesPerRow = ((w * 4) + 63) & ~63
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        // Back the context with a manually-managed buffer so the finished pixels can be handed
        // to a CGImage without `makeImage()`'s full-size copy (half the memory at save peak).
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * h, alignment: 64)
        guard let ctx = CGContext(data: buffer, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            buffer.deallocate()
            presentSaveFailure(message: L10n.s("无法创建图像缓冲区。", "Could not create the image buffer."))
            return
        }
        // Clear first. `UnsafeMutableRawPointer.allocate` returns uninitialised memory, and drawing
        // with source-over leaves it visible wherever the source is not fully opaque. A window
        // capture is exactly that case — its drop shadow is semi-transparent and its outer area is
        // transparent — so the leftovers showed up as coloured blocks in the shadow of the saved
        // file. Region and full-screen captures are opaque everywhere, which is why only annotated
        // window captures looked wrong.
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        NSGraphicsContext.saveGraphicsState()
        let g = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = g
        let s = exportScale
        g.cgContext.saveGState()
        g.cgContext.translateBy(x: 0, y: CGFloat(h))
        g.cgContext.scaleBy(x: s, y: -s)
        for shape in canvas.shapes {
            renderShape(shape)
        }
        g.cgContext.restoreGState()
        g.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let out = Self.makeImage(owning: buffer, width: w, height: h,
                                       bytesPerRow: bytesPerRow, colorSpace: colorSpace) else {
            buffer.deallocate()
            presentSaveFailure(message: L10n.s("无法生成图像。", "Could not render the image."))
            return
        }
        let url: URL
        if let fileURL {
            // Imported JPG/JPEG converts to a PNG next to the source; everything else
            // overwrites its source file.
            let ext = fileURL.pathExtension.lowercased()
            if isImported && (ext == "jpg" || ext == "jpeg") {
                // Converting next to the source must not clobber an unrelated PNG already sitting
                // under the same name — this target was never reserved.
                url = CapturePipeline.uniqueOnDisk(fileURL.deletingPathExtension().appendingPathExtension("png"))
            } else {
                url = fileURL        // re-saving an import (or its own capture) replaces it on purpose
            }
        } else {
            // Reserved at capture time, but a file could have taken the name since; never replace
            // one blindly (the landing path makes the same check).
            url = CapturePipeline.uniqueOnDisk(CapturePipeline.desktopURL())
        }
        isSaving = true
        let snapshot = out
        // Re-saving an imported file must not throw its EXIF/GPS/IPTC away.
        let inherited: [CFString: Any] = {
            guard isImported, let source = fileURL else { return [:] }
            return CapturePipeline.metadata(from: source)
        }()
        // Route the encode+write through CaptureWriter so quitting waits for it too. Corners and
        // shadow are applied here, to the annotated result, so the shadow wraps what the user
        // actually made — and the clipboard gets that same finished image.
        CaptureWriter.schedule {
            let outcome: SaveOutcome
            do {
                let finished = self.writtenImage(snapshot)
                // Encode once: the same bytes go to the file and to the clipboard.
                let png = try CapturePipeline.encodePNG(finished, sourceProperties: inherited)
                try CapturePipeline.writePNG(png, to: url)
                CaptureClipboard.copy(png: png)
                outcome = .success
            } catch {
                outcome = .failure(L10n.s("无法保存：", "Could not save: ") + error.localizedDescription)
            }
            DispatchQueue.main.async { self.finishSave(outcome) }
        }
    }

    private func finishSave(_ outcome: SaveOutcome) {
        isSaving = false
        switch outcome {
        case .success:
            didSave = true
            window.close()
        case .failure(let message):
            presentSaveFailure(message: message)
            // Never lose the *capture*: if nothing was written, land the un-annotated image — but
            // decorated, through the same naming rules, and never into an imported file (which is
            // still intact on disk; writing here used to put PNG bytes back into a .jpg source).
            if !didSave, !isImported, let url = fileURL {
                rawLandingQueued = true          // the close path must not write a second time
                let snapshot = writtenImage(image)
                CaptureWriter.schedule {
                    let destination = CapturePipeline.uniqueOnDisk(url)
                    do { try CapturePipeline.write(image: snapshot, to: destination) }
                    catch { NSLog("[Capit] 保存失败后的兜底落盘也失败了：\(error.localizedDescription)") }
                }
            }
        }
    }

    private func presentSaveFailure(message: String) {
        presentAlert(L10n.s("保存失败", "Save Failed"), message)
    }

    /// Wraps a manually-managed bitmap buffer in a CGImage without copying. The provider owns
    /// the buffer and frees it when the image (and any encode using it) is released.
    private static func makeImage(owning buffer: UnsafeMutableRawPointer,
                                  width: Int, height: Int, bytesPerRow: Int,
                                  colorSpace: CGColorSpace) -> CGImage? {
        let release: CGDataProviderReleaseDataCallback = { _, data, _ in
            UnsafeMutableRawPointer(mutating: data).deallocate()
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: buffer,
                                            size: bytesPerRow * height,
                                            releaseData: release) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}

/// NSClipView that keeps the document centered whenever it's smaller than the visible area.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return r }
        if doc.frame.width < r.width {
            r.origin.x = (doc.frame.width - r.width) / 2
        }
        if doc.frame.height < r.height {
            r.origin.y = (doc.frame.height - r.height) / 2
        }
        return r
    }
}

final class AnnotationCanvasView: NSView, NSTextFieldDelegate {
    var shapes: [AnnotationShape] = []
    var currentKind: AnnotationShape.Kind = .rect
    /// True once the user has picked a tool (button) or selected an existing shape.
    private(set) var hasActiveTool = false
    var lineDashed = false
    var textFontSize: CGFloat = 20

    private var selectedIndex: Int?
    /// Undo has to carry the picture's orientation as well as the shapes: after a rotation the
    /// annotations are expressed in the rotated document, so restoring shapes alone would draw them
    /// at the wrong place on a still-turned picture.
    private struct Snapshot {
        var shapes: [AnnotationShape]
        var rotation: Int
    }
    private var history: [Snapshot] = []
    private var redoHistory: [Snapshot] = []

    /// A spotlight the click landed on while a drawing tool was active. The spot's lit area is meant
    /// to be seen through, so the gesture goes to the tool; a click that never becomes a drag still
    /// selects the spotlight (handled in mouseUp), which keeps it reachable without a "no tool" state.
    private var pendingSpotlightClick: Int?
    private var moveIndex: Int?
    private var moveDown: CGPoint?
    private var moveStart0: CGPoint = .zero
    private var moveEnd0: CGPoint = .zero
    private var movePoints0: [CGPoint] = []
    private var movePushed = false
    /// Upper bound on captured freehand samples; past this the path is decimated
    /// instead of dropping the stroke.
    private static let highlighterMaxPoints = 4096

    private var snapshot: Snapshot { Snapshot(shapes: shapes, rotation: rotationQuarterTurns) }

    func pushState() {
        history.append(snapshot)
        if history.count > 60 { history.removeFirst() }
        redoHistory.removeAll()
    }

    /// Menu-less rotate: turns the picture (and every annotation with it) 90° counter-clockwise.
    /// Doing it again keeps turning, so 180° is two presses and 270° is three — no angle picker.
    func rotateLeft90() {
        pushState()
        let oldWidth = documentSize.width
        shapes = shapes.map { $0.rotatedLeft(oldDocumentWidth: oldWidth) }
        applyRotation(rotationQuarterTurns + 1)
        selectedIndex = nil
        selectionChanged()
    }

    /// Rebuilds the picture for `turns` quarter turns, without touching the shapes' coordinates.
    private func applyRotation(_ turns: Int) {
        rotationQuarterTurns = ((turns % 4) + 4) % 4
        // Turn the short way: 270° left is 90° right, and each turn is a full-size copy.
        let clockwise = rotationQuarterTurns > 2
        let steps = clockwise ? 4 - rotationQuarterTurns : rotationQuarterTurns
        var img = originalImage
        for _ in 0..<steps {
            img = (clockwise ? ImageProcessor.rotatedRight90(img) : ImageProcessor.rotatedLeft90(img)) ?? img
        }
        currentImage = img
        let pixelW = CGFloat(img.width) / annotationPixelsPerPoint
        let pixelH = CGFloat(img.height) / annotationPixelsPerPoint
        documentSize = CGSize(width: pixelW, height: pixelH)
        currentDocumentImage = img
        currentDocumentSize = documentSize
        baseDraw = NSImage(cgImage: img, size: NSSize(width: pixelW, height: pixelH))
        frame = NSRect(origin: .zero, size: documentSize)
        needsDisplay = true
        onDocumentGeometryChanged?()
    }

    func undo() {
        guard let s = history.popLast() else { return }
        redoHistory.append(snapshot)
        restore(s)
    }
    func redo() {
        guard let s = redoHistory.popLast() else { return }
        history.append(snapshot)
        restore(s)
    }

    private func restore(_ s: Snapshot) {
        shapes = s.shapes
        if s.rotation != rotationQuarterTurns { applyRotation(s.rotation) }
        selectedIndex = nil
        selectionChanged()
        needsDisplay = true
    }

    func deleteSelected() {
        guard let i = selectedIndex, i < shapes.count else { return }
        pushState()
        shapes.remove(at: i)
        selectedIndex = nil
        renumberNumbers()
        selectionChanged()
        needsDisplay = true
    }
    func requestDelete() { if selectedIndex != nil { deleteSelected() } }
    func requestUndo() { undo() }
    func requestRedo() { redo() }

    var hasSelection: Bool { selectedIndex != nil }

    /// Moves the selected annotation by (dx, dy) — used by the arrow keys. One undo step
    /// per press.
    func nudgeSelected(dx: CGFloat, dy: CGFloat) {
        guard let i = selectedIndex, i < shapes.count else { return }
        colorEditHistoryPushed = false
        pushState()
        shapes[i].start.x += dx
        shapes[i].start.y += dy
        shapes[i].end.x += dx
        shapes[i].end.y += dy
        shapes[i].points = shapes[i].points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        needsDisplay = true
    }

    // MARK: Inline text editing

    private var textField: NSTextField?
    private var editingTextIndex: Int?
    private var pendingTextStart: CGPoint = .zero
    private var pendingTextColor: NSColor = .black
    /// Set when a live font-size change has already recorded an undo snapshot for this edit: the
    /// slider fires continuously, and one snapshot per gesture is enough.
    private var textSizeEditPushed = false
    private var swallowCommitClick = false

    func beginText(at p: CGPoint, editingIndex: Int?) {
        commitTextEditor()
        let size = editingIndex.map { shapes[$0].fontSize } ?? textFontSize
        let color = editingIndex.map { shapes[$0].color } ?? strokeColor
        pendingTextStart = p
        pendingTextColor = color
        textSizeEditPushed = false
        editingTextIndex = editingIndex
        // The shape being edited is skipped while it draws (see draw()), rather than hidden by
        // setting its opacity to 0: mutating the model mid-edit meant a commit that changed nothing
        // left the shape invisible, and an undo snapshotted the hidden value.

        let field = NSTextField(string: editingIndex.map { shapes[$0].text } ?? "")
        field.font = NSFont.systemFont(ofSize: size)
        field.textColor = color
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = true
        field.isSelectable = true
        field.focusRingType = .none
        field.delegate = self
        field.target = self
        field.action = #selector(commitAction(_:))
        field.frame = NSRect(x: p.x, y: p.y, width: 200, height: size + 8)
        addSubview(field)
        textField = field
        window?.makeFirstResponder(field)
        needsDisplay = true
    }

    @objc private func commitAction(_ sender: Any?) { commitTextEditor() }

    func commitTextEditor() {
        guard let field = textField else { return }
        textField = nil
        let editing = editingTextIndex
        editingTextIndex = nil
        field.delegate = nil
        field.target = nil
        field.action = nil

        let text = field.stringValue
        if editing == nil {
            if !text.isEmpty {
                pushState()
                shapes.append(AnnotationShape(kind: .text, start: pendingTextStart, end: pendingTextStart,
                                              color: pendingTextColor, opacity: 1,
                                              fontSize: textFontSize, text: text))
            }
        } else if let i = editing, i < shapes.count {
            if text.isEmpty {
                pushState()
                shapes.remove(at: i)
                selectedIndex = nil   // the removed index may now point at the wrong shape
            } else {
                if shapes[i].text != text || shapes[i].color != pendingTextColor {
                    pushState()
                }
                shapes[i].text = text
                shapes[i].color = pendingTextColor
                shapes[i].opacity = 1      // in case an older snapshot recorded a hidden text
            }
        }
        field.removeFromSuperview()
        needsDisplay = true
    }

    func setLiveTextSize(_ size: CGFloat) {
        textFontSize = size
        if let field = textField {
            field.font = NSFont.systemFont(ofSize: size)
            var r = field.frame
            r.size.height = size + 8
            field.frame = r
            if let i = editingTextIndex, i < shapes.count, abs(shapes[i].fontSize - size) > 0.001 {
                // Without this the size change had no snapshot of its own, so undo jumped past it.
                if !textSizeEditPushed { pushState(); textSizeEditPushed = true }
                shapes[i].fontSize = size
            }
            controlTextDidChange(Notification(name: NSText.didChangeNotification, object: field))
            needsDisplay = true
            return
        }
        if let i = selectedIndex, i < shapes.count,
           (shapes[i].kind == .text || shapes[i].kind == .number) {
            pushState()
            shapes[i].fontSize = size
        }
        needsDisplay = true
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = textField else { return }
        let size = (field.stringValue as NSString)
            .size(withAttributes: [.font: field.font ?? NSFont.systemFont(ofSize: 18)])
        var r = field.frame
        r.size.width = max(140, size.width + 8)
        field.frame = r
        needsDisplay = true
    }

    private func renumberNumbers() {
        var k = 1
        for i in shapes.indices where shapes[i].kind == .number {
            shapes[i].number = k
            k += 1
        }
    }
    var strokeColor: NSColor = .red
    var strokeWidth: CGFloat = 2
    private var colorEditHistoryPushed = false

    private var colorByKind: [AnnotationShape.Kind: NSColor] = [
        .highlighter: NSColor(calibratedRed: 0.90, green: 0.68, blue: 0.0, alpha: highlighterAlpha),
        .mosaic: NSColor.black
    ]
    private static let defaultColor: NSColor = .red

    private func colorFor(_ kind: AnnotationShape.Kind) -> NSColor {
        colorByKind[kind] ?? Self.defaultColor
    }

    func selectTool(_ kind: AnnotationShape.Kind) {
        hasActiveTool = true
        currentKind = kind
        strokeColor = colorFor(kind)
        strokeWidth = defaultWidth(for: kind)
        // Selecting a shape shows *its* width and dash, and keeps them as the default for the next
        // one — resetting them here silently threw away what the user had just picked.
        let adopted = selectedIndex.flatMap { i in
            i < shapes.count && shapes[i].kind == kind ? shapes[i] : nil
        }
        if let adopted {
            strokeWidth = adopted.strokeWidth
            lineDashed = adopted.dashed
        } else {
            lineDashed = false   // a fresh tool starts solid
        }
        spotlightOpacityEditPushed = false
        if kind == .spotlight, let i = selectedIndex, i < shapes.count,
           shapes[i].kind == .spotlight {
            spotlightOpacity = shapes[i].opacity
        }
        notifyWidthDisplay()
        onActiveTool?(kind)
        refreshCursorRects()
    }

    private func defaultWidth(for kind: AnnotationShape.Kind) -> CGFloat {
        kind == .highlighter ? 16 : Self.defaultStrokeWidth
    }

    func setCurrentColor(_ color: NSColor) {
        // The highlighter is always the same translucent marker: whatever color is chosen
        // gets its alpha pinned to `highlighterAlpha` (per-kind).
        func sized(_ c: NSColor, for kind: AnnotationShape.Kind) -> NSColor {
            kind == .highlighter ? c.withAlphaComponent(highlighterAlpha) : c
        }
        let active = sized(color, for: currentKind)
        colorByKind[currentKind] = active
        strokeColor = active
        if let i = selectedIndex, i < shapes.count {
            let sc = sized(color, for: shapes[i].kind)
            colorByKind[shapes[i].kind] = sc
            if !colorEditHistoryPushed { pushState(); colorEditHistoryPushed = true }
            shapes[i].color = sc
        }
        if let field = textField {
            pendingTextColor = color
            field.textColor = color
        }
        needsDisplay = true
    }

    /// Default line width for the outline tools (rect, ellipse, line, arrow). The highlighter has
    /// its own default; it is a nib width, not a stroke width.
    static let defaultStrokeWidth: CGFloat = 2

    var onCurrentWidthChanged: ((CGFloat) -> Void)?
    var onActiveTool: ((AnnotationShape.Kind?) -> Void)?

    private func notifyWidthDisplay() {
        let w: CGFloat
        if let i = selectedIndex, i < shapes.count,
           strokeWidthKinds.contains(shapes[i].kind) {
            w = shapes[i].strokeWidth
        } else {
            w = defaultWidth(for: currentKind)
        }
        onCurrentWidthChanged?(w)
    }

    private func selectionChanged() {
        colorEditHistoryPushed = false
        // Selecting only *shows* a shape's width (view only) — it never changes the tool
        // default. Deselecting resets the active width back to the tool default (2, or 16 for the
        // highlighter) — see `defaultWidth(for:)`.
        if selectedIndex == nil {
            strokeWidth = defaultWidth(for: currentKind)
        }
        // With no tool active nothing may be shown as selected: the editor opens that way, and a
        // rotation deselects too. This used to always report `currentKind`, which lit the rect
        // button after a rotate while the canvas stayed in "no tool" mode — the button lied.
        onActiveTool?(hasActiveTool ? currentKind : nil)
        notifyWidthDisplay()
        refreshCursorRects()
    }

    /// Sets the dashed flag for the tool; if an outline shape is selected, applies in place.
    func setLineDashed(_ dashed: Bool) {
        lineDashed = dashed
        if let i = selectedIndex, i < shapes.count,
           outlineKinds.contains(shapes[i].kind), shapes[i].dashed != dashed {
            pushState()
            shapes[i].dashed = dashed
            needsDisplay = true
        }
        colorEditHistoryPushed = false
    }

    /// The outline-style value to show follows a selected shape when one exists.
    var effectiveLineDashed: Bool {
        if let i = selectedIndex, i < shapes.count,
           outlineKinds.contains(shapes[i].kind) {
            return shapes[i].dashed
        }
        return lineDashed
    }

    /// Dim strength for a new spotlight, mirrored by the toolbar slider.
    var spotlightOpacity: CGFloat = 0.5

    /// Set while a slider drag is in progress, so the whole drag is one undo step. The slider is
    /// continuous, so without this a single drag would push dozens of snapshots — the history holds
    /// 60 and a drag can reach that on its own, wiping the user's earlier edits.
    private var spotlightOpacityEditPushed = false

    func setSpotlightOpacity(_ value: CGFloat) {
        let clamped = min(max(value, 0.05), 0.95)
        spotlightOpacity = clamped
        if let i = selectedIndex, i < shapes.count, shapes[i].kind == .spotlight,
           abs(shapes[i].opacity - clamped) > 0.0005 {
            if !spotlightOpacityEditPushed {
                pushState()
                spotlightOpacityEditPushed = true
            }
            shapes[i].opacity = clamped
            needsDisplay = true
        }
    }

    /// Called when the slider drag ends, so the next drag starts a new undo step.
    func endSpotlightOpacityEdit() {
        spotlightOpacityEditPushed = false
    }

    func setCurrentWidth(_ width: CGFloat) {
        strokeWidth = width
        if let i = selectedIndex, i < shapes.count,
           strokeWidthKinds.contains(shapes[i].kind), abs(shapes[i].strokeWidth - width) > 0.001 {
            pushState()
            shapes[i].strokeWidth = width
            notifyWidthDisplay()
            needsDisplay = true
        }
        colorEditHistoryPushed = false
        refreshCursorRects()
    }

    private var baseDraw: NSImage
    private var dragStart: CGPoint?
    private var inProgress: AnnotationShape?

    /// The picture as it arrived; every orientation is derived from it, so going back and forth can
    /// never accumulate resampling. Rotating only ever moves pixels.
    private let originalImage: CGImage
    private var rotationQuarterTurns = 0
    /// The picture in the orientation currently on screen — what the editor writes to disk.
    private(set) var currentImage: CGImage
    /// The document's size in points, which swaps with every odd quarter turn.
    private(set) var documentSize: CGSize
    /// Called after the document changes shape, so the editor can re-fit the scroll view.
    var onDocumentGeometryChanged: (() -> Void)?

    init(image: CGImage, docSize: CGSize) {
        originalImage = image
        currentImage = image
        documentSize = docSize
        currentDocumentImage = image
        currentDocumentSize = docSize
        self.baseDraw = NSImage(cgImage: image,
                                size: NSSize(width: docSize.width, height: docSize.height))
        super.init(frame: NSRect(origin: .zero, size: docSize))
        self.frame = NSRect(origin: .zero, size: docSize)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: Tool cursors

    /// Cached per (nib width, magnification): the caret is a *screen-space* ruler, so a 16 pt nib at
    /// 25% zoom must be a 4 pt caret, not a 16 pt one.
    private static var caretCache: [String: NSCursor] = [:]

    private func currentCursor() -> NSCursor {
        guard hasActiveTool else { return .arrow }
        switch currentKind {
        case .highlighter:
            let zoom = enclosingScrollView?.magnification ?? 1
            return Self.highlighterCaret(width: strokeWidth, zoom: zoom)
        default: return NSCursor.crosshair   // rect/ellipse/arrow/line/text/number/mosaic
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: currentCursor())
    }

    private func refreshCursorRects() {
        window?.invalidateCursorRects(for: self)
    }

    /// Rebuilds the cursor rects after a zoom change (the highlighter's caret depends on it).
    func invalidateCursorRectsForZoom() {
        window?.invalidateCursorRects(for: self)
    }

    /// The highlighter's caret doubles as a ruler for the nib: its top and bottom edges *are* the
    /// stroke's edges, so its height equals the stroke width **as drawn**, which means it has to
    /// follow the zoom — the whole point of the caret is judging the nib against the picture.
    ///
    /// Drawn through a bitmap rep instead of `NSImage.lockFocus`: that path rounds the backing store up
    /// to a multiple of four points and scales the drawing into it, which stretched the caret by ~3%
    /// for a thick nib and ~11% for a thin one — exactly the inaccuracy that matters here. The black
    /// band spans the image exactly; the white outline is painted *inside* it, so the outer edges stay
    /// on the nib.
    private static func highlighterCaret(width: CGFloat, zoom: CGFloat) -> NSCursor {
        let key = String(format: "%.2f@%.3f", width, zoom)
        if let c = caretCache[key] { return c }

        let stroke = max(1, (max(6, width) * zoom * 2).rounded() / 2)   // screen points, half-point steps
        let stemW: CGFloat = 2, capW: CGFloat = 5
        let capH = min(2, (stroke / 3).rounded(.down))
        let W: CGFloat = capW + 4
        let backing: CGFloat = 2

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int((W * backing).rounded()),
                                         pixelsHigh: max(1, Int((stroke * backing).rounded())),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return .crosshair }
        rep.size = NSSize(width: W, height: stroke)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let midX = (W / 2).rounded()
        // White frame first, entirely inside the band, then the black nib over it.
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: W, height: stroke)).fill()
        NSColor.black.setFill()
        NSBezierPath(rect: NSRect(x: midX - stemW / 2, y: 0, width: stemW, height: stroke)).fill()
        if capH >= 1 {
            for y in [CGFloat(0), stroke - capH] {
                NSBezierPath(rect: NSRect(x: midX - capW / 2, y: y, width: capW, height: capH)).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: W, height: stroke))
        image.addRepresentation(rep)
        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: midX, y: stroke / 2))
        caretCache[key] = cursor
        return cursor
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        baseDraw.draw(in: bounds)
        for (i, shape) in shapes.enumerated() {
            // While a text is being edited the field shows it instead of the shape.
            if i != editingTextIndex { renderShape(shape) }
            if i == selectedIndex {
                drawSelectionIndicator(for: shape)
            }
        }
        if let p = inProgress { renderShape(p) }

        if let field = textField {
            let rect = field.frame.insetBy(dx: 1, dy: 1)
            NSColor.controlAccentColor.setStroke()
            let dashed = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            dashed.lineWidth = 1.5
            dashed.setLineDash([4, 3], count: 2, phase: 0)
            dashed.stroke()
        }
    }

    private func drawSelectionIndicator(for shape: AnnotationShape) {
        let rect: CGRect
        if shape.kind == .number {
            let d = shape.fontSize * 1.4 + 8
            rect = CGRect(x: shape.start.x - d / 2, y: shape.start.y - d / 2,
                          width: d, height: d)
        } else if shape.kind == .text {
            rect = textShapeBounds(shape)
        } else {
            rect = shape.rect.insetBy(dx: -6, dy: -6)
        }
        NSColor.controlAccentColor.setStroke()
        let dashed = NSBezierPath(rect: rect)
        dashed.lineWidth = 1.5
        dashed.setLineDash([4, 3], count: 2, phase: 0)
        dashed.stroke()
    }

    private func hitShape(at p: CGPoint) -> Int? {
        for i in shapes.indices.reversed() {
            let s = shapes[i]
            let hit: Bool
            switch s.kind {
            case .rect, .ellipse, .mosaic, .spotlight:
                hit = s.rect.insetBy(dx: -4, dy: -4).contains(p)
            case .line, .arrow, .highlighter:
                hit = dist(p, to: s) <= max(6, s.strokeWidth / 2 + 3)
            case .text:
                hit = textShapeBounds(s).contains(p)
            case .number:
                // The badge is drawn with radius 0.7 x fontSize; 1.1 made the clickable area 57%
                // wider than the visible circle, stealing clicks from shapes underneath.
                hit = hypot(p.x - s.start.x, p.y - s.start.y) <= s.fontSize * 0.7 + 3
            }
            if hit { return i }
        }
        return nil
    }

    private func dist(_ p: CGPoint, to a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        var t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2
        t = max(0, min(1, t))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Shortest distance from `p` to a shape's stroke polyline.
    private func dist(_ p: CGPoint, to shape: AnnotationShape) -> CGFloat {
        let pts = shape.strokePoints
        var best = CGFloat.greatestFiniteMagnitude
        for i in 0..<(pts.count - 1) {
            best = min(best, dist(p, to: pts[i], pts[i + 1]))
        }
        return best
    }

    private func textShapeIndex(at p: CGPoint) -> Int? {
        for i in shapes.indices.reversed() where shapes[i].kind == .text {
            let s = shapes[i]
            if textShapeBounds(s).insetBy(dx: -4, dy: -4).contains(p) { return i }
        }
        return nil
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pendingSpotlightClick = nil

        if textField != nil {
            commitTextEditor()
            swallowCommitClick = true
        }
        if swallowCommitClick {
            swallowCommitClick = false
            needsDisplay = true
            return
        }

        if event.clickCount == 2, let idx = textShapeIndex(at: p) {
            beginText(at: shapes[idx].start, editingIndex: idx)
            return
        }
        if event.clickCount == 1, let idx = hitShape(at: p) {
            if shapes[idx].kind == .spotlight, hasActiveTool {
                pendingSpotlightClick = idx      // let the drawing tools have the gesture
            } else {
                selectedIndex = idx
                selectTool(shapes[idx].kind)
                selectionChanged()
                needsDisplay = true
                // Every kind is movable, so this is unconditional (the old set listed all of them).
                moveIndex = idx
                moveDown = p
                moveStart0 = shapes[idx].start
                moveEnd0 = shapes[idx].end
                movePoints0 = shapes[idx].points
                movePushed = false
                return
            }
        }
        // Single-click on empty space clears the selection. For drag-drawn tools, keep going
        // so the same drag that deselected can start drawing. Text/number need a fresh click.
        if event.clickCount == 1, selectedIndex != nil {
            selectedIndex = nil
            selectionChanged()
            needsDisplay = true
            if currentKind == .text || currentKind == .number {
                return
            }
        }

        guard event.clickCount == 1 else {
            needsDisplay = true
            return
        }
        guard hasActiveTool else {
            needsDisplay = true
            return
        }

        let color = strokeColor
        switch currentKind {
        case .text:
            beginText(at: p, editingIndex: nil)
        case .number:
            pushState()
            let n = (shapes.filter { $0.kind == .number }.count) + 1
            shapes.append(AnnotationShape(kind: .number, start: p, end: p,
                                          color: color, fontSize: textFontSize, number: n))
            needsDisplay = true
        default:
            var shape = AnnotationShape(kind: currentKind, start: p, end: p,
                                        color: color, strokeWidth: strokeWidth,
                                        opacity: currentKind == .spotlight ? spotlightOpacity : 1)
            if outlineKinds.contains(currentKind) { shape.dashed = lineDashed }
            if currentKind == .highlighter {
                // Freehand by default. The samples are spline-smoothed, so the stroke reads as
                // a marker rather than as pointer input; ⇧ constrains it to the straight
                // horizontal bar that used to be the only option (see mouseDragged).
                shape.points = [p]
            }
            inProgress = shape
            dragStart = p
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let mi = moveIndex, let md = moveDown {
            if !movePushed { pushState(); movePushed = true }
            let dx = p.x - md.x, dy = p.y - md.y
            shapes[mi].start = CGPoint(x: moveStart0.x + dx, y: moveStart0.y + dy)
            shapes[mi].end = CGPoint(x: moveEnd0.x + dx, y: moveEnd0.y + dy)
            if !movePoints0.isEmpty {
                shapes[mi].points = movePoints0.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            }
            needsDisplay = true
            return
        }

        guard let start = dragStart, var shape = inProgress else { return }
        var q = p
        if event.modifierFlags.contains(.shift) {
            switch shape.kind {
            case .ellipse: q = constrainingCircle(start, to: q)
            case .line, .arrow: q = constrainingAngle(start, to: q)
            // Shift on a freehand highlighter keeps the stroke horizontal.
            case .highlighter: q.y = start.y
            default: break
            }
        }
        if shape.kind == .highlighter {
            appendHighlighterPoint(q, to: &shape)
        } else {
            shape.start = start
            shape.end = q
        }
        inProgress = shape
        needsDisplay = true
    }

    /// Appends a sampled point to a freehand highlighter stroke (⌥-started strokes only).
    /// Samples are spaced about 3 *screen* points apart (so density follows the zoom level),
    /// low-passed so pointer jitter reads as a marker stroke, and an over-long path is
    /// decimated rather than truncated so the stroke is never lost.
    private func appendHighlighterPoint(_ p: CGPoint, to shape: inout AnnotationShape) {
        guard let last = shape.points.last else { return }
        let zoom = max(enclosingScrollView?.magnification ?? 1, 0.01)
        if hypot(p.x - last.x, p.y - last.y) < 3.0 / zoom { return }
        let k = highlighterSmoothing
        let smoothed = CGPoint(x: last.x + (p.x - last.x) * k, y: last.y + (p.y - last.y) * k)
        if shape.points.count >= Self.highlighterMaxPoints {
            shape.points = shape.points.enumerated()
                .compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        }
        shape.points.append(smoothed)
        shape.start = shape.points[0]
        shape.end = shape.points[shape.points.count - 1]
    }

    private func constrainingCircle(_ anchor: CGPoint, to p: CGPoint) -> CGPoint {
        let side = max(abs(p.x - anchor.x), abs(p.y - anchor.y))
        let sx: CGFloat = (p.x - anchor.x) >= 0 ? 1 : -1
        let sy: CGFloat = (p.y - anchor.y) >= 0 ? 1 : -1
        return CGPoint(x: anchor.x + sx * side, y: anchor.y + sy * side)
    }

    private func constrainingAngle(_ anchor: CGPoint, to p: CGPoint) -> CGPoint {
        let dx = p.x - anchor.x, dy = p.y - anchor.y
        let len = hypot(dx, dy)
        guard len > 0 else { return p }
        var angle = atan2(dy, dx)
        let degrees = round(angle * 180 / .pi / 45) * 45
        angle = degrees * .pi / 180
        return CGPoint(x: anchor.x + len * cos(angle), y: anchor.y + len * sin(angle))
    }

    override func mouseUp(with event: NSEvent) {
        if moveIndex != nil {
            moveIndex = nil
            moveDown = nil
        }
        if let shape = inProgress {
            if shape.rect.width < 1 && shape.rect.height < 1 {
                inProgress = nil; needsDisplay = true; dragStart = nil
                if let idx = pendingSpotlightClick, idx < shapes.count {
                    selectedIndex = idx
                    selectTool(shapes[idx].kind)
                    selectionChanged()
                }
                pendingSpotlightClick = nil
                return
            }
            pushState()
            shapes.append(shape)
            inProgress = nil
            dragStart = nil
            needsDisplay = true
        }
    }
}

/// An NSSlider that also reports the end of a drag. A continuous slider's action fires many times
/// per drag, which is what a live preview wants, but there is no other signal for "the drag is
/// over" — and that is where an undo step should end.
private final class DragEndSlider: NSSlider {
    var onDragEnd: (() -> Void)?
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        onDragEnd?()
    }
}

/// Top toolbar.
final class ToolbarView: NSView {
    var onSelectTool: ((AnnotationShape.Kind) -> Void)?
    var onColor: ((NSColor) -> Void)?
    var onWidth: ((CGFloat) -> Void)?
    var onFontSize: ((CGFloat) -> Void)?
    var onLineStyle: ((Bool) -> Void)?
    var onSpotlightOpacity: ((CGFloat) -> Void)?
    var onSpotlightOpacityEnd: (() -> Void)?
    var onSave: (() -> Void)?
    var onRotate: (() -> Void)?
    var onPanelColorSeed: (() -> NSColor)?

    private var fontPop: NSPopUpButton?
    private var opacitySlider: NSSlider?
    private var opacityLabel: NSTextField?
    private var fontLabel: NSTextField?
    private var linePop: NSPopUpButton?
    private var widthPop: NSPopUpButton?
    private var colorButton: NSButton?


    /// Toolbar icon for the spotlight: a hatched ring around an empty centre — "everything around
    /// this is covered, this is not". SF Symbols has no hatched variant, so it is drawn. Template
    /// image, so it follows the toolbar's tint in light and dark.
    static func spotlightToolIcon() -> NSImage {
        let side: CGFloat = 18
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let outer = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 15, height: 15),
                                     xRadius: 3.5, yRadius: 3.5)
            outer.addClip()
            let hatch = NSBezierPath()
            var x: CGFloat = -16
            while x < 22 {
                hatch.move(to: NSPoint(x: x, y: -2))
                hatch.line(to: NSPoint(x: x + 20, y: 20))
                x += 2.4
            }
            NSColor.black.setStroke()
            hatch.lineWidth = 1.1
            hatch.stroke()

            // Clear the middle out of the same layer, leaving the hatching as a ring.
            if let cg = NSGraphicsContext.current?.cgContext {
                cg.saveGState()
                cg.setBlendMode(.destinationOut)
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: 5.4, y: 5.4, width: 7.2, height: 7.2),
                             xRadius: 1.8, yRadius: 1.8).fill()
                cg.restoreGState()
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    func setFontControlsVisible(_ visible: Bool) {
        fontPop?.isHidden = !visible
        fontLabel?.isHidden = !visible
    }

    func setWidthDisplay(_ value: CGFloat) {
        widthPop?.selectItem(withTitle: String(Int(value.rounded())))
    }

    func setActiveTool(_ kind: AnnotationShape.Kind, lineDashed: Bool) {
        activeKind = kind
        configureStyleControls(tool: kind, lineDashed: lineDashed)
        setFontControlsVisible(kind == .text || kind == .number)
    }

    func setNoTool() {
        activeKind = nil
        widthPop?.isHidden = true
        linePop?.isHidden = true
        colorButton?.isHidden = true
        opacitySlider?.isHidden = true
        opacityLabel?.isHidden = true
        fontPop?.isHidden = true
        fontLabel?.isHidden = true
    }

    func configureStyleControls(tool: AnnotationShape.Kind, lineDashed: Bool) {
        let showLine = outlineKinds.contains(tool)
        let showWidth = strokeWidthKinds.contains(tool)
        linePop?.isHidden = !showLine
        widthPop?.isHidden = !showWidth
        // The spotlight has no colour or line style — it is a black dim whose strength comes from
        // its opacity, so that gets a slider of its own instead.
        let spotlight = tool == .spotlight
        colorButton?.isHidden = spotlight
        opacitySlider?.isHidden = !spotlight
        opacityLabel?.isHidden = !spotlight
        if showLine { linePop?.selectItem(at: lineDashed ? 1 : 0) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()

        for (kind, btn) in toolButtons where kind == activeKind {
            let r = btn.convert(btn.bounds, to: self).insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            (NSColor.controlColor.blended(withFraction: 0.55, of: .black) ?? NSColor.systemGray).setFill()
            path.fill()
        }
        super.draw(dirtyRect)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        refreshSelection()
    }

    private func build() {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        // Leftmost: rotate the picture. It sits before the tools because it is about the picture, not
        // about what is drawn on it.
        let rotateBtn = NSButton(title: "", target: self, action: #selector(rotateClicked))
        rotateBtn.bezelStyle = .texturedRounded
        rotateBtn.isBordered = false
        rotateBtn.focusRingType = .none
        rotateBtn.refusesFirstResponder = true
        rotateBtn.image = NSImage(systemSymbolName: "rotate.left",
                                  accessibilityDescription: L10n.s("逆时针旋转 90°", "Rotate left 90°"))
        rotateBtn.toolTip = L10n.s("逆时针旋转 90°（⌘R）", "Rotate left 90° (⌘R)")
        NSLayoutConstraint.activate([
            rotateBtn.widthAnchor.constraint(equalToConstant: 32),
            rotateBtn.heightAnchor.constraint(equalToConstant: 28)
        ])
        stack.addArrangedSubview(rotateBtn)
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([divider.heightAnchor.constraint(equalToConstant: 20)])
        stack.addArrangedSubview(divider)

        // Every control carries a tooltip: the buttons are icon-only, and a palette where one button
        // explains itself and the rest do not reads as an oversight. The strings stay short — a tooltip
        // that wraps is worse than a one-word label.
        let items: [(AnnotationShape.Kind, String, String)] = [
            (.rect, "rectangle", L10n.s("矩形", "Rectangle")),
            (.ellipse, "circle", L10n.s("椭圆", "Ellipse")),
            (.spotlight, "", L10n.s("高亮选区", "Highlight")),   // drawn below: hatching has no SF Symbol
            (.arrow, "arrow.right", L10n.s("箭头", "Arrow")),
            (.line, "line.diagonal", L10n.s("直线", "Line")),
            (.highlighter, "highlighter", L10n.s("荧光笔", "Highlighter")),
            (.text, "textformat", L10n.s("文字", "Text")),
            (.number, "number", L10n.s("序号", "Number")),
            (.mosaic, "square.grid.3x3", L10n.s("马赛克", "Mosaic"))
        ]
        for (kind, sym, tip) in items {
            let b = NSButton(title: "", target: nil, action: nil)
            b.bezelStyle = .texturedRounded
            b.isBordered = false
            b.image = kind == .spotlight
                ? Self.spotlightToolIcon()
                : NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            b.refusesFirstResponder = true
            b.focusRingType = .none
            b.target = self
            b.action = #selector(toolClicked(_:))
            b.toolTip = tip
            objc_setAssociatedObject(b, &toolKindKey, kind, .OBJC_ASSOCIATION_RETAIN)
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 32),
                b.heightAnchor.constraint(equalToConstant: 28)
            ])
            stack.addArrangedSubview(b)
            toolButtons.append((kind, b))
        }

        let colorBtn = NSButton(title: "", target: self, action: #selector(colorClicked))
        colorBtn.bezelStyle = .texturedRounded
        colorBtn.isBordered = false
        colorBtn.focusRingType = .none
        colorBtn.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        colorBtn.toolTip = L10n.s("颜色", "Color")
        colorBtn.contentTintColor = .labelColor
        NSLayoutConstraint.activate([
            colorBtn.widthAnchor.constraint(equalToConstant: 32),
            colorBtn.heightAnchor.constraint(equalToConstant: 28)
        ])
        stack.addArrangedSubview(colorBtn)
        colorButton = colorBtn

        let widthPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        widthPopup.toolTip = L10n.s("线宽", "Stroke width")
        widthPopup.addItems(withTitles: ["1", "2", "3", "5", "8", "12", "16", "18", "24", "36", "48", "72"])
        widthPopup.selectItem(withTitle: "2")
        widthPopup.target = self
        widthPopup.action = #selector(widthChanged(_:))
        widthPopup.widthAnchor.constraint(equalToConstant: 64).isActive = true
        stack.addArrangedSubview(widthPopup)
        self.widthPop = widthPopup

        let lpop = NSPopUpButton(frame: .zero, pullsDown: false)
        lpop.toolTip = L10n.s("线型", "Line style")
        lpop.addItems(withTitles: [L10n.s("实线", "Solid"), L10n.s("虚线", "Dashed")])
        lpop.selectItem(at: 0)
        lpop.target = self
        lpop.action = #selector(lineStyleChanged(_:))
        lpop.isHidden = true
        lpop.widthAnchor.constraint(equalToConstant: 76).isActive = true
        stack.addArrangedSubview(lpop)
        self.linePop = lpop

        let dimLabel = NSTextField(labelWithString: L10n.s("压暗", "Dim"))
        dimLabel.font = NSFont.systemFont(ofSize: 12)
        dimLabel.isHidden = true
        stack.addArrangedSubview(dimLabel)
        self.opacityLabel = dimLabel

        let slider = DragEndSlider(value: 0.5, minValue: 0.05, maxValue: 0.95,
                                  target: self, action: #selector(spotlightOpacityChanged(_:)))
        slider.onDragEnd = { [weak self] in self?.onSpotlightOpacityEnd?() }
        slider.controlSize = .small
        slider.isContinuous = true          // live feedback while dragging
        slider.isHidden = true
        slider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        stack.addArrangedSubview(slider)
        slider.toolTip = L10n.s("选区外的压暗强度", "How much to dim outside the selection")
        self.opacitySlider = slider

        let sizeLabel = NSTextField(labelWithString: L10n.s("字号", "Size"))
        sizeLabel.font = NSFont.systemFont(ofSize: 12)
        sizeLabel.isHidden = true
        stack.addArrangedSubview(sizeLabel)
        self.fontLabel = sizeLabel

        let fpop = NSPopUpButton(frame: .zero, pullsDown: false)
        fpop.toolTip = L10n.s("字号", "Font size")
        fpop.addItems(withTitles: ["12", "16", "20", "24", "32", "40", "48", "60"])
        fpop.selectItem(withTitle: "20")
        fpop.target = self
        fpop.action = #selector(fontSizeChanged(_:))
        fpop.isHidden = true
        fpop.widthAnchor.constraint(equalToConstant: 60).isActive = true
        stack.addArrangedSubview(fpop)
        self.fontPop = fpop

        let save = NSButton(title: L10n.s("保存", "Save"), target: self, action: #selector(saveClicked))
        save.toolTip = L10n.s("保存（⌘S）", "Save (⌘S)")
        save.bezelStyle = .rounded
        save.refusesFirstResponder = true
        save.translatesAutoresizingMaskIntoConstraints = false
        addSubview(save)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: save.leadingAnchor, constant: -12),
            save.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            save.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private var toolButtons: [(AnnotationShape.Kind, NSButton)] = []
    private var colorPanelTargetActive = false

    @objc private func toolClicked(_ sender: NSButton) {
        guard let k = objc_getAssociatedObject(sender, &toolKindKey) as? AnnotationShape.Kind else { return }
        onSelectTool?(k)
    }

    private var activeKind: AnnotationShape.Kind? = nil {
        didSet { refreshSelection() }
    }

    private func refreshSelection() {
        for (kind, btn) in toolButtons {
            let on = kind == activeKind
            btn.contentTintColor = on ? NSColor.labelColor : NSColor.secondaryLabelColor
        }
        needsDisplay = true
    }

    @objc private func rotateClicked() { onRotate?() }

    @objc private func colorClicked() {
        let panel = NSColorPanel.shared
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        colorPanelTargetActive = true
        panel.showsAlpha = true
        if activeKind == .highlighter {
            let base = onPanelColorSeed?() ?? NSColor.black
            panel.color = base.withAlphaComponent(highlighterAlpha)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func detachColorPanelTarget() {
        guard colorPanelTargetActive else { return }
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.setAction(nil)
        colorPanelTargetActive = false
    }

    @objc private func colorChanged(_ sender: NSColorPanel) {
        onColor?(sender.color)
        // Keep the highlighter's panel opacity slider pinned after each pick.
        if activeKind == .highlighter {
            let centered = sender.color.withAlphaComponent(highlighterAlpha)
            DispatchQueue.main.async {
                if abs(sender.color.alphaComponent - highlighterAlpha) > 0.001 {
                    sender.color = centered
                }
            }
        }
    }

    @objc private func spotlightOpacityChanged(_ sender: NSSlider) {
        onSpotlightOpacity?(CGFloat(sender.doubleValue))
    }

    /// Reflects the pending value back into the slider (e.g. after selecting a spotlight).
    func setSpotlightOpacityDisplay(_ value: CGFloat) {
        opacitySlider?.doubleValue = Double(value)
    }

    @objc private func widthChanged(_ sender: NSPopUpButton) {
        onWidth?(CGFloat(sender.titleOfSelectedItem.flatMap(Double.init) ?? 2))
    }
    @objc private func fontSizeChanged(_ sender: NSPopUpButton) {
        onFontSize?(CGFloat(sender.titleOfSelectedItem.flatMap(Double.init) ?? 20))
    }
    @objc private func lineStyleChanged(_ sender: NSPopUpButton) {
        onLineStyle?(sender.indexOfSelectedItem == 1)
    }
    @objc private func saveClicked() { onSave?() }
}
