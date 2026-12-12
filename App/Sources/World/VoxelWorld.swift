import Foundation
#if canImport(simd)
import simd
#endif

/// Runtime-sized destructible voxel grid (v3.0: one resident grid, dual scene).
///  * Layout = Metal texture order: index = (z * Y + y) * X + x (single replace/blit for a full upload).
///  * Voxel byte: low 6 bits material (MR_MAT_MASK), high 2 bits crack / damage level.
///  * Occupancy pyramid: 4^3 coarse bricks + 16^3 macro regions (ground layer excluded).
///  * GL-5: dirty bricks are a FIFO (+ dedupe flags, + priority lane for hit bricks); coarse/macro
///    cells are recomputed ONLY for bricks that are actually handed to the GPU this frame.
///  * All public geometric queries (raycast, groundHeight, boxOverlapsSolid, digSphere) take METRES.
final class VoxelWorld {
    let spec: VoxelGridSpec
    let sizeX: Int
    let sizeY: Int
    let sizeZ: Int
    let s: Float          // voxel size (m)
    let invS: Float
    let brick = Int(MR_BRICK)
    let macroSize = Int(MR_MACRO)
    let cx: Int, cy: Int, cz: Int
    let mx: Int, my: Int, mz: Int
    let groundY: Int
    let groundTopM: Float
    let waterY: Float
    let art: ArtCatalog

    /// Raw voxel storage (owned, never reallocated).
    let voxels: UnsafeMutablePointer<UInt8>
    let voxelCount: Int
    private(set) var coarse: [UInt8]
    private(set) var macro: [UInt8]

    // Sparse 8^3 damage pages (accumulated hp loss per voxel).
    private var damagePages: [Int: Int] = [:]      // page key -> slot
    private var damageSlots: [[Float]] = []
    private var freeDamageSlots: [Int] = []

    /// City only: water columns + r8Unorm shore-distance mask.
    var waterColumns: [UInt8]
    private(set) var waterMask: [UInt8]
    private(set) var waterMaskDirty = true

    // GL-5 FIFO dirty queue
    private var dirtyFlags: [UInt8]
    private var dirtyQueue: [Int32] = []
    private var dirtyHead = 0
    private var priorityQueue: [Int32] = []
    private(set) var coarseDirty = true
    /// Brick-space AABB of coarse cells changed since the last coarse upload (inclusive).
    private(set) var coarseDirtyMin = SIMD3<Int>(Int.max, Int.max, Int.max)
    private(set) var coarseDirtyMax = SIMD3<Int>(-1, -1, -1)
    private(set) var macroDirtyMin = SIMD3<Int>(Int.max, Int.max, Int.max)
    private(set) var macroDirtyMax = SIMD3<Int>(-1, -1, -1)
    private(set) var fullUploadPending = true

    /// Solid voxels removed since the city structural solver last looked (seeds for flood fill).
    var removedSinceLastCheck: [Int] = []
    /// Indices of voxels added above the ground layer since the last structural check
    /// (baked rubble, telegraph cancel restores). P0-4.
    var addedSinceCheck: [Int] = []
    /// Every solid->air change since the member-graph solver last consumed them (integrity updates).
    var structuralRemovals: [Int32] = []
    var trackStructuralRemovals = true   // P0-1: default ON so MemberGraph sees every blast
    /// Special (chain-reaction) voxels destroyed by damage: (cell, material) for ChainReactionSystem.
    var destroyedSpecial: [(SIMD3<Int>, UInt8)] = []

    var destroyedCount: Int = 0
    var totalSolidAtStart: Int = 0

    /// Building footprints (x0, z0, x1, z1) in CELLS for the radar (generator-recorded).
    var footprints: [SIMD4<Int32>] = []

    /// Replay / undo journal (all runtime writes go through `write`).
    var journal: VoxelJournal?

    /// Cells that must not be overwritten by rubble baking (player / vehicles), metres AABBs.
    var keepClear: [(SIMD3<Float>, SIMD3<Float>)] = []

    init(spec: VoxelGridSpec, art: ArtCatalog) {
        self.spec = spec
        self.art = art
        sizeX = spec.sizeX; sizeY = spec.sizeY; sizeZ = spec.sizeZ
        s = spec.voxelSize
        invS = 1 / spec.voxelSize
        cx = (sizeX + brick - 1) / brick
        cy = (sizeY + brick - 1) / brick
        cz = (sizeZ + brick - 1) / brick
        mx = (sizeX + macroSize - 1) / macroSize
        my = (sizeY + macroSize - 1) / macroSize
        mz = (sizeZ + macroSize - 1) / macroSize
        groundY = spec.groundY
        groundTopM = spec.groundTopM
        waterY = spec.waterY
        voxelCount = spec.voxelCount
        voxels = UnsafeMutablePointer<UInt8>.allocate(capacity: voxelCount)
        voxels.initialize(repeating: 0, count: voxelCount)
        coarse = [UInt8](repeating: 0, count: cx * cy * cz)
        macro = [UInt8](repeating: 0, count: mx * my * mz)
        dirtyFlags = [UInt8](repeating: 0, count: cx * cy * cz)
        let cols = spec.kind == .city ? sizeX * sizeZ : 1
        waterColumns = [UInt8](repeating: 0, count: cols)
        waterMask = [UInt8](repeating: 0, count: cols)
    }

