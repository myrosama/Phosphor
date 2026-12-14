#if canImport(UIKit)
import UIKit

/// A made-up camera roll, painted on demand.
///
/// Nothing is bundled or downloaded: every picture is generated from its index. It gives the
/// simulator, the tests and first-time users thousands of photos without touching anyone's
/// library. Like a real roll it comes in bursts, so neighbouring photos look alike.
@MainActor
public final class SampleLibrary: MediaLibrary {
    public var onChange: (() -> Void)?
    private let items: [MediaItem]
    private let scenes: [SampleScene]
    private var favorites: Set<Int> = []
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
        queue.qualityOfService = .userInitiated
        return queue
    }()

    public init(count: Int = 2400, endingAt end: Date = Date()) {
        var rng = SeededGenerator(seed: 7)
        var items: [MediaItem] = []
        var scenes: [SampleScene] = []
        var date = end.addingTimeInterval(-3600)
        while items.count < count {
            let kind = SampleScene.Kind.allCases.randomElement(using: &rng)!
            let seed = UInt64.random(in: .min ... .max, using: &rng)
            let aspect = [3.0 / 4, 3.0 / 4, 4.0 / 3, 9.0 / 16, 1].randomElement(using: &rng)!
            let burst = [1, 1, 2, 3, 3, 4, 5, 7].randomElement(using: &rng)!
            for shot in 0..<min(burst, count - items.count) {
                let long: CGFloat = 4032
                let size = aspect < 1 ? CGSize(width: (long * aspect).rounded(), height: long)
                                      : CGSize(width: long, height: (long / aspect).rounded())
                let duration = kind != .abstract && rng.next() % 23 == 0 ? Double.random(in: 4...95, using: &rng) : nil
                let number = count - items.count
                items.append(MediaItem(id: "sample-\(number)", creationDate: date, pixelSize: size, duration: duration,
                                       filename: String(format: "SAMPLE_%04d", number), pictureVersion: "s"))
                scenes.append(SampleScene(kind: kind, seed: seed, shot: shot, aspect: aspect))
                date.addTimeInterval(-Double.random(in: 4...70, using: &rng))
            }
            date.addTimeInterval(-Double.random(in: 900...50_000, using: &rng))
        }
        self.items = items.reversed()
        self.scenes = scenes.reversed()
    }

    public var count: Int { items.count }

    public func item(at index: Int) -> MediaItem {
        var item = items[index]
        item.isFavorite = favorites.contains(index)
        return item
    }

    public func requestImage(at index: Int, kind: MediaImageKind,
                             handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        let scene = scenes[index]
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation] in
            guard operation?.isCancelled == false, let image = scene.image(kind) else { return }
            DispatchQueue.main.async { [weak operation] in
                guard operation?.isCancelled != true else { return }
                handler(image, true)
            }
        }
        queue.addOperation(operation)
        return OperationRequest(operation)
    }

    public func monthSections() async -> [MonthSection] {
        FluidTimeline.monthSections(of: items.lazy.map(\.creationDate))
    }

    public func setFavorite(_ favorite: Bool, at index: Int) async throws {
        if favorite { favorites.insert(index) } else { favorites.remove(index) }
    }

    private final class OperationRequest: MediaRequest {
        private let operation: SendableBox<Operation>
        init(_ operation: Operation) { self.operation = SendableBox(operation) }
        func cancel() { operation.value.cancel() }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A picture described by a seed. Draws itself at any size with no shared state.
struct SampleScene: Sendable {
    enum Kind: CaseIterable, Sendable { case ridge, sea, skyline, night, meadow, abstract, plate, portrait }

    let kind: Kind
    let seed: UInt64
    /// Position within a burst; nudges the composition a little.
    let shot: Int
    let aspect: CGFloat

    func image(_ request: MediaImageKind) -> CGImage? {
        // Like PhotoKit, a thumbnail covers its square but keeps the picture's proportions, so
        // it can stand in for the whole photo while a transition is under way.
        let output: CGSize
        switch request {
        case .thumbnail(let pixels):
            let size = MotionMath.aspectFill(aspect, covering: CGSize(width: pixels, height: pixels))
            output = CGSize(width: size.width.rounded(), height: size.height.rounded())
        case .full, .original:
            let maxPixels = if case .full(let m) = request { m } else { 2400 }
            let long = CGFloat(min(maxPixels, 2400))
            output = aspect < 1 ? CGSize(width: (long * aspect).rounded(), height: long)
                                : CGSize(width: long, height: (long / aspect).rounded())
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(output.width), height: Int(output.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // Work in a y-down space, like UIKit.
        context.translateBy(x: 0, y: output.height)
        context.scaleBy(x: 1, y: -1)
        draw(in: context, size: output)
        return context.makeImage()
    }

    private func draw(in context: CGContext, size: CGSize) {
        var rng = SeededGenerator(seed: seed)
        var jitter = SeededGenerator(seed: seed &+ UInt64(shot) &* 977)
        func random(_ range: ClosedRange<CGFloat>) -> CGFloat { .random(in: range, using: &rng) }
        func nudge(_ amount: CGFloat) -> CGFloat { shot == 0 ? 0 : .random(in: -amount...amount, using: &jitter) }
        func color(_ h: CGFloat, _ s: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            UIColor(hue: GridHue.wrap(h), saturation: s, brightness: b, alpha: a).cgColor
        }
        func sky(_ colors: [CGColor]) {
            guard let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil) else { return }
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        func glow(_ center: CGPoint, _ radius: CGFloat, _ color: UIColor) {
            let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: nil) else { return }
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
        let w = size.width, h = size.height, unit = min(w, h)
        let dx = nudge(0.05) * w, dy = nudge(0.03) * h

        switch kind {
        case .ridge, .meadow:
            let hue = kind == .meadow ? random(0.5...0.58) : random(0.52...0.98)
            sky([color(hue, 0.55, 0.95), color(hue + 0.08, 0.35, 1), color(hue + 0.16, 0.25, 0.98)])
            glow(CGPoint(x: random(0.2...0.8) * w + dx, y: random(0.2...0.45) * h + dy), unit * 0.35, UIColor(white: 1, alpha: 0.9))
            let base = kind == .meadow ? random(0.22...0.36) : hue + random(0.02...0.12)
            for layer in 0..<4 {
                let t = CGFloat(layer) / 3
                let top = h * (0.42 + 0.14 * CGFloat(layer)) + dy
                let (f1, f2, p1, p2) = (random(1.2...2.6), random(4...8), random(0...6.28), random(0...6.28))
                let amp = h * (kind == .meadow ? 0.035 : 0.09) * (1.1 - t * 0.5)
                let path = CGMutablePath()
                path.move(to: CGPoint(x: -1, y: h + 1))
                for step in 0...36 {
                    let u = CGFloat(step) / 36
                    let x = u * w
                    let wave = sin((u + dx / w) * f1 * .pi * 2 + p1) + 0.35 * sin((u + dx / w) * f2 * .pi * 2 + p2)
                    path.addLine(to: CGPoint(x: x, y: top - wave * amp))
                }
                path.addLine(to: CGPoint(x: w + 1, y: h + 1))
                context.addPath(path)
                context.setFillColor(color(base, 0.3 + 0.35 * t, 0.75 - 0.5 * t))
                context.fillPath()
            }
        case .sea:
            let hue = random(0.5...0.62), warm = random(0.02...0.1)
            sky([color(hue, 0.5, 0.6), color(warm, 0.45, 1), color(warm + 0.05, 0.5, 1)])
            let horizon = h * random(0.52...0.62) + dy
            let sun = CGPoint(x: w * random(0.25...0.75) + dx, y: horizon - unit * 0.06)
            glow(sun, unit * 0.4, UIColor(hue: 0.12, saturation: 0.25, brightness: 1, alpha: 0.95))
            context.setFillColor(color(hue, 0.65, 0.35))
            context.fill(CGRect(x: 0, y: horizon, width: w, height: h - horizon))
            for _ in 0..<46 {
                let t = random(0...1)
                let y = horizon + (h - horizon) * t * t
                let length = unit * (0.04 + 0.2 * t) * random(0.5...1.2)
                context.setFillColor(color(warm + 0.03, 0.3, 1, 0.16 + 0.2 * (1 - t)))
                context.fill(CGRect(x: sun.x + random(-0.5...0.5) * w * (0.15 + t) - length / 2, y: y, width: length, height: max(0.6, unit * 0.008)))
            }
        case .skyline, .night:
            let night = kind == .night
            let hue = night ? random(0.6...0.76) : random(0.54...0.62)
            sky(night ? [color(hue, 0.8, 0.1), color(hue + 0.05, 0.7, 0.28)] : [color(hue, 0.45, 0.92), color(hue, 0.12, 1)])
            if night {
                let center = CGPoint(x: w * random(0.2...0.8) + dx, y: h * random(0.15...0.3) + dy)
                glow(center, unit * 0.2, UIColor(white: 1, alpha: 0.25))
                context.setFillColor(color(0.13, 0.08, 1))
                let r = unit * 0.055
                context.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
            for row in 0..<2 {
                var x = -unit * 0.1 + dx
                while x < w {
                    let bw = unit * random(0.08...0.18), bh = h * random(0.16...0.5) * (row == 0 ? 1 : 0.7)
                    let body = CGRect(x: x, y: h - bh, width: bw, height: bh + 1)
                    context.setFillColor(night ? color(hue, 0.5, row == 0 ? 0.16 : 0.08) : color(hue, 0.18, row == 0 ? 0.72 : 0.5))
                    context.fill(body)
                    let cell = bw / 5
                    var wy = body.minY + cell
                    while wy < h {
                        for column in 0..<3 where random(0...1) < (night ? 0.45 : 0.8) {
                            context.setFillColor(night ? color(random(0.09...0.14), 0.5, 1, 0.9) : color(hue, 0.25, 0.95, 0.55))
                            context.fill(CGRect(x: body.minX + cell * (1 + CGFloat(column) * 1.2), y: wy, width: cell * 0.7, height: cell * 0.8))
                        }
                        wy += cell * 1.7
                    }
                    x += bw + unit * random(0...0.03)
                }
            }
        case .abstract:
            let hue = random(0...1)
            sky([color(hue, 0.6, 0.95), color(hue + 0.14, 0.7, 0.8)])
            for _ in 0..<7 {
                let r = unit * random(0.12...0.42)
                let center = CGPoint(x: random(0...1) * w + dx * 1.6, y: random(0...1) * h + dy * 1.6)
                context.setFillColor(color(hue + random(-0.16...0.2), random(0.4...0.85), random(0.6...1), 0.55))
                context.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
        case .plate:
            sky([color(random(0.06...0.1), 0.35, 0.55), color(0.08, 0.4, 0.38)])
            let center = CGPoint(x: w / 2 + dx, y: h / 2 + dy), r = unit * 0.42
            glow(CGPoint(x: center.x + r * 0.06, y: center.y + r * 0.1), r * 1.25, UIColor(white: 0, alpha: 0.5))
            for (scale, white) in [(1.0, 0.95), (0.78, 0.88)] as [(CGFloat, CGFloat)] {
                context.setFillColor(UIColor(white: white, alpha: 1).cgColor)
                context.fillEllipse(in: CGRect(x: center.x - r * scale, y: center.y - r * scale, width: r * 2 * scale, height: r * 2 * scale))
            }
            let hue = random(0...0.42)
            for _ in 0..<11 {
                let angle = random(0...6.28), distance = r * random(0...0.5), s = r * random(0.12...0.24)
                context.setFillColor(color(hue + random(-0.08...0.08), random(0.6...0.9), random(0.6...0.98)))
                context.fillEllipse(in: CGRect(x: center.x + cos(angle) * distance - s, y: center.y + sin(angle) * distance - s, width: s * 2, height: s * 2))
            }
        case .portrait:
            let hue = random(0...1)
            sky([color(hue, 0.35, 0.85), color(hue + 0.1, 0.5, 0.55)])
            for _ in 0..<9 { glow(CGPoint(x: random(0...1) * w, y: random(0...0.7) * h), unit * random(0.05...0.16), UIColor(white: 1, alpha: 0.28)) }
            let center = CGPoint(x: w / 2 + dx * 1.4, y: h * 0.44 + dy), r = unit * 0.17
            let skin = color(0.07, random(0.28...0.55), random(0.5...0.95))
            context.setFillColor(color(hue + 0.5, 0.55, 0.6))
            context.fillEllipse(in: CGRect(x: center.x - r * 2.3, y: center.y + r * 1.25, width: r * 4.6, height: h))
            context.setFillColor(skin)
            context.fill(CGRect(x: center.x - r * 0.42, y: center.y + r * 0.6, width: r * 0.84, height: r))
            context.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r * 1.2, width: r * 2, height: r * 2.5))
            context.setFillColor(color(random(0.02...0.12), random(0.3...0.7), random(0.08...0.5)))
            let hair = CGMutablePath()
            hair.addArc(center: CGPoint(x: center.x, y: center.y - r * 0.25), radius: r * 1.12, startAngle: .pi, endAngle: 0, clockwise: false)
            hair.addQuadCurve(to: CGPoint(x: center.x - r * 1.12, y: center.y - r * 0.25), control: CGPoint(x: center.x, y: center.y - r * 0.95))
            context.addPath(hair)
            context.fillPath()
        }
    }
}

private enum GridHue {
    static func wrap(_ hue: CGFloat) -> CGFloat {
        let r = hue.truncatingRemainder(dividingBy: 1)
        return r < 0 ? r + 1 : r
    }
}
#endif
