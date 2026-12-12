import Foundation
#if canImport(simd)
import simd
#endif

/// Deterministic v2.0 city builder: road network + the 12 archetypes of
/// /workspace/metro-raze-art/architecture-upgrade.json, laid out on the bounds of city-spec.json.
/// All buildings start at y = 5 (top of the road layer y = 4). Water is carved as open columns
/// (bedrock only) and flagged in `world.waterColumns` for the analytic water plane.
final class CityGenerator {
    private let w: VoxelWorld
    private var rng: UInt64 = 0x5EED_2026_0002

    // material shorthands
    private let AIR: UInt8 = 0
    private let ASPHALT = UInt8(MR_MAT_ASPHALT)
    private let SIDEWALK = UInt8(MR_MAT_SIDEWALK)
    private let CONCRETE = UInt8(MR_MAT_CONCRETE)
    private let GLASS = UInt8(MR_MAT_GLASS)
    /// GL-8: vehicle windows, bus shelters, aircraft glazing use plain glass (no window grid / interior).
    private let GLASS_PLAIN_M = UInt8(MR_MAT_GLASS_PLAIN)
    private let STEEL = UInt8(MR_MAT_STEEL)
    private let BRICK = UInt8(MR_MAT_BRICK)
    private let OFFICE = UInt8(MR_MAT_OFFICE)
    private let NEON = UInt8(MR_MAT_NEON)
    private let WOOD = UInt8(MR_MAT_WOOD)
    private let HVAC = UInt8(MR_MAT_HVAC)
    private let GRASS = UInt8(MR_MAT_GRASS)
    private let VIADUCT = UInt8(MR_MAT_VIADUCT)
    private let OILDRUM = UInt8(MR_MAT_OILDRUM)
    private let GASTANK = UInt8(MR_MAT_GASTANK)
    private let STREETLIGHT = UInt8(MR_MAT_STREETLIGHT)
    private let BEDROCK = UInt8(MR_MAT_BEDROCK)
    private let RED = UInt8(MR_MAT_PAINT_RED)
    private let BLUE = UInt8(MR_MAT_PAINT_BLUE)
    private let YELLOW = UInt8(MR_MAT_PAINT_YELLOW)
    private let WHITE = UInt8(MR_MAT_PAINT_WHITE)
    private let GREEN = UInt8(MR_MAT_PAINT_GREEN)
    private let FOLIAGE = UInt8(MR_MAT_FOLIAGE)
    private let CYAN = UInt8(MR_MAT_NEON_CYAN)
    private let LAMP = UInt8(MR_MAT_LAMP_WARM)
    private let NEONRED = UInt8(MR_MAT_NEON_RED)
    private let EARTH = UInt8(MR_MAT_EARTH)

    private let G = Int(MR_GROUND_Y)   // 4
    private let B = Int(MR_GROUND_Y) + 1  // first building voxel (5)

    /// Areas that must stay clear (spawns, intersections) — props skip them.
    private var reserved: [SIMD4<Int>] = []

    init(world: VoxelWorld) {
        self.w = world
    }

    // MARK: - RNG

    private func next() -> UInt64 {
        rng &+= 0x9E3779B97F4A7C15
        var z = rng
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    private func rand() -> Float { Float(next() % 1_000_000) / 1_000_000 }
    private func randInt(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }

    // MARK: - Primitives

    private func box(_ x0: Int, _ y0: Int, _ z0: Int, _ x1: Int, _ y1: Int, _ z1: Int, _ m: UInt8) {
        w.fillBox(minX: min(x0, x1), minY: min(y0, y1), minZ: min(z0, z1),
                  maxX: max(x0, x1), maxY: max(y0, y1), maxZ: max(z0, z1), mat: m)
    }

    private func put(_ x: Int, _ y: Int, _ z: Int, _ m: UInt8) { w.put(x, y, z, m) }

    private func get(_ x: Int, _ y: Int, _ z: Int) -> UInt8 { w.get(x, y, z) }

    /// Hollow rectangular shell (walls only) on a footprint.
    private func walls(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int, _ y0: Int, _ y1: Int, _ m: UInt8) {
        box(x0, y0, z0, x1, y1, z0, m)
        box(x0, y0, z1, x1, y1, z1, m)
        box(x0, y0, z0, x0, y1, z1, m)
        box(x1, y0, z0, x1, y1, z1, m)
    }

    private func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ m: UInt8, thick: Int = 0) {
        let d = b - a
        let n = max(1, Int(ceil(max(abs(d.x), max(abs(d.y), abs(d.z))) * 1.5)))
        for i in 0...n {
            let p = a + d * (Float(i) / Float(n))
            let x = Int(floor(p.x)), y = Int(floor(p.y)), z = Int(floor(p.z))
            if thick == 0 { put(x, y, z, m) } else { box(x, y, z, x + thick, y + thick, z + thick, m) }
        }
    }

    private func cylinder(cx: Float, cz: Float, r: Float, y0: Int, y1: Int, _ m: UInt8, shell: Float = 0) {
        let ri = Int(ceil(r))
        let x0 = Int(floor(cx)) - ri, x1 = Int(floor(cx)) + ri
        let z0 = Int(floor(cz)) - ri, z1 = Int(floor(cz)) + ri
        for z in z0...z1 {
            for x in x0...x1 {
                let dx = Float(x) + 0.5 - cx, dz = Float(z) + 0.5 - cz
                let d = sqrt(dx * dx + dz * dz)
                if d > r { continue }
                if shell > 0 && d < r - shell { continue }
                box(x, y0, z, x, y1, z, m)
            }
        }
    }

    private func sphere(cx: Float, cy: Float, cz: Float, r: Float, _ m: UInt8, shell: Float = 0) {
        let ri = Int(ceil(r))
        for z in (Int(cz) - ri)...(Int(cz) + ri) {
            for y in (Int(cy) - ri)...(Int(cy) + ri) {
                for x in (Int(cx) - ri)...(Int(cx) + ri) {
                    let dx = Float(x) + 0.5 - cx, dy = Float(y) + 0.5 - cy, dz = Float(z) + 0.5 - cz
                    let d = sqrt(dx * dx + dy * dy + dz * dz)
                    if d > r { continue }
                    if shell > 0 && d < r - shell { continue }
                    put(x, y, z, m)
                }
            }
        }
    }

    private func footprint(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int) {
        w.footprints.append(SIMD4<Int32>(Int32(x0), Int32(z0), Int32(x1), Int32(z1)))
    }

    private func isReserved(_ x: Int, _ z: Int) -> Bool {
        for r in reserved where x >= r.x && x <= r.z && z >= r.y && z <= r.w { return true }
        return false
    }

    private func waterColumn(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int) {
        for z in max(0, z0)...min(w.sizeZ - 1, z1) {
            for x in max(0, x0)...min(w.sizeX - 1, x1) {
                w.waterColumns[z * w.sizeX + x] = 1
            }
        }
        box(x0, 2, z0, x1, G, z1, AIR)
    }

    // MARK: - Entry point

    func generate() {
        reserved = [
            SIMD4(194, 166, 207, 179),   // on-foot spawn (200.5, 172.5)
            SIMD4(246, 318, 265, 345),   // tank spawn (255.5, 330.5)
            SIMD4(470, 266, 493, 300),   // jet spawn on the runway
        ]
        baseTerrain()
        water()
        roads()
        riverEmbankment()
        perimeterPromenade()
        cbd()
        bridgeViaduct()
        commercialDistrict()
        industrial()
        airport()
        tankBoulevard()
        harborPark()
        docks()
        crosswalks()
        streetscape()
        w.rebuildWaterMask()
        w.rebuildCoarseFull()
        w.totalSolidAtStart = w.countSolidAboveGround()
        w.removedSinceLastCheck.removeAll()
        w.destroyedCount = 0
    }

    // MARK: - Terrain / water / roads

    private func baseTerrain() {
        box(0, 0, 0, 511, 1, 511, BEDROCK)
        box(0, 2, 0, 511, 3, 511, EARTH)
        box(0, G, 0, 511, G, 511, SIDEWALK)
        box(0, G, 256, 223, G, 350, GRASS)                 // harbor park lawn
        box(344, G, 24, 503, G, 183, ASPHALT)              // depot yard
        box(296, G, 260, 511, G, 511, CONCRETE)            // airport apron
        box(0, G, 356, 215, G, 500, CONCRETE)              // dock quay
        box(228, G, 400, 241, G, 511, GRASS)               // boulevard greenbelts
        box(270, G, 400, 283, G, 511, GRASS)
    }

    private func water() {
        waterColumn(0, 200, 511, 243)                       // central river
        waterColumn(0, 501, 215, 511)                       // south bay inlet at the docks
        // park pond (rounded rectangle 120..175 x 276..315)
        for z in 276...315 {
            for x in 120...175 {
                let dx = max(0, max(124 - x, x - 171)), dz = max(0, max(280 - z, z - 311))
                if dx * dx + dz * dz <= 16 { waterColumn(x, z, x, z) }
            }
        }
    }

    private struct RoadDef { let x0: Int; let z0: Int; let x1: Int; let z1: Int }

    private let roadDefs: [RoadDef] = [
        RoadDef(x0: 0, z0: 184, x1: 511, z1: 199),
        RoadDef(x0: 0, z0: 244, x1: 511, z1: 255),
        RoadDef(x0: 248, z0: 58, x1: 263, z1: 183),
        RoadDef(x0: 242, z0: 260, x1: 269, z1: 511),
        RoadDef(x0: 8, z0: 100, x1: 167, z1: 111),
        RoadDef(x0: 80, z0: 24, x1: 91, z1: 183),
        RoadDef(x0: 344, z0: 110, x1: 503, z1: 121),
        RoadDef(x0: 288, z0: 260, x1: 295, z1: 511),
    ]

