import Foundation
import Metal
import simd

/// 512 x 128 x 512 destructible voxel grid.
/// v2.0 layout = Metal texture order: index = (z * Y + y) * X + x, so a full upload is a single
/// `replace(region:)`/blit with bytesPerRow = X and bytesPerImage = X * Y (v1-audit P0-R1).
/// Ground: bedrock y0-1, EARTH y2-3, surface layer y = MR_GROUND_Y (4) whose top is at 5.0.
/// Water is NOT voxels: an analytic plane at MR_WATER_Y + a 2D mask (river / pond / docks / bay).
final class VoxelWorld {
    let sizeX = Int(MR_WORLD_X)
    let sizeY = Int(MR_WORLD_Y)
    let sizeZ = Int(MR_WORLD_Z)
    let brick = Int(MR_BRICK)
    let cx = Int(MR_COARSE_X)
    let cy = Int(MR_COARSE_Y)
    let cz = Int(MR_COARSE_Z)
    let groundY = Int(MR_GROUND_Y)
    let waterY = Float(MR_WATER_Y)
    let art: ArtCatalog

    /// Raw voxel storage (owned, never reallocated). 33.5 MB.
    let voxels: UnsafeMutablePointer<UInt8>
    let voxelCount: Int
    private(set) var coarse: [UInt8]
    /// Accumulated damage per voxel index (replaces the 64 MB UInt16 hp array).
    private var damage: [Int: Float] = [:]

    /// 1 = water column (river / pond / basin / docks). Built by the generator.
    var waterColumns: [UInt8]
    /// r8Unorm mask uploaded to the GPU: 0 land, >0 water = shore distance / 64 m.
    private(set) var waterMask: [UInt8]
    private(set) var waterMaskDirty = true

    private var dirtyBricks = Set<Int>()
    private(set) var coarseDirty = true
    private(set) var fullUploadPending = true

    /// Solid voxels removed since the structural solver last looked (seeds for collapse checks).
    var removedSinceLastCheck: [Int] = []

    var destroyedCount: Int = 0
    var totalSolidAtStart: Int = 0

    /// Building footprints (x0, z0, x1, z1) for the radar, recorded by the generator.
    var footprints: [SIMD4<Int32>] = []

    init(art: ArtCatalog) {
        self.art = art
        voxelCount = Int(MR_WORLD_X) * Int(MR_WORLD_Y) * Int(MR_WORLD_Z)
        voxels = UnsafeMutablePointer<UInt8>.allocate(capacity: voxelCount)
        voxels.initialize(repeating: 0, count: voxelCount)
        coarse = [UInt8](repeating: 0, count: Int(MR_COARSE_X * MR_COARSE_Y * MR_COARSE_Z))
        waterColumns = [UInt8](repeating: 0, count: Int(MR_WORLD_X * MR_WORLD_Z))
        waterMask = [UInt8](repeating: 0, count: Int(MR_WORLD_X * MR_WORLD_Z))
    }

    deinit {
        voxels.deallocate()
    }

    // MARK: - Indexing

    @inline(__always)
    func index(_ x: Int, _ y: Int, _ z: Int) -> Int {
        return (z * sizeY + y) * sizeX + x
    }

    @inline(__always)
    func coords(of i: Int) -> SIMD3<Int> {
        let x = i % sizeX
        let t = i / sizeX
        return SIMD3<Int>(x, t % sizeY, t / sizeY)
    }

    @inline(__always)
    func brickKey(_ x: Int, _ y: Int, _ z: Int) -> Int {
        return ((z / brick) * cy + (y / brick)) * cx + (x / brick)
    }

    @inline(__always)
    func inBounds(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        return x >= 0 && y >= 0 && z >= 0 && x < sizeX && y < sizeY && z < sizeZ
    }

    @inline(__always)
    func get(_ x: Int, _ y: Int, _ z: Int) -> UInt8 {
        guard inBounds(x, y, z) else { return 0 }
        return voxels[index(x, y, z)]
    }

    @inline(__always)
    func isSolid(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        guard inBounds(x, y, z) else { return false }
        return voxels[index(x, y, z)] != 0
    }

    func isWaterColumn(_ x: Int, _ z: Int) -> Bool {
        if x < 0 || z < 0 || x >= sizeX || z >= sizeZ { return true }   // outer bay
        return waterColumns[z * sizeX + x] != 0
    }

    /// Water surface present at (x, z): water column AND the surface voxel is open.
    func isWaterAt(_ p: SIMD3<Float>) -> Bool {
        let x = Int(floor(p.x)), z = Int(floor(p.z))
        if !isWaterColumn(x, z) { return false }
        return get(x, groundY, z) == 0
    }

