import Foundation
#if canImport(simd)
import simd
#endif

// MARK: - demolition-levels.json

struct LevelsFile: Decodable {
    struct Sector: Decodable {
        let azimuthDeg: Float
        let halfAngleDeg: Float
        let rangeM: Float
    }
    struct Protected: Decodable {
        let id: String
        let name: String
        let rectM: [Float]
        let maxCollateralDamagePct: Float
    }
    struct Loadout: Decodable {
        let weapons: [String]
        let c4Charges: Int
        let rpgRockets: Int
        let shapedHeCharges: Int
        let explosiveBudgetUnits: Int
    }
    struct Stars: Decodable {
        let minDemolitionPct: Float
        let minRemainingExplosives: Int
        let maxCollateralDamagePct: Float
    }
    struct Reward: Decodable { let type: String; let id: String }
    struct Unlock: Decodable { let onClear: [Reward]; let onThreeStar: [Reward] }
    struct Level: Decodable {
        let id: String
        let name: String
        let difficulty: Int
        let timeLimitSec: Float
        let safeCollapseSector: Sector
        let protectedBuildings: [Protected]
        let loadout: Loadout
        let starThresholds: [String: Stars]
        let unlockReward: Unlock
    }
    let arenaM: [Float]
    let levels: [Level]

    static func loadBundled() throws -> LevelsFile {
        try ArtCatalog.loadResource(LevelsFile.self, name: "demolition-levels")
    }
}

/// Which content the 10 cm demolition field shows.
enum DemoContent: Equatable {
    case sandbox            // 8F test tower, everything unlocked
    case level(Int)         // 0..2 -> L1..L3
    var title: String {
        switch self {
        case .sandbox: return "TEST TOWER (SANDBOX)"
        case .level(let i): return "LEVEL \(i + 1)"
        }
    }
}

/// Placement of a level inside the 25.6 m (or 38.4 m) demolition grid.
/// The JSON arena is 240 m wide and L2/L3 call for 12F/16F towers; the resident 10 cm grid is
/// 25.6 x 32 x 25.6 m, so every level uses the 8F blueprint (30 m) and a scaled-down site plan
/// that keeps the JSON's relative directions, sector azimuths, budgets and star thresholds.
struct LevelLayout {
    struct Building {
        var id: String
        var name: String
        var minC: SIMD3<Int>   // cells (y = first cell above ground)
        var maxC: SIMD3<Int>
        var maxCollateralPct: Float
        var style: Int         // 0 brick office, 1 concrete + glass, 2 pier deck, 3 metro canopy
    }
    var towerOrigin: SIMD3<Int>
    var spawn: SIMD3<Float>
    var spawnYaw: Float
    var buildings: [Building]

