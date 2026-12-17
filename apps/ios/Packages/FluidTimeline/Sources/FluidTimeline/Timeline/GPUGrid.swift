#if canImport(UIKit)
import Metal
import QuartzCore
import UIKit

/// What the GPU base needs from the timeline.
@MainActor
protocol GPUGridDelegate: AnyObject {
    func gridItem(at index: Int) -> MediaItem
    /// Where a photo is now (nil: not in this library).
    func gridIndex(of id: String) -> Int?
    /// The item's small picture for its square, once, when the library has its final one.
    func gridSquare(at index: Int, handler: @escaping @MainActor (CGImage) -> Void) -> any MediaRequest
}

/// The grid's base: one Metal layer under the tiles. Every frame it draws each level the zoom shows (mid-pinch both,
/// with their opacities) from the squares in the phone's packs (`SquareStore`). A cell is never white or black: at
/// worst grey for the few frames its page takes to arrive. Photos draws its grid this way. A pinch's in-between
/// layout depends on the fingers, so no level can be drawn ahead as a bitmap, which is what flashed with the mosaics.
///
/// Pages of 1,024 squares are copied from disk into a GPU texture array of `slices` (least recently drawn goes),
/// without decoding; a square that arrives later is copied into its page. Nothing is drawn while the app is in the
/// background (iOS refuses GPU work there); the texture is released then and on a memory warning.
@MainActor
final class GPUGrid {
    let layer = CAMetalLayer()
    static let slices = 8
    nonisolated private static let perRow = 2048 / SquareStore.side
    private static let work = DispatchQueue(label: "FluidTimeline.Squares", qos: .userInitiated, attributes: .concurrent)
    private static let pageQueue = DispatchQueue(label: "FluidTimeline.Pages", qos: .userInitiated)

    var hiddenIndex: Int? { didSet { if hiddenIndex != oldValue { setNeedsRender() } } }

    private let store: SquareStore
    private weak var delegate: GPUGridDelegate?
    private let device = MTLCreateSystemDefaultDevice()
    private let queue: MTLCommandQueue?
    /// Pages and squares are copied on their own queue, into a texture the GPU does not track: a frame never waits for
    /// a copy (a page is 1,024 squares; waiting for one held the main thread up to 53 ms on the phone, 2026-12-17). A
    /// page or square counts as there only once its copy has completed; until then its cells are grey.
    private let uploadQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var pages: MTLTexture?
    /// Bumped when the texture goes: pages being copied into the old one must not count as loaded.
    private var textureEpoch = 0
    /// Bumped when the library or the store changes: squares asked for before must not land after.
    private var generation = 0
    /// The store's own generation: a wipe or a repack moves every slot, so all of them are asked for again.
    private var storeGeneration: Int

    private var resident: [Int32: Int] = [:]
    /// Squares written before each resident page was read (all in its texture), and those copied in since.
    private var residentFilled: [Int32: Int64] = [:]
    private var refreshed: [Int32: Set<Int32>] = [:]
    private var refreshing: Set<SquareStore.Slot> = []
    /// Slices of the texture: 8, or 5 after a memory warning until the app comes back to the foreground.
    private var sliceCount = slices
    private var slicePage: [Int32?] = Array(repeating: nil, count: slices)
    private var sliceUse = Array(repeating: 0, count: slices)
    private var loading: [Int32: [(slot: SquareStore.Slot, bytes: Data)]] = [:]
    /// The texture is untracked (`uploadQueue`), so a slice is reused only when no square copy into it is running and
    /// every frame that drew it has finished on the GPU (Gate 3: an overlap would put one photo's square in another's cell).
    private var copying: [Int: Int] = [:]
    private var finishedFrame = 0
    /// When each square was asked for: one never answered (offline, failed) gives its place back after a while.
    private var asked: [Int: CFTimeInterval] = [:]
    private var uploads: [(slot: SquareStore.Slot, bytes: Data)] = []
    private var frameNumber = 0

    /// Each item's square by index; nil once asked for and not there yet.
    private var known: [Int: SquareStore.Slot?] = [:]
    private var requests: [Int: any MediaRequest] = [:]