    // MARK: - Editing

    func setVoxel(_ x: Int, _ y: Int, _ z: Int, _ mat: UInt8, markDirty: Bool = true) {
        guard inBounds(x, y, z) else { return }
        let i = index(x, y, z)
        let old = voxels[i]
        if old == mat { return }
        if old != 0 && mat == 0 {
            destroyedCount += 1
            removedSinceLastCheck.append(i)
        }
        voxels[i] = mat
        damage.removeValue(forKey: i)
        if markDirty { dirtyBricks.insert(brickKey(x, y, z)) }
    }

    /// Generation-time fill (no damage bookkeeping). Inclusive bounds, clipped to the grid.
    func fillBox(minX: Int, minY: Int, minZ: Int, maxX: Int, maxY: Int, maxZ: Int, mat: UInt8) {
        let x0 = max(0, minX), x1 = min(sizeX - 1, maxX)
        let y0 = max(0, minY), y1 = min(sizeY - 1, maxY)
        let z0 = max(0, minZ), z1 = min(sizeZ - 1, maxZ)
        if x0 > x1 || y0 > y1 || z0 > z1 { return }
        let w = x1 - x0 + 1
        for z in z0...z1 {
            for y in y0...y1 {
                let base = index(x0, y, z)
                (voxels + base).update(repeating: mat, count: w)
            }
        }
        markRegionDirty(x0: x0, y0: y0, z0: z0, x1: x1, y1: y1, z1: z1)
    }

    /// Generation-time put (no dirty marking; generator rebuilds everything at the end).
    @inline(__always)
    func put(_ x: Int, _ y: Int, _ z: Int, _ mat: UInt8) {
        guard inBounds(x, y, z) else { return }
        voxels[index(x, y, z)] = mat
    }

    func markRegionDirty(x0: Int, y0: Int, z0: Int, x1: Int, y1: Int, z1: Int) {
        if fullUploadPending { return }
        for bz in (z0 / brick)...(z1 / brick) {
            for by in (y0 / brick)...(y1 / brick) {
                for bx in (x0 / brick)...(x1 / brick) {
                    dirtyBricks.insert((bz * cy + by) * cx + bx)
                }
            }
        }
    }

    // MARK: - Coarse occupancy

    private func computeBrick(_ key: Int) -> UInt8 {
        let bx = key % cx
        let t = key / cx
        let by = t % cy
        let bz = t / cy
        let x0 = bx * brick, y0 = by * brick, z0 = bz * brick
        let yStart = max(y0, groundY + 1)
        let yEnd = y0 + brick
        if yStart >= yEnd { return 0 }
        for z in z0..<(z0 + brick) {
            for y in yStart..<yEnd {
                let base = index(x0, y, z)
                for k in 0..<brick where voxels[base + k] != 0 { return 1 }
            }
        }
        return 0
    }

    func rebuildCoarseFull() {
        coarse.withUnsafeMutableBufferPointer { c in
            for key in 0..<(cx * cy * cz) { c[key] = computeBrick(key) }
        }
        dirtyBricks.removeAll(keepingCapacity: true)
        coarseDirty = true
        fullUploadPending = true
    }

    /// Recomputes coarse cells of dirty bricks and returns their keys (for the GPU brick upload).
    func takeDirtyBricks() -> [Int] {
        if dirtyBricks.isEmpty { return [] }
        let keys = Array(dirtyBricks)
        dirtyBricks.removeAll(keepingCapacity: true)
        for key in keys {
            let v = computeBrick(key)
            if coarse[key] != v { coarse[key] = v; coarseDirty = true }
        }
        return keys
    }

    /// Put keys back that did not fit into this frame's upload budget.
    func requeueBricks<S: Sequence>(_ keys: S) where S.Element == Int {
        for k in keys { dirtyBricks.insert(k) }
    }

    func clearCoarseDirty() { coarseDirty = false }
    func clearFullUpload() { fullUploadPending = false }
    func clearWaterDirty() { waterMaskDirty = false }

    // MARK: - Water mask (BFS distance transform from the shore)