    private func roads() {
        if let specRoads = w.art.city.roads, !specRoads.isEmpty {
            for r in specRoads {
                box(r.bounds.min[0], G, r.bounds.min[2], r.bounds.max[0], G, r.bounds.max[2], ASPHALT)
            }
        } else {
            for r in roadDefs { box(r.x0, G, r.z0, r.x1, G, r.z1, ASPHALT) }
        }
        // the river has no road surface (bridges only)
        box(0, 2, 200, 511, G, 243, AIR)
    }

    private func riverEmbankment() {
        // low concrete parapet + steel rail on both banks, open under the bridge
        for x in 0...511 {
            if x >= 228 && x <= 283 { continue }
            put(x, B, 199, CONCRETE)
            put(x, B, 244, CONCRETE)
            if x % 4 == 0 { put(x, B + 1, 199, STEEL); put(x, B + 1, 244, STEEL) }
        }
        // quay walls below the parapet (visible from the water)
        box(0, 2, 199, 511, 3, 199, CONCRETE)
        box(0, 2, 244, 511, 3, 244, CONCRETE)
    }

    private func perimeterPromenade() {
        box(0, G, 0, 511, G, 23, SIDEWALK)
        for x in 0...511 {
            put(x, B, 0, CONCRETE)
            if x % 3 == 0 { put(x, B + 1, 0, STEEL) }
        }
        for x in stride(from: 6, to: 506, by: 16) { streetLamp(x, 3, facing: SIMD2(0, 1)) }
        for x in stride(from: 14, to: 506, by: 24) { tree(x, 12, h: 5) }
        for x in stride(from: 22, to: 500, by: 32) { bench(x, 7, alongX: true) }
        // east / west shore strips
        for z in 24...183 {
            put(0, B, z, CONCRETE); put(511, B, z, CONCRETE)
            if z % 3 == 0 { put(0, B + 1, z, STEEL); put(511, B + 1, z, STEEL) }
        }
    }

    private func crosswalks() {
        // zebra crosswalks: sidewalk material painted inside the road rect (shader draws bars)
        func zebraZ(_ x0: Int, _ x1: Int, _ z0: Int, _ z1: Int) { box(x0, G, z0, x1, G, z1, SIDEWALK) }
        zebraZ(248, 263, 178, 181)      // cbd avenue at riverside north
        zebraZ(248, 263, 60, 63)        // cbd avenue north end
        zebraZ(242, 269, 262, 265)      // boulevard at riverside south
        zebraZ(242, 269, 404, 407)      // boulevard mid
        zebraZ(80, 91, 94, 97)          // cross street north of neon street
        zebraZ(80, 91, 114, 117)
        zebraZ(74, 77, 100, 111)        // neon street west of the cross street
        zebraZ(94, 97, 100, 111)
        zebraZ(240, 243, 184, 199)      // riverside north, west of the avenue
        zebraZ(268, 271, 184, 199)
        zebraZ(288, 295, 262, 265)      // airport access road
    }

    // MARK: - Street props

    private func streetLamp(_ x: Int, _ z: Int, facing: SIMD2<Int>, h: Int = 6, baseY: Int? = nil) {
        let y0 = baseY ?? B
        box(x, y0, z, x, y0 + h - 1, z, STEEL)
        put(x + facing.x, y0 + h - 1, z + facing.y, STEEL)
        put(x + facing.x, y0 + h - 2, z + facing.y, STREETLIGHT)
    }

    private func tree(_ x: Int, _ z: Int, h: Int, baseY: Int? = nil) {
        let y0 = baseY ?? B
        box(x, y0, z, x, y0 + h - 1, z, WOOD)
        let r: Float = h >= 6 ? 2.6 : 2.0
        sphere(cx: Float(x) + 0.5, cy: Float(y0 + h) + 0.5, cz: Float(z) + 0.5, r: r, FOLIAGE)
    }

    private func bench(_ x: Int, _ z: Int, alongX: Bool) {
        if alongX { box(x, B, z, x + 2, B, z, WOOD) } else { box(x, B, z, x, B, z + 2, WOOD) }
    }

    private func car(_ x: Int, _ z: Int, alongZ: Bool, taxi: Bool) {
        let palette: [UInt8] = [RED, BLUE, WHITE, STEEL, GREEN]
        let body = taxi ? YELLOW : palette[randInt(palette.count)]
        if alongZ {
            box(x, B, z, x + 1, B, z + 3, body)
            box(x, B + 1, z + 1, x + 1, B + 1, z + 2, GLASS_PLAIN_M)
        } else {
            box(x, B, z, x + 3, B, z + 1, body)
            box(x + 1, B + 1, z, x + 2, B + 1, z + 1, GLASS_PLAIN_M)
        }
    }

    private func busShelter(_ x: Int, _ z: Int, alongX: Bool) {
        if alongX {
            box(x, B, z, x + 5, B + 2, z, GLASS_PLAIN_M)
            box(x, B + 3, z, x + 5, B + 3, z + 2, STEEL)
            put(x, B, z + 2, STEEL); put(x + 5, B, z + 2, STEEL)
            put(x, B + 1, z + 2, STEEL); put(x + 5, B + 1, z + 2, STEEL)
            put(x, B + 2, z + 2, STEEL); put(x + 5, B + 2, z + 2, STEEL)
            box(x + 1, B, z + 1, x + 4, B, z + 1, WOOD)
            put(x + 5, B + 2, z, LAMP)
        } else {
            box(x, B, z, x, B + 2, z + 5, GLASS_PLAIN_M)
            box(x, B + 3, z, x + 2, B + 3, z + 5, STEEL)
            box(x + 2, B, z, x + 2, B + 2, z, STEEL); box(x + 2, B, z + 5, x + 2, B + 2, z + 5, STEEL)
            box(x + 1, B, z + 1, x + 1, B, z + 4, WOOD)
            put(x, B + 2, z + 5, LAMP)
        }
    }

    private func trafficSignal(_ x: Int, _ z: Int) {
        box(x, B, z, x, B + 4, z, STEEL)
        put(x, B + 5, z, NEONRED)
        put(x, B + 4, z, STEEL)
    }

    /// Is a small area free above ground (props must not intersect buildings / water / roads)?
    private func free(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int, height: Int = 3) -> Bool {
        for z in z0...z1 {
            for x in x0...x1 {
                if !w.inBounds(x, G, z) { return false }
                if isReserved(x, z) || w.isWaterColumn(x, z) { return false }
                let s = get(x, G, z)
                if s != SIDEWALK && s != GRASS && s != CONCRETE { return false }
                for y in B..<(B + height) where get(x, y, z) != 0 { return false }
            }
        }
        return true
    }

    private func streetscape() {
        // Spacing from architecture-upgrade.json roadStreetscape: trees 8, lamps 16 staggered,
        // parked cars along the kerb, a bus shelter per long block, signals at intersections.
        var carCount = 0
        for (ri, r) in roadDefs.enumerated() {
            let alongZ = (r.z1 - r.z0) > (r.x1 - r.x0)
            let length = alongZ ? (r.z1 - r.z0) : (r.x1 - r.x0)
            for side in 0..<2 {
                var s = 4
                while s < length - 4 {
                    let a = alongZ ? r.z0 + s : r.x0 + s
                    // lamp positions (1 m outside the kerb)
                    let off = side == 0 ? -2 : 2
                    let lx = alongZ ? (side == 0 ? r.x0 - 2 : r.x1 + 2) : a
                    let lz = alongZ ? a : (side == 0 ? r.z0 - 2 : r.z1 + 2)
                    let stagger = (side == 0) ? 0 : 8
                    if (s + stagger) % 16 == 0 && free(lx, lz, lx, lz, height: 7) {
                        let face = alongZ ? SIMD2<Int>(side == 0 ? 1 : -1, 0) : SIMD2<Int>(0, side == 0 ? 1 : -1)
                        streetLamp(lx, lz, facing: face)
                    } else if s % 8 == 4 {
                        let tx = alongZ ? lx + (side == 0 ? -1 : 1) : lx
                        let tz = alongZ ? lz : lz + (side == 0 ? -1 : 1)
                        if free(tx - 2, tz - 2, tx + 2, tz + 2, height: 8) { tree(tx, tz, h: 5 + randInt(2)) }
                    }
                    if s % 40 == 20 && ri != 3 {
                        let bx = alongZ ? (side == 0 ? r.x0 - 5 : r.x1 + 3) : a
                        let bz = alongZ ? a : (side == 0 ? r.z0 - 5 : r.z1 + 3)
                        if alongZ {
                            if free(bx, bz, bx + 2, bz + 5, height: 4) { busShelter(bx + (side == 0 ? 2 : 0), bz, alongX: false) }
                        } else {
                            if free(bx, bz, bx + 5, bz + 2, height: 4) { busShelter(bx, bz + (side == 0 ? 2 : 0), alongX: true) }
                        }
                    }
                    _ = off
                    s += 4
                }
            }
            // parked cars on the kerb lane (not on the tank boulevard or airport road)
            if ri == 0 || ri == 1 || ri == 2 || ri == 4 || ri == 5 || ri == 6 {
                var s = 10
                while s < length - 10 {
                    if randInt(3) != 0 {
                        let taxi = carCount % 5 == 4
                        if alongZ {
                            let x = randInt(2) == 0 ? r.x0 : r.x1 - 1
                            if !isReserved(x, r.z0 + s) && get(x, B, r.z0 + s) == 0 && get(x, G, r.z0 + s) == ASPHALT {
                                car(x, r.z0 + s, alongZ: true, taxi: taxi); carCount += 1
                            }
                        } else {
                            let z = randInt(2) == 0 ? r.z0 : r.z1 - 1
                            if !isReserved(r.x0 + s, z) && get(r.x0 + s, B, z) == 0 && get(r.x0 + s, G, z) == ASPHALT
                                && !w.isWaterColumn(r.x0 + s, z) {
                                car(r.x0 + s, z, alongZ: false, taxi: taxi); carCount += 1
                            }
                        }
                    }
                    s += 9
                }
            }
        }
        // traffic signals at the main intersections
        for p in [SIMD2(246, 182), SIMD2(265, 182), SIMD2(240, 257), SIMD2(271, 257),
                  SIMD2(78, 98), SIMD2(93, 113), SIMD2(286, 258)] where free(p.x, p.y, p.x, p.y, height: 6) {
            trafficSignal(p.x, p.y)
        }
    }

