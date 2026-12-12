import Foundation
#if canImport(simd)
import simd
#endif

/// Platform-free simulation core (compiles on Linux for the runtime tests):
/// one resident voxel grid (dual scene), tower member graph, rigid bodies, rebar, chain
/// reactions, disasters, panes, levels, replay journal and instant reset.
final class SimCore {
    let art: ArtCatalog
    let highTier: Bool
    private(set) var scene: SceneKind = .demolition
    private(set) var content: DemoContent = .sandbox
    private(set) var world: VoxelWorld
    /// Increments whenever `world` is replaced (renderer re-creates its textures).
    private(set) var worldGeneration = 0

    private(set) var tower: TowerModel?
    private(set) var members: MemberGraph?
    private(set) var chain: ChainReactionSystem?
    private(set) var layout: LevelLayout?
    private(set) var level: LevelSession?
    let bodies = RigidBodySystem()
    let rebar = RebarFX()
    let panes = PaneRegistry()
    let disasters = DisasterSystem()
    let shake = CameraShake()
    let replay = ReplayRecorder()
    private(set) var structural: StructuralSolver
    /// P0-5: collapse watchdog (0.5 s scan, 1.5 s force-wake, 3 s force-shatter).
    let watchdog = CollapseWatchdog()
    /// Debug view: colour bodies by support state (supported/telegraph/floating/sleeping).
    var debugSupportView = false

    weak var fx: FXSink?
    weak var sound: SoundSink?

    private(set) var time: Float = 0
    private var snapshotVoxels: [UInt8] = []
    private(set) var lastResetMs: Double = 0

    // debug panel
    var dustScale: Float = 1 { didSet { bodies.dustScale = dustScale } }
    var debrisCap: Int = 1500 { didSet { bodies.debrisCap = max(200, min(3000, debrisCap)) } }
    var collapseDelay: Float = 0 { didSet { members?.extraDelay = collapseDelay } }

    // telegraphs
    struct Telegraph {
        var id: Int
        var bodyIDs: [Int]
        var original: [(Int32, UInt8)]
        var extracted: [Int]
        var duration: Float
        var time: Float = 0
        var pivot: SIMD3<Float>
        var axis: SIMD3<Float>
        var seam: [SIMD3<Float>]
        var groanTimer: Float = 0
        var crackTimer: Float = 0
    }
    private(set) var telegraphs: [Int: Telegraph] = [:]
    let telegraphPartBudget = 1400
    /// Member groups waiting to become rigid bodies (spread over frames: <= 200k voxels / frame).
    struct BodyJob { var members: [Int]; var telegraph: Int }
    private var bodyJobs: [BodyJob] = []
    private var bodyMembers = Set<Int>()
    let bodyJobVoxelBudget = 200_000
    var pendingBodyJobs: Int { bodyJobs.count }

    // collapse stats (runtime tests / HUD)
    private(set) var collapseLog: [String] = []
    private(set) var releasedMembers = 0
    private(set) var telegraphsStarted = 0
    private(set) var telegraphsCancelled = 0
    private(set) var lastCollapseMass: Float = 0

    // delayed secondary explosions (city oil drums / gas tanks)
    private var pendingBlasts: [(Float, SIMD3<Float>, Float, Float)] = []
    private var rng = SimRandom(seed: 0x51C0E)
    var spawnPoint = SIMD3<Float>(0, 0, 0)
    var spawnYaw: Float = 0

    // MARK: - Shared JSON (loaded once)
    private static var cachedBlueprint: TowerBlueprintFile?
    private static var cachedLevels: LevelsFile?
    static func blueprint() -> TowerBlueprintFile? {
        if cachedBlueprint == nil { cachedBlueprint = try? TowerBlueprintFile.loadBundled() }
        return cachedBlueprint
    }
    static func levelsFile() -> LevelsFile? {
        if cachedLevels == nil { cachedLevels = try? LevelsFile.loadBundled() }
        return cachedLevels
    }

    init(art: ArtCatalog, highTier: Bool, scene: SceneKind = .demolition, content: DemoContent = .sandbox) {
        self.art = art
        self.highTier = highTier
        let spec: VoxelGridSpec = scene == .city ? .city : .demolition(highTier: highTier)
        world = VoxelWorld(spec: spec, art: art)
        structural = StructuralSolver(maxCluster: scene == .city ? 70_000 : 20_000)
        load(scene: scene, content: content)
    }

    // MARK: - Scene loading