    /// Legacy convenience (1 m city).
    convenience init(art: ArtCatalog) {
        self.init(spec: .city, art: art)
    }

    deinit {
        voxels.deallocate()
    }

    // MARK: - Indexing

    @inline(__always) func index(_ x: Int, _ y: Int, _ z: Int) -> Int { (z * sizeY + y) * sizeX + x }

    @inline(__always) func coords(of i: Int) -> SIMD3<Int> {
        let x = i % sizeX
        let t = i / sizeX
        return SIMD3<Int>(x, t % sizeY, t / sizeY)
    }

    @inline(__always) func brickKey(_ x: Int, _ y: Int, _ z: Int) -> Int {
        ((z / brick) * cy + (y / brick)) * cx + (x / brick)
    }

    @inline(__always) func brickCoords(_ key: Int) -> SIMD3<Int> {
        SIMD3<Int>(key % cx, (key / cx) % cy, key / (cx * cy))
    }

    @inline(__always) func inBounds(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        x >= 0 && y >= 0 && z >= 0 && x < sizeX && y < sizeY && z < sizeZ
    }

    /// Material (crack bits masked off).
    @inline(__always) func get(_ x: Int, _ y: Int, _ z: Int) -> UInt8 {
        guard inBounds(x, y, z) else { return 0 }
        return voxels[index(x, y, z)] & UInt8(MR_MAT_MASK)
    }

    @inline(__always) func raw(_ x: Int, _ y: Int, _ z: Int) -> UInt8 {
        guard inBounds(x, y, z) else { return 0 }
        return voxels[index(x, y, z)]
    }

    @inline(__always) func isSolid(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        guard inBounds(x, y, z) else { return false }
        return voxels[index(x, y, z)] != 0
    }

    @inline(__always) func cell(at p: SIMD3<Float>) -> SIMD3<Int> {
        SIMD3<Int>(Int(floor(p.x * invS)), Int(floor(p.y * invS)), Int(floor(p.z * invS)))
    }