    // MARK: - CBD

    private enum TowerStyle { case stepped, twin, chamfer45(cut: Int), fluted, hybrid, office, officeTall }

    private func cbd() {
        box(176, G, 24, 335, G, 183, SIDEWALK)
        box(248, G, 58, 263, G, 183, ASPHALT)
        // podiums (y5..12) with arcade + neon billboards
        podium(176, 132, 243, 159)
        podium(268, 132, 335, 159)
        // staircase from the forecourt plaza to the west podium roof (8 one-voxel steps)
        for k in 0..<8 {
            box(196, B, 167 - k, 205, B + k, 167 - k, CONCRETE)
        }
        box(195, B, 160, 195, B + 8, 167, STEEL)   // side rails
        box(206, B, 160, 206, B + 8, 167, STEEL)

        let towers = w.art.city.zones.first(where: { $0.id == "cbd_skyscrapers" })?.towers ?? []
        var byId: [String: (CityBounds, Int)] = [:]
        for t in towers {
            if let id = t.id, let b = t.bounds { byId[id] = (b, Int(t.heightMeters ?? Float(b.max[1] - b.min[1]))) }
        }
        func T(_ id: String, _ fx0: Int, _ fz0: Int, _ fx1: Int, _ fz1: Int, _ fh: Int) -> (Int, Int, Int, Int, Int) {
            if let (b, h) = byId[id] { return (b.min[0], b.min[2], b.max[0], b.max[2], h) }
            return (fx0, fz0, fx1, fz1, fh)
        }
        let spire = T("cbd_tower_spire", 244, 30, 267, 53, 115)
        steppedTower(spire, spireTop: true, billboard: true)
        steppedTower(T("cbd_tower_r1b", 215, 28, 238, 51, 84), spireTop: false, billboard: true)
        steppedTower(T("cbd_tower_r2a", 180, 66, 203, 89, 90), spireTop: false, billboard: true)
        steppedTower(T("cbd_tower_r3c", 273, 104, 296, 127, 88), spireTop: false, billboard: true)
        let r2b = T("cbd_tower_r2b", 215, 66, 238, 89, 104)
        let r2c = T("cbd_tower_r2c", 273, 66, 296, 89, 98)
        twinTower(r2b)
        twinTower(r2c)
        skybridge()
        chamferTower(T("cbd_tower_r1a", 180, 28, 203, 51, 72), cut: 0, flutes: true)
        chamferTower(T("cbd_tower_r1d", 308, 28, 331, 51, 66), cut: 4, flutes: false)
        chamferTower(T("cbd_tower_r3b", 215, 104, 238, 127, 82), cut: 3, flutes: true)
        chamferTower(T("cbd_tower_r3d", 308, 104, 331, 127, 70), cut: 4, flutes: false)
        let r1c = T("cbd_tower_r1c", 273, 28, 296, 51, 78)
        officeTower(r1c, variant: 0)
        helipad(onTopOf: r1c)
        let r2d = T("cbd_tower_r2d", 308, 66, 331, 89, 60)
        officeTower(r2d, variant: 1)
        helipad(onTopOf: r2d)
        let r3a = T("cbd_tower_r3a", 180, 104, 203, 127, 66)
        officeTower(r3a, variant: 2)
        towerCrane(x: r3a.0 + 6, z: r3a.1 + 6, baseY: B + r3a.4, jibDir: SIMD2(1, 0))
        // forecourt fountain (east forecourt 288..327 x 160..183)
        fountain(cx: 307, cz: 171, small: true)
        for x in stride(from: 180, through: 332, by: 12) where !(x >= 236 && x <= 275) {
            if free(x, 176, x, 176, height: 7) { streetLamp(x, 176, facing: SIMD2(0, -1)) }
        }
    }

    private func podium(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int) {
        let top = 12
        footprint(x0, z0, x1, z1)
        // structure: roof slab + floor slab + perimeter colonnade
        box(x0, top, z0, x1, top, z1, CONCRETE)
        box(x0, B + 3, z0 + 2, x1, B + 3, z1 - 2, CONCRETE)
        walls(x0 + 2, z0 + 2, x1 - 2, z1 - 2, B, top - 1, GLASS)
        // colonnade pillars every 4 on the long faces (arcade)
        for x in stride(from: x0, through: x1, by: 4) {
            box(x, B, z0, x, top - 1, z0, CONCRETE)
            box(x, B, z1, x, top - 1, z1, CONCRETE)
        }
        for z in stride(from: z0, through: z1, by: 4) {
            box(x0, B, z, x0, top - 1, z, CONCRETE)
            box(x1, B, z, x1, top - 1, z, CONCRETE)
        }
        // spandrel band + neon billboards on the south face (towards the plaza)
        box(x0, top - 2, z1, x1, top - 1, z1, CONCRETE)
        var x = x0 + 6
        while x + 8 < x1 {
            box(x, top - 2, z1 + 1, x + 6, top - 1, z1 + 1, (x / 10) % 2 == 0 ? NEON : CYAN)
            x += 18
        }
        // rooftop parapet + HVAC
        walls(x0, z0, x1, z1, top + 1, top + 1, CONCRETE)
        box(x0 + 8, top + 1, z0 + 6, x0 + 12, top + 2, z0 + 9, HVAC)
        box(x1 - 14, top + 1, z0 + 6, x1 - 10, top + 2, z0 + 9, HVAC)
        // openings where the bridge deck meets the roof (deck x236..275 z>=160)
        if x1 >= 236 && x0 <= 243 { box(236, top + 1, z1, min(x1, 243), top + 1, z1, AIR) }
        if x0 <= 275 && x1 >= 268 { box(max(x0, 268), top + 1, z1, 275, top + 1, z1, AIR) }
        // stair landing opening on the west podium
        if x0 <= 196 && x1 >= 205 { box(196, top + 1, z1, 205, top + 1, z1, AIR) }
    }

    /// Glass curtain shell with spandrels every 4 m and ribs every `rib` voxels.
    private func curtainShell(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int, _ y0: Int, _ y1: Int,
                              rib: Int = 3, ribMat: UInt8? = nil, glass: UInt8? = nil,
                              inside: ((Int, Int) -> Bool)? = nil) {
        guard y1 >= y0 else { return }
        let gm = glass ?? GLASS
        let rm = ribMat ?? STEEL
        for z in z0...z1 {
            for x in x0...x1 {
                if let inside, !inside(x, z) { continue }
                // perimeter test (neighbour outside footprint or outside predicate)
                let edge: Bool
                if x == x0 || x == x1 || z == z0 || z == z1 {
                    edge = true
                } else if let inside {
                    edge = !inside(x - 1, z) || !inside(x + 1, z) || !inside(x, z - 1) || !inside(x, z + 1)
                } else {
                    edge = false
                }
                if edge {
                    let onRib = ((x - x0) % rib == 0 && (z == z0 || z == z1)) || ((z - z0) % rib == 0 && (x == x0 || x == x1))
                    for y in y0...y1 {
                        let spandrel = (y - B) % 4 == 3
                        put(x, y, z, spandrel ? CONCRETE : (onRib ? rm : gm))
                    }
                } else {
                    // interior floor slabs every 4 m
                    var y = y0 + (((3 - (y0 - B)) % 4) + 4) % 4
                    while y <= y1 { put(x, y, z, CONCRETE); y += 4 }
                }
            }
        }
        // service core (keeps floors connected to the ground for the structural solver)
        let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
        box(mx - 1, y0, mz - 1, mx + 1, y1, mz + 1, CONCRETE)
    }

    private func roofCap(_ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int, _ y: Int, lights: Bool) {
        box(x0, y, z0, x1, y, z1, CONCRETE)
        walls(x0, z0, x1, z1, y + 1, y + 1, lights ? CONCRETE : STEEL)
        if lights {
            for x in stride(from: x0, through: x1, by: 2) { put(x, y + 1, z0, LAMP); put(x, y + 1, z1, LAMP) }
            for z in stride(from: z0, through: z1, by: 2) { put(x0, y + 1, z, LAMP); put(x1, y + 1, z, LAMP) }
        }
    }

