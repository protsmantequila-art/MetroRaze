import Foundation
import Metal
import simd

final class VoxelWorld {
    let sizeX = Int(MR_WORLD_X)
    let sizeY = Int(MR_WORLD_Y)
    let sizeZ = Int(MR_WORLD_Z)
    let brick = Int(MR_BRICK)

    private(set) var voxels: [UInt8]
    private(set) var coarse: [UInt8]
    private(set) var hp: [UInt16]
    let art: ArtCatalog

    private var dirtyBricks = Set<Int>()
    var destroyedCount: Int = 0
    var totalSolidAtStart: Int = 0

    init(art: ArtCatalog) {
        self.art = art
        let count = Int(MR_WORLD_X * MR_WORLD_Y * MR_WORLD_Z)
        voxels = [UInt8](repeating: 0, count: count)
        hp = [UInt16](repeating: 0, count: count)
        coarse = [UInt8](repeating: 0, count: Int(MR_COARSE_X * MR_COARSE_Y * MR_COARSE_Z))
    }

    @inline(__always)
    func index(_ x: Int, _ y: Int, _ z: Int) -> Int {
        return (y * sizeZ + z) * sizeX + x
    }

    @inline(__always)
    func inBounds(_ x: Int, _ y: Int, _ z: Int) -> Bool {
        return x >= 0 && y >= 0 && z >= 0 && x < sizeX && y < sizeY && z < sizeZ
    }

    func get(_ x: Int, _ y: Int, _ z: Int) -> UInt8 {
        guard inBounds(x, y, z) else { return 0 }
        return voxels[index(x, y, z)]
    }

    func setVoxel(_ x: Int, _ y: Int, _ z: Int, _ mat: UInt8, markDirty: Bool = true) {
        guard inBounds(x, y, z) else { return }
        let i = index(x, y, z)
        let old = voxels[i]
        if old == mat { return }
        if old != 0 && mat == 0 { destroyedCount += 1 }
        voxels[i] = mat
        hp[i] = mat == 0 ? 0 : UInt16(min(art.hardness(for: mat), Float(UInt16.max)))
        if markDirty {
            let bx = x / brick
            let by = y / brick
            let bz = z / brick
            dirtyBricks.insert((by * Int(MR_COARSE_Z) + bz) * Int(MR_COARSE_X) + bx)
        }
    }

    func fillBox(minX: Int, minY: Int, minZ: Int, maxX: Int, maxY: Int, maxZ: Int, mat: UInt8) {
        let x0 = max(0, minX), x1 = min(sizeX - 1, maxX)
        let y0 = max(0, minY), y1 = min(sizeY - 1, maxY)
        let z0 = max(0, minZ), z1 = min(sizeZ - 1, maxZ)
        if x0 > x1 || y0 > y1 || z0 > z1 { return }
        for y in y0...y1 {
            for z in z0...z1 {
                for x in x0...x1 {
                    setVoxel(x, y, z, mat, markDirty: false)
                }
            }
        }
        // Mark all touched bricks dirty
        for by in (y0 / brick)...(y1 / brick) {
            for bz in (z0 / brick)...(z1 / brick) {
                for bx in (x0 / brick)...(x1 / brick) {
                    dirtyBricks.insert((by * Int(MR_COARSE_Z) + bz) * Int(MR_COARSE_X) + bx)
                }
            }
        }
    }

    func rebuildCoarseFull() {
        coarse = [UInt8](repeating: 0, count: Int(MR_COARSE_X * MR_COARSE_Y * MR_COARSE_Z))
        for y in 0..<sizeY {
            for z in 0..<sizeZ {
                for x in 0..<sizeX {
                    if voxels[index(x, y, z)] != 0 {
                        let bx = x / brick
                        let by = y / brick
                        let bz = z / brick
                        coarse[(by * Int(MR_COARSE_Z) + bz) * Int(MR_COARSE_X) + bx] = 1
                    }
                }
            }
        }
        dirtyBricks.removeAll(keepingCapacity: true)
    }