    /// Cell placements for a 256-wide frame; `offset` = (size - 256) / 2 for the 384 grid.
    static func make(_ index: Int, groundCell gy: Int, offset o: Int, s: Float) -> LevelLayout {
        func b(_ id: String, _ name: String, _ x0: Int, _ z0: Int, _ x1: Int, _ z1: Int, h: Float, _ pct: Float, _ style: Int) -> Building {
            Building(id: id, name: name, minC: SIMD3(x0 + o, gy + 1, z0 + o), maxC: SIMD3(x1 + o, gy + Int(h / s), z1 + o),
                     maxCollateralPct: pct, style: style)
        }
        let top = Float(gy + 1) * s
        let off = Float(o) * s
        switch index {
        case 0:
            return LevelLayout(towerOrigin: SIMD3(48 + o, gy + 1, 28 + o), spawn: SIMD3(12.8 + off, top, 1.0 + off), spawnYaw: 0, buildings: [
                b("L1_P1", "派出所 Police Station", 212, 40, 255, 170, h: 7, 25, 0),
                b("L1_P2", "银行支行 Bank Branch", 0, 40, 43, 170, h: 6, 25, 1),
                b("L1_P3", "公寓楼 Apartment Block", 70, 236, 186, 255, h: 9, 25, 0),
            ])
        case 1:
            return LevelLayout(towerOrigin: SIMD3(64 + o, gy + 1, 48 + o), spawn: SIMD3(3.0 + off, top, 14.0 + off), spawnYaw: .pi / 2, buildings: [
                b("L2_P1", "双塔B Twin Tower B", 232, 60, 255, 196, h: 16, 12, 1),
                b("L2_P2", "滨河酒店 Riverside Hotel", 0, 216, 50, 255, h: 8, 20, 0),
                b("L2_P3", "滨河步道桥头 Promenade Pier", 0, 0, 200, 12, h: 1.5, 20, 2),
                b("L2_P4", "地铁站 Metro Station", 205, 0, 255, 40, h: 4, 20, 3),
            ])
        default:
            return LevelLayout(towerOrigin: SIMD3(32 + o, gy + 1, 64 + o), spawn: SIMD3(23.0 + off, top, 3.0 + off), spawnYaw: -0.80, buildings: [
                b("L3_P1", "证券交易所 Stock Exchange", 0, 80, 27, 200, h: 8, 10, 1),
                b("L3_P2", "酒店塔 Hotel Tower", 200, 232, 255, 255, h: 12, 10, 1),
                b("L3_P3", "地铁枢纽 Metro Hub", 0, 0, 28, 56, h: 4, 12, 3),
                b("L3_P4", "医院附楼 Hospital Annex", 228, 90, 255, 180, h: 6, 8, 0),
                b("L3_P5", "历史大厅 Heritage Hall", 60, 0, 160, 20, h: 5, 8, 0),
            ])
        }
    }

    static func sandbox(groundCell gy: Int, offset o: Int, s: Float) -> LevelLayout {
        LevelLayout(towerOrigin: SIMD3(48 + o, gy + 1, 48 + o), spawn: SIMD3(12.8 + Float(o) * s, Float(gy + 1) * s, 2.0 + Float(o) * s),
                    spawnYaw: 0, buildings: [])
    }
}

/// Live state of a level attempt: ammo, budget, metrics, stars, persistence.
final class LevelSession {
    enum Outcome: Equatable { case running, settling, success(stars: Int), failed(reason: String) }

    let index: Int
    let def: LevelsFile.Level
    let layout: LevelLayout
    private(set) var c4Left: Int
    private(set) var rpgLeft: Int
    private(set) var heLeft: Int
    private(set) var unitsUsed = 0
    private(set) var time: Float = 0
    private(set) var outcome: Outcome = .running
    private(set) var settleTimer: Float = 0
    private(set) var demolitionPct: Float = 0
    private(set) var collateral: [String: Float] = [:]
    private(set) var worstCollateral: Float = 0
    private(set) var sectorDeviationDeg: Float = 0
    var allowedWeapons: Set<WeaponKind>

    // initial counts
    private var towerInitial = 0
    private var buildingInitial: [String: Int] = [:]
    private let towerBoxMin: SIMD3<Int>
    private let towerBoxMax: SIMD3<Int>
    private let towerCenter: SIMD3<Float>

    init(index: Int, def: LevelsFile.Level, layout: LevelLayout, tower: TowerModel, world: VoxelWorld) {
        self.index = index
        self.def = def
        self.layout = layout
        c4Left = def.loadout.c4Charges
        rpgLeft = def.loadout.rpgRockets
        heLeft = def.loadout.shapedHeCharges
        var w: Set<WeaponKind> = []
        for name in def.loadout.weapons {
            switch name {
            case "sledgehammer": w.insert(.hammer)
            case "c4_detonator_charge": w.insert(.c4)
            case "rpg_launcher": w.insert(.rpg)
            case "demolition_laser": w.insert(.laser)
            case "shaped_he_micronuke": w.insert(.nuke)
            default: break
            }
        }
        allowedWeapons = w
        towerBoxMin = tower.originCell &+ SIMD3(0, Int(2.0 / world.s), 0)
        towerBoxMax = tower.originCell &+ tower.sizeCells &- 1
        towerCenter = (SIMD3<Float>(Float(tower.originCell.x), 0, Float(tower.originCell.z)) + SIMD3<Float>(Float(tower.sizeCells.x), 0, Float(tower.sizeCells.z)) * 0.5) * world.s
        towerInitial = countTower(world)
        for b in layout.buildings { buildingInitial[b.id] = countBuilding(b, world) }
    }