    private func steppedTower(_ t: (Int, Int, Int, Int, Int), spireTop: Bool, billboard: Bool) {
        let (x0, z0, x1, z1, H) = t
        footprint(x0, z0, x1, z1)
        let top = B + H - 1
        let lobby = 8
        // lobby podium with colonnade (pitch 4) and recessed glass lobby
        box(x0, B + lobby - 1, z0, x1, B + lobby - 1, z1, CONCRETE)
        walls(x0 + 2, z0 + 2, x1 - 2, z1 - 2, B, B + lobby - 2, GLASS)
        for x in stride(from: x0, through: x1, by: 4) { box(x, B, z0, x, B + lobby - 2, z0, CONCRETE); box(x, B, z1, x, B + lobby - 2, z1, CONCRETE) }
        for z in stride(from: z0, through: z1, by: 4) { box(x0, B, z, x0, B + lobby - 2, z, CONCRETE); box(x1, B, z, x1, B + lobby - 2, z, CONCRETE) }
        box((x0 + x1) / 2 - 1, B, (z0 + z1) / 2 - 1, (x0 + x1) / 2 + 1, B + lobby - 1, (z0 + z1) / 2 + 1, CONCRETE)
        // tiers
        let spireH = spireTop ? Int(Float(H) * 0.12) : 0
        let body = H - lobby - spireH
        let ratios: [Float] = [0.4, 0.24, 0.16, 0.08]
        let total = ratios.reduce(0, +)
        let insets = [0, 2, 4, 6]
        var y = B + lobby
        let mech = B + Int(Float(H) * 0.66)
        for (i, r) in ratios.enumerated() {
            let th = max(4, Int(Float(body) * r / total))
            let ins = insets[i]
            let ax0 = x0 + ins, az0 = z0 + ins, ax1 = x1 - ins, az1 = z1 - ins
            if ax1 - ax0 < 4 || az1 - az0 < 4 { break }
            let y1 = min(i == ratios.count - 1 ? (top - spireH) : y + th - 1, top)
            curtainShell(ax0, az0, ax1, az1, y, y1)
            // mechanical floor louvre band
            if mech >= y && mech + 1 <= y1 {
                walls(ax0, az0, ax1, az1, mech, mech + 1, HVAC)
            }
            // sky terrace on the setback (warm light strip on the outer edge)
            if i > 0 {
                let px0 = x0 + insets[i - 1], pz0 = z0 + insets[i - 1], px1 = x1 - insets[i - 1], pz1 = z1 - insets[i - 1]
                box(px0, y - 1, pz0, px1, y - 1, pz1, CONCRETE)
                walls(px0, pz0, px1, pz1, y, y, LAMP)
            }
            y = y1 + 1
            if y >= top - spireH { break }
        }
        let capY = min(y, top - spireH + 1)
        let lastIns = 6
        roofCap(x0 + lastIns, z0 + lastIns, x1 - lastIns, z1 - lastIns, capY, lights: true)
        if spireTop {
            let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
            box(mx - 2, capY + 1, mz - 2, mx + 1, capY + spireH / 2, mz + 1, STEEL)
            box(mx - 1, capY + spireH / 2, mz - 1, mx, top, mz, STEEL)
            put(mx, top + 1, mz, NEONRED)
            put(mx - 1, top + 1, mz - 1, NEONRED)
        } else {
            let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
            box(mx - 2, capY + 1, mz - 2, mx + 2, capY + 2, mz + 2, HVAC)
            box(mx, capY + 3, mz, mx, capY + 8, mz, STEEL)
            put(mx, capY + 9, mz, NEONRED)
        }
        if billboard && H >= 80 {
            // billboard at >= 80 m on the face looking at the plaza (south)
            let by = B + 70
            box(x0 + 8, by, z1 + 1, x1 - 8, by + 5, z1 + 1, NEON)
            box(x0 + 8, by - 1, z1 + 1, x1 - 8, by - 1, z1 + 1, STEEL)
        }
    }

    private func twinTower(_ t: (Int, Int, Int, Int, Int)) {
        let (x0, z0, x1, z1, H) = t
        footprint(x0, z0, x1, z1)
        let top = B + H - 1
        // vertical fins every 2 on the curtain wall, two crown setbacks, glowing lantern crown
        curtainShell(x0, z0, x1, z1, B, top - 12, rib: 2)
        curtainShell(x0 + 2, z0 + 2, x1 - 2, z1 - 2, top - 11, top - 5, rib: 2)
        box(x0, top - 12, z0, x1, top - 12, z1, CONCRETE)
        walls(x0, z0, x1, z1, top - 11, top - 11, LAMP)
        box(x0 + 2, top - 5, z0 + 2, x1 - 2, top - 5, z1 - 2, CONCRETE)
        walls(x0 + 4, z0 + 4, x1 - 4, z1 - 4, top - 4, top, GLASS)
        walls(x0 + 4, z0 + 4, x1 - 4, z1 - 4, top - 2, top - 2, LAMP)
        box(x0 + 4, top, z0 + 4, x1 - 4, top, z1 - 4, STEEL)
        let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
        box(mx, top + 1, mz, mx, top + 10, mz, STEEL)
        put(mx, top + 11, mz, NEONRED)
        // entrance canopy
        box(mx - 5, B + 4, z1 + 1, mx + 5, B + 4, z1 + 3, STEEL)
    }

    private func skybridge() {
        // base world y 62, 9 thick, 8 wide (z 74..81), spanning x 239..272 between the twins
        let y0 = 62, y1 = 70, z0 = 74, z1 = 81
        box(239, y0, z0, 272, y0, z1, CONCRETE)
        box(239, y1, z0, 272, y1, z1, STEEL)
        walls(239, z0, 272, z1, y0 + 1, y1 - 1, GLASS)
        box(239, y0 + 1, z0 + 1, 272, y1 - 1, z1 - 1, AIR)
        box(239, y0 + 1, z0 + 1, 272, y0 + 1, z1 - 1, CONCRETE)     // walkway floor
        // open the tower walls into the bridge
        box(238, y0 + 2, z0 + 2, 238, y0 + 5, z1 - 2, AIR)
        box(273, y0 + 2, z0 + 2, 273, y0 + 5, z1 - 2, AIR)
        box(239, y0 + 2, z0 + 1, 239, y0 + 5, z1 - 1, AIR)
        box(272, y0 + 2, z0 + 1, 272, y0 + 5, z1 - 1, AIR)
        for x in stride(from: 239, through: 272, by: 4) {
            box(x, y0 + 1, z0, x, y1 - 1, z0, STEEL)
            box(x, y0 + 1, z1, x, y1 - 1, z1, STEEL)
        }
        put(255, y1 + 1, 77, NEONRED)
        // diagonal braces from the tower faces
        for z in [z0, z1] {
            line(SIMD3(239, Float(y0 - 12), Float(z)), SIMD3(250, Float(y0), Float(z)), STEEL)
            line(SIMD3(272, Float(y0 - 12), Float(z)), SIMD3(261, Float(y0), Float(z)), STEEL)
        }
    }

    private func chamferTower(_ t: (Int, Int, Int, Int, Int), cut: Int, flutes: Bool) {
        let (x0, z0, x1, z1, H) = t
        footprint(x0, z0, x1, z1)
        let top = B + H - 1
        let inside: (Int, Int) -> Bool = { x, z in
            if x < x0 || x > x1 || z < z0 || z > z1 { return false }
            if cut <= 0 { return true }
            let dx = min(x - x0, x1 - x), dz = min(z - z0, z1 - z)
            return dx + dz >= cut
        }
        curtainShell(x0, z0, x1, z1, B, top, rib: 3, inside: inside)
        if flutes {
            // vertical flutes: every 3rd facade column recessed by one voxel
            for x in stride(from: x0 + 2, through: x1 - 2, by: 3) {
                for z in [z0, z1] where inside(x, z) {
                    let zi = z == z0 ? z0 + 1 : z1 - 1
                    box(x, B + 8, z, x, top - 2, z, AIR)
                    box(x, B + 8, zi, x, top - 2, zi, GLASS)
                }
            }
            for z in stride(from: z0 + 2, through: z1 - 2, by: 3) {
                for x in [x0, x1] where inside(x, z) {
                    let xi = x == x0 ? x0 + 1 : x1 - 1
                    box(x, B + 8, z, x, top - 2, z, AIR)
                    box(xi, B + 8, z, xi, top - 2, z, GLASS)
                }
            }
        }
        // mechanical floor at 0.5 H with cross bracing
        let mech = B + H / 2
        for z in z0...z1 {
            for x in x0...x1 where inside(x, z) && (!inside(x - 1, z) || !inside(x + 1, z) || !inside(x, z - 1) || !inside(x, z + 1)) {
                put(x, mech, z, HVAC); put(x, mech + 1, z, HVAC)
            }
        }
        let mx = (x0 + x1) / 2
        line(SIMD3(Float(x0 + cut), Float(mech - 6), Float(z1)), SIMD3(Float(mx), Float(mech), Float(z1)), STEEL)
        line(SIMD3(Float(x1 - cut), Float(mech - 6), Float(z1)), SIMD3(Float(mx), Float(mech), Float(z1)), STEEL)
        // roof
        for z in z0...z1 { for x in x0...x1 where inside(x, z) { put(x, top, z, CONCRETE) } }
        let mz = (z0 + z1) / 2
        box(mx - 3, top + 1, mz - 3, mx + 3, top + 2, mz + 3, HVAC)
        box(mx, top + 3, mz, mx, top + 7, mz, STEEL)
        put(mx, top + 8, mz, NEONRED)
        // entrance canopy (south)
        box(mx - 4, B + 4, z1 + 1, mx + 4, B + 4, z1 + 3, STEEL)
        put(mx - 4, B + 3, z1 + 3, STEEL); put(mx + 4, B + 3, z1 + 3, STEEL)
    }

    /// Warm-gray office block. variant 0 canopy_terrace, 1 plain, 2 tall_office_stepped,
    /// 3 louver_bands, 4 hotel_roof_sign.
    private func officeTower(_ t: (Int, Int, Int, Int, Int), variant: Int) {
        let (x0, z0, x1, z1, H) = t
        footprint(x0, z0, x1, z1)
        let top = B + H - 1
        var levels: [(Int, Int, Int)] = [(0, B, top)]
        if variant == 2 {
            let a = B + Int(Float(H) * 0.55), b = B + Int(Float(H) * 0.8)
            levels = [(0, B, a - 1), (2, a, b - 1), (4, b, top)]
        }
        for (ins, y0, y1) in levels {
            let ax0 = x0 + ins, az0 = z0 + ins, ax1 = x1 - ins, az1 = z1 - ins
            walls(ax0, az0, ax1, az1, y0, y1, OFFICE)
            var y = y0 + 3
            while y <= y1 { box(ax0 + 1, y, az0 + 1, ax1 - 1, y, az1 - 1, CONCRETE); y += 4 }
            box(ax0, y1, az0, ax1, y1, az1, CONCRETE)
            if ins > 0 { walls(ax0 - ins, az0 - ins, ax1 + ins, az1 + ins, y0, y0, CONCRETE) }
            let mx = (ax0 + ax1) / 2, mz = (az0 + az1) / 2
            box(mx - 1, y0, mz - 1, mx + 1, y1, mz + 1, CONCRETE)
        }
        // ground-floor glazing
        walls(x0, z0, x1, z1, B, B + 2, GLASS)
        for x in stride(from: x0, through: x1, by: 4) { box(x, B, z0, x, B + 2, z0, CONCRETE); box(x, B, z1, x, B + 2, z1, CONCRETE) }
        switch variant {
        case 0:
            // canopy terrace: deep cantilevered slab with planters every 12 m
            var y = B + 11
            while y < top - 6 {
                box(x0 - 2, y, z1 + 1, x1 + 2, y, z1 + 2, CONCRETE)
                for x in stride(from: x0, through: x1, by: 3) { put(x, y + 1, z1 + 2, FOLIAGE) }
                y += 12
            }
        case 3:
            var y = B + 6
            while y < top - 2 {
                walls(x0 - 1, z0 - 1, x1 + 1, z1 + 1, y, y, HVAC)
                y += 8
            }
        case 4:
            // hotel roof sign: steel frame + neon letters
            let mz = (z0 + z1) / 2
            box(x0 + 2, top + 1, mz, x1 - 2, top + 1, mz, STEEL)
            box(x0 + 3, top + 2, mz, x1 - 3, top + 6, mz, NEON)
            for x in stride(from: x0 + 4, through: x1 - 4, by: 3) { box(x, top + 3, mz, x, top + 5, mz, LAMP) }
            box(x0 - 1, B + 3, z1 + 1, x1 + 1, B + 3, z1 + 3, RED)
        default:
            break
        }
        let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
        if variant != 4 {
            box(x0 + 2, top + 1, z0 + 2, x0 + 5, top + 2, z0 + 4, HVAC)
            box(x1 - 5, top + 1, z1 - 4, x1 - 2, top + 2, z1 - 2, HVAC)
        }
        _ = mx; _ = mz
    }