    func rebuildWaterMask() {
        let n = sizeX * sizeZ
        var dist = [Int32](repeating: -1, count: n)
        var queue = [Int32]()
        queue.reserveCapacity(n / 4)
        for z in 0..<sizeZ {
            for x in 0..<sizeX {
                let i = z * sizeX + x
                if waterColumns[i] == 0 { continue }
                // shore = water cell touching land (grid edge counts as more water)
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

    // MARK: - Queries

    /// Top surface height (y of the first open voxel above solid) at column (x, z), scanning down from `fromY`.
    func groundHeight(x: Float, z: Float, fromY: Float) -> Float {
        let ix = Int(floor(x)), iz = Int(floor(z))
        if ix < 0 || iz < 0 || ix >= sizeX || iz >= sizeZ { return waterY }
        var y = min(sizeY - 1, Int(floor(fromY)))
        while y >= 0 {
            if voxels[index(ix, y, iz)] != 0 { return Float(y + 1) }
            y -= 1
        }
        return 0
    }

    struct RayResult {
        var hit: Bool
        var t: Float
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var cell: SIMD3<Int>
        var material: UInt8
        var water: Bool
    }

    /// CPU voxel DDA (aiming, melee, C4 placement, laser, chase-camera wall clipping).
    func raycast(origin: SIMD3<Float>, direction: SIMD3<Float>, maxDist: Float,
                 hitWater: Bool = true, skipStartCell: Bool = false) -> RayResult {
        let len = simd_length(direction)
        let none = RayResult(hit: false, t: maxDist, position: origin + direction * (maxDist / max(len, 1e-6)),
                             normal: .zero, cell: .zero, material: 0, water: false)
        guard len > 1e-6 else { return none }
        let d = direction / len
        var tLimit = maxDist
        var waterT: Float = -1
        if hitWater && d.y < -1e-4 && origin.y > waterY {
            let tw = (waterY - origin.y) / d.y
            if tw < tLimit && isWaterAt(origin + d * tw - SIMD3<Float>(0, 0.5, 0)) {
                waterT = tw
                tLimit = tw
            }
        }
        // clip to grid bounds
        let bmin = SIMD3<Float>(0, 0, 0)
        let bmax = SIMD3<Float>(Float(sizeX), Float(sizeY), Float(sizeZ))
        var tEnter: Float = 0
        var tExit: Float = tLimit
        for a in 0..<3 {
            if abs(d[a]) < 1e-8 {
                if origin[a] < bmin[a] || origin[a] > bmax[a] { tExit = -1 }
            } else {
                var t0 = (bmin[a] - origin[a]) / d[a]
                var t1 = (bmax[a] - origin[a]) / d[a]
                if t0 > t1 { swap(&t0, &t1) }
                tEnter = max(tEnter, t0)
                tExit = min(tExit, t1)
            }
        }
        if tExit > tEnter {
            var t = tEnter
            let p0 = origin + d * (t + 1e-4)
            var cell = SIMD3<Int>(Int(floor(p0.x)), Int(floor(p0.y)), Int(floor(p0.z)))
            cell = SIMD3<Int>(MathUtil.clamp(cell.x, 0, sizeX - 1), MathUtil.clamp(cell.y, 0, sizeY - 1), MathUtil.clamp(cell.z, 0, sizeZ - 1))
            let step = SIMD3<Int>(d.x > 0 ? 1 : -1, d.y > 0 ? 1 : -1, d.z > 0 ? 1 : -1)
            let inv = SIMD3<Float>(1 / (abs(d.x) < 1e-8 ? 1e-8 : d.x), 1 / (abs(d.y) < 1e-8 ? 1e-8 : d.y), 1 / (abs(d.z) < 1e-8 ? 1e-8 : d.z))
            var tMax = SIMD3<Float>(0, 0, 0)
            for a in 0..<3 {
                let boundary = Float(cell[a] + (step[a] > 0 ? 1 : 0))
                tMax[a] = (boundary - origin[a]) * inv[a]
            }
            let tDelta = SIMD3<Float>(abs(inv.x), abs(inv.y), abs(inv.z))
            var normal = SIMD3<Float>(0, 1, 0)
            if tEnter > 0 {
                // entered through a grid face
                let pe = origin + d * tEnter
                if abs(pe.x - bmin.x) < 1e-3 || abs(pe.x - bmax.x) < 1e-3 { normal = SIMD3<Float>(-Float(step.x), 0, 0) }
                else if abs(pe.z - bmin.z) < 1e-3 || abs(pe.z - bmax.z) < 1e-3 { normal = SIMD3<Float>(0, 0, -Float(step.z)) }
                else { normal = SIMD3<Float>(0, -Float(step.y), 0) }
            }
            var first = true
            var guardCount = 0
            while t <= tExit && guardCount < 4096 {
                guardCount += 1
                if !inBounds(cell.x, cell.y, cell.z) { break }
                let m = voxels[index(cell.x, cell.y, cell.z)]
                if m != 0 && !(first && skipStartCell) {
                    return RayResult(hit: true, t: t, position: origin + d * t, normal: normal,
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
        if waterT > 0 {
            let p = origin + d * waterT
            return RayResult(hit: true, t: waterT, position: p, normal: SIMD3<Float>(0, 1, 0),
                             cell: SIMD3<Int>(Int(floor(p.x)), Int(floor(p.y)), Int(floor(p.z))), material: 0, water: true)
        }
        // open bay outside the grid
        if hitWater && d.y < -1e-4 && origin.y > waterY {
            let tw = (waterY - origin.y) / d.y
            if tw < maxDist {
                let p = origin + d * tw
                if p.x < 0 || p.z < 0 || p.x >= Float(sizeX) || p.z >= Float(sizeZ) {
                    return RayResult(hit: true, t: tw, position: p, normal: SIMD3<Float>(0, 1, 0),
                                     cell: SIMD3<Int>(Int(floor(p.x)), 3, Int(floor(p.z))), material: 0, water: true)
                }
            }
        }
        return none
    }

    /// True if an axis-aligned box (min/max, world meters) overlaps any solid voxel.
    func boxOverlapsSolid(min bmin: SIMD3<Float>, max bmax: SIMD3<Float>) -> Bool {
        let x0 = Int(floor(bmin.x)), x1 = Int(floor(bmax.x - 1e-4))
        let y0 = Int(floor(bmin.y)), y1 = Int(floor(bmax.y - 1e-4))
        let z0 = Int(floor(bmin.z)), z1 = Int(floor(bmax.z - 1e-4))
        if x1 < x0 || y1 < y0 || z1 < z0 { return false }
        for z in z0...z1 {
            for y in y0...y1 {
                for x in x0...x1 where isSolid(x, y, z) { return true }
            }
        }
        return false
    }

    // MARK: - Destruction

    func isProtected(_ mat: UInt8, y: Int) -> Bool {
        return mat == UInt8(MR_MAT_BEDROCK) || y <= 1
    }

    /// Spherical damage with hardness. Returns explosive cells that were destroyed.
    @discardableResult
    func digSphere(center: SIMD3<Float>, radius: Float, damage dmg: Float, scorch: Bool = true) -> [SIMD3<Int>] {
        var triggered: [SIMD3<Int>] = []
        let r = Int(ceil(radius))
        let icx = Int(floor(center.x)), icy = Int(floor(center.y)), icz = Int(floor(center.z))
        let r2 = radius * radius
        var destroyedCells: [SIMD3<Int>] = []
        for z in (icz - r)...(icz + r) {
            for y in (icy - r)...(icy + r) {
                for x in (icx - r)...(icx + r) {
                    guard inBounds(x, y, z) else { continue }
                    let dx = Float(x) + 0.5 - center.x
                    let dy = Float(y) + 0.5 - center.y
                    let dz = Float(z) + 0.5 - center.z
                    let d2 = dx * dx + dy * dy + dz * dz
                    if d2 > r2 { continue }
                    let i = index(x, y, z)
                    let mat = voxels[i]
                    if mat == 0 || isProtected(mat, y: y) { continue }
                    let falloff = 1.0 - sqrt(d2) / max(radius, 0.01) * 0.75
                    let hpMax = art.hardness(for: mat)
                    let taken = (damage[i] ?? 0) + dmg * falloff
                    if taken >= hpMax {
                        if art.isExplosive(mat) { triggered.append(SIMD3(x, y, z)) }
                        setVoxel(x, y, z, 0)
                        destroyedCells.append(SIMD3(x, y, z))
                    } else {
                        damage[i] = taken
                    }
                }
            }
        }
        if scorch && !destroyedCells.isEmpty {
            // Scorch only exposed ground-type tops at the crater floor (never mid-air facades).
            var seen = Set<Int>()
            for c in destroyedCells {
                let below = SIMD3<Int>(c.x, c.y - 1, c.z)
                guard inBounds(below.x, below.y, below.z) else { continue }
                let k = index(below.x, below.y, below.z)
                if seen.contains(k) { continue }
                seen.insert(k)
                let m = voxels[k]
                if m == UInt8(MR_MAT_ASPHALT) || m == UInt8(MR_MAT_SIDEWALK) || m == UInt8(MR_MAT_GRASS)
                    || m == UInt8(MR_MAT_EARTH) || m == UInt8(MR_MAT_CONCRETE) && below.y <= groundY {
                    if get(below.x, below.y + 1, below.z) == 0 && Float.random(in: 0...1) < 0.7 {
                        voxels[k] = UInt8(MR_MAT_SCORCH)
                        dirtyBricks.insert(brickKey(below.x, below.y, below.z))
                    }
                }
            }
        }
        return triggered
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
}
