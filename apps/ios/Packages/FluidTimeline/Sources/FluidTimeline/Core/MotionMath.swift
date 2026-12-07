import CoreGraphics
import Foundation

/// Small, pure helpers shared by the zoom engine and the viewer.
public enum MotionMath {
    public static func clamp<T: Comparable>(_ value: T, _ range: ClosedRange<T>) -> T {
        min(max(value, range.lowerBound), range.upperBound)
    }

    public static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

    public static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t),
               width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
    }

    /// Where `value` sits between two bounds, clamped to `0...1`.
    public static func progress(_ value: CGFloat, from a: CGFloat, to b: CGFloat) -> CGFloat {
        guard a != b else { return value < a ? 0 : 1 }
        return clamp((value - a) / (b - a), 0...1)
    }

    public static func smoothstep(_ value: CGFloat, from a: CGFloat, to b: CGFloat) -> CGFloat {
        let t = progress(value, from: a, to: b)
        return t * t * (3 - 2 * t)
    }

    /// Resistance past an edge: tracks 1:1 at first, then approaches `limit` and never reaches it.
    public static func rubberBand(_ overshoot: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        let magnitude = abs(overshoot)
        let resisted = limit * (1 - 1 / (magnitude / limit + 1))
        return overshoot < 0 ? -resisted : resisted
    }

    /// How far a flick travels before friction stops it, for a given per-millisecond deceleration.
    public static func projection(of velocity: CGFloat, deceleration: CGFloat = 0.998) -> CGFloat {
        velocity / 1000 * deceleration / (1 - deceleration)
    }

    /// Largest rect of the given aspect ratio (width / height) that fits inside `bounds`.
    public static func aspectFit(_ aspect: CGFloat, in bounds: CGRect) -> CGRect {
        guard aspect > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        var size = CGSize(width: bounds.width, height: bounds.width / aspect)
        if size.height > bounds.height { size = CGSize(width: bounds.height * aspect, height: bounds.height) }
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// Smallest size of the given aspect ratio that covers `size`.
    public static func aspectFill(_ aspect: CGFloat, covering size: CGSize) -> CGSize {
        guard aspect > 0, size.width > 0, size.height > 0 else { return size }
        return size.width / size.height > aspect
            ? CGSize(width: size.width, height: size.width / aspect)
            : CGSize(width: size.height * aspect, height: size.height)
    }
}