    private struct Frame {
        var placements: [ZoomEngine.Placement]
        var levels: [GridLevel]
        var pitches: [CGFloat]
        var viewport: CGRect
        var offset: CGFloat
        var scale: CGFloat
    }
    private var last: Frame?
    private struct Fade {
        var placement: ZoomEngine.Placement
        let offset: CGFloat
        let start: CFTimeInterval
        let duration: CFTimeInterval
        let above: Bool
    }
    private var fades: [Fade] = []
    /// At most one extra frame per display refresh (fades, squares arriving), never one the timeline already drew:
    /// several `nextDrawable` calls before a commit could block the main thread (Gate 3).
    private lazy var driver = DisplayLinkDriver { [weak self] _ in self?.tick() }
    private var needsRender = false
    private var cleared = false
    private var lastRendered: CFTimeInterval = 0
    /// Off screen (another tab, a closed album): nothing drawn and no GPU memory held until the timeline draws again.
    private var offScreen = false
    private var flushQueued = false

    /// Main-thread time of the GPU frames since the last call (the log's "GPU").
    static var cost = FrameCost()
    /// Of that, the waits: for a drawable from the system, and for the GPU to schedule the frame.
    static var drawableWait = FrameCost(), scheduleWait = FrameCost()

    /// Cells drawn without their square since the last call (the log's "leer").
    private(set) static var emptyCells = 0
    static func takeEmptyCells() -> Int { defer { emptyCells = 0 }; return emptyCells }

    private struct Instance {
        var rect: SIMD4<Float>
        var uv: SIMD2<Float>
        var opacity: Float
        var slice: UInt32
    }

