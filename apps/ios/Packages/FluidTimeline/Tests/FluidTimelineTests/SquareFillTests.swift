import CoreGraphics
import Foundation
import Testing
@testable import FluidTimeline

@MainActor @Suite final class SquareFillTests {
    nonisolated(unsafe) private var made: [URL] = []   // read in deinit, which may run off the main thread
    deinit { made.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func store() -> SquareStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fill-\(UUID().uuidString)")
        made.append(dir)
        return SquareStore(folder: dir)
    }

    private let picture: CGImage = {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: SquareStore.space,
                                bitmapInfo: SquareStore.bitmapInfo)!
        context.setFillColor(CGColor(colorSpace: SquareStore.space, components: [0, 0, 1, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return context.makeImage()!
    }()

    private func item(_ i: Int) -> SquareFill.Item { SquareFill.Item(index: i, id: "p\(i)", version: "1") }

    @Test func fillsEveryItemNewestFirst() async {
        let s = store()
        let image = picture
        let written = await SquareFill.run(count: 2_000, store: s, item: item, picture: { _ in image }, pause: { false }, stop: { false })
        #expect(written == 2_000)
        #expect(s.slot(id: "p1999", version: "1")?.page == 0)   // the newest are written first: the first page
        #expect(s.slot(id: "p0", version: "1")?.page == 1)
    }

    @Test func stopsAndResumes() async {
        let s = store()
        let image = picture
        var asked = 0
        let first = await SquareFill.run(count: 2_000, store: s, item: item, picture: { _ in asked += 1; return image },
                                         pause: { false }, stop: { asked >= 300 })
        #expect(first > 0 && first < 2_000)
        let second = await SquareFill.run(count: 2_000, store: s, item: item, picture: { _ in image }, pause: { false }, stop: { false })
        #expect(first + second == 2_000)                         // nothing written twice
        #expect((0..<2_000).allSatisfy { s.slot(id: "p\($0)", version: "1") != nil })
    }

    @Test func itemsWithoutAPictureAreSkipped() async {
        let s = store()
        let image = picture
        let written = await SquareFill.run(count: 10, store: s, item: item, picture: { $0.index % 2 == 0 ? image : nil },
                                           pause: { false }, stop: { false })
        #expect(written == 5)
        #expect(s.slot(id: "p1", version: "1") == nil)
    }
    @Test func aWipeMidFillEndsIt() async {
        let s = store()
        let image = picture
        var asked = 0
        let written = await SquareFill.run(count: 2_000, store: s, item: item, picture: { _ in
            asked += 1
            if asked == 40 { s.wipe() }                    // sign-out while the fill runs
            return image
        }, pause: { false }, stop: { false })
        #expect(asked < 60)                                // it stopped asking for the old account's pictures
        #expect(written < 40 && s.filled == 0)             // and wrote nothing after the wipe
    }
}