    private func helipad(onTopOf t: (Int, Int, Int, Int, Int)) {
        let (x0, z0, x1, z1, H) = t
        let y = B + H
        let mx = (x0 + x1) / 2, mz = (z0 + z1) / 2
        box(mx - 7, y, mz - 7, mx + 7, y, mz + 7, CONCRETE)
        for z in (mz - 7)...(mz + 7) {
            for x in (mx - 7)...(mx + 7) {
                let dx = Float(x - mx), dz = Float(z - mz)
                let d = sqrt(dx * dx + dz * dz)
                if d > 5.5 && d < 6.6 { put(x, y, z, YELLOW) }
            }
        }
        // the "H"
        box(mx - 2, y, mz - 3, mx - 2, y, mz + 3, WHITE)
        box(mx + 2, y, mz - 3, mx + 2, y, mz + 3, WHITE)
        box(mx - 2, y, mz, mx + 2, y, mz, WHITE)
        for (dx, dz) in [(-7, -7), (7, -7), (-7, 7), (7, 7)] { put(mx + dx, y + 1, mz + dz, LAMP) }
        box(x0 + 1, B + H - 1, z0 + 1, x1 - 1, B + H - 1, z1 - 1, CONCRETE)
    }

    private func towerCrane(x: Int, z: Int, baseY: Int, jibDir: SIMD2<Int>) {
        let mastTop = baseY + 30
        // lattice mast 2x2 (corner posts + bracing every 3)
        for (dx, dz) in [(0, 0), (1, 0), (0, 1), (1, 1)] { box(x + dx, baseY, z + dz, x + dx, mastTop, z + dz, YELLOW) }
        var y = baseY
        while y < mastTop { put(x, y, z, YELLOW); y += 3 }
        // jib + counter-jib
        let jx = jibDir.x, jz = jibDir.y
        for i in -10...30 {
            put(x + jx * i, mastTop + 1, z + jz * i, YELLOW)
            put(x + jx * i + jz, mastTop + 1, z + jz * i + jx, YELLOW)
            if i % 3 == 0 { put(x + jx * i, mastTop + 2, z + jz * i, YELLOW) }
        }
        box(x - jx * 10, mastTop - 1, z - jz * 10, x - jx * 7 + jz, mastTop, z - jz * 7 + jx, CONCRETE) // counterweight
        box(x, mastTop + 2, z, x + 1, mastTop + 4, z + 1, YELLOW)    // apex
        put(x, mastTop + 5, z, NEONRED)
        box(x + jx * 2, mastTop - 2, z + jz * 2, x + jx * 3 + jz, mastTop, z + jz * 3 + jx, WHITE) // cab
        // hook line
        for k in 1...10 { put(x + jx * 22, mastTop + 1 - k, z + jz * 22, STEEL) }
    }

    // MARK: - Bridge / viaduct (cable_stayed_bridge_viaduct)

    private func bridgeViaduct() {
        let deckTop = 12
        // water footings
        for (fx, fz) in [(231, 200), (231, 237), (274, 200), (274, 237)] {
            box(fx, 0, fz, fx + 6, B, fz + 6, VIADUCT)
        }
        // deck (2 thick), asphalt carriageways, raised median, parapets
        box(236, deckTop - 1, 160, 275, deckTop - 1, 259, VIADUCT)
        box(236, deckTop, 160, 275, deckTop, 259, ASPHALT)
        box(254, deckTop, 160, 257, deckTop, 259, CONCRETE)
        box(254, deckTop + 1, 160, 257, deckTop + 1, 259, CONCRETE)
        box(236, deckTop + 1, 160, 236, deckTop + 1, 259, CONCRETE)
        box(275, deckTop + 1, 160, 275, deckTop + 1, 259, CONCRETE)
        for z in stride(from: 162, through: 258, by: 6) { put(255, deckTop + 2, z, FOLIAGE); put(256, deckTop + 2, z + 3, FOLIAGE) }
        // south apron joining both ramps (z 250..259, x 228..283)
        box(228, deckTop - 1, 250, 283, deckTop - 1, 259, VIADUCT)
        box(228, deckTop, 250, 283, deckTop, 259, ASPHALT)
        box(228, deckTop + 1, 250, 228, deckTop + 1, 259, CONCRETE)
        box(283, deckTop + 1, 250, 283, deckTop + 1, 259, CONCRETE)
        box(236, deckTop + 1, 250, 236, deckTop + 1, 259, AIR)
        box(275, deckTop + 1, 250, 275, deckTop + 1, 259, AIR)
        // truss under the main span (between the pylons z 203..240)
        for xl in [238, 273] {
            box(xl, deckTop - 5, 203, xl, deckTop - 5, 240, STEEL)
            var z = 203
            while z < 240 {
                line(SIMD3(Float(xl), Float(deckTop - 5), Float(z)), SIMD3(Float(xl), Float(deckTop - 2), Float(z + 3)), STEEL)
                line(SIMD3(Float(xl), Float(deckTop - 2), Float(z + 3)), SIMD3(Float(xl), Float(deckTop - 5), Float(z + 6)), STEEL)
                z += 6
            }
        }
        for z in stride(from: 203, through: 240, by: 6) { box(238, deckTop - 5, z, 273, deckTop - 5, z, STEEL) }
        // land piers + cap beams
        let piers: [(Int, Int, Int, Int)] = [(238, 164, 241, 167), (270, 164, 273, 167), (238, 180, 241, 183),
                                              (270, 180, 273, 183), (238, 256, 241, 259), (270, 256, 273, 259)]
        for p in piers { box(p.0, B, p.1, p.2, deckTop - 2, p.3, VIADUCT) }
        for z in [165, 181, 257] { box(236, deckTop - 2, z - 1, 275, deckTop - 2, z + 1, VIADUCT) }
        // H-pylons (legs at spec bounds), crossbeams at 0.55 and 0.9 of the height
        let pylonTop = 78
        for pz in [200, 241] {
            box(233, B, pz, 235, pylonTop, pz + 2, VIADUCT)
            box(276, B, pz, 278, pylonTop, pz + 2, VIADUCT)
            for f in [Float(0.55), Float(0.9)] {
                let cyb = B + Int(Float(pylonTop - B) * f)
                box(233, cyb, pz, 278, cyb + 1, pz + 2, VIADUCT)
            }
            put(234, pylonTop + 1, pz + 1, NEONRED)
            put(277, pylonTop + 1, pz + 1, NEONRED)
            // stay cables: 6 per side per pylon per span in the planes x = 236 / x = 275
            for side in [236, 275] {
                for k in 0..<6 {
                    let anchorY = Float(pylonTop - 3 - k * 3)
                    let d = Float(4 + k * 3)
                    let zc = Float(pz) + 1.5
                    line(SIMD3(Float(side) + 0.5, anchorY, zc), SIMD3(Float(side) + 0.5, Float(deckTop + 1), zc + d), WHITE)
                    line(SIMD3(Float(side) + 0.5, anchorY, zc), SIMD3(Float(side) + 0.5, Float(deckTop + 1), zc - d), WHITE)
                }
            }
        }
        // deck streetlights every 16 m, staggered
        var i = 0
        for z in stride(from: 164, through: 256, by: 8) {
            if i % 2 == 0 { streetLamp(237, z, facing: SIMD2(1, 0), h: 6, baseY: deckTop + 1) }
            else { streetLamp(274, z, facing: SIMD2(-1, 0), h: 6, baseY: deckTop + 1) }
            i += 1
        }
        // ramps 12 -> 4 over z 260..399 (drop 1 per ~17.5 m), solid viaduct fill + barriers
        for (rx0, rx1) in [(228, 241), (270, 283)] {
            for z in 260...399 {
                let h = deckTop - Int(Float(z - 260) / 17.5)
                if h <= G { continue }
                box(rx0, B, z, rx1, h - 1, z, VIADUCT)
                box(rx0 + 1, h, z, rx1 - 1, h, z, ASPHALT)
                put(rx0, h, z, CONCRETE); put(rx1, h, z, CONCRETE)
                put(rx0, h + 1, z, CONCRETE); put(rx1, h + 1, z, CONCRETE)
            }
            footprint(rx0, 260, rx1, 399)
        }
        footprint(236, 160, 275, 259)
    }

    // MARK: - Commercial district (red_brick_arcade_commercial + warm_gray_office_block)