    @inline(__always) func center(of c: SIMD3<Int>) -> SIMD3<Float> {
        (SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z)) + 0.5) * s
    }

    func isSolid(at p: SIMD3<Float>) -> Bool {
        let c = cell(at: p)
        if !inBounds(c.x, c.y, c.z) { return spec.kind == .demolition && p.y < groundTopM }
        return voxels[index(c.x, c.y, c.z)] != 0
    }

    func isWaterColumn(_ x: Int, _ z: Int) -> Bool {
        guard spec.hasWater else { return false }
        if x < 0 || z < 0 || x >= sizeX || z >= sizeZ { return true }   // outer bay
        return waterColumns[z * sizeX + x] != 0
    }

    /// Water surface present at p (metres): water column AND the surface voxel is open.
    func isWaterAt(_ p: SIMD3<Float>) -> Bool {
        guard spec.hasWater else { return false }
        let x = Int(floor(p.x * invS)), z = Int(floor(p.z * invS))
        if !isWaterColumn(x, z) { return false }
        return get(x, groundY, z) == 0
    }

    // MARK: - Editing

    /// The single runtime write path (journal + dirty FIFO + bookkeeping). Writes the RAW byte.
    @inline(__always)
    private func write(_ i: Int, _ x: Int, _ y: Int, _ z: Int, _ value: UInt8, priority: Bool = false) {
        let old = voxels[i]
        if old == value { return }
        journal?.record(index: i, old: old, new: value)
        if old != 0 && value == 0 {
            destroyedCount += 1
            removedSinceLastCheck.append(i)
            if trackStructuralRemovals { structuralRemovals.append(Int32(i)) }
        }
        if old == 0 && value != 0 && y > groundY {
            addedSinceCheck.append(i)   // P0-4: bakes/restores must be re-checked for support
        }
        voxels[i] = value
        markBrick(brickKey(x, y, z), priority: priority)
    }

    func setVoxel(_ x: Int, _ y: Int, _ z: Int, _ mat: UInt8, markDirty: Bool = true) {
        guard inBounds(x, y, z) else { return }
        let i = index(x, y, z)
        clearDamage(i)
        if markDirty {
            write(i, x, y, z, mat & UInt8(MR_MAT_MASK))
        } else {
            voxels[i] = mat & UInt8(MR_MAT_MASK)
        }
    }

    /// Raw write by linear index (replay undo/redo, snapshot tools).
    func setRaw(index i: Int, _ value: UInt8) {
        let c = coords(of: i)
        write(i, c.x, c.y, c.z, value)
    }

    /// Set the 2-bit crack level of a solid voxel (keeps the material).
    func setCrack(_ x: Int, _ y: Int, _ z: Int, level: Int) {
        guard inBounds(x, y, z) else { return }
        let i = index(x, y, z)
        let v = voxels[i]
        if v == 0 { return }
        let lvl = UInt8(max(0, min(3, level)))
        let cur = v >> UInt8(MR_CRACK_SHIFT)
        if lvl <= cur { return }
        write(i, x, y, z, (v & UInt8(MR_MAT_MASK)) | (lvl << UInt8(MR_CRACK_SHIFT)))
    }

    /// Generation-time fill (no journal / damage bookkeeping). Inclusive CELL bounds, clipped.
    func fillBox(minX: Int, minY: Int, minZ: Int, maxX: Int, maxY: Int, maxZ: Int, mat: UInt8) {
        let x0 = max(0, minX), x1 = min(sizeX - 1, maxX)
        let y0 = max(0, minY), y1 = min(sizeY - 1, maxY)
        let z0 = max(0, minZ), z1 = min(sizeZ - 1, maxZ)
        if x0 > x1 || y0 > y1 || z0 > z1 { return }
        let w = x1 - x0 + 1
        for z in z0...z1 {
            for y in y0...y1 {
                (voxels + index(x0, y, z)).update(repeating: mat, count: w)
            }
        }
        markRegionDirty(x0: x0, y0: y0, z0: z0, x1: x1, y1: y1, z1: z1)
    }

    /// Generation-time put (no dirty marking; generators rebuild everything at the end).
    @inline(__always) func put(_ x: Int, _ y: Int, _ z: Int, _ mat: UInt8) {
        guard inBounds(x, y, z) else { return }
        voxels[index(x, y, z)] = mat
    }

    func markRegionDirty(x0: Int, y0: Int, z0: Int, x1: Int, y1: Int, z1: Int) {
        if fullUploadPending { return }
        for bz in (z0 / brick)...(z1 / brick) {
            for by in (y0 / brick)...(y1 / brick) {
                for bx in (x0 / brick)...(x1 / brick) {
                    markBrick((bz * cy + by) * cx + bx, priority: false)
                }
            }
        }
    }

    @inline(__always) private func markBrick(_ key: Int, priority: Bool) {
        if fullUploadPending { return }
        if dirtyFlags[key] != 0 { return }
        dirtyFlags[key] = 1
        if priority { priorityQueue.append(Int32(key)) } else { dirtyQueue.append(Int32(key)) }
    }

    /// Mark the bricks around a hit point as high priority (they upload first next frame).
    func prioritize(around p: SIMD3<Float>, radius: Float) {
        let c0 = cell(at: p - SIMD3<Float>(repeating: radius))
        let c1 = cell(at: p + SIMD3<Float>(repeating: radius))
        let lo = SIMD3<Int>(max(0, c0.x), max(0, c0.y), max(0, c0.z)) / brick
        let hi = SIMD3<Int>(min(sizeX - 1, c1.x), min(sizeY - 1, c1.y), min(sizeZ - 1, c1.z)) / brick
        if hi.x < lo.x || hi.y < lo.y || hi.z < lo.z { return }
        for bz in lo.z...hi.z { for by in lo.y...hi.y { for bx in lo.x...hi.x {
            let key = (bz * cy + by) * cx + bx
            if dirtyFlags[key] == 1 { dirtyFlags[key] = 2; priorityQueue.append(Int32(key)) }
        } } }
    }

    /// CPU occupancy query for a brick containing cell (x,y,z): uses the coarse cache when it is
    /// current, otherwise scans the brick (bricks waiting for upload / before the first upload).
    func brickOccupied(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        guard inBounds(x, y, z) else { return false }
        let key = brickKey(x, y, z)
        if !fullUploadPending && dirtyFlags[key] == 0 { return coarse[key] != 0 }
        return computeBrick(key) != 0
    }

    var pendingDirtyCount: Int { (dirtyQueue.count - dirtyHead) + priorityQueue.count }

    // MARK: - Occupancy pyramid

    private func computeBrick(_ key: Int) -> UInt8 {
        let b = brickCoords(key)
        let x0 = b.x * brick, y0 = b.y * brick, z0 = b.z * brick
        let yStart = max(y0, groundY + 1)
        let yEnd = min(y0 + brick, sizeY)
        let xEnd = min(x0 + brick, sizeX), zEnd = min(z0 + brick, sizeZ)
        if yStart >= yEnd { return 0 }
        for z in z0..<zEnd {
            for y in yStart..<yEnd {
                let base = index(0, y, z)
                for x in x0..<xEnd where voxels[base + x] != 0 { return 1 }
            }
        }
        return 0
    }

    private func computeMacro(_ m: SIMD3<Int>) -> UInt8 {
        let r = macroSize / brick
        for bz in (m.z * r)..<min((m.z + 1) * r, cz) {
            for by in (m.y * r)..<min((m.y + 1) * r, cy) {
                let base = (bz * cy + by) * cx
                for bx in (m.x * r)..<min((m.x + 1) * r, cx) where coarse[base + bx] != 0 { return 1 }
            }
        }
        return 0
    }

    func rebuildCoarseFull() {
        coarse.withUnsafeMutableBufferPointer { c in
            for key in 0..<(cx * cy * cz) { c[key] = computeBrick(key) }
        }
        for z in 0..<mz { for y in 0..<my { for x in 0..<mx {
            macro[(z * my + y) * mx + x] = computeMacro(SIMD3(x, y, z))
        } } }
        dirtyQueue.removeAll(keepingCapacity: true)
        priorityQueue.removeAll(keepingCapacity: true)
        dirtyHead = 0
        for i in dirtyFlags.indices { dirtyFlags[i] = 0 }
        coarseDirty = true
        coarseDirtyMin = .zero
        coarseDirtyMax = SIMD3(cx - 1, cy - 1, cz - 1)
        macroDirtyMin = .zero
        macroDirtyMax = SIMD3(mx - 1, my - 1, mz - 1)
        fullUploadPending = true
    }

    /// GL-5: pops up to `limit` bricks (priority lane first, then FIFO). Coarse / macro cells are
    /// recomputed only for the returned keys, so the GPU never sees occupancy for bricks whose
    /// voxels it has not received yet. The caller MUST upload every returned brick.
    func takeDirtyBricks(limit: Int = 4096) -> [Int] {
        var keys: [Int] = []
        keys.reserveCapacity(min(limit, pendingDirtyCount))
        var pi = 0
        while pi < priorityQueue.count && keys.count < limit {
            let k = Int(priorityQueue[pi]); pi += 1
            if dirtyFlags[k] != 0 { dirtyFlags[k] = 0; keys.append(k) }
        }
        priorityQueue.removeFirst(pi)
        while dirtyHead < dirtyQueue.count && keys.count < limit {
            let k = Int(dirtyQueue[dirtyHead]); dirtyHead += 1
            if dirtyFlags[k] != 0 { dirtyFlags[k] = 0; keys.append(k) }
        }
        if dirtyHead >= dirtyQueue.count {
            dirtyQueue.removeAll(keepingCapacity: true); dirtyHead = 0
        } else if dirtyHead > 65536 {
            dirtyQueue.removeFirst(dirtyHead); dirtyHead = 0
        }
        let ratio = macroSize / brick
        var macroTouched = Set<Int>()
        for key in keys {
            let v = computeBrick(key)
            if coarse[key] != v {
                coarse[key] = v
                coarseDirty = true
                let b = brickCoords(key)
                coarseDirtyMin = pointwiseMin(coarseDirtyMin, b)
                coarseDirtyMax = pointwiseMax(coarseDirtyMax, b)
                let m = b / ratio
                macroTouched.insert((m.z * my + m.y) * mx + m.x)
            }
        }
        for mk in macroTouched {
            let m = SIMD3<Int>(mk % mx, (mk / mx) % my, mk / (mx * my))
            let v = computeMacro(m)
            if macro[mk] != v {
                macro[mk] = v
                macroDirtyMin = pointwiseMin(macroDirtyMin, m)
                macroDirtyMax = pointwiseMax(macroDirtyMax, m)
            }
        }
        return keys
    }

    /// Put keys back that did not fit into this frame's upload budget (front of the FIFO).
    func requeueBricks<S: Sequence>(_ keys: S) where S.Element == Int {
        for k in keys where dirtyFlags[k] == 0 {
            dirtyFlags[k] = 2
            priorityQueue.append(Int32(k))
        }
    }

    var hasMacroDirty: Bool { macroDirtyMax.x >= 0 }

    func clearCoarseDirty() {
        coarseDirty = false
        coarseDirtyMin = SIMD3(Int.max, Int.max, Int.max)
        coarseDirtyMax = SIMD3(-1, -1, -1)
        macroDirtyMin = SIMD3(Int.max, Int.max, Int.max)
        macroDirtyMax = SIMD3(-1, -1, -1)
    }
    func clearFullUpload() { fullUploadPending = false }
    func clearWaterDirty() { waterMaskDirty = false }

    // MARK: - Damage pages (sparse 8^3)

    @inline(__always) private func pageKey(_ i: Int) -> (Int, Int) {
        let c = coords(of: i)
        let key = ((c.z >> 3) * ((sizeY + 7) >> 3) + (c.y >> 3)) * ((sizeX + 7) >> 3) + (c.x >> 3)
        let local = ((c.z & 7) << 6) | ((c.y & 7) << 3) | (c.x & 7)
        return (key, local)
    }

    func damage(at i: Int) -> Float {
        let (k, l) = pageKey(i)
        guard let slot = damagePages[k] else { return 0 }
        return damageSlots[slot][l]
    }

    private func setDamage(_ i: Int, _ v: Float) {
        let (k, l) = pageKey(i)
        if let slot = damagePages[k] { damageSlots[slot][l] = v; return }
        if v <= 0 { return }
        let slot: Int
        if let f = freeDamageSlots.popLast() {
            slot = f
            for j in 0..<512 { damageSlots[slot][j] = 0 }
        } else {
            slot = damageSlots.count
            damageSlots.append([Float](repeating: 0, count: 512))
        }
        damagePages[k] = slot
        damageSlots[slot][l] = v
    }

    private func clearDamage(_ i: Int) {
        if damagePages.isEmpty { return }
        let (k, l) = pageKey(i)
        if let slot = damagePages[k] { damageSlots[slot][l] = 0 }
    }

    var damagePageCount: Int { damagePages.count }

    func resetDamage() {
        damagePages.removeAll()
        damageSlots.removeAll()
        freeDamageSlots.removeAll()
    }

    // MARK: - Water mask (city: BFS distance transform from the shore)

    func rebuildWaterMask() {
        guard spec.hasWater else { waterMaskDirty = false; return }
        let n = sizeX * sizeZ
        var dist = [Int32](repeating: -1, count: n)
        var queue = [Int32]()
        queue.reserveCapacity(n / 4)
        for z in 0..<sizeZ {
            for x in 0..<sizeX {
                let i = z * sizeX + x
                if waterColumns[i] == 0 { continue }
                var shore = false
                for (dx, dz) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, nz = z + dz
                    if nx < 0 || nz < 0 || nx >= sizeX || nz >= sizeZ { continue }
                    if waterColumns[nz * sizeX + nx] == 0 { shore = true; break }
                }
                if shore { dist[i] = 0; queue.append(Int32(i)) }
            }
        }
        var head = 0
        while head < queue.count {
            let i = Int(queue[head]); head += 1
            let x = i % sizeX, z = i / sizeX
            let d = dist[i]
            for (dx, dz) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nx = x + dx, nz = z + dz
                if nx < 0 || nz < 0 || nx >= sizeX || nz >= sizeZ { continue }
                let j = nz * sizeX + nx
                if waterColumns[j] != 0 && dist[j] < 0 {
                    dist[j] = d + 1
                    queue.append(Int32(j))
                }
            }
        }
        for i in 0..<n {
            if waterColumns[i] == 0 { waterMask[i] = 0; continue }
            let d = dist[i] < 0 ? 64 : Int(dist[i]) + 1
            waterMask[i] = UInt8(max(1, min(255, d * 255 / 64)))
        }
        waterMaskDirty = true
    }

    // MARK: - Queries (metres)

    /// Top surface height (m) at (x, z), scanning down from `fromY` (m).
    func groundHeight(x: Float, z: Float, fromY: Float) -> Float {
        let ix = Int(floor(x * invS)), iz = Int(floor(z * invS))
        if ix < 0 || iz < 0 || ix >= sizeX || iz >= sizeZ {
            return spec.hasWater ? waterY : groundTopM
        }
        var y = min(sizeY - 1, Int(floor(fromY * invS)))
        while y >= 0 {
            if voxels[index(ix, y, iz)] != 0 { return Float(y + 1) * s }
            y -= 1
        }
        return spec.hasWater ? 0 : groundTopM
    }

    struct RayResult {
        var hit: Bool
        var t: Float
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var cell: SIMD3<Int>
        var material: UInt8
        var water: Bool
        var ground: Bool = false   // analytic ground plane outside the grid (demolition field)
    }

    /// CPU voxel DDA in grid units (aiming, melee, C4 placement, laser, camera clip, eye rays).
    func raycast(origin: SIMD3<Float>, direction: SIMD3<Float>, maxDist: Float,
                 hitWater: Bool = true, skipStartCell: Bool = false) -> RayResult {
        let len = simd_length(direction)
        let none = RayResult(hit: false, t: maxDist, position: origin + direction * (maxDist / max(len, 1e-6)),
                             normal: .zero, cell: .zero, material: 0, water: false)
        guard len > 1e-6 else { return none }
        let d = direction / len
        var tLimit = maxDist
        var planeT: Float = -1
        var planeIsWater = false
        if spec.hasWater {
            if hitWater && d.y < -1e-4 && origin.y > waterY {
                let tw = (waterY - origin.y) / d.y
                if tw < tLimit && isWaterAt(origin + d * tw - SIMD3<Float>(0, 0.5, 0)) {
                    planeT = tw; planeIsWater = true; tLimit = tw
                }
            }
        }
        // grid-space DDA
        let o = origin * invS
        let tLimitG = tLimit * invS
        let bmax = SIMD3<Float>(Float(sizeX), Float(sizeY), Float(sizeZ))
        var tEnter: Float = 0
        var tExit: Float = tLimitG
        for a in 0..<3 {
            if abs(d[a]) < 1e-8 {
                if o[a] < 0 || o[a] > bmax[a] { tExit = -1 }
            } else {
                var t0 = (0 - o[a]) / d[a]
                var t1 = (bmax[a] - o[a]) / d[a]
                if t0 > t1 { swap(&t0, &t1) }
                tEnter = max(tEnter, t0)
                tExit = min(tExit, t1)
            }
        }
        if tExit > tEnter {
            var t = tEnter
            let p0 = o + d * (t + 1e-4)
            var cell = SIMD3<Int>(Int(floor(p0.x)), Int(floor(p0.y)), Int(floor(p0.z)))
            cell = SIMD3<Int>(MathUtil.clamp(cell.x, 0, sizeX - 1), MathUtil.clamp(cell.y, 0, sizeY - 1), MathUtil.clamp(cell.z, 0, sizeZ - 1))
            let step = SIMD3<Int>(d.x > 0 ? 1 : -1, d.y > 0 ? 1 : -1, d.z > 0 ? 1 : -1)
            let inv = SIMD3<Float>(1 / (abs(d.x) < 1e-8 ? 1e-8 : d.x), 1 / (abs(d.y) < 1e-8 ? 1e-8 : d.y), 1 / (abs(d.z) < 1e-8 ? 1e-8 : d.z))
            var tMax = SIMD3<Float>(0, 0, 0)
            for a in 0..<3 {
                let boundary = Float(cell[a] + (step[a] > 0 ? 1 : 0))
                tMax[a] = (boundary - o[a]) * inv[a]
            }
            let tDelta = SIMD3<Float>(abs(inv.x), abs(inv.y), abs(inv.z))
            var normal = SIMD3<Float>(0, 1, 0)
            if tEnter > 0 {
                let pe = o + d * tEnter
                if abs(pe.x) < 1e-3 || abs(pe.x - bmax.x) < 1e-3 { normal = SIMD3<Float>(-Float(step.x), 0, 0) }
                else if abs(pe.z) < 1e-3 || abs(pe.z - bmax.z) < 1e-3 { normal = SIMD3<Float>(0, 0, -Float(step.z)) }
                else { normal = SIMD3<Float>(0, -Float(step.y), 0) }
            }
            var first = true
            var guardCount = 0
            let maxIter = sizeX + sizeY + sizeZ + 16
            while t <= tExit && guardCount < maxIter * 2 {
                guardCount += 1
                if !inBounds(cell.x, cell.y, cell.z) { break }
                let m = voxels[index(cell.x, cell.y, cell.z)] & UInt8(MR_MAT_MASK)
                if m != 0 && !(first && skipStartCell) {
                    return RayResult(hit: true, t: t * s, position: (o + d * t) * s, normal: normal,
                                     cell: cell, material: m, water: false)
                }
                first = false
                if tMax.x < tMax.y && tMax.x < tMax.z {
                    t = tMax.x; tMax.x += tDelta.x; cell.x += step.x; normal = SIMD3<Float>(-Float(step.x), 0, 0)
                } else if tMax.y < tMax.z {
                    t = tMax.y; tMax.y += tDelta.y; cell.y += step.y; normal = SIMD3<Float>(0, -Float(step.y), 0)
                } else {
                    t = tMax.z; tMax.z += tDelta.z; cell.z += step.z; normal = SIMD3<Float>(0, 0, -Float(step.z))
                }
            }
        }
        if planeT > 0 {
            let p = origin + d * planeT
            return RayResult(hit: true, t: planeT, position: p, normal: SIMD3<Float>(0, 1, 0),
                             cell: cell(at: p), material: 0, water: planeIsWater)
        }
        // outside the grid: open bay (city) or the analytic field plane (demolition)
        let planeY = spec.hasWater ? waterY : groundTopM
        if (hitWater || !spec.hasWater) && d.y < -1e-4 && origin.y > planeY {
            let tw = (planeY - origin.y) / d.y
            if tw < maxDist {
                let p = origin + d * tw
                let c = cell(at: p)
                if !inBounds(c.x, max(0, min(sizeY - 1, c.y)), c.z) {
                    return RayResult(hit: true, t: tw, position: p, normal: SIMD3<Float>(0, 1, 0),
                                     cell: c, material: spec.hasWater ? 0 : UInt8(MR_MAT_GRASS),
                                     water: spec.hasWater, ground: !spec.hasWater)
                }
            }
        }
        return none
    }

    /// True if an axis-aligned box (metres) overlaps any solid voxel (or the field below ground).
    func boxOverlapsSolid(min bmin: SIMD3<Float>, max bmax: SIMD3<Float>) -> Bool {
        if spec.kind == .demolition && bmin.y < groundTopM - 1e-3 {
            // outside the grid the analytic ground is solid below groundTop
            let c0 = cell(at: bmin), c1 = cell(at: bmax)
            if c0.x < 0 || c0.z < 0 || c1.x >= sizeX || c1.z >= sizeZ { return true }
        }
        let x0 = Int(floor(bmin.x * invS)), x1 = Int(floor(bmax.x * invS - 1e-4))
        let y0 = Int(floor(bmin.y * invS)), y1 = Int(floor(bmax.y * invS - 1e-4))
        let z0 = Int(floor(bmin.z * invS)), z1 = Int(floor(bmax.z * invS - 1e-4))
        if x1 < x0 || y1 < y0 || z1 < z0 { return false }
        let ax0 = max(0, x0), ax1 = min(sizeX - 1, x1)
        let ay0 = max(0, y0), ay1 = min(sizeY - 1, y1)
        let az0 = max(0, z0), az1 = min(sizeZ - 1, z1)
        if ax0 > ax1 || ay0 > ay1 || az0 > az1 { return false }
        for z in az0...az1 {
            for y in ay0...ay1 {
                let base = index(0, y, z)
                for x in ax0...ax1 where voxels[base + x] != 0 { return true }
            }
        }
        return false
    }

    // MARK: - Destruction

    func isProtected(_ mat: UInt8, y: Int) -> Bool {
        if mat == UInt8(MR_MAT_BEDROCK) { return true }
        return spec.kind == .city ? y <= 1 : y <= 1
    }

    static func isSpecial(_ m: UInt8) -> Bool {
        m == UInt8(MR_MAT_DRUM) || m == UInt8(MR_MAT_PIPE) || m == UInt8(MR_MAT_EBOX) || m == UInt8(MR_MAT_WIRE)
    }

    /// Spherical damage with hardness (centre / radius in METRES). Returns explosive cells (city
    /// oil drums / gas tanks) that were destroyed. Special 10 cm props are reported via
    /// `destroyedSpecial`; cracked survivors get their 2 crack bits raised.
    /// `immune` materials are skipped entirely (e.g. rebar vs. the hammer).
    @discardableResult
    func digSphere(center: SIMD3<Float>, radius: Float, damage dmg: Float, scorch: Bool = true,
                   immune: Set<UInt8> = [], maxVoxels: Int = 150_000) -> [SIMD3<Int>] {
        var triggered: [SIMD3<Int>] = []
        let rCells = radius * invS
        let r = Int(ceil(rCells))
        let cc = center * invS
        let icx = Int(floor(cc.x)), icy = Int(floor(cc.y)), icz = Int(floor(cc.z))
        let r2 = rCells * rCells
        var destroyedCells: [SIMD3<Int>] = []
        var visited = 0
        prioritize(around: center, radius: radius)
        outer: for z in (icz - r)...(icz + r) {
            if z < 0 || z >= sizeZ { continue }
            for y in (icy - r)...(icy + r) {
                if y < 0 || y >= sizeY { continue }
                for x in (icx - r)...(icx + r) {
                    if x < 0 || x >= sizeX { continue }
                    let dx = Float(x) + 0.5 - cc.x
                    let dy = Float(y) + 0.5 - cc.y
                    let dz = Float(z) + 0.5 - cc.z
                    let d2 = dx * dx + dy * dy + dz * dz
                    if d2 > r2 { continue }
                    visited += 1
                    if visited > maxVoxels { break outer }
                    let i = index(x, y, z)
                    let rawv = voxels[i]
                    let mat = rawv & UInt8(MR_MAT_MASK)
                    if mat == 0 || isProtected(mat, y: y) || immune.contains(mat) { continue }
                    let falloff = 1.0 - sqrt(d2) / max(rCells, 0.01) * 0.75
                    let hpMax = art.hardness(for: mat)
                    let taken = damage(at: i) + dmg * falloff
                    if taken >= hpMax {
                        if art.isExplosive(mat) { triggered.append(SIMD3(x, y, z)) }
                        if VoxelWorld.isSpecial(mat) { destroyedSpecial.append((SIMD3(x, y, z), mat)) }
                        clearDamage(i)
                        write(i, x, y, z, 0, priority: true)
                        destroyedCells.append(SIMD3(x, y, z))
                    } else {
                        setDamage(i, taken)
                        // GL / 10 cm detail: crack bits follow the damage fraction
                        let lvl = Int(taken / hpMax * 3.99)
                        let cur = Int(rawv >> UInt8(MR_CRACK_SHIFT))
                        if lvl > cur {
                            write(i, x, y, z, mat | (UInt8(min(lvl, 3)) << UInt8(MR_CRACK_SHIFT)), priority: true)
                        }
                    }
                }
            }
        }
        if scorch && !destroyedCells.isEmpty {
            var seen = Set<Int>()
            for c in destroyedCells {
                let below = SIMD3<Int>(c.x, c.y - 1, c.z)
                guard inBounds(below.x, below.y, below.z) else { continue }
                let k = index(below.x, below.y, below.z)
                if seen.contains(k) { continue }
                seen.insert(k)
                let m = voxels[k] & UInt8(MR_MAT_MASK)
                let groundish = m == UInt8(MR_MAT_ASPHALT) || m == UInt8(MR_MAT_SIDEWALK) || m == UInt8(MR_MAT_GRASS)
                    || m == UInt8(MR_MAT_EARTH) || m == UInt8(MR_MAT_PAVING) || (m == UInt8(MR_MAT_CONCRETE) && below.y <= groundY)
                if groundish && get(below.x, below.y + 1, below.z) == 0 && Float.random(in: 0...1) < 0.7 {
                    write(k, below.x, below.y, below.z, UInt8(MR_MAT_SCORCH))
                }
            }
        }
        return triggered
    }

    /// GL-2: shatter the coplanar, connected pane-glass region around a hit cell. Only glass voxels
    /// with (cell - hit) . normal == 0 are visited, so the hole stays in the pane plane. Returns removed cells.
    @discardableResult
    func shatterGlass(cell start: SIMD3<Int>, normal: SIMD3<Float>, radius: Int, limit: Int = 600) -> [SIMD3<Int>] {
        guard inBounds(start.x, start.y, start.z) else { return [] }
        let m0 = get(start.x, start.y, start.z)
        guard VoxelWorld.isPaneGlass(m0) else { return [] }
        // plane axis = dominant normal axis
        let an = SIMD3<Float>(abs(normal.x), abs(normal.y), abs(normal.z))
        let axis = (an.x >= an.y && an.x >= an.z) ? 0 : (an.y >= an.z ? 1 : 2)
        var out: [SIMD3<Int>] = []
        var stack: [SIMD3<Int>] = [start]
        var seen = Set<Int>([index(start.x, start.y, start.z)])
        let r2 = radius * radius
        let dirs: [SIMD3<Int>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]
        while let c = stack.popLast() {
            if out.count >= limit { break }
            let i = index(c.x, c.y, c.z)
            let mat = voxels[i] & UInt8(MR_MAT_MASK)
            if !VoxelWorld.isPaneGlass(mat) { continue }
            clearDamage(i)
            write(i, c.x, c.y, c.z, 0, priority: true)
            out.append(c)
            for dv in dirs {
                if dv[axis] != 0 { continue }            // coplanar only (delta . n == 0)
                let n = c &+ dv
                guard inBounds(n.x, n.y, n.z) else { continue }
                let dd = n &- start
                if radius > 0 && dd.x * dd.x + dd.y * dd.y + dd.z * dd.z > r2 { continue }
                let k = index(n.x, n.y, n.z)
                if seen.contains(k) { continue }
                seen.insert(k)
                stack.append(n)
            }
        }
        return out
    }

    static func isPaneGlass(_ m: UInt8) -> Bool {
        m == UInt8(MR_MAT_GLASS) || m == UInt8(MR_MAT_GLASS_CURTAIN)
    }
    static func isGlass(_ m: UInt8) -> Bool {
        isPaneGlass(m) || m == UInt8(MR_MAT_GLASS_PLAIN) || m == UInt8(MR_MAT_GLASS_SHARD)
    }

    var destructionRatio: Float {
        guard totalSolidAtStart > 0 else { return 0 }
        return min(1, Float(destroyedCount) / Float(totalSolidAtStart))
    }

    func countSolidAboveGround() -> Int {
        var n = 0
        for z in 0..<sizeZ {
            for y in (groundY + 1)..<sizeY {
                let base = index(0, y, z)
                for x in 0..<sizeX where voxels[base + x] != 0 { n += 1 }
            }
        }
        return n
    }

    /// Count voxels whose material is in `mats` inside an inclusive cell box (yMin.. clipped).
    func countMaterials(x0: Int, y0: Int, z0: Int, x1: Int, y1: Int, z1: Int, where pred: (UInt8) -> Bool) -> Int {
        let ax0 = max(0, x0), ax1 = min(sizeX - 1, x1)
        let ay0 = max(0, y0), ay1 = min(sizeY - 1, y1)
        let az0 = max(0, z0), az1 = min(sizeZ - 1, z1)
        if ax0 > ax1 || ay0 > ay1 || az0 > az1 { return 0 }
        var n = 0
        for z in az0...az1 {
            for y in ay0...ay1 {
                let base = index(0, y, z)
                for x in ax0...ax1 {
                    let v = voxels[base + x]
                    if v != 0 && pred(v & UInt8(MR_MAT_MASK)) { n += 1 }
                }
            }
        }
        return n
    }

    // MARK: - Snapshot (instant reset < 100 ms)

    func snapshot() -> [UInt8] {
        return Array(UnsafeBufferPointer(start: voxels, count: voxelCount))
    }

    func restore(_ snap: [UInt8]) {
        guard snap.count == voxelCount else { return }
        snap.withUnsafeBufferPointer { src in
            voxels.update(from: src.baseAddress!, count: voxelCount)
        }
        resetDamage()
        removedSinceLastCheck.removeAll()
        addedSinceCheck.removeAll()
        structuralRemovals.removeAll()
        destroyedSpecial.removeAll()
        destroyedCount = 0
        rebuildCoarseFull()
    }
}

/// Undo / redo journal of raw voxel writes (collapse replay). Entries are grouped by sim time.
final class VoxelJournal {
    struct Entry { var index: Int32; var old: UInt8; var new: UInt8 }
    private(set) var entries: [Entry] = []
    /// (sim time, entry count at that time) marks, appended each frame.
    private(set) var marks: [(Float, Int)] = []
    let capacity: Int
    private(set) var overflowed = false

    init(capacity: Int = 6_000_000) { self.capacity = capacity }

    @inline(__always) func record(index: Int, old: UInt8, new: UInt8) {
        if entries.count >= capacity { overflowed = true; return }
        entries.append(Entry(index: Int32(index), old: old, new: new))
    }

    func mark(time: Float) {
        if let last = marks.last, last.1 == entries.count { return }
        marks.append((time, entries.count))
    }

    /// Number of entries recorded up to (and including) sim time t.
    func entryCount(atTime t: Float) -> Int {
        var n = 0
        for m in marks { if m.0 <= t { n = m.1 } else { break } }
        return n
    }
}