    init(store: SquareStore, delegate: GPUGridDelegate) {
        self.store = store
        self.delegate = delegate
        storeGeneration = store.generation
        queue = device?.makeCommandQueue()
        uploadQueue = device?.makeCommandQueue()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = SquareStore.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        // the Metal frame lands in the same Core Animation commit as the tiles and labels: no double image
        layer.presentsWithTransaction = true
        layer.zPosition = -100
        // placed in the timeline's transactions, but its first frame comes from the shader's completion: no animation
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contentsScale": NSNull()]
        Self.all.add(self)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            // 5 slices still hold a year-level screen (~2,400 squares over up to 4 pages); 8 again on the next return
            MainActor.assumeIsolated { self?.sliceCount = 5; self?.releaseTexture() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseTexture() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Self.work.async { store.flush() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sliceCount = Self.slices; self?.setNeedsRender() }
        }
        device?.makeLibrary(source: Self.shader, options: nil) { [weak self] library, error in
            let box = SendableBox(library)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.build(box.value) } }
        }
    }

    // MARK: Drawing

    /// Draws these placements (the engine's, in order: the denser level first) and any level still fading out.
    func draw(_ placements: [ZoomEngine.Placement], levels: [GridLevel], pitches: [CGFloat], viewport: CGRect,
              offset: CGFloat, scale: CGFloat) {
        last = Frame(placements: placements, levels: levels, pitches: pitches, viewport: viewport, offset: offset, scale: scale)
        offScreen = false
        render()
    }

    /// A level leaving fades out over `duration`, below the others or above them, as its tiles' layer did.
    func fade(_ placement: ZoomEngine.Placement, offset: CGFloat, above: Bool, duration: TimeInterval) {
        guard placement.opacity > 0.01 else { return }
        fades.append(Fade(placement: placement, offset: offset, start: CACurrentMediaTime(), duration: duration, above: above))
    }

    /// The library changed (or another one came): indices mean other photos now.
    func libraryChanged() {
        generation += 1
        for request in requests.values { request.cancel() }
        requests.removeAll()
        asked.removeAll()
        givenUp.removeAll()
        waiting.removeAll()
        known.removeAll()
        fades.removeAll()
    }

    /// Sign-out: nothing of the account stays, on disk or in GPU memory.
    static func wipe(_ store: SquareStore) {
        store.wipe()
        for grid in all.allObjects {
            grid.libraryChanged()
            grid.uploads.removeAll()
            grid.releaseTexture()
        }
    }
    private static let all = NSHashTable<GPUGrid>.weakObjects()

    /// The store's index is written a couple of seconds after squares stop arriving, and when the app leaves.
    private func flushSoon() {
        guard !flushQueued else { return }
        flushQueued = true
        let store = store
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.flushQueued = false }
            Self.work.async { store.flush() }
        }
    }

    private func setNeedsRender() {
        needsRender = true
        if !driver.isRunning { driver.start() }
    }

    private func tick() {
        guard needsRender || !fades.isEmpty else { return driver.stop() }
        if CACurrentMediaTime() - lastRendered > 0.004 { render() }   // else the timeline drew this refresh already
    }

    private func render() {
        needsRender = false   // an early return below must not leave the display link spinning
        guard !offScreen else { return driver.stop() }
        guard let f = last, let device, let queue, let pipeline, let sampler, f.viewport.width > 0, f.viewport.height > 0,
              UIApplication.shared.applicationState != .background else { return }
        if layer.frame != f.viewport || layer.contentsScale != f.scale {
            layer.frame = f.viewport
            layer.contentsScale = f.scale
            layer.drawableSize = CGSize(width: f.viewport.width * f.scale, height: f.viewport.height * f.scale)
        }
        let layout = store.generation
        if layout != storeGeneration {
            storeGeneration = layout
            libraryChanged()
            uploads.removeAll()
            releaseTexture()
        }
        if pages == nil { pages = makeTexture(device) }
        guard let pages else { return }
        let started = CACurrentMediaTime()
        defer { Self.cost.add(CACurrentMediaTime() - started) }
        frameNumber += 1
        lastRendered = CACurrentMediaTime()

        let copies = takeArrivals()
        upload(copies, into: pages, device: device)   // before any load below can hand a slice to another page
        let now = CACurrentMediaTime()
        fades.removeAll { now - $0.start >= $0.duration }
        var instances: [Instance] = []
        instances.reserveCapacity(3_000)
        var wanted = Set<Int>()
        // pages to bring in: the screen's first (they may push out pages not drawn lately), the margin's into free slices
        var screenPages: [Int32] = [], marginPages: [Int32] = []
        var empty = 0
        let margin = f.viewport.height * 0.25
        dropUnanswered()
        lookupDeadline = now + Self.lookupTime
        lookedUp = 0
        moreToLookUp = false
        waitingForPlace = false
        func add(_ placement: ZoomEngine.Placement, opacity: CGFloat) {
            // the years and months only: at 5, 3 and 1 columns the tiles show the squares themselves, and a GPU frame
            // beside theirs made each frame wait for a drawable on a warm phone (17 ms, the log 2026-12-17 13:22)
            guard opacity > 0.001, f.levels.indices.contains(placement.level), f.levels[placement.level].isOverview else { return }
            let level = f.levels[placement.level]
            let cells = GridCells.visible(placement, pitch: f.pitches[placement.level], spacing: level.spacing, scale: f.scale,
                                          viewport: f.viewport, margin: margin)
            for pass in 0..<2 {
            for cell in cells where cell.index != hiddenIndex && cell.frame.intersects(f.viewport) == (pass == 0) {
                wanted.insert(cell.index)
                var slice = UInt32(0xFFFF), uv = SIMD2<Float>(0, 0)
                let onScreen = pass == 0
                if let slot = lookup(cell.index) {
                    if let s = resident[slot.page] {
                        if onScreen { sliceUse[s] = frameNumber }   // margin pages never hold a slice the screen needs
                        if inTexture(slot) {
                            slice = UInt32(s)
                            let i = Int(slot.index)
                            uv = SIMD2(Float(i % Self.perRow * SquareStore.side), Float(i / Self.perRow * SquareStore.side)) / 2048
                        }
                    } else if onScreen {
                        if !screenPages.contains(slot.page) { screenPages.append(slot.page) }
                    } else if !marginPages.contains(slot.page) {
                        marginPages.append(slot.page)
                    }
                }
                guard onScreen else { continue }
                if slice == 0xFFFF { empty += 1 }
                instances.append(Instance(rect: SIMD4(Float(cell.frame.minX), Float(cell.frame.minY),
                                                      Float(cell.frame.width), Float(cell.frame.height)),
                                          uv: uv, opacity: Float(opacity), slice: slice))
            }
            }
        }
        func shifted(_ fade: Fade) -> ZoomEngine.Placement {
            var p = fade.placement
            p.origin.y -= f.offset - fade.offset
            return p
        }
        for fade in fades where !fade.above {
            add(shifted(fade), opacity: fade.placement.opacity * (1 - (now - fade.start) / fade.duration))
        }
        for placement in f.placements { add(placement, opacity: placement.opacity) }
        for fade in fades where fade.above {
            add(shifted(fade), opacity: fade.placement.opacity * (1 - (now - fade.start) / fade.duration))
        }
        Self.emptyCells += empty
        // requests of cells gone from the screen give their places back before the next frame is decided: after a
        // fling, waiting cells take them at once (Gate 3: they waited 5 s)
        var freed = false
        for index in requests.keys where !wanted.contains(index) {
            requests.removeValue(forKey: index)?.cancel()
            asked[index] = nil
            known[index] = nil      // asked again when it comes back
            freed = true
        }
        let gone = givenUp.subtracting(wanted)
        for index in gone { known[index] = nil }   // looked up again when it comes back: filled since, maybe
        givenUp.subtract(gone)
        waiting.formIntersection(wanted)
        // the next frame looks up more (cells waiting for a place don't count, unless a place was just freed)
        if moreToLookUp || (freed && waitingForPlace) { needsRender = true }
        if waitingForPlace { retrySoon() }
        for page in screenPages { load(page, evicting: true) }
        for page in marginPages { load(page, evicting: false) }
        if fades.isEmpty, !needsRender { driver.stop() } else if !driver.isRunning { driver.start() }

        // nothing of the years or months on screen: one empty frame clears the layer, then no frames at all
        if instances.isEmpty, cleared { return }
        let waitFrom = CACurrentMediaTime()
        guard let commands = queue.makeCommandBuffer(), let drawable = layer.nextDrawable() else { return }
        Self.drawableWait.add(CACurrentMediaTime() - waitFrom)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if !instances.isEmpty,
           let buffer = device.makeBuffer(bytes: instances, length: MemoryLayout<Instance>.stride * instances.count) {
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            var size = SIMD2<Float>(Float(f.viewport.width), Float(f.viewport.height))
            encoder.setVertexBytes(&size, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
            encoder.setFragmentTexture(pages, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
        }
        encoder.endEncoding()
        let drawn = frameNumber
        commands.addCompletedHandler { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.frameFinished(drawn) } }
        }
        commands.commit()
        let committed = CACurrentMediaTime()
        commands.waitUntilScheduled()
        Self.scheduleWait.add(CACurrentMediaTime() - committed)
        drawable.present()
        cleared = instances.isEmpty   // only once that frame is really on its way (a drawable may not come)
    }

    // MARK: Squares

    /// Squares asked of the library at once: thousands of replies in a few seconds held the main thread on the phone
    /// (151 ms/s of stutter on a first visit to the year level, 2026-12-17). Cells beyond it are not looked up (nor
    /// their photos read) until a place is free; then afresh, as the photo at an index may have changed meanwhile.
    private static let inFlight = 48
    /// Looking up a frame: a first visit to the year level looks ~2,400 photos up, PhotoKit work for each (110 ms in one
    /// frame on the phone, 2026-12-17 19:09); the rest in the next frames, the screen's first.
    private static let lookupTime: CFTimeInterval = 0.003
    private var lookupDeadline: CFTimeInterval = 0
    private var lookedUp = 0
    private var moreToLookUp = false, waitingForPlace = false
    /// Not in the packs when looked up, and no place free: not looked up again (nor their photos read) until one is.
    /// Indices only: the photo is read afresh then, as the library may have changed meanwhile (Gate 3).
    private var waiting: Set<Int> = []
    /// Asked, but nothing came (declined, unanswered for 5 s, not written): grey until they leave the screen.
    private var givenUp: Set<Int> = []
    private var retryQueued = false

    private func lookup(_ index: Int) -> SquareStore.Slot? {
        if let entry = known[index] { return entry }
        if waiting.contains(index), requests.count >= Self.inFlight { waitingForPlace = true; return nil }
        guard let delegate else { return nil }
        // a few always: a slow frame (a hot phone, two levels mid-zoom) still gets on rather than redrawing for nothing
        guard lookedUp < 8 || CACurrentMediaTime() < lookupDeadline else { moreToLookUp = true; return nil }
        lookedUp += 1
        let item = delegate.gridItem(at: index)
        guard !item.id.isEmpty else { return nil }
        let id = item.id, version = item.pictureVersion ?? ""
        // the packs first: a square on the phone never waits behind slow requests (Gate 3)
        if let slot = store.slot(id: id, version: version) {
            known[index] = slot
            waiting.remove(index)
            return slot
        }
        guard requests.count < Self.inFlight else {
            waiting.insert(index)
            waitingForPlace = true
            return nil
        }
        waiting.remove(index)
        ask(index, id, version)
        return nil
    }

    private func ask(_ index: Int, _ id: String, _ version: String) {
        guard let delegate else { return }
        known[index] = .some(nil)
        let generation = generation, wipes = store.generation
        let request = delegate.gridSquare(at: index) { [weak self] image in
            self?.arrived(image, index: index, id: id, version: version, generation: generation, wipes: wipes)
        }
        guard request.isPending else { givenUp.insert(index); return }   // declined: nothing will come, no place held
        asked[index] = CACurrentMediaTime()
        requests[index] = request
    }

    /// One frame 5 s on, while places are full: no frames at rest otherwise (the requests' own replies redraw).
    private func retrySoon() {
        guard !retryQueued else { return }
        retryQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.1) { [weak self] in
            MainActor.assumeIsolated {
                self?.retryQueued = false
                self?.setNeedsRender()
            }
        }
    }

    /// A picture for a square: made and written off the main thread, then copied to the GPU with the next frame.
    private func arrived(_ image: CGImage, index: Int, id: String, version: String, generation: Int, wipes: Int) {
        guard generation == self.generation else { return }
        requests[index] = nil
        asked[index] = nil
        let store = store, box = SendableBox(image)
        Self.work.async {
            let slot = try? store.put(box.value, id: id, version: version, generation: wipes)
            let bytes = slot.flatMap { store.square($0)?.dataProvider?.data as Data? }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, generation == self.generation else { return }
                    if let slot, let bytes {
                        known[index] = slot
                        uploads.append((slot, bytes))
                        flushSoon()
                    } else {
                        givenUp.insert(index)
                    }
                    setNeedsRender()   // its place is free for a waiting cell, too
                }
            }
        }
    }

    /// A square written after its page was read from disk is not in the texture yet: copied in first (grey till then).
    private func inTexture(_ slot: SquareStore.Slot) -> Bool {
        let global = Int64(slot.page) * Int64(SquareStore.perPage) + Int64(slot.index)
        if global < residentFilled[slot.page] ?? 0 || refreshed[slot.page]?.contains(slot.index) == true { return true }
        guard refreshing.insert(slot).inserted else { return false }
        let store = store, epoch = textureEpoch
        Self.work.async {
            let bytes = store.square(slot)?.dataProvider?.data as Data?
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    refreshing.remove(slot)
                    guard let bytes, epoch == textureEpoch else { return }
                    uploads.append((slot, bytes))
                    setNeedsRender()
                }
            }
        }
        return false
    }

    /// The squares to copy into resident pages now (in the texture once their copy completes).
    private func takeArrivals() -> [(slice: Int, slot: SquareStore.Slot, bytes: Data)] {
        var ready: [(slice: Int, slot: SquareStore.Slot, bytes: Data)] = []
        for upload in uploads {
            if let slice = resident[upload.slot.page] {
                ready.append((slice, upload.slot, upload.bytes))
                refreshing.insert(upload.slot)   // not asked for again while its copy runs
            } else if loading[upload.slot.page] != nil {
                loading[upload.slot.page]?.append(upload)
            }
            // else: its page is not in GPU memory; it is read whole from disk when needed, this square included
        }
        uploads.removeAll()
        return ready
    }

    private func upload(_ ready: [(slice: Int, slot: SquareStore.Slot, bytes: Data)], into texture: MTLTexture, device: MTLDevice) {
        guard !ready.isEmpty else { return }
        guard let staging = device.makeBuffer(length: ready.count * SquareStore.squareBytes, options: .storageModeShared),
              let commands = uploadQueue?.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            for item in ready { refreshing.remove(item.slot) }   // asked for again
            return
        }
        for (n, item) in ready.enumerated() {
            item.bytes.withUnsafeBytes { staging.contents().advanced(by: n * SquareStore.squareBytes).copyMemory(from: $0.baseAddress!, byteCount: SquareStore.squareBytes) }
            Self.copySquare(from: staging, offset: n * SquareStore.squareBytes, cell: Int(item.slot.index), slice: item.slice, to: texture, blit: blit)
        }
        blit.endEncoding()
        let epoch = textureEpoch, done = ready.map { (slice: $0.slice, slot: $0.slot) }
        for item in done { copying[item.slice, default: 0] += 1 }
        commands.addCompletedHandler { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    if epoch == textureEpoch { for item in done { copying[item.slice, default: 1] -= 1 } }
                    for item in done {
                        refreshing.remove(item.slot)
                        // the same page still in the same slice: the square is there to draw
                        if epoch == textureEpoch, resident[item.slot.page] == item.slice {
                            refreshed[item.slot.page, default: []].insert(item.slot.index)
                        }
                    }
                    setNeedsRender()
                }
            }
        }
        commands.commit()
    }

    nonisolated private static func copySquare(from buffer: MTLBuffer, offset: Int, cell: Int, slice: Int, to texture: MTLTexture,
                                   blit: MTLBlitCommandEncoder) {
        let side = SquareStore.side
        blit.copy(from: buffer, sourceOffset: offset, sourceBytesPerRow: side * 4, sourceBytesPerImage: SquareStore.squareBytes,
                  sourceSize: MTLSize(width: side, height: side, depth: 1), to: texture, destinationSlice: slice,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: cell % perRow * side, y: cell / perRow * side, z: 0))
    }

    // MARK: Pages

    /// Brings a page into GPU memory, in a free slice or (`evicting`) the one drawn longest ago, never one drawn in the
    /// last three frames: a screen wanting more pages than there are slices shows grey, it never reloads in a loop.
    private func load(_ page: Int32, evicting: Bool) {
        guard loading[page] == nil, resident[page] == nil, let device, let queue = uploadQueue, let texture = pages else { return }
        let free = slicePage.firstIndex { $0 == nil }
        let oldest = !evicting ? nil : slicePage.indices
            .filter { s in sliceUse[s] < finishedFrame && copying[s, default: 0] == 0 && slicePage[s].map { resident[$0] == s } == true }
            .min { sliceUse[$0] < sliceUse[$1] }
        guard let slice = free ?? oldest else { return }
        if let old = slicePage[slice] { resident[old] = nil; residentFilled[old] = nil; refreshed[old] = nil }
        slicePage[slice] = page
        loading[page] = []
        let epoch = textureEpoch, store = store, filled = store.filled
        let box = SendableBox((device, queue, texture))
        Self.pageQueue.async {
            let (device, queue, texture) = box.value
            guard let buffer = device.makeBuffer(length: SquareStore.pageBytes, options: .storageModeShared),
                  let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
                // the slice must not stay reserved for a page that never comes
                DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.failed(page, slice: slice, epoch: epoch) } }
                return
            }
            store.readPage(page, into: buffer.contents())
            for cell in 0..<SquareStore.perPage {
                Self.copySquare(from: buffer, offset: cell * SquareStore.squareBytes, cell: cell, slice: slice, to: texture, blit: blit)
            }
            blit.endEncoding()
            commands.addCompletedHandler { _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.landed(page, slice: slice, epoch: epoch, filled: filled) }
                }
            }
            commands.commit()
        }
    }

    private func landed(_ page: Int32, slice: Int, epoch: Int, filled: Int64) {
        guard epoch == textureEpoch, slicePage[slice] == page else { return }
        resident[page] = slice
        residentFilled[page] = filled
        refreshed[page] = []
        uploads.append(contentsOf: loading.removeValue(forKey: page) ?? [])
        setNeedsRender()
    }

    private func failed(_ page: Int32, slice: Int, epoch: Int) {
        guard epoch == textureEpoch, slicePage[slice] == page else { return }
        slicePage[slice] = nil
        loading[page] = nil
    }

    /// Off screen (another tab, a closed album): its GPU memory goes; it comes back with the next frame.
    func leftScreen() {
        offScreen = true
        releaseTexture()
    }

    /// A photo's picture changed (an edit elsewhere, a first ThumbHash): its square is looked up again with its new
    /// version. Only those photos' cells, gathered twice a second, so a sync's stream of hashes never cancels the rest.
    static func pictureChanged(_ id: String) {
        changedPictures.insert(id)
        guard changedPictures.count == 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated {
                let ids = changedPictures
                changedPictures.removeAll()
                for grid in all.allObjects {
                    for id in ids {
                        guard let index = grid.delegate?.gridIndex(of: id) else { continue }
                        grid.known[index] = nil
                        grid.requests.removeValue(forKey: index)?.cancel()
                        grid.asked[index] = nil
                        grid.givenUp.remove(index)
                        grid.waiting.remove(index)
                    }
                    grid.setNeedsRender()
                }
            }
        }
    }
    private static var changedPictures: Set<String> = []

    private func frameFinished(_ frame: Int) { finishedFrame = max(finishedFrame, frame) }

    /// Requests unanswered for 5 s (offline, a failed download) give their place back. Their cells stay grey until
    /// the library changes or they leave the screen and come back: never asked again in a loop.
    private func dropUnanswered() {
        let now = CACurrentMediaTime()
        for (index, at) in asked where now - at > 5 {
            requests.removeValue(forKey: index)?.cancel()
            asked[index] = nil
            givenUp.insert(index)
        }
    }

    private func releaseTexture() {
        textureEpoch += 1
        pages = nil
        resident.removeAll()
        residentFilled.removeAll()
        refreshed.removeAll()
        loading.removeAll()
        copying.removeAll()
        slicePage = Array(repeating: nil, count: sliceCount)
        sliceUse = Array(repeating: 0, count: sliceCount)
    }

    private func makeTexture(_ device: MTLDevice) -> MTLTexture? {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .bgra8Unorm
        d.width = 2048
        d.height = 2048
        d.arrayLength = sliceCount
        d.usage = .shaderRead
        d.storageMode = .private
        d.hazardTrackingMode = .untracked   // copies and frames never touch the same cells at once (see `uploadQueue`)
        return device.makeTexture(descriptor: d)
    }

    // MARK: Shader

    private func build(_ library: MTLLibrary?) {
        guard let device, let library else { return }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "gridVertex")
        d.fragmentFunction = library.makeFunction(name: "gridFragment")
        let color = d.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try? device.makeRenderPipelineState(descriptor: d)
        let s = MTLSamplerDescriptor()
        s.minFilter = .linear
        s.magFilter = .linear
        s.sAddressMode = .clampToEdge
        s.tAddressMode = .clampToEdge
        sampler = device.makeSamplerState(descriptor: s)
        render()
    }

    // Compiled at run time (once, cached by the system): no Metal toolchain needed to build the app.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Instance { float4 rect; float2 uv; float opacity; uint slice; };
    struct Out { float4 position [[position]]; float2 uv; float opacity; uint slice [[flat]]; };

    vertex Out gridVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                          const device Instance *instances [[buffer(0)]], constant float2 &viewport [[buffer(1)]]) {
        Instance i = instances[iid];
        float2 corner = float2(float(vid & 1), float(vid >> 1));
        float2 p = i.rect.xy + corner * i.rect.zw;
        Out o;
        o.position = float4(p.x / viewport.x * 2 - 1, 1 - p.y / viewport.y * 2, 0, 1);
        // half a texel in from each edge: a square never picks up its neighbour's border
        o.uv = i.uv + (0.5 + corner * \(SquareStore.side - 1).0) / 2048.0;
        o.opacity = i.opacity;
        o.slice = i.slice;
        return o;
    }

    fragment float4 gridFragment(Out in [[stage_in]], texture2d_array<float> pages [[texture(0)]], sampler s [[sampler(0)]]) {
        if (in.slice == 0xFFFF) { return float4(0.09, 0.09, 0.09, 0.18) * in.opacity; }   // a tile's grey, premultiplied
        return pages.sample(s, in.uv, in.slice) * in.opacity;
    }
    """
}
#endif