    /// Switch scene / content. Re-uses the grid allocation when the spec is unchanged.
    func load(scene newScene: SceneKind, content newContent: DemoContent) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let spec: VoxelGridSpec = newScene == .city ? .city : .demolition(highTier: highTier)
        if spec != world.spec {
            world = VoxelWorld(spec: spec, art: art)
            worldGeneration += 1
        } else {
            world.restore([UInt8](repeating: 0, count: world.voxelCount))
            worldGeneration += 1
        }
        scene = newScene
        content = newContent
        structural = StructuralSolver(maxCluster: scene == .city ? 70_000 : 20_000)
        resetSystems()
        tower = nil; members = nil; chain = nil; layout = nil; level = nil
        world.journal = nil
        if scene == .city {
            CityGenerator(world: world).generate()
            let fp = art.city.spawns.onFoot.position
            spawnPoint = SIMD3(fp[0], world.groundHeight(x: fp[0], z: fp[2], fromY: 30), fp[2])
            spawnYaw = art.city.spawns.onFoot.yawDeg * .pi / 180
        } else {
            buildDemolitionField()
        }
        world.journal = VoxelJournal()
        snapshotVoxels = world.snapshot()
        time = 0
        lastResetMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        collapseLog.append(String(format: "load %@ %@ in %.0f ms", scene.title, content.title, lastResetMs))
    }

    private func resetSystems() {
        bodies.reset(); rebar.reset(); panes.reset(); disasters.reset(); shake.reset(); replay.reset()
        watchdog.reset()
        telegraphs.removeAll(); pendingBlasts.removeAll(); bodyJobs.removeAll(); bodyMembers.removeAll()
        releasedMembers = 0; telegraphsStarted = 0; telegraphsCancelled = 0
        bodies.windField = nil; bodies.groundAccel = .zero
        bodies.debrisCap = debrisCap; bodies.dustScale = dustScale
        world.keepClear.removeAll()
    }

    private func buildDemolitionField() {
        let w = world
        let gy = w.groundY
        w.fillBox(minX: 0, minY: 0, minZ: 0, maxX: w.sizeX - 1, maxY: 1, maxZ: w.sizeZ - 1, mat: UInt8(MR_MAT_BEDROCK))
        w.fillBox(minX: 0, minY: 2, minZ: 0, maxX: w.sizeX - 1, maxY: gy - 1, maxZ: w.sizeZ - 1, mat: UInt8(MR_MAT_EARTH))
        w.fillBox(minX: 0, minY: gy, minZ: 0, maxX: w.sizeX - 1, maxY: gy, maxZ: w.sizeZ - 1, mat: UInt8(MR_MAT_PAVING))
        let o = (w.sizeX - 256) / 2
        let lay: LevelLayout
        switch content {
        case .sandbox: lay = LevelLayout.sandbox(groundCell: gy, offset: o, s: w.s)
        case .level(let i): lay = LevelLayout.make(i, groundCell: gy, offset: o, s: w.s)
        }
        layout = lay
        spawnPoint = lay.spawn
        spawnYaw = lay.spawnYaw
        if let bp = SimCore.blueprint() {
            let t = TowerPainter.paint(bp, into: w, origin: lay.towerOrigin)
            tower = t
            for b in lay.buildings { paintBuilding(b) }
            if case .level(let i) = content, let lf = SimCore.levelsFile(), i < lf.levels.count {
                paintDropZone(sector: lf.levels[i].safeCollapseSector, tower: t)
            }
            w.rebuildCoarseFull()
            members = MemberGraph(tower: t, world: w)
            members?.extraDelay = collapseDelay
            chain = ChainReactionSystem(tower: t, voxelSize: w.s)
            chain?.onExplode = { [weak self] p, r, d in self?.explode(at: p, radius: r, damage: d, source: .drum) }
            if case .level(let i) = content, let lf = SimCore.levelsFile(), i < lf.levels.count {
                level = LevelSession(index: i, def: lf.levels[i], layout: lay, tower: t, world: w)
            }
            let tmin = SIMD3<Float>(Float(t.originCell.x), 0, Float(t.originCell.z)) * w.s
            let tmax = SIMD3<Float>(Float(t.originCell.x + t.sizeCells.x), 0, Float(t.originCell.z + t.sizeCells.z)) * w.s
            bodies.depositFilter = { p in p.x < tmin.x || p.x > tmax.x || p.z < tmin.z || p.z > tmax.z }
        } else {
            w.rebuildCoarseFull()
            collapseLog.append("ERROR: test-tower-8f.json missing")
        }
        w.totalSolidAtStart = w.countSolidAboveGround()
        w.removedSinceLastCheck.removeAll()
        w.structuralRemovals.removeAll()
        w.destroyedCount = 0
    }

    private func paintBuilding(_ b: LevelLayout.Building) {
        let w = world
        let a = b.minC, c = b.maxC
        let wall: UInt8 = b.style == 0 ? UInt8(MR_MAT_BRICK) : UInt8(MR_MAT_CONCRETE)
        switch b.style {
        case 2: // pier deck: concrete deck on piers + railing
            w.fillBox(minX: a.x, minY: c.y - 2, minZ: a.z, maxX: c.x, maxY: c.y, maxZ: c.z, mat: UInt8(MR_MAT_CONCRETE))
            var x = a.x
            while x <= c.x { w.fillBox(minX: x, minY: a.y, minZ: a.z + 2, maxX: x + 2, maxY: c.y - 3, maxZ: a.z + 4, mat: UInt8(MR_MAT_CONCRETE)); x += 20 }
            w.fillBox(minX: a.x, minY: c.y + 1, minZ: c.z, maxX: c.x, maxY: c.y + 8, maxZ: c.z, mat: UInt8(MR_MAT_STEEL))
        case 3: // metro entrance: concrete box + glass canopy (GL-8: plain glass)
            w.fillBox(minX: a.x, minY: a.y, minZ: a.z, maxX: c.x, maxY: c.y, maxZ: c.z, mat: UInt8(MR_MAT_CONCRETE))
            w.fillBox(minX: a.x + 2, minY: a.y, minZ: a.z + 2, maxX: c.x - 2, maxY: c.y - 3, maxZ: c.z - 2, mat: 0)
            w.fillBox(minX: a.x + 6, minY: a.y, minZ: c.z - 2, maxX: c.x - 6, maxY: a.y + 24, maxZ: c.z, mat: 0)   // doorway
            w.fillBox(minX: a.x, minY: c.y + 1, minZ: a.z, maxX: c.x, maxY: c.y + 1, maxZ: c.z, mat: UInt8(MR_MAT_GLASS_PLAIN))
            w.fillBox(minX: a.x, minY: c.y + 2, minZ: a.z, maxX: c.x, maxY: c.y + 2, maxZ: a.z + 1, mat: UInt8(MR_MAT_STEEL))
        default:
            // shell walls 2 cells, slabs every 30 cells, window bands (pane glass, real transmission)
            w.fillBox(minX: a.x, minY: a.y, minZ: a.z, maxX: c.x, maxY: c.y, maxZ: c.z, mat: wall)
            w.fillBox(minX: a.x + 2, minY: a.y, minZ: a.z + 2, maxX: c.x - 2, maxY: c.y - 2, maxZ: c.z - 2, mat: 0)
            var y = a.y + 30
            while y < c.y - 4 {
                w.fillBox(minX: a.x + 2, minY: y, minZ: a.z + 2, maxX: c.x - 2, maxY: y + 1, maxZ: c.z - 2, mat: UInt8(MR_MAT_CONCRETE))
                y += 30
            }
            var fy = a.y + 9
            while fy + 12 < c.y - 2 {
                var x = a.x + 6
                while x + 10 < c.x - 4 {
                    w.fillBox(minX: x, minY: fy, minZ: a.z, maxX: x + 9, maxY: fy + 12, maxZ: a.z + 1, mat: 0)
                    w.fillBox(minX: x, minY: fy, minZ: a.z + 1, maxX: x + 9, maxY: fy + 12, maxZ: a.z + 1, mat: UInt8(MR_MAT_GLASS))
                    w.fillBox(minX: x, minY: fy, minZ: c.z - 1, maxX: x + 9, maxY: fy + 12, maxZ: c.z, mat: 0)
                    w.fillBox(minX: x, minY: fy, minZ: c.z - 1, maxX: x + 9, maxY: fy + 12, maxZ: c.z - 1, mat: UInt8(MR_MAT_GLASS))
                    x += 16
                }
                var z = a.z + 6
                while z + 10 < c.z - 4 {
                    w.fillBox(minX: a.x, minY: fy, minZ: z, maxX: a.x + 1, maxY: fy + 12, maxZ: z + 9, mat: 0)
                    w.fillBox(minX: a.x + 1, minY: fy, minZ: z, maxX: a.x + 1, maxY: fy + 12, maxZ: z + 9, mat: UInt8(MR_MAT_GLASS))
                    w.fillBox(minX: c.x - 1, minY: fy, minZ: z, maxX: c.x, maxY: fy + 12, maxZ: z + 9, mat: 0)
                    w.fillBox(minX: c.x - 1, minY: fy, minZ: z, maxX: c.x - 1, maxY: fy + 12, maxZ: z + 9, mat: UInt8(MR_MAT_GLASS))
                    z += 16
                }
                fy += 30
            }
            w.fillBox(minX: a.x, minY: c.y - 1, minZ: a.z, maxX: c.x, maxY: c.y, maxZ: c.z, mat: UInt8(MR_MAT_CONCRETE))
            if c.y - a.y > 40 {
                w.fillBox(minX: (a.x + c.x) / 2 - 4, minY: c.y + 1, minZ: (a.z + c.z) / 2 - 4, maxX: (a.x + c.x) / 2 + 4, maxY: c.y + 8, maxZ: (a.z + c.z) / 2 + 4, mat: UInt8(MR_MAT_HVAC))
            }
        }
        // protected-building outline painted on the paving (red, 1 cell, 3 cells out)
        let gy = w.groundY
        let red = UInt8(MR_MAT_PAINT_RED)
        for x in (a.x - 3)...(c.x + 3) where x >= 0 && x < w.sizeX {
            if a.z - 3 >= 0 { w.fillBox(minX: x, minY: gy, minZ: a.z - 3, maxX: x, maxY: gy, maxZ: a.z - 3, mat: red) }
            if c.z + 3 < w.sizeZ { w.fillBox(minX: x, minY: gy, minZ: c.z + 3, maxX: x, maxY: gy, maxZ: c.z + 3, mat: red) }
        }
        for z in (a.z - 3)...(c.z + 3) where z >= 0 && z < w.sizeZ {
            if a.x - 3 >= 0 { w.fillBox(minX: a.x - 3, minY: gy, minZ: z, maxX: a.x - 3, maxY: gy, maxZ: z, mat: red) }
            if c.x + 3 < w.sizeX { w.fillBox(minX: c.x + 3, minY: gy, minZ: z, maxX: c.x + 3, maxY: gy, maxZ: z, mat: red) }
        }
    }

    /// Safe collapse sector painted as dashed yellow lines on the paving (drop zone).
    private func paintDropZone(sector: LevelsFile.Sector, tower t: TowerModel) {
        let w = world
        let gy = w.groundY
        let c = SIMD2<Float>(Float(t.originCell.x) + Float(t.sizeCells.x) * 0.5, Float(t.originCell.z) + Float(t.sizeCells.z) * 0.5)
        let yellow = UInt8(MR_MAT_PAINT_YELLOW)
        let az = sector.azimuthDeg * .pi / 180
        let ha = sector.halfAngleDeg * .pi / 180
        let start = Float(t.sizeCells.x) * 0.5 + 4
        for a in [az - ha, az + ha, az] {
            let d = SIMD2<Float>(sin(a), cos(a))     // azimuth clockwise from +Z (x east)
            var r = start
            while r < Float(max(w.sizeX, w.sizeZ)) {
                let p = c + d * r
                let x = Int(p.x), z = Int(p.y)
                if x < 0 || z < 0 || x >= w.sizeX || z >= w.sizeZ { break }
                if Int(r) % 10 < 6 && w.get(x, gy + 1, z) == 0 {
                    w.fillBox(minX: x, minY: gy, minZ: z, maxX: x + 1, maxY: gy, maxZ: z + 1, mat: yellow)
                }
                r += 1
            }
        }
    }

    // MARK: - Reset (< 100 ms target)

    func reset() {
        let t0 = DispatchTime.now().uptimeNanoseconds
        resetSystems()
        world.journal = nil
        world.restore(snapshotVoxels)
        structural.reset()
        if let t = tower {
            members = MemberGraph(tower: t, world: world)
            members?.extraDelay = collapseDelay
            chain?.reset()
            if let lay = layout, case .level(let i) = content, let lf = SimCore.levelsFile(), i < lf.levels.count {
                level = LevelSession(index: i, def: lf.levels[i], layout: lay, tower: t, world: world)
            }
        }
        world.journal = VoxelJournal()
        time = 0
        bodies.depositSum = .zero; bodies.depositCount = 0
        lastResetMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }

    // MARK: - Damage entry points

    enum Source { case hammer, c4, rpg, laser, nuke, tank, jet, bomb, drum, meteor, quake, tornado, other }

    /// All explosions (weapons, drums, meteors) route through here.
    func explode(at p: SIMD3<Float>, radius r: Float, damage dmg: Float, source: Source) {
        let w = world
        let triggered = w.digSphere(center: p, radius: r, damage: dmg)
        // city explosive props (v2): delayed secondaries
        if scene == .city {
            for c in triggered.prefix(6) {
                pendingBlasts.append((time + 0.15 + rng.range(0, 0.25), w.center(of: c), 4, 300))
            }
        }
        // glass: overpressure out to 3 r (delay d / 340)
        panes.shockwave(at: p, radius: min(r * 3, scene == .city ? 45 : 8), world: w, now: time)
        // chain-reaction props
        if let ch = chain {
            let ds = w.destroyedSpecial
            w.destroyedSpecial.removeAll()
            if !ds.isEmpty { ch.notifyDestroyed(ds, hitDirection: nil, voxelSize: w.s) }
            if source != .drum { ch.notifyBlast(at: p, radius: r * 1.5) }
        }
        // rigid bodies: radial impulse
        for b in bodies.bodies where !b.kinematic {
            let d = b.pos - p
            let l = simd_length(d)
            let reach = r * 4 + b.radius
            if l > reach { continue }
            let k = (1 - l / reach) * dmg * 0.08 / max(pow(b.mass, 0.33), 1)
            b.vel += (l > 0.01 ? d / l : SIMD3(0, 1, 0)) * k + SIMD3(0, k * 0.4, 0)
            b.omega += rng.unitVector() * k * 0.3
            b.sleepTimer = 0
        }
        // exposed rebar: bent bars with hanging chunks
        if scene == .demolition && source != .hammer {
            let lo = w.cell(at: p - SIMD3(repeating: r)), hi = w.cell(at: p + SIMD3(repeating: r))
            let n = w.countMaterials(x0: lo.x, y0: lo.y, z0: lo.z, x1: hi.x, y1: hi.y, z1: hi.z) { $0 == UInt8(MR_MAT_REBAR) }
            if n > 20 {
                rebar.spawn(at: p + SIMD3(0, r * 0.6, 0), outward: SIMD3(rng.range(-1, 1), 0, rng.range(-1, 1)), count: min(3, 1 + n / 200), voxelSize: w.s)
            }
            rebar.disturb(at: p, strength: 3, radius: r * 4)
        }
        // feedback
        let cam = fx?.cameraPos ?? p
        let dist = simd_distance(cam, p)
        let power = r / (scene == .city ? 3 : 0.8)
        fx?.emitExplosion(at: p, power: power)
        fx?.addLight(at: p, color: SIMD3(1, 0.7, 0.35), intensity: 10 * power, radius: r * 6)
        sound?.playAt(r > (scene == .city ? 8 : 2.5) ? .bigExplosion : .explosion, position: p, volume: 1)
        shake.addImpact(massKg: dmg * r * r * 40, distance: dist)
    }

    /// Hammer / melee hit on a cell (glass hits shatter the coplanar pane — GL-2).
    func hammerHit(cell c: SIMD3<Int>, normal n: SIMD3<Float>, radius r: Float, damage dmg: Float) {
        let w = world
        let m = w.get(c.x, c.y, c.z)
        if VoxelWorld.isPaneGlass(m) {
            let cells = w.shatterGlass(cell: c, normal: n, radius: scene == .city ? 2 : 8)
            fx?.emitGlassShards(at: w.center(of: c), normal: n, count: min(120, 10 + cells.count / 2), spread: w.s * 4)
            sound?.playAt(.glassBreak, position: w.center(of: c), volume: 0.9)
            return
        }
        // centred on the hit cell (GL fix: + 0.5)
        let center = w.center(of: c)
        w.digSphere(center: center, radius: r, damage: dmg, scorch: false,
                    immune: scene == .demolition ? [UInt8(MR_MAT_REBAR)] : [])
        let ds = w.destroyedSpecial
        w.destroyedSpecial.removeAll()
        if let ch = chain, !ds.isEmpty { ch.notifyDestroyed(ds, hitDirection: -n, voxelSize: w.s) }
        fx?.emitImpactSpark(at: center + n * w.s * 0.5, normal: n)
        fx?.emitDebrisBits(at: center + n * w.s * 0.5, color: art.albedo(for: m), count: 10, speed: 2.5, size: w.s * 0.6)
        sound?.playAt(m == UInt8(MR_MAT_WOOD_FLOOR) || m == UInt8(MR_MAT_WOOD_FURN) ? .woodSnap : .hammer, position: center, volume: 0.8)
        shake.add(0.08)
    }

    /// Continuous laser cut (radius in metres, dps damage).
    func laserDig(at p: SIMD3<Float>, normal n: SIMD3<Float>, radius r: Float, damage dmg: Float) {
        let w = world
        let c = w.cell(at: p - n * w.s * 0.5)
        if VoxelWorld.isPaneGlass(w.get(c.x, c.y, c.z)) {
            w.shatterGlass(cell: c, normal: n, radius: scene == .city ? 2 : 6)
            fx?.emitGlassShards(at: p, normal: n, count: 20, spread: w.s * 3)
            return
        }
        w.digSphere(center: p, radius: r, damage: dmg, scorch: true)
        let ds = w.destroyedSpecial
        w.destroyedSpecial.removeAll()
        if let ch = chain, !ds.isEmpty { ch.notifyDestroyed(ds, hitDirection: -n, voxelSize: w.s) }
    }

    // MARK: - Disaster hooks

    func quakeDamageSample(pga: Float, rng r: inout SimRandom) {
        let w = world
        if scene == .demolition {
            // glass rattles out of the frames, partitions crack
            if let t = tower, !t.glassBoxes.isEmpty {
                let (mn, mx) = t.glassBoxes[r.int(t.glassBoxes.count)]
                let c = SIMD3<Int>(mn.x + r.int(max(1, mx.x - mn.x + 1)), mn.y + r.int(max(1, mx.y - mn.y + 1)), mn.z + r.int(max(1, mx.z - mn.z + 1)))
                let n: SIMD3<Float> = (mx.x - mn.x) < (mx.z - mn.z) ? SIMD3(1, 0, 0) : SIMD3(0, 0, 1)
                let cells = w.shatterGlass(cell: c, normal: n, radius: 10, limit: 200)
                if !cells.isEmpty {
                    fx?.emitGlassShards(at: w.center(of: c), normal: n, count: min(80, cells.count / 2 + 8), spread: 0.6)
                    sound?.playAt(.glassRain, position: w.center(of: c), volume: 0.6)
                }
            }
            if let lay = layout, !lay.buildings.isEmpty, pga > 0.4 {
                let b = lay.buildings[r.int(lay.buildings.count)]
                let p = (SIMD3<Float>(Float(b.minC.x + r.int(max(1, b.maxC.x - b.minC.x))), Float(b.maxC.y - r.int(20)), Float(b.minC.z + r.int(max(1, b.maxC.z - b.minC.z)))) + 0.5) * w.s
                w.digSphere(center: p, radius: 0.25, damage: 40 * pga, scorch: false)
            }
        } else {
            guard !w.footprints.isEmpty else { return }
            let f = w.footprints[r.int(w.footprints.count)]
            let x = Int(f.x) + r.int(max(1, Int(f.z - f.x) + 1)), z = Int(f.y) + r.int(max(1, Int(f.w - f.y) + 1))
            var top = w.sizeY - 1
            while top > w.groundY && w.get(x, top, z) == 0 { top -= 1 }
            if top <= w.groundY + 2 { return }
            let y = w.groundY + 1 + r.int(top - w.groundY)
            w.digSphere(center: w.center(of: SIMD3(x, y, z)), radius: 1.2 + pga, damage: 90 * pga, scorch: false)
            if r.float() < 0.5 { fx?.emitDust(at: w.center(of: SIMD3(x, y, z)), size: 3) }
        }
    }

    func tornadoStrip(base: SIMD3<Float>, core rc: Float, height: Float, lifted: inout Set<Int>, maxLifted: Int, rng r: inout SimRandom) {
        let w = world
        let ang = r.range(0, 2 * .pi)
        let rad = sqrt(r.float()) * rc * 1.3
        let px = base.x + cos(ang) * rad, pz = base.z + sin(ang) * rad
        let x = Int(floor(px / w.s)), z = Int(floor(pz / w.s))
        guard x >= 0, z >= 0, x < w.sizeX, z < w.sizeZ else { return }
        let maxY = min(w.sizeY - 1, Int((base.y + height) / w.s))
        var y = maxY
        while y > w.groundY && w.get(x, y, z) == 0 { y -= 1 }
        if y <= w.groundY { return }
        let k = scene == .demolition ? 2 : 0      // chunk half size in cells (5^3 at 10 cm, 1^3 at 1 m)
        var n = 0
        var hist: [UInt8: Int] = [:]
        for zz in (z - k)...(z + k) { for yy in max(w.groundY + 1, y - k)...(y + k) { for xx in (x - k)...(x + k) {
            let m = w.get(xx, yy, zz)
            if m == 0 || m == UInt8(MR_MAT_BEDROCK) { continue }
            hist[m, default: 0] += 1
            w.setVoxel(xx, yy, zz, 0)
            n += 1
        } } }
        if n == 0 { return }
        let mat = hist.max { $0.value < $1.value }!.key
        let p = w.center(of: SIMD3(x, y, z))
        if VoxelWorld.isGlass(mat) {
            fx?.emitGlassShards(at: p, normal: SIMD3(0, 1, 0), count: 12, spread: 0.3)
            return
        }
        if lifted.count < maxLifted, let b = bodies.makeChunk(at: p, half: SIMD3(repeating: Float(2 * k + 1) * w.s * 0.5), mat: mat, voxels: n, world: w) {
            let d = SIMD3<Float>(p.x - base.x, 0, p.z - base.z)
            let tang = simd_length(d) > 0.01 ? SIMD3<Float>(-d.z, 0, d.x) / simd_length(d) : SIMD3(1, 0, 0)
            b.vel = tang * 6 + SIMD3(0, 5, 0)
            b.omega = r.unitVector() * 4
            b.lifted = true
            lifted.insert(b.id)
        } else {
            fx?.emitDebrisBits(at: p, color: art.albedo(for: mat), count: 8, speed: 6, size: w.s)
        }
    }

    func meteorImpact(at p: SIMD3<Float>, radius r: Float) {
        explode(at: p, radius: r, damage: 300, source: .meteor)
        panes.shockwave(at: p, radius: scene == .city ? 60 : 15, world: world, now: time)
        fx?.emitDustSurge(at: p, radius: r * 1.5, speed: scene == .city ? 20 : 6, count: Int(400 * dustScale))
        sound?.playAt(.meteor, position: p, volume: 1)
        if let m = members { m.addImpact(atCell: world.cell(at: p), load: 2.0e5) }
        let cam = fx?.cameraPos ?? p
        shake.addImpact(massKg: scene == .city ? 5e6 : 4e5, distance: simd_distance(cam, p))
    }

    // MARK: - Frame update

    func update(dt rawDt: Float) {
        if replay.playing { return }
        let dt = min(rawDt, 1.0 / 20.0)
        time += dt
        world.journal?.mark(time: time)
        if (world.journal?.entries.count ?? 0) > 5_000_000 { world.journal = VoxelJournal(); replay.reset() }
        disasters.update(dt: dt, core: self)
        // chain props triggered by any voxel destruction this frame
        if let ch = chain {
            let ds = world.destroyedSpecial
            world.destroyedSpecial.removeAll()
            if !ds.isEmpty { ch.notifyDestroyed(ds, hitDirection: nil, voxelSize: world.s) }
            ch.update(dt: dt, fx: fx, sound: sound)
        } else {
            world.destroyedSpecial.removeAll()
        }
        // delayed secondaries
        if !pendingBlasts.isEmpty {
            let due = pendingBlasts.filter { $0.0 <= time }
            pendingBlasts.removeAll { $0.0 <= time }
            for b in due { explode(at: b.1, radius: b.2, damage: b.3, source: .other) }
        }
        // member graph (tower)
        if let mg = members {
            mg.update(dt: dt, world: world)
            for e in mg.consumeEvents() { handle(e, mg) }
            processBodyJobs()
            updateTelegraphs(dt, mg)
        }
        // loose voxel clusters (city buildings / demo leftovers)
        let clusters = structural.step(world: world)
        for c in clusters {
            if let b = bodies.makeBody(fromCells: c, world: world) {
                b.vel = SIMD3(0, -0.5, 0)
                lastCollapseMass = b.mass
            }
            // P0-2: keep the journal (no trim) so the solver re-checks what this cluster supported
            sound?.playAt(.collapse, position: world.center(of: world.coords(of: c[0])), volume: min(1, Float(c.count) / 4000 + 0.3))
        }
        // rigid bodies + baking
        bodies.onImpact = { [weak self] b, p, v in self?.bodyImpact(b, p, v) }
        bodies.update(dt: dt, world: world, fx: fx)
        bodies.processBakes(world: world)
        // P0-5: collapse watchdog (telegraph timeout every frame; body sweep every 0.5 s)
        watchdog.update(dt: dt, sim: self)
        // rebar pendulums
        var torn = rebar.update(dt: dt, groundShake: disasters.currentPGA)
        if Int(time * 2) != Int((time - dt) * 2) {
            let w = world
            torn += rebar.detachUnanchored { a in
                let c = w.cell(at: a)
                for dz in -2...2 { for dy in -2...2 { for dx in -2...2 where w.isSolid(c.x + dx, c.y + dy, c.z + dz) { return true } } }
                return false
            }
        }
        for (p, h, m, v) in torn {
            if let b = bodies.makeChunk(at: p, half: h, mat: m, voxels: Int(h.x * h.y * h.z * 8 / pow(world.s, 3)), world: world) {
                b.vel = v; b.generation = 2
                sound?.playAt(.concreteCrack, position: p, volume: 0.4)
            }
        }
        // pane shockwaves
        for (p, n, count) in panes.update(now: time, world: world) {
            fx?.emitGlassShards(at: p, normal: n, count: min(140, 8 + count / 3), spread: scene == .city ? 2 : 0.8)
            sound?.playAt(count > 200 ? .glassRain : .glassBreak, position: p, volume: 0.7)
        }
        shake.update(dt: dt)
        // level
        if let lv = level {
            let quiet = bodies.activeCount == 0 && telegraphs.isEmpty && bodies.pendingBakeJobs == 0 && (chain?.activeCount ?? 0) == 0
            let measureNow = Int(time * 2) != Int((time - dt) * 2)
            lv.update(dt: dt, world: world, quiet: quiet, deposit: (bodies.depositSum, bodies.depositCount), measureNow: measureNow)
        }
        replay.record(time: time, bodies: bodies.bodies)
    }

    // MARK: - Diagnostics export (P0-6)

    var floatingBodyCount: Int { watchdog.floatingBodies }
    var watchdogCounters: String {
        "wake=\(watchdog.forcedWakes) shatter=\(watchdog.forceShatters) frag=\(watchdog.removedFragments) tgTimeout=\(watchdog.timedOutTelegraphs)"
    }

    /// One-shot scene state dump for the debug drawer / bug reports (no Metal needed).
    func exportDiagnostics() -> String {
        func f1(_ v: Float) -> String { String(format: "%.1f", v) }
        func f2(_ v: Float) -> String { String(format: "%.2f", v) }
        var lines: [String] = []
        lines.append("=== MetroRaze scene diagnostics @ t=" + f2(time) + " ===")
        lines.append("grid \(world.sizeX)x\(world.sizeY)x\(world.sizeZ) voxel=\(world.s)m scene=\(scene) content=\(content)")
        lines.append("voxels: totalStart=\(world.totalSolidAtStart) now=\(world.countSolidAboveGround()) destroyed=\(world.destroyedCount)")
        lines.append("solver: pendingSeeds=\(structural.pendingSeedCount) removedJournal=\(world.removedSinceLastCheck.count) addedJournal=\(world.addedSinceCheck.count) budget=\(Int(structural.frameBudget))")
        if let mg = members {
            let alive = mg.members.filter { $0.state == .alive }.count
            lines.append("members: \(mg.members.count) alive=\(alive) failed=\(mg.failedCount) hangMax=\(Int(mg.maxHangStoreys)) pga=\(f2(mg.lateralPGA))")
        }
        lines.append("telegraphs: \(telegraphs.count) started=\(telegraphsStarted) cancelled=\(telegraphsCancelled) watchdogTimeout=\(watchdog.timedOutTelegraphs)")
        for (id, tg) in telegraphs.sorted(by: { $0.key < $1.key }) {
            lines.append("  tg#\(id) t=\(f1(tg.time))/\(f1(tg.duration)) bodies=\(tg.bodyIDs.count) extracted=\(tg.extracted.count)")
        }
        lines.append("bodies: \(bodies.activeCount) floating=\(watchdog.floatingBodies) \(watchdogCounters)")
        for b in bodies.bodies where !b.kinematic && watchdog.floatingIDs.contains(b.id) {
            let aabb = b.worldAABB()
            lines.append("  floating#\(b.id) pos=(\(f1(b.pos.x)),\(f1(b.pos.y)),\(f1(b.pos.z))) aabbY=\(f1(aabb.0.y))-\(f1(aabb.1.y)) vel=\(f2(simd_length(b.vel))) vox=\(b.voxelTotal)")
        }
        lines.append("rebar hangers: \(rebar.hangers.count) outsideRubble: \(bodies.outsideRubble.count)")
        lines.append("--- collapse log (tail) ---")
        for l in collapseLog.suffix(24) { lines.append(l) }
        return lines.joined(separator: "\n")
    }

    // MARK: - Collapse events

    private func handle(_ e: MemberGraph.Event, _ mg: MemberGraph) {
        switch e {
        case .warningStarted(let id, let trigger, let atRisk, let duration):
            telegraphsStarted += 1
            startTelegraph(id: id, trigger: trigger, atRisk: atRisk, duration: duration, mg)
        case .warningCancelled(let id):
            telegraphsCancelled += 1
            cancelTelegraph(id, mg)
            collapseLog.append(String(format: "%.2f warning %d cancelled", time, id))
        case .warningExpired(let id, let failed):
            if failed {
                if telegraphs[id] != nil {
                    bodies.releaseKinematic(warning: id, angularSpeed: 0.35)
                    for k in bodyJobs.indices where bodyJobs[k].telegraph == id { bodyJobs[k].telegraph = 0 }
                    telegraphs[id] = nil
                }
                sound?.playAt(.collapse, position: mg.member(0).center, volume: 1)
            } else {
                cancelTelegraph(id, mg)
            }
            collapseLog.append(String(format: "%.2f warning %d expired failed=%@", time, id, failed ? "yes" : "no"))
        case .released(let list):
            releaseMembers(list, mg)
        }
    }

    /// P0-5: telegraph hard timeout. A leaning slab must never lean forever: release the
    /// kinematic bodies as dynamics so they fall, retag queued jobs to immediate dynamics.
    func forceReleaseTelegraph(id: Int, byWatchdog: Bool) {
        guard telegraphs[id] != nil else { return }
        bodies.releaseKinematic(warning: id, angularSpeed: 0.35)
        for k in bodyJobs.indices where bodyJobs[k].telegraph == id { bodyJobs[k].telegraph = 0 }
        telegraphs[id] = nil
        collapseLog.append(String(format: "%.2f telegraph %d force-released%@ (hard timeout)", time, id, byWatchdog ? " by watchdog" : ""))
    }

    private func groupKey(_ m: MemberGraph.Member, _ t: TowerModel) -> Int {
        let lx = Int(m.center.x / world.s) - t.originCell.x
        let lz = Int(m.center.z / world.s) - t.originCell.z
        return (m.storey * 3 + t.bay(ofLocal: max(0, lx))) * 3 + t.bay(ofLocal: max(0, lz))
    }

    private func releaseMembers(_ list: [Int], _ mg: MemberGraph) {
        guard let t = tower else { return }
        releasedMembers += list.count
        var groups: [Int: [Int]] = [:]
        for mi in list where !bodyMembers.contains(mi) {
            groups[groupKey(mg.member(mi), t), default: []].append(mi)
        }
        for (_, ms) in groups.sorted(by: { $0.key < $1.key }) {
            for mi in ms { bodyMembers.insert(mi) }
            bodyJobs.append(BodyJob(members: ms, telegraph: 0))
            // bent rebar at the broken ends that stay attached (stump below a column, beam ends)
            for mi in ms {
                let m = mg.member(mi)
                if m.kind == .column {
                    rebar.spawn(at: SIMD3(m.center.x, Float(m.boxMin.y) * world.s, m.center.z), outward: SIMD3(rng.range(-1, 1), 0, rng.range(-1, 1)), count: 1, voxelSize: world.s)
                } else if (m.kind == .beamX || m.kind == .beamZ) && rng.float() < 0.3 {
                    let end = m.kind == .beamX ? SIMD3<Float>(Float(m.boxMin.x) * world.s, m.center.y, m.center.z) : SIMD3<Float>(m.center.x, m.center.y, Float(m.boxMin.z) * world.s)
                    rebar.spawn(at: end, outward: m.kind == .beamX ? SIMD3(1, 0, 0) : SIMD3(0, 0, 1), count: 1, voxelSize: world.s)
                }
            }
        }
        var mass: Float = 0
        var center = SIMD3<Float>(0, 0, 0)
        for mi in list { let m = mg.member(mi); mass += m.ownMass; center += m.center * m.ownMass }
        if mass > 0 {
            center /= mass
            lastCollapseMass = mass
            let cam = fx?.cameraPos ?? center
            shake.addImpact(massKg: mass, distance: simd_distance(cam, center))
            sound?.playAt(.collapse, position: center, volume: min(1, 0.4 + mass / 2e5))
            sound?.playAt(.steelGroan, position: center, volume: 0.6)
        }
        collapseLog.append(String(format: "%.2f released %d members (%.0f t)", time, list.count, mass / 1000))
        processBodyJobs()
    }

    /// Turn queued member groups into rigid bodies within the per-frame voxel budget.
    /// P0-2: each body job now only takes voxels it OWNS. Part boxes overlap at beam/column
    /// joints and re-voxelise boxes are wider than the actual voxels, so the old take-everything
    /// carve silently destroyed voxels of NEIGHBOURING live members and then trimmed the journal,
    /// which starved the structural check and left leftovers floating. The job keeps a cell only
    /// when every live owner is part of this job; leftover voxels are re-checked by the solver.
    private func processBodyJobs() {
        guard let t = tower, let mg = members, !bodyJobs.isEmpty else { return }
        var budget = bodyJobVoxelBudget
        world.trackStructuralRemovals = false
        while budget > 0 && !bodyJobs.isEmpty {
            let job = bodyJobs.removeFirst()
            let jobMembers = Set(job.members)
            let voxelFilter: (SIMD3<Int>) -> Bool = { cell in
                let owners = mg.members(atCell: cell)
                for mi in owners where !jobMembers.contains(mi) {
                    let m = mg.member(mi)
                    if !m.extracted && m.state != .failed { return false }   // a live neighbour owns this voxel
                }
                return true
            }
            var parts: [TowerPart] = []
            for mi in job.members { for pi in mg.member(mi).parts { parts.append(t.parts[pi]); budget -= t.parts[pi].volumeCells } }
            var orig: [(Int32, UInt8)] = []
            let tgActive = job.telegraph != 0 && telegraphs[job.telegraph] != nil
            let journal = world.journal
            if tgActive { world.journal = nil }
            let b = bodies.makeBody(fromParts: parts, world: world, original: &orig, voxelFilter: voxelFilter)
            world.journal = journal
            if tgActive, var tg = telegraphs[job.telegraph] {
                tg.original.append(contentsOf: orig)
                if let b = b {
                    b.tower = true
                    b.members = job.members
                    bodies.setKinematicTilt(b, pivot: tg.pivot, axis: tg.axis, warning: tg.id)
                    let k = min(1, tg.time / max(tg.duration, 0.1))
                    bodies.applyTilt(b, angle: (0.5 + 3.0 * k * k) * .pi / 180)
                    tg.bodyIDs.append(b.id)
                }
                telegraphs[job.telegraph] = tg
            } else if let b = b {
                b.tower = true
                b.members = job.members
                b.vel = SIMD3(0, -0.3, 0)
                b.omega = rng.unitVector() * 0.15
            }
        }
        world.trackStructuralRemovals = true
        // P0-2: journal entries from this job are KEPT. The removals carve this body out; the
        // structural solver re-seeds around them and re-checks what the body used to support.
    }

    private func startTelegraph(id: Int, trigger: Int, atRisk: [Int], duration: Float, _ mg: MemberGraph) {
        guard let t = tower else { return }
        let tm = mg.member(trigger)
        // choose the members to tilt: nearest at-risk members first, within the render part budget
        let cand = atRisk.filter { mg.member($0).state != .failed && !mg.member($0).extracted }
            .sorted { simd_distance(mg.member($0).center, tm.center) < simd_distance(mg.member($1).center, tm.center) }
        var chosen: [Int] = []
        var partCount = 0
        for mi in cand {
            let n = mg.member(mi).parts.count
            if partCount + n > telegraphPartBudget { continue }
            chosen.append(mi); partCount += n
        }
        // hinge: far edge (away from the failing member) at the base of the lowest tilted storey
        var lo = SIMD3<Float>(Float(tm.boxMin.x), Float(tm.boxMin.y), Float(tm.boxMin.z)) * world.s
        var hi = SIMD3<Float>(Float(tm.boxMax.x + 1), Float(tm.boxMax.y + 1), Float(tm.boxMax.z + 1)) * world.s
        for mi in chosen {
            let m = mg.member(mi)
            lo = pointwiseMin(lo, SIMD3<Float>(Float(m.boxMin.x), Float(m.boxMin.y), Float(m.boxMin.z)) * world.s)
            hi = pointwiseMax(hi, SIMD3<Float>(Float(m.boxMax.x + 1), Float(m.boxMax.y + 1), Float(m.boxMax.z + 1)) * world.s)
        }
        let mid = (lo + hi) * 0.5
        var d = SIMD3<Float>(tm.center.x - mid.x, 0, tm.center.z - mid.z)
        if simd_length(d) < 0.05 { d = SIMD3(rng.range(-1, 1), 0, rng.range(-1, 1)) }
        d = simd_normalize(d)
        let axis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), d))
        // pivot: far side of the tilted block, along -d
        let half = (hi - lo) * 0.5
        let pivot = SIMD3<Float>(mid.x - d.x * half.x, chosen.isEmpty ? tm.center.y : lo.y, mid.z - d.z * half.z)
        var tg = Telegraph(id: id, bodyIDs: [], original: [], extracted: [], duration: duration, pivot: pivot, axis: axis, seam: [])
        telegraphs[id] = tg
        if !chosen.isEmpty {
            var groups: [Int: [Int]] = [:]
            for mi in chosen { groups[groupKey(mg.member(mi), t), default: []].append(mi) }
            for (_, ms) in groups.sorted(by: { $0.key < $1.key }) { bodyJobs.append(BodyJob(members: ms, telegraph: id)) }
            mg.setExtracted(chosen, true)
            for mi in chosen { bodyMembers.insert(mi) }
            tg.extracted = chosen
        }
        // seam points for dust jets: along the hinge plane at the trigger and the block base
        for k in 0..<6 {
            let f = Float(k) / 5
            tg.seam.append(SIMD3(lo.x + (hi.x - lo.x) * f, lo.y + 0.1, tm.center.z) * SIMD3(1, 1, 0) + SIMD3(0, 0, lo.z + (hi.z - lo.z) * (1 - f)))
        }
        tg.seam.append(tm.center)
        telegraphs[id] = tg
        // crack the trigger member's voxels progressively (visible cracks)
        crackMember(tm, level: 1)
        sound?.playAt(.steelGroan, position: tm.center, volume: 0.8)
        sound?.playAt(.rumble, position: tm.center, volume: 0.5)
        collapseLog.append(String(format: "%.2f warning %d trigger %d (%@ L%d) atRisk %d tilt %d dur %.2f", time, id, trigger,
                                  "\(tm.kind)", tm.storey, atRisk.count, chosen.count, duration))
    }

    private func crackMember(_ m: MemberGraph.Member, level: Int) {
        var n = 0
        let w = world
        let step = 3
        for z in stride(from: m.boxMin.z, through: m.boxMax.z, by: step) {
            for y in stride(from: m.boxMin.y, through: m.boxMax.y, by: step) {
                for x in stride(from: m.boxMin.x, through: m.boxMax.x, by: step) where (x + y * 7 + z * 13) % 5 == 0 {
                    w.setCrack(x, y, z, level: level)
                    n += 1
                    if n > 4000 { return }
                }
            }
        }
    }

    private func cancelTelegraph(_ id: Int, _ mg: MemberGraph) {
        guard let tg = telegraphs[id] else { return }
        bodyJobs.removeAll { $0.telegraph == id }
        for bid in tg.bodyIDs { if let b = bodies.bodies.first(where: { $0.id == bid }) { bodies.remove(b) } }
        // exact restore of the extracted voxels
        let journal = world.journal
        world.journal = nil
        for (i, v) in tg.original { world.setRaw(index: Int(i), v) }
        world.journal = journal
        mg.setExtracted(tg.extracted, false)
        for mi in tg.extracted { bodyMembers.remove(mi) }
        telegraphs[id] = nil
    }

    private func updateTelegraphs(_ dt: Float, _ mg: MemberGraph) {
        for (id, var tg) in telegraphs {
            tg.time += dt
            let k = min(1, tg.time / max(tg.duration, 0.1))
            let angle = (0.5 + 3.0 * k * k) * .pi / 180          // 0.5 deg -> 3.5 deg
            for b in bodies.bodies(forWarning: id) { bodies.applyTilt(b, angle: angle) }
            // seam dust 40 -> 260 / s, groans + cracks
            let rate = (40 + 220 * k) * dt * dustScale
            let per = max(1, Int(rate / Float(max(tg.seam.count, 1))))
            for p in tg.seam { fx?.emitDust(at: p, size: 0.4 + Float(per) * 0.05) }
            tg.groanTimer -= dt
            if tg.groanTimer <= 0 {
                tg.groanTimer = 0.6 - 0.4 * k
                sound?.playAt(rng.float() < 0.5 ? .steelGroan : .concreteCrack, position: tg.pivot, volume: 0.4 + 0.5 * k)
                shake.add(0.04 + 0.1 * k)
            }
            tg.crackTimer -= dt
            if tg.crackTimer <= 0 {
                tg.crackTimer = 0.4
                if let w = mg.warningList.first(where: { $0.id == id }) { crackMember(mg.member(w.trigger), level: 1 + Int(k * 2.9)) }
            }
            telegraphs[id] = tg
        }
    }

    // MARK: - Body impacts

    private func bodyImpact(_ b: RigidBody, _ p: SIMD3<Float>, _ v: Float) {
        let w = world
        let m = b.mass
        let cam = fx?.cameraPos ?? p
        let dist = simd_distance(cam, p)
        let mat = b.parts.first?.mat ?? UInt8(MR_MAT_CONCRETE)
        // dust: impact puff + ground-hugging surge for heavy chunks
        fx?.emitDust(at: p, size: min(6, 0.3 + pow(m, 0.33) * 0.05))
        if m > 1500 && v > 3 {
            let count = Int(max(200, min(1500, pow(m, 1.0 / 3.0) * 40)) * dustScale)
            fx?.emitDustSurge(at: SIMD3(p.x, max(p.y, w.groundTopM), p.z), radius: min(8, 0.5 + pow(m, 0.33) * 0.06), speed: min(12, 2 + v * 0.8), count: count)
        }
        // per-material fracture feedback
        switch Int32(mat) {
        case MR_MAT_BRICK, MR_MAT_BRICK_PART, MR_MAT_BRICK_LOOSE:
            sound?.playAt(.brickFall, position: p, volume: min(1, 0.3 + v / 20))
            fx?.emitDebrisBits(at: p, color: art.albedo(for: mat), count: min(60, Int(pow(m, 0.33) * 2)), speed: 3, size: w.s * 1.5)
        case MR_MAT_WOOD, MR_MAT_WOOD_FLOOR, MR_MAT_WOOD_FURN, MR_MAT_WOOD_PLANK:
            sound?.playAt(.woodSnap, position: p, volume: min(1, 0.3 + v / 20))
            fx?.emitDebrisBits(at: p, color: art.albedo(for: mat), count: min(40, Int(pow(m, 0.33) * 2)), speed: 3, size: w.s * 0.8)
        default:
            sound?.playAt(m > 5000 ? .collapse : .debris, position: p, volume: min(1, 0.25 + v / 15))
        }
        shake.addImpact(massKg: m * min(1, v / 8), distance: dist)
        sound?.setRumble(min(1, m / 4e5))
        // collateral: heavy impacts damage what they land on. Small fragments (well under a
        // carton of voxels) must NOT crater: a 1-2 voxel chip punching a ~1 m sphere per touch
        // kept the pile permanently re-flooding and re-detaching (infinite churn, nothing ever
        // settled). Only real chunks dig.
        if v > 4 && Float(b.voxelTotal) >= 64 {
            let r = min(scene == .city ? 4 : 1.2, 0.1 + pow(m, 0.33) * (scene == .city ? 0.06 : 0.025))
            w.digSphere(center: p, radius: r, damage: min(400, v * pow(m, 0.33) * 0.8), scorch: false, maxVoxels: 20_000)
        }
        if let mg = members { mg.addImpact(atCell: w.cell(at: p), load: m * 9.81 * (1 + v / 3)) }
        chain?.notifyImpact(at: p, speed: v)
        rebar.disturb(at: p, strength: min(6, v * 0.6), radius: 3)
    }

    // MARK: - Rendering

    /// Bodies (parts), rebar, disasters, permanent outside rubble — largest faces first, within budget.
    func entities(budget: Int) -> [SimEntity] {
        var out: [SimEntity] = []
        out.append(contentsOf: disasters.entities())
        out.append(contentsOf: rebar.entities())
        var parts: [(Float, SimEntity)] = []
        let dbg = debugSupportView
        let src: [(SIMD3<Float>, Quat, [BodyPart], Float, Int)] = replay.playing
            ? replay.playbackBodies().map { ($0.0, $0.1, $0.2, $0.3, -1) }
            : bodies.bodies.map { ($0.pos, $0.rot, $0.parts, $0.seed, $0.id) }
        for (pos, rot, ps, seed, bodyID) in src {
            // P0-6 debug view: green = supported, yellow = telegraph tilt, red = floating, blue = sleeping
            var dbgColor: SIMD3<Float>? = nil
            var dbgEmissive: Float = 0
            if dbg, bodyID >= 0 {
                switch watchdog.state(of: bodies.bodies.first { $0.id == bodyID }!) {
                case .telegraph: dbgColor = SIMD3(0.9, 0.85, 0.1); dbgEmissive = 0.35
                case .floating: dbgColor = SIMD3(0.95, 0.15, 0.1); dbgEmissive = 0.6
                case .sleeping: dbgColor = SIMD3(0.2, 0.45, 0.9); dbgEmissive = 0.15
                case .supported: dbgColor = SIMD3(0.2, 0.85, 0.25); dbgEmissive = 0.0
                }
            }
            for p in ps {
                let h = p.half
                let area = max(h.x * h.y, max(h.y * h.z, h.x * h.z))
                var e = SimEntity(center: pos + rot.rotate(p.center), half: h, rot: rot, color: art.albedo(for: p.mat))
                e.pattern = Int32(SimCore.pattern(for: p.mat))
                e.rough = 0.85
                if p.glass { e.metal = 0; e.rough = 0.08 }
                if p.mat == UInt8(MR_MAT_REBAR) || p.mat == UInt8(MR_MAT_WIN_FRAME) || p.mat == UInt8(MR_MAT_STEEL) { e.metal = 0.7; e.rough = 0.45 }
                e.emissive = seed
                if let dc = dbgColor { e.color = dc; e.emissive = dbgEmissive; e.pattern = MR_PAT_PLAIN }
                parts.append((area, e))
            }
        }
        for (c, rot, h, mat) in bodies.outsideRubble {
            parts.append((max(h.x * h.y, h.x * h.z) * 0.5, SimEntity(center: c, half: h, rot: rot, color: art.albedo(for: mat), pattern: Int32(SimCore.pattern(for: mat)))))
        }
        let room = max(0, budget - out.count)
        if parts.count > room {
            parts.sort { $0.0 > $1.0 }
            parts.removeLast(parts.count - room)
        }
        out.append(contentsOf: parts.map { $0.1 })
        return out
    }

    static func pattern(for m: UInt8) -> Int32 {
        switch Int32(m) {
        case MR_MAT_REBAR: return MR_PAT_REBAR
        case MR_MAT_GLASS, MR_MAT_GLASS_CURTAIN, MR_MAT_GLASS_PLAIN, MR_MAT_GLASS_SHARD: return MR_PAT_GLASSY
        case MR_MAT_CONCRETE, MR_MAT_CONC_CORE, MR_MAT_CONC_SKIN, MR_MAT_RUBBLE, MR_MAT_TRIM, MR_MAT_VIADUCT: return MR_PAT_CONCRETE
        case MR_MAT_WOOD, MR_MAT_WOOD_FLOOR, MR_MAT_WOOD_FURN, MR_MAT_WOOD_PLANK: return MR_PAT_WOODGRAIN
        case MR_MAT_BRICK, MR_MAT_BRICK_PART, MR_MAT_BRICK_LOOSE: return MR_PAT_BRICKWORK
        default: return MR_PAT_DEBRIS
        }
    }

    /// Anything moving / pending (for the "settled" test and slow-mo autoplay).
    var busy: Bool {
        bodies.activeCount > 0 || !telegraphs.isEmpty || bodies.pendingBakeJobs > 0 || disasters.active || (chain?.activeCount ?? 0) > 0
    }

    // MARK: - Replay

    /// Collapse replay: rewind the voxel journal `seconds` and play it back with the body tracks.
    @discardableResult
    func startReplay(seconds: Float = 10) -> Bool {
        guard let j = world.journal, !replay.playing, !j.overflowed else { return false }
        let t0 = max(0, time - seconds)
        let target = j.entryCount(atTime: t0)
        world.journal = nil
        for k in stride(from: j.entries.count - 1, through: target, by: -1) {
            let e = j.entries[k]
            world.setRaw(index: Int(e.index), e.old)
        }
        replay.begin(journal: j, from: t0, to: time, cursor: target)
        return true
    }

    func updateReplay(dt: Float) {
        guard replay.playing, let j = replay.journal else { return }
        let (from, to) = replay.advance(dt: dt)
        if to > from {
            for k in from..<to { let e = j.entries[k]; world.setRaw(index: Int(e.index), e.new) }
        }
        if !replay.playing {
            // finished: make sure every entry has been re-applied, resume journaling
            for k in replay.cursor..<j.entries.count { let e = j.entries[k]; world.setRaw(index: Int(e.index), e.new) }
            world.journal = j
        }
    }

    func stopReplay() {
        guard replay.playing else { return }
        replay.finishNow()
        updateReplay(dt: 0)
    }
}

