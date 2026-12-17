import CoreGraphics
import Foundation

/// Fills the phone's packs ahead of time, so the grid finds every photo's square on its first visit: newest first
/// (what is looked at most), four at a time, skipping what is there. Runs while the app is idle and in the night task;
/// `pause` holds it while the finger moves, `stop` ends it (the next run picks up where it stopped).
enum SquareFill {
    struct Item: Sendable {
        let index: Int
        let id: String
        let version: String
    }

    /// Returns the squares written. `item` gives the item at an index (nil: none there); `picture` its small picture
    /// (nil: skip it this time).
    @MainActor
    static func run(count: Int, store: SquareStore, item: (Int) -> Item?, picture: @escaping @MainActor (Item) async -> CGImage?,
                    pause: () -> Bool, stop: () -> Bool) async -> Int {
        let wipes = store.generation
        var written = 0, unflushed = 0, next = count - 1
        while next >= 0 {
            await Task.yield()   // a library already filled is scanned 256 at a time, never holding the main thread
            if store.generation != wipes { break }   // signed out: the old account's pictures are not asked for
            while pause(), !stop() { try? await Task.sleep(for: .milliseconds(300)) }
            if stop() || Task.isCancelled { break }
            var batch: [Item] = [], scanned = 0
            while batch.count < 4, next >= 0, scanned < 256 {
                if let i = item(next), !i.id.isEmpty, store.slot(id: i.id, version: i.version) == nil { batch.append(i) }
                next -= 1
                scanned += 1
            }
            let tasks = batch.map { i in
                Task { @MainActor () -> Int in
                    guard let image = await picture(i) else { return 0 }
                    let box = SendableImage(image)
                    return await Task.detached(priority: .utility) {
                        (try? store.put(box.image, id: i.id, version: i.version, generation: wipes)) == nil ? 0 : 1
                    }.value
                }
            }
            for task in tasks {
                let n = await task.value
                written += n
                unflushed += n
            }
            // saved off the main thread: encoding the index froze the phone 0.66 s (log 2026-12-17 12:45)
            if unflushed >= 200 { Task.detached(priority: .utility) { store.flush() }; unflushed = 0 }
        }
        if unflushed > 0 { await Task.detached(priority: .utility) { store.flush() }.value }
        return written
    }

    private struct SendableImage: @unchecked Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
}