    private func commercialDistrict() {
        let s = w.art
        func S(_ id: String, _ d: (Int, Int, Int, Int, Int)) -> (Int, Int, Int, Int, Int) {
            if let st = s.structure(id) {
                return (st.bounds.min[0], st.bounds.min[2], st.bounds.max[0], st.bounds.max[2],
                        Int(st.heightMeters ?? Float(st.bounds.max[1] - st.bounds.min[1])))
            }
            return d
        }
        brickBlock(S("com_brick_arcade", (12, 28, 43, 59, 24)), style: .arcadeNeon)
        brickBlock(S("com_scaffold_block", (48, 28, 71, 51, 30)), style: .scaffold)
        brickBlock(S("com_neon_row", (96, 30, 131, 61, 20)), style: .neonRow)
        brickBlock(S("com_cinema", (96, 116, 125, 147, 18)), style: .cinema)
        brickBlock(S("com_market", (12, 116, 43, 147, 14)), style: .market)
        officeTower(S("com_office_1", (136, 30, 163, 70, 32)), variant: 0)
        officeTower(S("com_office_2", (48, 120, 71, 160, 28)), variant: 3)
        officeTower(S("com_hotel", (136, 116, 163, 160, 34)), variant: 4)
        // infill brick blocks on free lots
        let lots: [(Int, Int, Int, Int, Int)] = [(12, 66, 39, 92, 16), (48, 60, 73, 92, 20), (100, 68, 128, 92, 14),
                                                (136, 78, 163, 96, 18), (12, 156, 43, 178, 12), (96, 156, 128, 178, 16),
                                                (136, 166, 163, 180, 10)]
        for (i, l) in lots.enumerated() {
            brickBlock(l, style: i % 2 == 0 ? .plain : .arcadeNeon)
        }
    }

    private enum BrickStyle { case plain, arcadeNeon, scaffold, neonRow, cinema, market }

    private func brickBlock(_ t: (Int, Int, Int, Int, Int), style: BrickStyle) {
        let (x0, z0, x1, z1, H) = t
        footprint(x0, z0, x1, z1)
        let top = B + H - 1
        let floors = max(1, H / 4)
        walls(x0, z0, x1, z1, B, top, BRICK)
        for f in 1...floors {
            let y = B + f * 4 - 1
            if y < top { box(x0 + 1, y, z0 + 1, x1 - 1, y, z1 - 1, CONCRETE) }
        }
        box(x0, top, z0, x1, top, z1, CONCRETE)
        // party wall every ~12 m keeps the floors supported
        var px = x0 + 12
        while px < x1 - 4 { box(px, B, z0 + 1, px, top, z1 - 1, BRICK); px += 12 }
        // punched windows 2x2 on a 4 m pitch (from the second floor)
        for y in stride(from: B + 5, through: top - 3, by: 4) {
            for x in stride(from: x0 + 2, through: x1 - 3, by: 4) {
                box(x, y, z0, x + 1, y + 1, z0, GLASS)
                box(x, y, z1, x + 1, y + 1, z1, GLASS)
            }
            for z in stride(from: z0 + 2, through: z1 - 3, by: 4) {
                box(x0, y, z, x0, y + 1, z + 1, GLASS)
                box(x1, y, z, x1, y + 1, z + 1, GLASS)
            }
        }
        // ground floor arcade arches (3 wide, 3 high, every 4) on both long faces
        if style != .market {
            for x in stride(from: x0 + 1, through: x1 - 3, by: 4) {
                box(x, B, z1, x + 2, B + 2, z1, AIR)
                box(x, B, z0, x + 2, B + 2, z0, AIR)
                put(x + 1, B + 3, z1, CONCRETE)   // keystone
            }
            walls(x0 + 2, z0 + 2, x1 - 2, z1 - 2, B, B + 2, GLASS)   // recessed shopfronts
        }
        // balconies every other floor on the south face
        for y in stride(from: B + 7, through: top - 4, by: 8) {
            for x in stride(from: x0 + 2, through: x1 - 4, by: 8) {
                box(x, y, z1 + 1, x + 3, y, z1 + 1, CONCRETE)
                box(x, y + 1, z1 + 1, x + 3, y + 1, z1 + 1, STEEL)
            }
        }
        // cornice with dentils
        walls(x0 - 1, z0 - 1, x1 + 1, z1 + 1, top, top, CONCRETE)
        for x in stride(from: x0, through: x1, by: 2) { put(x, top - 1, z1 + 1, CONCRETE); put(x, top - 1, z0 - 1, CONCRETE) }
        walls(x0, z0, x1, z1, top + 1, top + 1, BRICK)
        // awnings over the shopfronts
        let awn: UInt8 = (x0 / 8) % 2 == 0 ? RED : GREEN
        if style != .scaffold { box(x0, B + 3, z1 + 1, x1, B + 3, z1 + 2, awn) }
        // corner neon
        box(x1 + 1, B + 4, z1 + 1, x1 + 1, min(top - 1, B + 14), z1 + 1, NEON)
        // rooftop water tank + HVAC
        let rx = x0 + 4, rz = z0 + 4
        for (dx, dz) in [(0, 0), (3, 0), (0, 3), (3, 3)] { box(rx + dx, top + 1, rz + dz, rx + dx, top + 3, rz + dz, STEEL) }
        cylinder(cx: Float(rx) + 2, cz: Float(rz) + 2, r: 2.4, y0: top + 4, y1: top + 7, WOOD)
        box(x1 - 6, top + 1, z1 - 6, x1 - 3, top + 2, z1 - 3, HVAC)
        switch style {
        case .arcadeNeon:
            box(x0 + 3, B + 6, z1 + 1, x1 - 3, B + 7, z1 + 1, NEON)
            for x in stride(from: x0 + 4, through: x1 - 4, by: 6) { box(x, B + 8, z1 + 1, x + 2, B + 10, z1 + 1, CYAN) }
        case .scaffold:
            // WOOD scaffold 2 m off the south and east facades, planks every 4 m, green nets
            for x in stride(from: x0 - 2, through: x1 + 2, by: 3) { box(x, B, z1 + 2, x, top + 1, z1 + 2, WOOD) }
            for z in stride(from: z0, through: z1 + 2, by: 3) { box(x1 + 2, B, z, x1 + 2, top + 1, z, WOOD) }
            var y = B + 3
            while y <= top {
                box(x0 - 2, y, z1 + 1, x1 + 2, y, z1 + 2, WOOD)
                box(x1 + 1, y, z0, x1 + 2, y, z1 + 2, WOOD)
                y += 4
            }
            for x in stride(from: x0, through: x1, by: 2) where randInt(3) == 0 {
                box(x, B + 8, z1 + 3, x, top - 2, z1 + 3, GREEN)
            }
        case .neonRow:
            for y in stride(from: B + 5, through: top - 4, by: 5) {
                box(x0 + 2, y, z1 + 1, x1 - 2, y, z1 + 1, (y / 5) % 2 == 0 ? NEON : CYAN)
            }
            box(x0 + 4, top + 2, z1 - 1, x1 - 4, top + 6, z1 - 1, NEON)
            box(x0 + 4, top + 1, z1 - 1, x1 - 4, top + 1, z1 - 1, STEEL)
        case .cinema:
            // marquee: protruding lit box over the entrance
            let mx = (x0 + x1) / 2
            box(mx - 8, B + 4, z1 + 1, mx + 8, B + 6, z1 + 4, STEEL)
            box(mx - 8, B + 5, z1 + 4, mx + 8, B + 5, z1 + 4, LAMP)
            box(mx - 6, B + 7, z1 + 1, mx + 6, B + 12, z1 + 1, NEON)
            for x in stride(from: mx - 8, through: mx + 8, by: 2) { put(x, B + 6, z1 + 4, LAMP) }
        case .market:
            // open market hall: stalls with striped awnings under the arcade
            box(x0 + 1, B, z0 + 1, x1 - 1, B + 2, z1 - 1, AIR)
            for x in stride(from: x0 + 2, through: x1 - 4, by: 4) {
                for z in stride(from: z0 + 3, through: z1 - 4, by: 7) {
                    box(x, B, z, x + 2, B, z + 1, WOOD)
                    box(x, B + 2, z, x + 2, B + 2, z + 2, (x / 4) % 2 == 0 ? RED : YELLOW)
                }
            }
            for x in stride(from: x0, through: x1, by: 4) {
                box(x, B, z0, x, B + 2, z0, BRICK); box(x, B, z1, x, B + 2, z1, BRICK)
            }
        case .plain:
            break
        }
    }

    // MARK: - Industrial (industrial_refinery_complex)

