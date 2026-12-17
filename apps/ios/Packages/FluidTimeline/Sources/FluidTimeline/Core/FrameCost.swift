/// Main-thread time per frame, for the log: how many frames, the average and the longest (seconds).
struct FrameCost {
    private(set) var count = 0
    private(set) var total = 0.0
    private(set) var longest = 0.0

    mutating func add(_ seconds: Double) {
        count += 1
        total += seconds
        longest = max(longest, seconds)
    }

    var average: Double { count == 0 ? 0 : total / Double(count) }
}
