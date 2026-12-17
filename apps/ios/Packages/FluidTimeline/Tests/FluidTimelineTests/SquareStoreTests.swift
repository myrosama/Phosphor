import CoreGraphics
import Foundation
import Testing
@testable import FluidTimeline

@Suite final class SquareStoreTests {
    private var made: [URL] = []
    deinit { made.forEach { try? FileManager.default.removeItem(at: $0) } }   // one instance per test: its folders go

    private func folder() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("squares-\(UUID().uuidString)", isDirectory: true)
        made.append(dir)
        return dir
    }

    /// A solid picture in the store's own colour space, so its pixels come back unchanged.
    private func solid(_ width: Int, _ height: Int, red: CGFloat, green: CGFloat = 0, blue: CGFloat = 0) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [red, green, blue, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// The square's centre pixel as (blue, green, red, alpha).
    private func centre(_ image: CGImage) -> [UInt8] {
        let data = image.dataProvider!.data! as Data
        let offset = (image.height / 2) * image.bytesPerRow + (image.width / 2) * 4
        return Array(data[offset..<offset + 4])
    }

    @Test func putThenReadBack() throws {
        let store = SquareStore(folder: folder())
        let slot = try store.put(solid(300, 200, red: 1), id: "a", version: "1")
        #expect(store.slot(id: "a", version: "1") == slot)
        let square = try #require(store.square(slot))
        #expect(square.width == SquareStore.side && square.height == SquareStore.side)
        #expect(centre(square) == [0, 0, 255, 255])
    }

    @Test func newVersionGetsNewSlot() throws {
        let store = SquareStore(folder: folder())
        let first = try store.put(solid(80, 80, red: 1), id: "a", version: "1")
        let second = try store.put(solid(80, 80, red: 0, green: 1), id: "a", version: "2")
        #expect(first != second)
        #expect(store.slot(id: "a", version: "1") == nil)
        #expect(store.slot(id: "a", version: "2") == second)
    }

    @Test func idsWithSlashesAreFine() throws {
        let dir = folder()
        let store = SquareStore(folder: dir)
        let slot = try store.put(solid(64, 64, red: 1), id: "ABC/L0/001", version: "1")
        store.flush()
        #expect(SquareStore(folder: dir).slot(id: "ABC/L0/001", version: "1") == slot)
    }

    @Test func pagesRollOver() throws {
        let store = SquareStore(folder: folder())
        var slots: [SquareStore.Slot] = []
        for i in 0..<1500 {
            slots.append(try store.put(solid(8, 8, red: CGFloat(i % 256) / 255), id: "p\(i)", version: "1"))
        }
        #expect(store.pageCount == 2)
        #expect(slots[1024] == SquareStore.Slot(page: 1, index: 0))
        let bytes = SquareStore.side * SquareStore.side * 4
        let page = UnsafeMutableRawPointer.allocate(byteCount: SquareStore.pageBytes, alignment: 16)
        defer { page.deallocate() }
        store.readPage(1, into: page)
        let fromPage = Data(bytes: page, count: bytes)
        let fromSquare = try #require(store.square(slots[1024])).dataProvider!.data! as Data
        #expect(fromPage == fromSquare)
    }

    @Test func reopenAfterInterruptedPut() throws {
        let dir = folder()
        let store = SquareStore(folder: dir)
        for i in 0..<10 { _ = try store.put(solid(16, 16, red: 1), id: "r\(i)", version: "1") }
        store.flush()
        _ = try store.put(solid(16, 16, red: 1), id: "r10", version: "1")   // the app dies before the next flush

        let reopened = SquareStore(folder: dir)
        for i in 0..<10 { #expect(reopened.slot(id: "r\(i)", version: "1") != nil) }
        #expect(reopened.slot(id: "r10", version: "1") == nil)
        let next = try reopened.put(solid(16, 16, red: 0, green: 1), id: "r11", version: "1")
        #expect(centre(try #require(reopened.square(next))) == [0, 255, 0, 255])
        #expect(reopened.slot(id: "r0", version: "1") != next)
    }

    @Test func wipeEmptiesEverything() throws {
        let dir = folder()
        let store = SquareStore(folder: dir)
        for i in 0..<5 { _ = try store.put(solid(16, 16, red: 1), id: "w\(i)", version: "1") }
        store.flush()
        store.wipe()
        for i in 0..<5 { #expect(store.slot(id: "w\(i)", version: "1") == nil) }
        #expect(store.pageCount == 0)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        #expect(left.isEmpty)
        #expect(SquareStore(folder: dir).slot(id: "w0", version: "1") == nil)
    }
    @Test func putFromBeforeAWipeIsRefused() throws {
        let store = SquareStore(folder: folder())
        let before = store.generation
        store.wipe()
        #expect(throws: (any Error).self) { try store.put(solid(16, 16, red: 1), id: "old", version: "1", generation: before) }
        #expect(store.slot(id: "old", version: "1") == nil)
        #expect(try store.put(solid(16, 16, red: 1), id: "new", version: "1", generation: store.generation) == SquareStore.Slot(page: 0, index: 0))
    }
    private func red(_ i: Int) -> CGFloat { CGFloat(i % 256) / 255 }

    /// 1,500 squares, 375 of them replaced by a new version (375 holes), asked for in a shuffled order.
    private func fragmented() throws -> (SquareStore, URL, [(id: String, version: String)]) {
        let dir = folder()
        let store = SquareStore(folder: dir)
        for i in 0..<1500 { try store.put(solid(8, 8, red: red(i)), id: "p\(i)", version: "1") }
        for i in stride(from: 0, to: 1500, by: 4).prefix(400) { try store.put(solid(8, 8, red: red(i), green: 1), id: "p\(i)", version: "2") }
        store.flush()
        var rng = SystemRandomNumberGenerator()
        let order = (0..<1500).shuffled(using: &rng).map { i in (id: "p\(i)", version: i % 4 == 0 && i < 1600 ? "2" : "1") }
        return (store, dir, order)
    }

    @Test func repackOrdersAndDropsHoles() throws {
        let (store, dir, order) = try fragmented()
        #expect(store.pageCount == 2 && store.filled == 1875)   // 375 replaced: 375 holes
        #expect(try store.repack(order: order, shouldStop: { false }))
        #expect(store.filled == 1500 && store.pageCount == 2)
        for (k, o) in order.enumerated() {
            let slot = try #require(store.slot(id: o.id, version: o.version))
            #expect(Int(slot.page) * SquareStore.perPage + Int(slot.index) == k)
        }
        let slot4 = try #require(store.slot(id: "p4", version: "2"))
        let replaced = try #require(store.square(slot4))
        #expect(centre(replaced) == [0, 255, 4, 255])
        #expect(store.slot(id: "p4", version: "1") == nil)
        let reopened = SquareStore(folder: dir)          // the new layout survives a relaunch
        #expect(reopened.slot(id: order[0].id, version: order[0].version) == SquareStore.Slot(page: 0, index: 0))
        let dirs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("pages") }
        #expect(dirs.count == 1)                          // the old pages are gone
    }

    @Test func stopBeforeSwapKeepsOldStore() throws {
        let (store, dir, order) = try fragmented()
        let before = order.map { store.slot(id: $0.id, version: $0.version) }
        var calls = 0
        #expect(try !store.repack(order: order, shouldStop: { calls += 1; return calls > 5 }))
        #expect(order.map { store.slot(id: $0.id, version: $0.version) } == before)
        #expect(SquareStore(folder: dir).slot(id: order[0].id, version: order[0].version) == before[0])
    }

    @Test func compactStoreIsLeftAlone() throws {
        let store = SquareStore(folder: folder())
        for i in 0..<100 { try store.put(solid(8, 8, red: red(i)), id: "c\(i)", version: "1") }
        let generation = store.generation
        #expect(try !store.repack(order: (0..<100).map { (id: "c\($0)", version: "1") }, shouldStop: { false }))
        #expect(store.generation == generation)
    }

    @Test func leftoverPagesAreRemovedOnOpen() throws {
        let dir = folder()
        let store = SquareStore(folder: dir)
        for i in 0..<10 { try store.put(solid(8, 8, red: 1), id: "l\(i)", version: "1") }
        store.flush()                                     // the index knows ten squares, one page
        for i in 10..<1100 { try store.put(solid(8, 8, red: 1), id: "l\(i)", version: "1") }   // the app dies before saving
        let reopened = SquareStore(folder: dir)
        let pages = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("pages").path)
        #expect(pages == ["0000"])
        #expect(reopened.slot(id: "l9", version: "1") != nil)
    }
    @Test func repackOfAnEmptyLibraryIsRefused() throws {
        let (store, _, _) = try fragmented()
        let generation = store.generation
        #expect(try !store.repack(order: [], shouldStop: { false }))   // a library still loading must not empty the packs
        #expect(store.generation == generation && store.filled == 1875)
    }

    @Test func anUnreadableIndexKeepsThePages() throws {
        let dir = folder()
        let store = SquareStore(folder: dir)
        for i in 0..<10 { try store.put(solid(8, 8, red: 1), id: "u\(i)", version: "1") }
        store.flush()
        try Data("{".utf8).write(to: dir.appendingPathComponent("index.json"))
        _ = SquareStore(folder: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("pages").path) == ["0000"])
    }
    @Test func repackKeepsSquaresMissingFromOrder() throws {
        let (store, _, order) = try fragmented()
        let half = Array(order.prefix(750))                // the other months are not loaded yet
        #expect(try store.repack(order: half, shouldStop: { false }))
        #expect(store.filled == 1500)                       // only the 375 old versions went
        for (k, o) in half.enumerated() {
            let slot = try #require(store.slot(id: o.id, version: o.version))
            #expect(Int(slot.page) * SquareStore.perPage + Int(slot.index) == k)
        }
        #expect(order.suffix(750).allSatisfy { store.slot(id: $0.id, version: $0.version) != nil })
    }
}