    private func industrial() {
        let gas: [(Int, Int, Int, Int)] = [(352, 30, 373, 51), (382, 30, 403, 51), (412, 30, 433, 51),
                                           (352, 62, 373, 83), (382, 62, 403, 83), (412, 62, 433, 83)]
        for g in gas {
            let cx = Float(g.0 + g.2 + 1) * 0.5, cz = Float(g.1 + g.3 + 1) * 0.5
            footprint(g.0, g.1, g.2, g.3)
            // legs
            for a in 0..<8 {
                let ang = Float(a) * .pi / 4
                let lx = Int(cx + cos(ang) * 8.5), lz = Int(cz + sin(ang) * 8.5)
                box(lx, B, lz, lx, 18, lz, STEEL)
            }
            sphere(cx: cx, cy: 18, cz: cz, r: 10.5, GASTANK, shell: 1.6)
            // equator ring + top valve
            for a in 0..<64 {
                let ang = Float(a) * .pi / 32
                put(Int(cx + cos(ang) * 10.8), 18, Int(cz + sin(ang) * 10.8), STEEL)
            }
            box(Int(cx) - 1, 29, Int(cz) - 1, Int(cx), 29, Int(cz), STEEL)
            // stair spiral hint
            line(SIMD3(cx + 10.5, Float(B), cz), SIMD3(cx + 6, 27, cz + 8), STEEL)
        }
        let oil: [(Int, Int, Int, Int)] = [(440, 30, 467, 57), (474, 30, 501, 57), (440, 64, 467, 91), (474, 64, 501, 91)]
        for o in oil {
            let cx = Float(o.0 + o.2 + 1) * 0.5, cz = Float(o.1 + o.3 + 1) * 0.5
            footprint(o.0, o.1, o.2, o.3)
            cylinder(cx: cx, cz: cz, r: 13.5, y0: B, y1: 20, GASTANK, shell: 1.2)
            for y in [8, 13, 18] { cylinder(cx: cx, cz: cz, r: 13.6, y0: y, y1: y, OILDRUM, shell: 1.3) }
            cylinder(cx: cx, cz: cz, r: 12.5, y0: B, y1: 9, OILDRUM)     // stored crude: explosive core
            cylinder(cx: cx, cz: cz, r: 13.5, y0: 21, y1: 21, GASTANK)   // roof
            cylinder(cx: cx, cz: cz, r: 9, y0: 22, y1: 22, GASTANK)
            cylinder(cx: cx, cz: cz, r: 4, y0: 23, y1: 23, STEEL)
            // bund wall
            walls(o.0 - 1, o.1 - 1, o.2 + 1, o.3 + 1, B, B, CONCRETE)
        }
        // pipe rack 344..503 x 96..99, y 5..12
        footprint(344, 96, 503, 99)
        for x in stride(from: 344, through: 503, by: 8) {
            box(x, B, 96, x, 12, 96, STEEL); box(x, B, 99, x, 12, 99, STEEL)
            box(x, 9, 96, x, 9, 99, STEEL); box(x, 12, 96, x, 12, 99, STEEL)
        }
        box(344, 10, 97, 503, 10, 97, STEEL)
        box(344, 10, 98, 503, 10, 98, YELLOW)
        box(344, 13, 97, 503, 13, 97, RED)
        box(344, 13, 98, 503, 13, 98, WHITE)
        // fractionation towers (new bounds from architecture-upgrade.json)
        for (x0, x1, top) in [(398, 403, 34), (410, 415, 40), (422, 427, 44)] {
            let cx = Float(x0 + x1 + 1) * 0.5, cz: Float = 161
            footprint(x0, 158, x1, 163)
            cylinder(cx: cx, cz: cz, r: 2.6, y0: B, y1: top, STEEL)
            var y = B + 6
            while y < top {
                cylinder(cx: cx, cz: cz, r: 3.4, y0: y, y1: y, YELLOW, shell: 0.9)
                y += 8
            }
            box(Int(cx) + 3, B, 160, Int(cx) + 3, top, 160, STEEL)  // ladder
            put(Int(cx), top + 1, 161, NEONRED)
        }
        // flare stack
        footprint(344, 160, 347, 163)
        box(345, B, 161, 346, 46, 162, STEEL)
        box(344, 47, 160, 347, 47, 163, STEEL)
        box(345, 48, 161, 346, 49, 162, LAMP)
        for (dx, dz) in [(-8, 0), (8, 0), (0, -8), (0, 8)] {
            line(SIMD3(345.5 + Float(dx), Float(B), 161.5 + Float(dz)), SIMD3(345.5, 40, 161.5), STEEL)
        }
        // tanker yard: trucks in rows
        footprint(352, 126, 431, 151)
        for z in stride(from: 128, through: 146, by: 9) {
            for x in stride(from: 354, through: 420, by: 13) {
                box(x, B, z, x + 2, B + 2, z + 2, WHITE)            // cab
                box(x, B + 1, z, x, B + 1, z + 2, GLASS_PLAIN_M)
                box(x + 3, B, z, x + 10, B, z + 2, STEEL)           // chassis
                for xx in (x + 3)...(x + 10) {
                    box(xx, B + 1, z, xx, B + 2, z + 2, OILDRUM)
                    put(xx, B + 3, z + 1, OILDRUM)
                }
            }
        }
        // drum farm
        footprint(440, 126, 497, 170)
        for z in stride(from: 128, through: 168, by: 3) {
            for x in stride(from: 442, through: 495, by: 3) where randInt(6) != 0 {
                box(x, B, z, x, B + 1, z, OILDRUM)
                if randInt(3) == 0 { box(x, B + 2, z, x, B + 3, z, OILDRUM) }
            }
        }
        // depot control building
        footprint(360, 160, 391, 178)
        walls(360, 160, 391, 178, B, 12, CONCRETE)
        box(360, 12, 160, 391, 12, 178, CONCRETE)
        box(360, 8, 160, 391, 9, 160, GLASS)
        box(360, 8, 178, 391, 9, 178, GLASS)
        box(365, B, 178, 370, B + 2, 178, AIR)
        box(385, 13, 165, 385, 24, 165, STEEL)
        put(385, 25, 165, NEONRED)
        box(372, 13, 168, 377, 14, 172, HVAC)
    }

    // MARK: - Airport (airport_hangar_atc_airliner)

    private func airport() {
        // runway / taxiway surfaces
        box(466, G, 272, 497, G, 505, ASPHALT)
        box(446, G, 272, 465, G, 505, ASPHALT)
        box(352, G, 276, 425, G, 440, CONCRETE)
        // runway edge lights every 20 m (flush-mounted: they replace the surface voxel)
        for z in stride(from: 274, through: 504, by: 20) {
            put(466, G, z, LAMP); put(497, G, z, LAMP)
        }
        for x in 466...497 where x % 3 == 0 { put(x, G, 272, NEONRED); put(x, G, 505, NEONRED) }
        // arched hangars 40 x 40 x 22 (axis along z, door 24 x 14 on the south face)
        for hz in [280, 330, 380] {
            let x0 = 304, x1 = 343, z0 = hz, z1 = hz + 39
            footprint(x0, z0, x1, z1)
            let cx = Float(x0 + x1 + 1) * 0.5
            for x in x0...x1 {
                for y in B...(B + 22) {
                    let ex = (Float(x) + 0.5 - cx) / 20.0
                    let ey = (Float(y) + 0.5 - Float(B)) / 22.0
                    let outer = ex * ex + ey * ey <= 1.0
                    let ix = (Float(x) + 0.5 - cx) / 18.8
                    let iy = (Float(y) + 0.5 - Float(B)) / 20.8
                    let inner = ix * ix + iy * iy <= 1.0
                    if outer && !inner {
                        let ribs: UInt8 = (y % 2 == 0) ? STEEL : HVAC
                        for z in z0...z1 { put(x, y, z, (z - z0) % 5 == 0 ? STEEL : ribs) }
                    }
                    if outer {
                        put(x, y, z0, STEEL)                                    // north end wall
                        let door = abs(Float(x) + 0.5 - cx) < 12 && y < B + 14
                        put(x, y, z1, door ? AIR : STEEL)                       // south end wall
                    }
                }
            }
            box(Int(cx) - 12, B + 14, z1 + 1, Int(cx) + 11, B + 14, z1 + 1, YELLOW)
            for x in stride(from: Int(cx) - 12, through: Int(cx) + 11, by: 4) { put(x, B + 15, z1 + 1, LAMP) }
        }
        // ATC tower
        footprint(430, 380, 437, 387)
        box(432, B, 382, 435, 32, 385, CONCRETE)
        box(430, 33, 380, 437, 33, 387, CONCRETE)
        walls(430, 380, 437, 387, 34, 37, GLASS)
        box(430, 38, 380, 437, 38, 387, STEEL)
        box(433, 39, 383, 433, 44, 383, STEEL)
        put(433, 45, 383, NEONRED)
        box(431, 34, 381, 436, 34, 386, CONCRETE)
        // terminal ops
        footprint(352, 450, 391, 475)
        walls(352, 450, 391, 475, B, 14, GLASS)
        for x in stride(from: 352, through: 391, by: 4) { box(x, B, 450, x, 14, 450, CONCRETE) }
        box(352, 9, 450, 391, 9, 475, CONCRETE)
        box(350, 14, 448, 393, 14, 477, STEEL)
        box(356, 15, 455, 362, 16, 460, HVAC)
        box(360, 15, 449, 384, 17, 449, NEON)
        // jet bridge 372..375 x 430..449 (elevated corridor on legs)
        box(372, 7, 430, 375, 9, 449, WHITE)
        box(373, 8, 430, 374, 8, 449, AIR)
        box(372, 7, 430, 375, 7, 449, STEEL)
        for z in [434, 442] { box(373, B, z, 374, 6, z, STEEL) }
        // airliners on the remote and gate stands
        airliner(cx: 373, z0: 322, z1: 367)
        airliner(cx: 373, z0: 384, z1: 429)
        // apron lighting masts
        for (x, z) in [(350, 300), (430, 300), (350, 420), (430, 440)] {
            box(x, B, z, x, B + 16, z, STEEL)
            box(x - 1, B + 17, z - 1, x + 1, B + 17, z + 1, LAMP)
        }
    }

    private func airliner(cx: Int, z0: Int, z1: Int) {
        footprint(cx - 20, z0, cx + 20, z1)
        let fy: Float = Float(B) + 5.0
        let len = z1 - z0
        for z in z0...z1 {
            let t = Float(z - z0) / Float(len)
            // nose (z1) taper and tail (z0) taper
            var r: Float = 2.6
            if t > 0.88 { r = 2.6 * sqrt(max(0, (1 - t) / 0.12)) + 0.6 }
            if t < 0.15 { r = 1.2 + 1.4 * (t / 0.15) }
            let yc = t < 0.15 ? fy + (0.15 - t) * 8 : fy
            for y in Int(yc - r)...Int(yc + r) {
                for x in (cx - 3)...(cx + 3) {
                    let dx = Float(x) + 0.5 - (Float(cx) + 0.5), dy = Float(y) + 0.5 - yc
                    if dx * dx + dy * dy <= r * r {
                        let stripe = abs(dy + 0.3) < 0.6 && t > 0.15 && t < 0.88
                        let window = abs(dy - 0.8) < 0.5 && abs(dx) > 1.6 && z % 2 == 0 && t > 0.2 && t < 0.85
                        put(x, y, z, window ? GLASS_PLAIN_M : (stripe ? BLUE : WHITE))
                    }
                }
            }
        }
        // cockpit glass
        box(cx - 1, Int(fy) + 1, z1 - 4, cx + 1, Int(fy) + 1, z1 - 3, GLASS_PLAIN_M)
        // wings (swept back) at ~45% length
        let wz = z0 + len * 45 / 100
        for i in 0...19 {
            let sweep = i / 2
            box(cx + 3 + i, Int(fy) - 1, wz - sweep, cx + 3 + i, Int(fy) - 1, wz - sweep + max(2, 7 - i / 3), WHITE)
            box(cx - 3 - i, Int(fy) - 1, wz - sweep, cx - 3 - i, Int(fy) - 1, wz - sweep + max(2, 7 - i / 3), WHITE)
        }
        put(cx + 22, Int(fy) - 1, wz - 9, NEONRED)
        put(cx - 22, Int(fy) - 1, wz - 9, LAMP)
        // engines
        for ex in [cx - 9, cx + 9] {
            box(ex - 1, Int(fy) - 3, wz + 2, ex + 1, Int(fy) - 2, wz + 7, STEEL)
            box(ex, Int(fy) - 3, wz + 7, ex, Int(fy) - 3, wz + 7, HVAC)
        }
        // tailplane + fin
        for i in 0...7 { box(cx - 1 - i, Int(fy) + 2, z0 + 1 + i / 2, cx + 1 + i, Int(fy) + 2, z0 + 4, WHITE) }
        for k in 0...8 { box(cx, Int(fy) + 2 + k, z0 + k / 2, cx, Int(fy) + 2 + k, z0 + 6, k > 5 ? BLUE : WHITE) }
        // landing gear
        for (gx, gz) in [(cx, z1 - 6), (cx - 3, wz + 3), (cx + 3, wz + 3)] { box(gx, B, gz, gx, Int(fy) - 3, gz, STEEL) }
    }

