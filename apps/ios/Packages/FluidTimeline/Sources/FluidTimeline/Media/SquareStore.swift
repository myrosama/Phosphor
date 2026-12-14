import CoreGraphics
import Foundation

/// The phone's packs: every photo's small square, as raw pixels, in a few large files, the way Photos keeps its
/// thumbnail tables. Reading a square needs no decoding, so the GPU grid draws any level from them at once.
///
/// A page file holds `perPage` squares, each `side × side` BGRA (premultiplied, Display P3) and contiguous, so a
/// page is one 2048 × 2048 GPU texture. The index (`index.json`) maps an item's id and picture version to its slot;
/// a square enters it only after its bytes are written, and the index is written whole, so an interrupted put or a
/// full disk never leaves a reference to half a square. Reads use `pread`, never a mapping: a file purged or cut
/// short under a mapping would crash the app.
final class SquareStore: @unchecked Sendable {
    static let side = 64
    static let perPage = 1024
    static let squareBytes = side * side * 4
    static let pageBytes = perPage * squareBytes
    static let space = CGColorSpace(name: CGColorSpace.displayP3)!
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Slot: Hashable, Sendable, Codable {
        let page: Int32
        let index: Int32
    }

    private struct Entry: Codable { var v: String; var p: Int32; var i: Int32 }
    private struct Index: Codable { var next: Int64 = 0; var squares: [String: Entry] = [:] }

    private let folder: URL
    private let lock = NSLock()
    private var index = Index()
    /// Bumped by `wipe`: an index encoded, or a square asked for, before it must not be written after it.
    private var wipes = 0
    var generation: Int { lock.withLock { wipes } }

    init(folder: URL) {
        self.folder = folder
        if let data = try? Data(contentsOf: indexFile), let saved = try? JSONDecoder().decode(Index.self, from: data) {
            index = saved
        }
    }

    private var indexFile: URL { folder.appendingPathComponent("index.json") }
    private var pages: URL { folder.appendingPathComponent("pages", isDirectory: true) }
    private func pageFile(_ page: Int32) -> URL { pages.appendingPathComponent(String(format: "%04d", page)) }

    /// Squares written so far (the next free slot): a page read from disk holds every square below this.
    var filled: Int64 { lock.withLock { index.next } }

    var pageCount: Int32 {
        lock.withLock { Int32((index.next + Int64(Self.perPage) - 1) / Int64(Self.perPage)) }
    }

    func slot(id: String, version: String) -> Slot? {
        lock.withLock {
            guard let e = index.squares[id], e.v == version else { return nil }
            return Slot(page: e.p, index: e.i)
        }
    }

    /// Centre-crops `image` (as the grid shows it), scales it into a new slot and records it. With `generation`, a
    /// square asked for before a wipe (another account's) is refused.
    @discardableResult
    func put(_ image: CGImage, id: String, version: String, generation: Int? = nil) throws -> Slot {
        let pixels = UnsafeMutableRawPointer.allocate(byteCount: Self.squareBytes, alignment: 16)
        defer { pixels.deallocate() }
        let edge = min(image.width, image.height)
        let square = image.cropping(to: CGRect(x: (image.width - edge) / 2, y: (image.height - edge) / 2,
                                               width: edge, height: edge)) ?? image
        guard let context = CGContext(data: pixels, width: Self.side, height: Self.side, bitsPerComponent: 8,
                                      bytesPerRow: Self.side * 4, space: Self.space, bitmapInfo: Self.bitmapInfo)
        else { throw CocoaError(.fileWriteUnknown) }
        context.interpolationQuality = .high
        context.clear(CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        context.draw(square, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))

        // Writing under the lock (~16 KiB, microseconds) keeps a wipe from landing between the bytes and the record.
        return try lock.withLock {
            if let generation, generation != wipes { throw CancellationError() }
            try makeFolders()
            let n = index.next
            let slot = Slot(page: Int32(n / Int64(Self.perPage)), index: Int32(n % Int64(Self.perPage)))
            let fd = open(pageFile(slot.page).path, O_WRONLY | O_CREAT, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard pwrite(fd, pixels, Self.squareBytes, off_t(Int(slot.index) * Self.squareBytes)) == Self.squareBytes
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            index.next += 1
            index.squares[id] = Entry(v: version, p: slot.page, i: slot.index)
            return slot
        }
    }

    /// The whole page into `buffer` (at least `pageBytes`). A page still filling leaves the rest of the buffer as is.
    func readPage(_ page: Int32, into buffer: UnsafeMutableRawPointer) {
        let fd = open(pageFile(page).path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = pread(fd, buffer, Self.pageBytes, 0)
    }

    func square(_ slot: Slot) -> CGImage? {
        let fd = open(pageFile(slot.page).path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var data = Data(count: Self.squareBytes)
        let read = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, Self.squareBytes, off_t(Int(slot.index) * Self.squareBytes)) }
        guard read == Self.squareBytes, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: Self.side, height: Self.side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Self.side * 4,
                       space: Self.space, bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Writes the index whole and atomically. Callers debounce it (every few hundred puts, and when the app leaves).
    func flush() {
        let (data, gen) = lock.withLock { (try? JSONEncoder().encode(index), wipes) }
        guard let data, (try? makeFolders()) != nil else { return }
        lock.withLock {
            guard wipes == gen else { return }      // wiped meanwhile: never bring the old index back
            try? data.write(to: indexFile, options: .atomic)
        }
    }

    /// Everything gone, on disk and in memory (sign-out, another account).
    func wipe() {
        lock.withLock {
            wipes += 1
            index = Index()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    /// The night task writes while the phone is locked, so the files stay readable after the first unlock.
    private func makeFolders() throws {
        guard !FileManager.default.fileExists(atPath: pages.path) else { return }
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        let attributes: [FileAttributeKey: Any] = [:]
        #endif
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true, attributes: attributes)
        try? FileManager.default.setAttributes(attributes, ofItemAtPath: folder.path)
    }
}
