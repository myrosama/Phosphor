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
    /// `dir`: the folder of pages in use (a repack writes a new one; the index naming it is the switch).
    private struct Index: Codable { var next: Int64 = 0; var squares: [String: Entry] = [:]; var dir: String? }

    private let folder: URL
    private let lock = NSLock()
    private var index = Index()
    /// Bumped by `wipe`: an index encoded, or a square asked for, before it must not be written after it.
    private var wipes = 0
    /// Saves of the index, numbered: two running at once never leave the older one on disk.
    private var flushes = 0, written = 0
    var generation: Int { lock.withLock { wipes } }

    init(folder: URL) {
        self.folder = folder
        let fm = FileManager.default
        if let data = try? Data(contentsOf: indexFile), let saved = try? JSONDecoder().decode(Index.self, from: data) {
            index = saved
        } else if fm.fileExists(atPath: indexFile.path) {
            return   // an index that does not read now (damaged): its pages are left alone, only cache is at stake
        }
        // leftovers of a repack that did not finish, and pages written after the index was last saved: never referenced
        let current = index.dir ?? "pages", count = pageCount
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        where (name.hasPrefix("pages") && name != current) || name.hasPrefix("index-") {   // an index saved but not renamed
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: pages.path)) ?? [] where (Int32(name) ?? -1) >= count {
            try? fm.removeItem(at: pages.appendingPathComponent(name))
        }
    }

    private var indexFile: URL { folder.appendingPathComponent("index.json") }
    /// The pages folder in use. Read under the lock (a repack switches it), except in `init`.
    private var pages: URL { folder.appendingPathComponent(index.dir ?? "pages", isDirectory: true) }
    private func pageFile(_ page: Int32, in dir: URL? = nil) -> URL {
        (dir ?? pages).appendingPathComponent(String(format: "%04d", page))
    }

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
        let fd = open(lock.withLock { pageFile(page) }.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = pread(fd, buffer, Self.pageBytes, 0)
    }

    /// A photo's square by its id and version: looked up and located under one lock, so a repack switching folders in
    /// between can never hand back another photo's (Gate 3); nil when it moved meanwhile.
    func square(id: String, version: String) -> CGImage? {
        let found: (Slot, URL)? = lock.withLock {
            guard let e = index.squares[id], e.v == version else { return nil }
            return (Slot(page: e.p, index: e.i), pageFile(e.p))
        }
        guard let (slot, file) = found else { return nil }
        return square(slot, in: file)
    }

    func square(_ slot: Slot) -> CGImage? { square(slot, in: lock.withLock { pageFile(slot.page) }) }

    private func square(_ slot: Slot, in file: URL) -> CGImage? {
        let fd = open(file.path, O_RDONLY)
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
        let (snapshot, gen, sequence) = lock.withLock { () -> (Index, Int, Int) in
            flushes += 1
            return (index, wipes, flushes)
        }
        // encoded outside the lock: 40,000 entries take a while, and the grid asks for slots every frame
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // written outside the lock too (3 MB at 40,000 photos): only the rename, which is atomic, happens under it
        let fresh = folder.appendingPathComponent("index-\(UUID().uuidString.prefix(8)).json")
        guard (try? data.write(to: fresh)) != nil else { return }
        let moved = lock.withLock {
            // wiped meanwhile, or a newer save already in: never an older index back
            guard wipes == gen, sequence > written, (try? makeFolders()) != nil else { return false }
            guard rename(fresh.path, indexFile.path) == 0 else { return false }
            written = sequence
            return true
        }
        if !moved { try? FileManager.default.removeItem(at: fresh) }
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

    /// Rewrites the packs in `order` (the library, newest first): gaps and squares of an older version go, and a
    /// screen's squares sit together again (the operator's nightly tidying). A square whose photo is not in `order`
    /// (a month not loaded yet) is kept, after the others. Only when worthwhile: over 10 % gaps or 2 % out of order;
    /// never from an empty `order` or without room for a second copy. New pages go to a new folder and one atomic
    /// index write switches to them, so a stop or a crash before it leaves the old packs whole. Every slot moves, so
    /// `generation` changes: whoever holds one asks again. Returns whether it rewrote.
    func repack(order: [(id: String, version: String)], shouldStop: () -> Bool) throws -> Bool {
        guard !order.isEmpty else { return false }
        let (squares, next, gen, old) = lock.withLock { (index.squares, index.next, wipes, pages) }
        var keep: [(id: String, entry: Entry)] = [], seen = Set<String>()
        for o in order where seen.insert(o.id).inserted {
            if let e = squares[o.id], e.v == o.version { keep.append((o.id, e)) }
        }
        func global(_ e: Entry) -> Int64 { Int64(e.p) * Int64(Self.perPage) + Int64(e.i) }
        keep += squares.filter { !seen.contains($0.key) }.sorted { global($0.value) < global($1.value) }
            .map { (id: $0.key, entry: $0.value) }
        var outOfOrder = 0, last: Int64 = -1
        for k in keep {
            let g = Int64(k.entry.p) * Int64(Self.perPage) + Int64(k.entry.i)
            if g < last { outOfOrder += 1 }
            last = g
        }
        guard (next - Int64(keep.count)) * 10 > next || outOfOrder * 50 > keep.count else { return false }
        let room = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard room > Int64(keep.count * Self.squareBytes) + (200 << 20) else { return false }

        let name = "pages-" + UUID().uuidString.prefix(8)
        let fresh = folder.appendingPathComponent(name, isDirectory: true)
        try makeFolders(fresh)
        var done = false
        defer { if !done { try? FileManager.default.removeItem(at: fresh) } }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.squareBytes, alignment: 16)
        defer { buffer.deallocate() }
        // one page written at a time, a few read: the process has 256 descriptors (the core's database and sockets too)
        var reads: [Int32: Int32] = [:], write: (page: Int32, fd: Int32)?
        defer { reads.values.forEach { close($0) }; if let write { close(write.fd) } }
        for (n, k) in keep.enumerated() {
            if n % 64 == 0, shouldStop() { return false }
            if reads[k.entry.p] == nil, reads.count >= 8 { reads.values.forEach { close($0) }; reads.removeAll() }
            let from = try reads[k.entry.p] ?? Self.openFile(pageFile(k.entry.p, in: old), O_RDONLY)
            reads[k.entry.p] = from
            let page = Int32(n / Self.perPage)
            if write?.page != page {
                if let write { close(write.fd) }
                write = (page, try Self.openFile(pageFile(page, in: fresh), O_WRONLY | O_CREAT))
            }
            let to = write!.fd
            guard pread(from, buffer, Self.squareBytes, off_t(Int(k.entry.i) * Self.squareBytes)) == Self.squareBytes,
                  pwrite(to, buffer, Self.squareBytes, off_t(n % Self.perPage * Self.squareBytes)) == Self.squareBytes
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        var packed = Index(next: Int64(keep.count), dir: name)
        for (n, k) in keep.enumerated() {
            packed.squares[k.id] = Entry(v: k.entry.v, p: Int32(n / Self.perPage), i: Int32(n % Self.perPage))
        }
        guard let data = try? JSONEncoder().encode(packed) else { return false }
        let trash = folder.appendingPathComponent("pages-old-" + UUID().uuidString.prefix(8), isDirectory: true)
        done = lock.withLock {
            // a square written meanwhile (or a wipe) would be lost: leave it for the next night
            guard wipes == gen, index.next == next, pages == old,
                  (try? data.write(to: indexFile, options: .atomic)) != nil else { return false }
            index = packed
            wipes += 1
            // moved aside under the lock: a sign-out and the next account's first square may recreate `pages` at once
            try? FileManager.default.moveItem(at: old, to: trash)
            return true
        }
        if done { try? FileManager.default.removeItem(at: trash) }
        return done
    }

    private static func openFile(_ url: URL, _ flags: Int32) throws -> Int32 {
        let fd = Darwin.open(url.path, flags, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return fd
    }

    /// The night task writes while the phone is locked, so the files stay readable after the first unlock.
    private func makeFolders(_ dir: URL? = nil) throws {
        let pages = dir ?? pages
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