/// 30 Hz body tracks + journal cursor for the collapse replay.
final class ReplayRecorder {
    struct Frame { var time: Float; var bodies: [(Int, SIMD3<Float>, Quat)] }
    private(set) var frames: [Frame] = []
    private(set) var shapes: [Int: ([BodyPart], Float)] = [:]
    private var lastRecord: Float = -1
    let window: Float = 12
    private(set) var playing = false
    private(set) var playTime: Float = 0
    private(set) var endTime: Float = 0
    private(set) var cursor = 0
    private(set) var journal: VoxelJournal?
    var speed: Float = 0.5

    func reset() { frames.removeAll(); shapes.removeAll(); lastRecord = -1; playing = false; journal = nil; cursor = 0 }

    func record(time: Float, bodies: [RigidBody]) {
        if time - lastRecord < 1.0 / 30.0 { return }
        lastRecord = time
        if bodies.isEmpty && (frames.last?.bodies.isEmpty ?? true) { return }
        var f = Frame(time: time, bodies: [])
        f.bodies.reserveCapacity(bodies.count)
        for b in bodies {
            f.bodies.append((b.id, b.pos, b.rot))
            if shapes[b.id] == nil { shapes[b.id] = (b.parts, b.seed) }
        }
        frames.append(f)
        while let first = frames.first, time - first.time > window { frames.removeFirst() }
        if shapes.count > 4000 {
            let live = Set(frames.flatMap { $0.bodies.map { $0.0 } })
            shapes = shapes.filter { live.contains($0.key) }
        }
    }

    func begin(journal j: VoxelJournal, from t0: Float, to t1: Float, cursor c: Int) {
        journal = j
        playTime = t0
        endTime = t1
        cursor = c
        playing = true
    }

    /// Advance playback; returns the journal entry range to re-apply.
    func advance(dt: Float) -> (Int, Int) {
        guard let j = journal else { return (0, 0) }
        playTime += dt * speed
        if playTime >= endTime { playTime = endTime; playing = false }
        let target = max(cursor, j.entryCount(atTime: playTime))
        let r = (cursor, target)
        cursor = target
        return r
    }

    func finishNow() { playTime = endTime; playing = false }

    var progress: Float {
        guard let f = frames.first else { return 1 }
        return max(0, min(1, (playTime - f.time) / max(endTime - f.time, 0.01)))
    }

    func playbackBodies() -> [(SIMD3<Float>, Quat, [BodyPart], Float)] {
        guard let f = frames.last(where: { $0.time <= playTime }) ?? frames.first else { return [] }
        return f.bodies.compactMap { (id, p, q) in
            guard let s = shapes[id] else { return nil }
            return (p, q, s.0, s.1)
        }
    }
}