    static func isTowerMaterial(_ m: UInt8) -> Bool {
        m >= UInt8(MR_MAT_CONC_CORE) && m <= UInt8(MR_MAT_ROOF_HVAC) && m != UInt8(MR_MAT_GLASS_SHARD)
    }
    static func isBuildingMaterial(_ m: UInt8) -> Bool {
        m == UInt8(MR_MAT_BRICK) || m == UInt8(MR_MAT_CONCRETE) || m == UInt8(MR_MAT_GLASS) || m == UInt8(MR_MAT_STEEL)
            || m == UInt8(MR_MAT_OFFICE) || m == UInt8(MR_MAT_HVAC) || m == UInt8(MR_MAT_GLASS_PLAIN)
    }

    private func countTower(_ w: VoxelWorld) -> Int {
        w.countMaterials(x0: towerBoxMin.x, y0: towerBoxMin.y, z0: towerBoxMin.z, x1: towerBoxMax.x, y1: towerBoxMax.y, z1: towerBoxMax.z) {
            LevelSession.isTowerMaterial($0)
        }
    }
    private func countBuilding(_ b: LevelLayout.Building, _ w: VoxelWorld) -> Int {
        w.countMaterials(x0: b.minC.x, y0: b.minC.y, z0: b.minC.z, x1: b.maxC.x, y1: b.maxC.y, z1: b.maxC.z) { LevelSession.isBuildingMaterial($0) }
    }

    var budgetUnits: Int { def.loadout.explosiveBudgetUnits }
    var remainingUnits: Int { max(0, budgetUnits - unitsUsed) }
    var timeLeft: Float { max(0, def.timeLimitSec - time) }

    /// Consume ammo for a shot. Returns false (and fires nothing) when empty / not allowed.
    func consume(_ w: WeaponKind) -> Bool {
        guard outcome == .running, allowedWeapons.contains(w) else { return false }
        switch w {
        case .hammer, .laser: return true
        case .c4:
            guard c4Left > 0, remainingUnits >= 1 else { return false }
            c4Left -= 1; unitsUsed += 1
        case .rpg:
            guard rpgLeft > 0, remainingUnits >= 2 else { return false }
            rpgLeft -= 1; unitsUsed += 2
        case .nuke:
            guard heLeft > 0, remainingUnits >= 4 else { return false }
            heLeft -= 1; unitsUsed += 4
        }
        return true
    }

    /// Unused placed C4 is refunded when it is picked up / reset (not detonated).
    func refundC4(_ n: Int) { c4Left += n; unitsUsed = max(0, unitsUsed - n) }

    func ammoText(_ w: WeaponKind) -> String {
        switch w {
        case .hammer: return "∞"
        case .laser: return allowedWeapons.contains(.laser) ? "∞" : "—"
        case .c4: return "\(c4Left)"
        case .rpg: return "\(rpgLeft)"
        case .nuke: return "\(heLeft)"
        }
    }