    func rebuildDirtyCoarse() {
        let bricks = dirtyBricks
        dirtyBricks.removeAll(keepingCapacity: true)
        for key in bricks {
            let bx = key % Int(MR_COARSE_X)
            let tmp = key / Int(MR_COARSE_X)
            let bz = tmp % Int(MR_COARSE_Z)
            let by = tmp / Int(MR_COARSE_Z)
            var occ: UInt8 = 0
            let x0 = bx * brick, y0 = by * brick, z0 = bz * brick
            outer: for y in y0..<(y0 + brick) {
                for z in z0..<(z0 + brick) {
                    for x in x0..<(x0 + brick) {
                        if inBounds(x, y, z), voxels[index(x, y, z)] != 0 {
                            occ = 1
                            break outer
                        }
                    }
                }
            }
            coarse[key] = occ
        }
    }

    func generateCity() {
        // Bedrock + water + road base
        fillBox(minX: 0, minY: 0, minZ: 0, maxX: sizeX - 1, maxY: 1, maxZ: sizeZ - 1, mat: UInt8(MR_MAT_BEDROCK))
        let sea = Int(art.seaLevel)
        fillBox(minX: 0, minY: 2, minZ: 0, maxX: sizeX - 1, maxY: sea, maxZ: sizeZ - 1, mat: UInt8(MR_MAT_WATER))
        let roadY = art.city.coordinateSystem?.roadBaseY ?? 4

        for zone in art.city.zones {
            generateZone(zone, roadY: roadY)
        }
        // Ensure road network skeleton
        stampRoads(roadY: roadY)
        rebuildCoarseFull()
        totalSolidAtStart = voxels.reduce(0) { $0 + ($1 != 0 && $1 != UInt8(MR_MAT_WATER) && $1 != UInt8(MR_MAT_BEDROCK) ? 1 : 0) }
    }

    private func generateZone(_ zone: CityZone, roadY: Int) {
        let b = zone.bounds
        let mats = zone.materialIds ?? [3, 4, 5, 6]
        switch zone.id {
        case "central_river":
            fillBox(minX: b.min[0], minY: 0, minZ: b.min[2],
                    maxX: b.max[0], maxY: max(b.max[1], Int(art.seaLevel)), maxZ: b.max[2],
                    mat: UInt8(MR_MAT_WATER))
        case "cross_river_bridge_viaduct":
            stampBridge(bounds: b)
        case "cbd_skyscrapers":
            stampCBD(zone: zone, roadY: roadY)
        case "commercial_district":
            stampCommercial(bounds: b, roadY: roadY, mats: mats)
        case "industrial_fuel_depot":
            stampIndustrial(bounds: b, roadY: roadY)
        case "airport_runway_apron":
            stampAirport(bounds: b, roadY: roadY)
        case "tank_boulevard":
            stampBoulevard(bounds: b, roadY: roadY)
        case "harbor_park":
            stampPark(bounds: b, roadY: roadY)
        case "south_bay_docks":
            stampDocks(bounds: b, roadY: roadY)
        default:
            stampCommercial(bounds: b, roadY: roadY, mats: mats)
        }
    }

    private func stampRoads(roadY: Int) {
        // Cross city arteries
        fillBox(minX: 0, minY: roadY, minZ: 248, maxX: sizeX - 1, maxY: roadY, maxZ: 255, mat: UInt8(MR_MAT_ASPHALT))
        fillBox(minX: 248, minY: roadY, minZ: 0, maxX: 255, maxY: roadY, maxZ: sizeZ - 1, mat: UInt8(MR_MAT_ASPHALT))
        // Sidewalks
        fillBox(minX: 0, minY: roadY, minZ: 246, maxX: sizeX - 1, maxY: roadY, maxZ: 247, mat: UInt8(MR_MAT_SIDEWALK))
        fillBox(minX: 0, minY: roadY, minZ: 256, maxX: sizeX - 1, maxY: roadY, maxZ: 257, mat: UInt8(MR_MAT_SIDEWALK))
    }

