import Foundation

/// A damped spring described by how it *feels* rather than by stiffness and mass.
///
/// Stepping is closed-form, so the result does not depend on the frame rate: one 16 ms
/// step and two 8 ms steps land on exactly the same value. That is what lets an
/// animation be grabbed, reversed and released at any instant without a visible jump.
public struct Spring: Hashable, Sendable {
    /// Roughly, the time in seconds the spring takes to cover its distance.
    public var response: Double
    /// 1 settles without overshoot; smaller values bounce. Clamped to `0.05...1`.
    public var dampingRatio: Double

    public init(response: Double, dampingRatio: Double = 1) {
        self.response = max(response, 0.001)
        self.dampingRatio = min(max(dampingRatio, 0.05), 1)
    }

    /// Advances a displacement *from the target* and its velocity by `time` seconds.
    public func step(displacement x: Double, velocity v: Double, time t: Double) -> (displacement: Double, velocity: Double) {
        let w = 2 * Double.pi / response
        if dampingRatio >= 0.9999 {
            let b = v + w * x
            let decay = exp(-w * t)
            return ((x + b * t) * decay, (v - w * b * t) * decay)
        }
        let wd = w * (1 - dampingRatio * dampingRatio).squareRoot()
        let sigma = dampingRatio * w
        let b = (v + sigma * x) / wd
        let decay = exp(-sigma * t)
        let (s, c) = (sin(wd * t), cos(wd * t))
        return (
            decay * (x * c + b * s),
            decay * ((b * wd - sigma * x) * c - (x * wd + sigma * b) * s)
        )
    }
}

public extension Spring {
    /// The grid settling on a zoom level (critically damped, in log-scale space).
    static let zoomSettle = Spring(response: 0.58)
    /// A thumbnail growing into the full-screen viewer.
    static let viewerOpen = Spring(response: 0.26)
    /// The viewer shrinking back into its thumbnail.
    static let viewerClose = Spring(response: 0.34, dampingRatio: 0.9)
    /// The viewer returning to full screen after a cancelled drag.
    static let viewerCancel = Spring(response: 0.38, dampingRatio: 0.86)
    /// The info panel sliding in and out.
    static let panel = Spring(response: 0.4, dampingRatio: 0.92)
}

/// A value chasing a target. Change `target` at any time; velocity is preserved.
public struct SpringValue: Sendable {
    public var value: Double
    public var velocity: Double
    public var target: Double

    public init(_ value: Double, velocity: Double = 0, target: Double? = nil) {
        self.value = value
        self.velocity = velocity
        self.target = target ?? value
    }

    public mutating func advance(by time: Double, spring: Spring) {
        let next = spring.step(displacement: value - target, velocity: velocity, time: time)
        value = target + next.displacement
        velocity = next.velocity
    }

    public func isSettled(within epsilon: Double, velocityEpsilon: Double? = nil) -> Bool {
        abs(value - target) < epsilon && abs(velocity) < (velocityEpsilon ?? epsilon * 20)
    }
}