    func measure(world: VoxelWorld, deposit: (SIMD3<Float>, Float)) {
        let t = countTower(world)
        demolitionPct = towerInitial > 0 ? 100 * (1 - Float(t) / Float(towerInitial)) : 0
        worstCollateral = 0
        for b in layout.buildings {
            let n0 = buildingInitial[b.id] ?? 0
            let n = countBuilding(b, world)
            let pct = n0 > 0 ? 100 * max(0, 1 - Float(n) / Float(n0)) : 0
            collateral[b.id] = pct
            worstCollateral = max(worstCollateral, pct)
        }
        if deposit.1 > 50 {
            let c = deposit.0 / deposit.1
            let d = c - towerCenter
            var az = atan2(d.x, d.z) * 180 / .pi
            if az < 0 { az += 360 }
            var dev = abs(az - def.safeCollapseSector.azimuthDeg).truncatingRemainder(dividingBy: 360)
            if dev > 180 { dev = 360 - dev }
            sectorDeviationDeg = dev
        } else {
            sectorDeviationDeg = 0
        }
    }

    /// Star rating from the JSON thresholds (+ sector check for 3 stars).
    func stars() -> Int {
        var best = 0
        for k in 1...3 {
            guard let t = def.starThresholds["\(k)"] else { continue }
            var ok = demolitionPct >= t.minDemolitionPct && remainingUnits >= t.minRemainingExplosives && worstCollateral <= t.maxCollateralDamagePct
            if k == 3 { ok = ok && sectorDeviationDeg <= def.safeCollapseSector.halfAngleDeg }
            if ok { best = k }
        }
        return best
    }

    /// Per-frame level logic. `quiet` = nothing is moving (no bodies, telegraphs, pending bakes).
    func update(dt: Float, world: VoxelWorld, quiet: Bool, deposit: (SIMD3<Float>, Float), measureNow: Bool) {
        guard outcome == .running || outcome == .settling else { return }
        time += dt
        if measureNow { measure(world: world, deposit: deposit) }
        for b in layout.buildings where (collateral[b.id] ?? 0) > b.maxCollateralPct {
            outcome = .failed(reason: "\(b.name) collateral \(Int(collateral[b.id] ?? 0))% > \(Int(b.maxCollateralPct))%")
            return
        }
        let minPct = def.starThresholds["1"]?.minDemolitionPct ?? 70
        if outcome == .running && demolitionPct >= minPct { outcome = .settling; settleTimer = 0 }
        if outcome == .settling {
            settleTimer = quiet ? settleTimer + dt : 0
            if settleTimer >= 4 {
                measure(world: world, deposit: deposit)
                let st = stars()
                outcome = st > 0 ? .success(stars: st) : .failed(reason: "not enough stars")
                if st > 0 { LevelProgress.record(level: index, stars: st) }
                return
            }
        }
        if time >= def.timeLimitSec {
            measure(world: world, deposit: deposit)
            let st = stars()
            outcome = st > 0 ? .success(stars: st) : .failed(reason: "time up")
            if st > 0 { LevelProgress.record(level: index, stars: st) }
        }
        // out of explosives and not enough demolition while quiet: fail
        if outcome == .running && quiet && c4Left == 0 && rpgLeft == 0 && heLeft == 0 && !allowedWeapons.contains(.laser) && time > 10
            && demolitionPct < minPct && !allowedWeapons.contains(.hammer) {
            outcome = .failed(reason: "out of explosives")
        }
    }

    func forceEvaluate(world: VoxelWorld, deposit: (SIMD3<Float>, Float)) -> Int {
        measure(world: world, deposit: deposit)
        return stars()
    }
}

/// UserDefaults persistence of level stars / unlocks.
enum LevelProgress {
    static var defaults: UserDefaults = .standard
    static func key(_ i: Int) -> String { "mr.v3.stars.L\(i + 1)" }
    static func stars(level i: Int) -> Int { defaults.integer(forKey: key(i)) }
    static func record(level i: Int, stars: Int) {
        if stars > self.stars(level: i) { defaults.set(stars, forKey: key(i)) }
    }
    /// L1 is always open; L2 / L3 unlock when the previous level is cleared (>= 1 star).
    static func isUnlocked(level i: Int) -> Bool { i == 0 || stars(level: i - 1) > 0 }
    static func reset() { for i in 0..<3 { defaults.removeObject(forKey: key(i)) } }
}