    private func stampCBD(zone: CityZone, roadY: Int) {
        let b = zone.bounds
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_ASPHALT))
        let towers = zone.towers ?? []
        if towers.isEmpty {
            // Deterministic procedural towers across CBD footprint
            var seed: UInt64 = 0xC0FFEE
            for gz in stride(from: b.min[2] + 8, through: b.max[2] - 16, by: 18) {
                for gx in stride(from: b.min[0] + 8, through: b.max[0] - 16, by: 16) {
                    seed = seed &* 6364136223846793005 &+ 1
                    let h = 40 + Int(seed % 70)
                    stampTower(x: gx, z: gz, w: 10, d: 10, height: h, roadY: roadY)
                }
            }
        } else {
            for (idx, t) in towers.enumerated() {
                if let tb = t.bounds {
                    let w = max(tb.max[0] - tb.min[0], 8)
                    let d = max(tb.max[2] - tb.min[2], 8)
                    let h = Int(t.heightMeters ?? Float(tb.max[1] - tb.min[1]))
                    stampTower(x: tb.min[0], z: tb.min[2], w: w, d: d, height: max(h, 20), roadY: roadY)
                } else {
                    let x = b.min[0] + 10 + idx * 16
                    let z = b.min[2] + 10
                    stampTower(x: x, z: z, w: 12, d: 12, height: 60, roadY: roadY)
                }
            }
        }
    }

    private func stampTower(x: Int, z: Int, w: Int, d: Int, height: Int, roadY: Int) {
        let h = min(height, sizeY - roadY - 2)
        // Core
        fillBox(minX: x + w/2 - 1, minY: roadY + 1, minZ: z + d/2 - 1,
                maxX: x + w/2 + 1, maxY: roadY + h, maxZ: z + d/2 + 1, mat: UInt8(MR_MAT_STEEL))
        // Floors + glass facade
        for y in stride(from: roadY + 1, through: roadY + h, by: 4) {
            fillBox(minX: x, minY: y, minZ: z, maxX: x + w, maxY: y, maxZ: z + d, mat: UInt8(MR_MAT_CONCRETE))
        }
        fillBox(minX: x, minY: roadY + 1, minZ: z, maxX: x, maxY: roadY + h, maxZ: z + d, mat: UInt8(MR_MAT_GLASS))
        fillBox(minX: x + w, minY: roadY + 1, minZ: z, maxX: x + w, maxY: roadY + h, maxZ: z + d, mat: UInt8(MR_MAT_GLASS))
        fillBox(minX: x, minY: roadY + 1, minZ: z, maxX: x + w, maxY: roadY + h, maxZ: z, mat: UInt8(MR_MAT_GLASS))
        fillBox(minX: x, minY: roadY + 1, minZ: z + d, maxX: x + w, maxY: roadY + h, maxZ: z + d, mat: UInt8(MR_MAT_GLASS))
        // Roof pad + HVAC
        fillBox(minX: x, minY: roadY + h, minZ: z, maxX: x + w, maxY: roadY + h, maxZ: z + d, mat: UInt8(MR_MAT_CONCRETE))
        fillBox(minX: x + 2, minY: roadY + h + 1, minZ: z + 2, maxX: x + w - 2, maxY: roadY + h + 2, maxZ: z + d - 2, mat: UInt8(MR_MAT_HVAC))
        // Neon band
        if h > 50 {
            fillBox(minX: x, minY: roadY + h - 6, minZ: z, maxX: x + w, maxY: roadY + h - 5, maxZ: z, mat: UInt8(MR_MAT_NEON))
        }
    }

    private func stampCommercial(bounds b: CityBounds, roadY: Int, mats: [Int]) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_SIDEWALK))
        var i = 0
        for z in stride(from: b.min[2] + 4, through: b.max[2] - 10, by: 14) {
            for x in stride(from: b.min[0] + 4, through: b.max[0] - 10, by: 12) {
                let h = 8 + (i % 5) * 4
                let mat = UInt8(mats[i % mats.count])
                fillBox(minX: x, minY: roadY + 1, minZ: z, maxX: x + 8, maxY: roadY + h, maxZ: z + 8, mat: mat == 0 ? UInt8(MR_MAT_BRICK) : mat)
                if i % 3 == 0 {
                    fillBox(minX: x, minY: roadY + h - 1, minZ: z, maxX: x + 8, maxY: roadY + h - 1, maxZ: z, mat: UInt8(MR_MAT_NEON))
                }
                i += 1
            }
        }
    }

    private func stampIndustrial(bounds b: CityBounds, roadY: Int) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_ASPHALT))
        // 10 fuel tanks in a grid — explosive hotspots
        var n = 0
        for z in stride(from: b.min[2] + 12, through: b.max[2] - 20, by: 28) {
            for x in stride(from: b.min[0] + 12, through: b.max[0] - 20, by: 28) where n < 10 {
                stampTank(cx: x + 6, cz: z + 6, roadY: roadY, radius: 5, height: 14)
                n += 1
            }
        }
        // Pipelines
        fillBox(minX: b.min[0] + 4, minY: roadY + 2, minZ: b.min[2] + 20,
                maxX: b.max[0] - 4, maxY: roadY + 3, maxZ: b.min[2] + 21, mat: UInt8(MR_MAT_STEEL))
    }

    private func stampTank(cx: Int, cz: Int, roadY: Int, radius: Int, height: Int) {
        for y in roadY...(roadY + height) {
            for z in (cz - radius)...(cz + radius) {
                for x in (cx - radius)...(cx + radius) {
                    let dx = x - cx, dz = z - cz
                    if dx * dx + dz * dz <= radius * radius {
                        let edge = dx * dx + dz * dz >= (radius - 1) * (radius - 1)
                        setVoxel(x, y, z, edge || y == roadY || y == roadY + height ? UInt8(MR_MAT_GASTANK) : UInt8(MR_MAT_OILDRUM), markDirty: false)
                    }
                }
            }
        }
        dirtyBricks.insert(((roadY / brick) * Int(MR_COARSE_Z) + (cz / brick)) * Int(MR_COARSE_X) + (cx / brick))
    }

    private func stampAirport(bounds b: CityBounds, roadY: Int) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_ASPHALT))
        // Runway strip ~234m (art: 234m clearance)
        let rx0 = b.min[0] + 20
        let rx1 = min(b.max[0] - 10, rx0 + 40)
        let rz0 = b.min[2] + 20
        let rz1 = min(b.max[2] - 10, rz0 + 234)
        fillBox(minX: rx0, minY: roadY, minZ: rz0, maxX: rx1, maxY: roadY, maxZ: rz1, mat: UInt8(MR_MAT_ASPHALT))
        // Runway markings
        for z in stride(from: rz0 + 4, through: rz1 - 4, by: 12) {
            fillBox(minX: (rx0 + rx1) / 2 - 1, minY: roadY, minZ: z, maxX: (rx0 + rx1) / 2 + 1, maxY: roadY, maxZ: z + 4, mat: UInt8(MR_MAT_SIDEWALK))
        }
        // Hangar + tower
        fillBox(minX: rx1 + 8, minY: roadY + 1, minZ: rz0 + 20, maxX: rx1 + 28, maxY: roadY + 12, maxZ: rz0 + 50, mat: UInt8(MR_MAT_STEEL))
        fillBox(minX: rx1 + 12, minY: roadY + 1, minZ: rz0 + 60, maxX: rx1 + 18, maxY: roadY + 28, maxZ: rz0 + 66, mat: UInt8(MR_MAT_CONCRETE))
    }

    private func stampBoulevard(bounds b: CityBounds, roadY: Int) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_ASPHALT))
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.min[0] + 1, maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_SIDEWALK))
        fillBox(minX: b.max[0] - 1, minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_SIDEWALK))
    }

    private func stampPark(bounds b: CityBounds, roadY: Int) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_GRASS))
        for z in stride(from: b.min[2] + 6, through: b.max[2] - 6, by: 10) {
            for x in stride(from: b.min[0] + 6, through: b.max[0] - 6, by: 10) {
                fillBox(minX: x, minY: roadY + 1, minZ: z, maxX: x, maxY: roadY + 5, maxZ: z, mat: UInt8(MR_MAT_WOOD))
                fillBox(minX: x - 1, minY: roadY + 5, minZ: z - 1, maxX: x + 1, maxY: roadY + 7, maxZ: z + 1, mat: UInt8(MR_MAT_GRASS))
            }
        }
    }

    private func stampDocks(bounds b: CityBounds, roadY: Int) {
        fillBox(minX: b.min[0], minY: roadY, minZ: b.min[2], maxX: b.max[0], maxY: roadY, maxZ: b.max[2], mat: UInt8(MR_MAT_WOOD))
        for x in stride(from: b.min[0] + 8, through: b.max[0] - 12, by: 20) {
            fillBox(minX: x, minY: roadY + 1, minZ: b.min[2] + 8, maxX: x + 10, maxY: roadY + 10, maxZ: b.min[2] + 24, mat: UInt8(MR_MAT_STEEL))
        }
    }

    private func stampBridge(bounds b: CityBounds) {
        let deckY = 18
        fillBox(minX: b.min[0], minY: deckY, minZ: b.min[2], maxX: b.max[0], maxY: deckY + 1, maxZ: b.max[2], mat: UInt8(MR_MAT_ASPHALT))
        // Piers
        for z in stride(from: b.min[2] + 10, through: b.max[2] - 10, by: 24) {
            fillBox(minX: (b.min[0] + b.max[0]) / 2 - 2, minY: 2, minZ: z,
                    maxX: (b.min[0] + b.max[0]) / 2 + 2, maxY: deckY, maxZ: z + 4, mat: UInt8(MR_MAT_VIADUCT))
        }
        // Cable towers
        let midZ = (b.min[2] + b.max[2]) / 2
        fillBox(minX: (b.min[0] + b.max[0]) / 2 - 3, minY: deckY, minZ: midZ - 2,
                maxX: (b.min[0] + b.max[0]) / 2 + 3, maxY: min(deckY + 55, sizeY - 1), maxZ: midZ + 2, mat: UInt8(MR_MAT_STEEL))
        // Streetlights
        for z in stride(from: b.min[2] + 4, through: b.max[2] - 4, by: 16) {
            setVoxel(b.min[0] + 1, deckY + 2, z, UInt8(MR_MAT_STREETLIGHT))
            setVoxel(b.max[0] - 1, deckY + 2, z, UInt8(MR_MAT_STREETLIGHT))
        }
    }

    /// Spherical dig with hardness. Returns list of explosive cells triggered.
    @discardableResult
    func digSphere(center: SIMD3<Float>, radius: Float, damage: Float) -> [SIMD3<Int>] {
        var triggered: [SIMD3<Int>] = []
        let r = Int(ceil(radius))
        let cx = Int(center.x), cy = Int(center.y), cz = Int(center.z)
        let r2 = radius * radius
        for y in (cy - r)...(cy + r) {
            for z in (cz - r)...(cz + r) {
                for x in (cx - r)...(cx + r) {
                    guard inBounds(x, y, z) else { continue }
                    let dx = Float(x) + 0.5 - center.x
                    let dy = Float(y) + 0.5 - center.y
                    let dz = Float(z) + 0.5 - center.z
                    let d2 = dx * dx + dy * dy + dz * dz
                    if d2 > r2 { continue }
                    let i = index(x, y, z)
                    let mat = voxels[i]
                    if mat == 0 || mat == UInt8(MR_MAT_BEDROCK) { continue }
                    let falloff = 1.0 - sqrt(d2) / max(radius, 0.01)
                    var h = Float(hp[i])
                    if h <= 0 { h = art.hardness(for: mat) }
                    h -= damage * falloff
                    if h <= 0 {
                        if art.isExplosive(mat) || mat == UInt8(MR_MAT_OILDRUM) || mat == UInt8(MR_MAT_GASTANK) {
                            triggered.append(SIMD3(x, y, z))
                        }
                        let scorch = (y <= Int(art.seaLevel) + 2) ? UInt8(MR_MAT_SCORCH) : UInt8(0)
                        setVoxel(x, y, z, scorch)
                    } else {
                        hp[i] = UInt16(h)
                    }
                }
            }
        }
        return triggered
    }

    func digRay(origin: SIMD3<Float>, direction: SIMD3<Float>, maxDist: Float, radius: Float, damagePerMeter: Float, dt: Float) {
        let steps = Int(maxDist / 0.5)
        let dir = simd_normalize(direction)
        for s in 0..<steps {
            let p = origin + dir * (Float(s) * 0.5)
            _ = digSphere(center: p, radius: radius, damage: damagePerMeter * dt)
        }
    }

    struct GPUUpload {
        let voxelBytes: UnsafeRawPointer
        let voxelCount: Int
        let coarseBytes: UnsafeRawPointer
        let coarseCount: Int
        let dirtyBrickKeys: [Int]
    }

    func prepareFullUpload() -> (voxels: [UInt8], coarse: [UInt8]) {
        rebuildDirtyCoarse()
        return (voxels, coarse)
    }

    func consumeDirtyBrickKeys() -> [Int] {
        rebuildDirtyCoarse()
        // After rebuildDirtyCoarse the set is cleared; track via return of previous — so call differently.
        return []
    }

    func takeDirtyBricksAndRebuild() -> [Int] {
        let keys = Array(dirtyBricks)
        rebuildDirtyCoarse()
        return keys
    }

    var destructionRatio: Float {
        guard totalSolidAtStart > 0 else { return 0 }
        return Float(destroyedCount) / Float(totalSolidAtStart)
    }
}