    // MARK: - Tank boulevard

    private func tankBoulevard() {
        box(224, G, 260, 227, G, 511, SIDEWALK)
        box(284, G, 260, 287, G, 511, SIDEWALK)
        // greenbelts with trees
        for z in stride(from: 404, through: 508, by: 8) {
            tree(234, z, h: 6)
            tree(276, z, h: 6)
        }
        for z in stride(from: 264, through: 508, by: 16) {
            if !isReserved(225, z) { streetLamp(225, z, facing: SIMD2(1, 0)) }
            if !isReserved(286, z + 8) { streetLamp(286, z + 8, facing: SIMD2(-1, 0)) }
        }
        busShelter(224, 420, alongX: false)
        busShelter(285, 450, alongX: false)
    }

    // MARK: - Harbor park + central fountain plaza

    private func harborPark() {
        // promenade paths
        box(0, G, 256, 223, G, 258, SIDEWALK)
        box(100, G, 256, 103, G, 350, SIDEWALK)
        box(0, G, 302, 223, G, 305, SIDEWALK)
        box(184, G, 290, 223, G, 329, SIDEWALK)   // main plaza
        // groves
        for (x0, z0, x1, z1, h) in [(12, 262, 99, 299, 6), (12, 310, 111, 345, 5)] {
            var z = z0 + 2
            while z <= z1 - 2 {
                var x = x0 + 2 + (z % 2) * 3
                while x <= x1 - 2 {
                    if randInt(5) != 0 && !w.isWaterColumn(x, z) && get(x, G, z) == GRASS { tree(x, z, h: h + randInt(3)) }
                    x += 7
                }
                z += 6
            }
        }
        // bridge lawn trees (outside the plaza)
        for z in stride(from: 264, through: 344, by: 10) {
            for x in stride(from: 182, through: 222, by: 10) where !(x >= 182 && z >= 288 && z <= 331) {
                tree(x, z, h: 6)
            }
        }
        // pavilion (concrete pillars + roof + warm light)
        footprint(130, 322, 145, 334)
        for x in stride(from: 130, through: 145, by: 5) { box(x, B, 322, x, B + 5, 322, CONCRETE); box(x, B, 334, x, B + 5, 334, CONCRETE) }
        box(129, B + 6, 321, 146, B + 6, 335, CONCRETE)
        box(131, B + 7, 323, 144, B + 7, 333, WOOD)
        box(130, B + 5, 322, 145, B + 5, 322, LAMP)
        // pond rim
        for z in 275...316 {
            for x in 119...176 where !w.isWaterColumn(x, z) {
                var nearWater = false
                for (dx, dz) in [(1, 0), (-1, 0), (0, 1), (0, -1)] where w.isWaterColumn(x + dx, z + dz) { nearWater = true }
                if nearWater { put(x, G, z, CONCRETE) }
            }
        }
        // benches + lamps along the paths
        for x in stride(from: 8, through: 216, by: 16) {
            bench(x, 259, alongX: true)
            if free(x + 8, 301, x + 8, 301, height: 7) { streetLamp(x + 8, 301, facing: SIMD2(0, 1)) }
        }
        fountain(cx: 203, cz: 309, small: false)
        for (x, z) in [(186, 292), (221, 292), (186, 327), (221, 327)] { streetLamp(x, z, facing: SIMD2(0, 1)) }
        for (x, z, ax) in [(193, 296, true), (210, 296, true), (193, 322, true), (210, 322, true)] { bench(x, z, alongX: ax) }
    }

    /// central_fountain_plaza: octagon pool (|dx|<=9, |dz|<=9, |dx|+|dz|<=12), carved water basin,
    /// NEON_CYAN central jet (8 m) + 8 ring jets at r = 6.
    private func fountain(cx: Int, cz: Int, small: Bool) {
        let R = small ? 6 : 9
        let D = small ? 8 : 12
        for dz in -R...R {
            for dx in -R...R {
                let ax = abs(dx), az = abs(dz)
                if ax + az > D { continue }
                let rim = ax == R || az == R || ax + az >= D - 1
                if rim {
                    put(cx + dx, B, cz + dz, CONCRETE)
                } else {
                    waterColumn(cx + dx, cz + dz, cx + dx, cz + dz)
                }
            }
        }
        let jetH = small ? 5 : 8
        box(cx, 2, cz, cx, 4 + jetH, cz, CYAN)
        box(cx - 1, 2, cz - 1, cx + 1, B, cz + 1, CONCRETE)
        let ringR: Float = small ? 4 : 6
        for k in 0..<8 {
            let a = Float(k) * .pi / 4
            let jx = cx + Int((cos(a) * ringR).rounded()), jz = cz + Int((sin(a) * ringR).rounded())
            box(jx, 2, jz, jx, 4 + (small ? 2 : 3), jz, CYAN)
        }
    }

    // MARK: - Docks (waterfront_container_terminal)

    private func docks() {
        // warehouses with sawtooth roofs + roller doors
        for (x0, x1, H) in [(8, 59, 14), (72, 123, 14), (136, 187, 12)] {
            let z0 = 372, z1 = 411
            footprint(x0, z0, x1, z1)
            let top = B + H - 1
            walls(x0, z0, x1, z1, B, top, CONCRETE)
            for x in stride(from: x0, through: x1, by: 6) { box(x, B, z0, x, top, z0, STEEL); box(x, B, z1, x, top, z1, STEEL) }
            // sawtooth roof
            for z in z0...z1 {
                let k = (z - z0) % 8
                let h = top + (k < 6 ? k / 2 : 0)
                box(x0, h, z, x1, h, z, k == 6 ? GLASS : HVAC)
            }
            for x in stride(from: x0 + 4, through: x1 - 8, by: 12) {
                box(x, B, z1, x + 5, B + 5, z1, BLUE)
                box(x, B + 6, z1, x + 5, B + 6, z1, YELLOW)
                put(x + 6, B + 6, z1 + 1, LAMP)
            }
            // interior columns
            for x in stride(from: x0 + 8, to: x1, by: 10) {
                for z in stride(from: z0 + 8, to: z1, by: 10) { box(x, B, z, x, top, z, STEEL) }
            }
        }
        // container yard 3 x 12 x 3 boxes, stacks 1-3
        let colors: [UInt8] = [RED, STEEL, BLUE, YELLOW]
        footprint(8, 430, 187, 470)
        var z = 431
        while z + 11 <= 470 {
            var x = 9
            while x + 2 <= 187 {
                let stack = 1 + randInt(3)
                for s in 0..<stack {
                    let c: UInt8 = randInt(10) == 0 ? OILDRUM : colors[randInt(colors.count)]
                    let y0 = B + s * 3
                    box(x, y0, z, x + 2, y0 + 2, z + 11, c)
                    // corrugation ribs + door end
                    for zz in stride(from: z, through: z + 11, by: 2) { put(x, y0 + 1, zz, STEEL) }
                    box(x, y0, z + 11, x + 2, y0 + 2, z + 11, STEEL)
                }
                x += randInt(4) == 0 ? 8 : 4
            }
            z += 14
        }
        // gantry cranes: legs 30 high, boom over the water
        for cxr in [40, 110, 180] {
            let x0 = cxr, x1 = cxr + 7
            for (lx, lz) in [(x0, 484), (x1, 484), (x0, 498), (x1, 498)] { box(lx, B, lz, lx, 34, lz, YELLOW) }
            box(x0, 34, 484, x1, 35, 498, YELLOW)
            box(x0 + 2, 36, 470, x0 + 5, 37, 511, YELLOW)          // boom toward the bay
            for zz in stride(from: 470, through: 510, by: 4) { put(x0 + 2, 38, zz, YELLOW); put(x0 + 5, 38, zz, YELLOW) }
            box(x0 + 2, 32, 490, x0 + 5, 33, 494, WHITE)            // cab
            put(x0 + 3, 39, 498, NEONRED)
            box(x0 + 3, 26, 504, x0 + 4, 31, 504, STEEL)            // spreader cable
            footprint(x0, 484, x1, 498)
        }
        // quay edge: fenders + bollards
        for x in 0...215 {
            if x % 8 == 0 { put(x, 3, 500, ASPHALT); put(x, G, 500, ASPHALT) }
            if x % 10 == 5 { put(x, B, 499, STEEL) }
        }
        // light masts
        for x in stride(from: 20, through: 200, by: 45) {
            box(x, B, 478, x, B + 18, 478, STEEL)
            box(x - 1, B + 19, 477, x + 1, B + 19, 479, LAMP)
        }
    }
}
