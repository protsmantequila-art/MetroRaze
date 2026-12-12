import Foundation
#if canImport(simd)
import simd
#endif

/// 10 cm chain-reaction props from test-tower-8f.json:
///  * oil drums cook off each other (probability by distance, stagger 0.1 + 0.06 d s),
///  * water pipes burst into jets (riser: radial; branch: axial at the open end),
///  * electrical boxes / wires spark for 8 s and can ignite drums within 3 m (0.12 / check, <= 4 checks / s).
final class ChainReactionSystem {
    enum Kind: Int { case drum, pipe, ebox, wire }
    enum State: Int { case intact, armed, exploded, bursting, sparking, spent }

    struct Prop {
        var id: String
        var kind: Kind
        var minC: SIMD3<Int>
        var maxC: SIMD3<Int>
        var center: SIMD3<Float>
        var initialVoxels: Int
        var destroyed = 0
        var state: State = .intact
        var timer: Float = 0
        var fireExposure: Float = 0
        var wet = false
        var axis = SIMD3<Float>(0, 1, 0)      // pipe axis
        var riser = false
        var jetPoint = SIMD3<Float>(0, 0, 0)
        var jetDir = SIMD3<Float>(1, 0, 0)
        var duration: Float = 0
        var nextBurst: Float = 0
        var ignitionBudget: Float = 0
        var linked = -1
    }

    struct FireZone { var center: SIMD3<Float>; var radius: Float; var time: Float }

    private(set) var props: [Prop] = []
    private(set) var fires: [FireZone] = []
    private var rng = SimRandom(seed: 0xC4A1)
    let drum: DrumParams?
    let pipe: PipeParams?
    let ebox: EboxParams?
    private(set) var explodedCount = 0
    private(set) var burstCount = 0
    private(set) var sparkingCount = 0
    private(set) var ignitionsFromSparks = 0
    private(set) var log: [String] = []
    private var time: Float = 0

    /// Callback: explosion at point (radius m, damage) — SimCore digs + shatters + chains.
    var onExplode: ((SIMD3<Float>, Float, Float) -> Void)?

    init(tower: TowerModel, voxelSize s: Float) {
        drum = tower.drumParams
        pipe = tower.pipeParams
        ebox = tower.eboxParams
        var idToIndex: [String: Int] = [:]
        for (i, inst) in tower.props.enumerated() {
            var lo = SIMD3<Int>(Int.max, Int.max, Int.max), hi = SIMD3<Int>(Int.min, Int.min, Int.min)
            for b in inst.boxes {
                lo = pointwiseMin(lo, SIMD3(b.min[0], b.min[1], b.min[2]))
                hi = pointwiseMax(hi, SIMD3(b.max[0], b.max[1], b.max[2]))
            }
            lo = lo &+ tower.originCell; hi = hi &+ tower.originCell
            let kindName = tower.propKinds[i]
            let kind: Kind
            if kindName == "oil_drum" { kind = .drum }
            else if kindName == "water_pipe" { kind = .pipe }
            else { kind = inst.part == "wire" ? .wire : .ebox }
            let c = (SIMD3<Float>(Float(lo.x + hi.x + 1), Float(lo.y + hi.y + 1), Float(lo.z + hi.z + 1)) * 0.5) * s
            var p = Prop(id: inst.id, kind: kind, minC: lo, maxC: hi, center: c,
                         initialVoxels: inst.boxes.reduce(0) { $0 + ($1.max[0] - $1.min[0] + 1) * ($1.max[1] - $1.min[1] + 1) * ($1.max[2] - $1.min[2] + 1) })
            if kind == .pipe {
                p.riser = inst.kind == "riser"
                switch inst.direction ?? "y" {
                case "x": p.axis = SIMD3(1, 0, 0)
                case "z": p.axis = SIMD3(0, 0, 1)
                default: p.axis = SIMD3(0, 1, 0)
                }
            }
            idToIndex[inst.id] = props.count
            props.append(p)
        }
        for (i, inst) in tower.props.enumerated() where props[i].kind == .wire {
            if let l = inst.linkedBox, let j = idToIndex[l] { props[i].linked = j }
        }
    }

    var drumCount: Int { props.filter { $0.kind == .drum }.count }
    var pipeCount: Int { props.filter { $0.kind == .pipe }.count }
    var eboxCount: Int { props.filter { $0.kind == .ebox || $0.kind == .wire }.count }

    func propIndex(containing c: SIMD3<Int>) -> Int? {
        for (i, p) in props.enumerated() where c.x >= p.minC.x && c.y >= p.minC.y && c.z >= p.minC.z && c.x <= p.maxC.x && c.y <= p.maxC.y && c.z <= p.maxC.z {
            return i
        }
        return nil
    }

    // MARK: - Triggers

    /// Voxels of props destroyed by weapons / impacts (from VoxelWorld.destroyedSpecial).
    func notifyDestroyed(_ cells: [(SIMD3<Int>, UInt8)], hitDirection: SIMD3<Float>?, voxelSize s: Float) {
        for (c, _) in cells {
            guard let i = propIndex(containing: c) else { continue }
            props[i].destroyed += 1
            let p = props[i]
            switch p.kind {
            case .drum:
                if p.state == .intact && Float(p.destroyed) >= Float(p.initialVoxels) * 0.12 {
                    arm(i, delay: rng.range(drum?.explosion.delaySec.first ?? 0.1, drum?.explosion.delaySec.last ?? 0.35), reason: "hp")
                }
            case .pipe:
                if p.state == .intact {
                    let hit = (SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z)) + 0.5) * s
                    burst(i, at: hit, hitDirection: hitDirection)
                }
            case .ebox:
                if p.state == .intact { startSparks(i, reason: "hp") }
            case .wire:
                if p.state == .intact {
                    props[i].state = .spent
                    if p.linked >= 0 && props[p.linked].state == .intact { startSparks(p.linked, reason: "wire snap") }
                    startSparks(i, reason: "wire snap")
                }
            }
        }
    }

    /// Blast overpressure from any explosion at `p` with blast radius `r`.
    func notifyBlast(at p: SIMD3<Float>, radius r: Float) {
        let chainR = drum?.chain.radiusM ?? 4
        for i in props.indices {
            let d = simd_distance(props[i].center, p)
            switch props[i].kind {
            case .drum:
                guard props[i].state == .intact, d <= max(chainR, r) else { continue }
                if rng.float() <= cookOffProbability(d) {
                    arm(i, delay: 0.1 + 0.06 * d, reason: String(format: "chain d=%.1f", d))
                }
            case .pipe:
                if props[i].state == .intact && d <= 3.0 { burst(i, at: props[i].center, hitDirection: props[i].center - p) }
            case .ebox:
                if props[i].state == .intact && d <= 3.0 { startSparks(i, reason: "blast") }
            case .wire:
                break
            }
        }
    }

    /// Impact of a falling body on a prop (drums trigger at >= 6 m/s).
    func notifyImpact(at p: SIMD3<Float>, speed: Float) {
        let thr = drum?.trigger?.impactSpeedMps ?? 6
        guard speed >= thr else { return }
        for i in props.indices where props[i].kind == .drum && props[i].state == .intact && simd_distance(props[i].center, p) < 1.0 {
            arm(i, delay: 0.15, reason: "impact")
        }
    }

    /// Interpolated cook-off probability table (distance m -> p).
    func cookOffProbability(_ d: Float) -> Float {
        let table = drum?.chain.cookOffProbabilityByDistanceM ?? [[0, 1], [2, 1], [3, 0.6], [4, 0.3]]
        guard let first = table.first, first.count == 2 else { return 0 }
        if d <= first[0] { return first[1] }
        for k in 1..<table.count {
            let a = table[k - 1], b = table[k]
            if d <= b[0] {
                let t = (d - a[0]) / max(b[0] - a[0], 1e-3)
                return a[1] + (b[1] - a[1]) * t
            }
        }
        return 0
    }

    private func arm(_ i: Int, delay: Float, reason: String) {
        guard props[i].state == .intact else { return }
        props[i].state = .armed
        props[i].timer = delay
        log.append(String(format: "%.2f armed %@ (%@)", time, props[i].id, reason))
    }

    private func burst(_ i: Int, at hit: SIMD3<Float>, hitDirection: SIMD3<Float>?) {
        guard props[i].state == .intact else { return }
        let p = props[i]
        props[i].state = .bursting
        props[i].timer = 0
        let dur = p.riser ? (pipe?.burst.durationSec["riser"] ?? 12) : (pipe?.burst.durationSec["branch"] ?? 6)
        props[i].duration = dur
        props[i].jetPoint = hit
        if p.riser {
            // radial jet at the hit height, normal to the hit face (horizontal)
            var d = hitDirection ?? SIMD3<Float>(1, 0, 0)
            d.y = 0
            if simd_length(d) < 1e-3 { d = SIMD3(1, 0, 0) }
            props[i].jetDir = -simd_normalize(d)
        } else {
            // axial jet out of the open end
            let toEnd = simd_dot(hit - p.center, p.axis) >= 0 ? p.axis : -p.axis
            props[i].jetDir = toEnd
        }
        burstCount += 1
        log.append(String(format: "%.2f burst %@", time, p.id))
        // wets electrical gear within 2.5 m
        for j in props.indices where (props[j].kind == .ebox || props[j].kind == .wire) && simd_distance(props[j].center, hit) < 2.5 {
            props[j].wet = true
            let pw = ebox?.trigger?.wetWithin2_5m ?? 0.6
            if props[j].kind == .ebox && props[j].state == .intact && rng.float() < pw { startSparks(j, reason: "wet") }
        }
    }

    private func startSparks(_ i: Int, reason: String) {
        guard props[i].state == .intact || props[i].kind == .wire else { return }
        props[i].state = .sparking
        props[i].timer = 0
        props[i].duration = ebox?.sparks.activeSec ?? 8
        props[i].nextBurst = 0
        sparkingCount += 1
        log.append(String(format: "%.2f sparks %@ (%@)", time, props[i].id, reason))
    }

    // MARK: - Update

    func update(dt: Float, fx: FXSink?, sound: SoundSink?) {
        time += dt
        // fire zones (drum secondary fires): cook off drums inside after 2.5 s exposure
        var keepFires: [FireZone] = []
        for var f in fires {
            f.time -= dt
            if f.time > 0 {
                keepFires.append(f)
                if Int(time * 20) % 3 == 0 { fx?.emitFire(at: f.center, size: f.radius * 0.6) }
            }
        }
        fires = keepFires
        let fireNeed = drum?.trigger?.fireExposureSec ?? 2.5
        for i in props.indices {
            switch props[i].state {
            case .intact where props[i].kind == .drum:
                let inFire = fires.contains { simd_distance($0.center, props[i].center) < $0.radius }
                props[i].fireExposure = inFire ? props[i].fireExposure + dt : max(0, props[i].fireExposure - dt * 0.5)
                if props[i].fireExposure >= fireNeed { arm(i, delay: 0.1, reason: "fire") }
            case .armed:
                props[i].timer -= dt
                if props[i].timer <= 0 { explode(i, fx: fx, sound: sound) }
            case .bursting:
                props[i].timer += dt
                let p = props[i]
                let flow = exp(-p.timer / max(p.duration * 0.6, 0.1))
                if p.timer >= p.duration {
                    props[i].state = .spent
                } else {
                    let rate = (pipe?.particles.jetDroplets.ratePerSec ?? 220) * flow
                    let n = Int(rate * dt + rng.float())
                    let spd = rng.range(pipe?.spray.speedMps.first ?? 6, pipe?.spray.speedMps.last ?? 9)
                    let cone = (pipe?.spray.coneHalfAngleDeg ?? 28) * .pi / 180
                    if n > 0 { fx?.emitWaterJet(at: p.jetPoint, direction: p.jetDir, speed: spd * max(flow, 0.3), cone: cone, count: n) }
                    if Int(time * 4) != Int((time - dt) * 4) { sound?.playAt(.waterJet, position: p.jetPoint, volume: 0.35 * flow) }
                    // water extinguishes fire in the cone (reach 7 m)
                    let reach = (pipe?.spray.reachM ?? 7) * flow
                    fires.removeAll { f in
                        let v = f.center - p.jetPoint
                        let d = simd_length(v)
                        return d < reach && d > 0.01 && simd_dot(v / d, p.jetDir) > cos(cone)
                    }
                }
            case .sparking:
                props[i].timer += dt
                let p = props[i]
                if p.timer >= p.duration { props[i].state = .spent; continue }
                props[i].nextBurst -= dt
                if props[i].nextBurst <= 0 {
                    let rr = ebox?.sparks.repeatEverySec ?? [0.15, 0.5]
                    props[i].nextBurst = rng.range(rr.first ?? 0.15, rr.last ?? 0.5)
                    let bc = ebox?.sparks.burstCount ?? [16, 28]
                    let n = (bc.first ?? 16) + rng.int(max(1, (bc.last ?? 28) - (bc.first ?? 16) + 1))
                    fx?.emitSparks(at: p.center, count: n, speed: 4)
                    sound?.playAt(.spark, position: p.center, volume: 0.4)
                }
                let flick = 0.5 + 0.5 * sin(time * 2 * .pi * 11)
                fx?.addLight(at: p.center, color: SIMD3(1.0, 0.85, 0.29), intensity: (ebox?.sparks.lightIntensity ?? 2.2) * flick,
                             radius: ebox?.sparks.lightRadiusM ?? 3.5)
                // ignition checks (<= 4 / s), drums within 3 m, 0.12 per check
                props[i].ignitionBudget += dt * (ebox?.ignition.maxIgnitionChecksPerSec ?? 4)
                while props[i].ignitionBudget >= 1 {
                    props[i].ignitionBudget -= 1
                    let r = ebox?.ignition.radiusM ?? 3
                    let pc = ebox?.ignition.igniteOilDrumProbabilityPerSpark ?? 0.12
                    for j in props.indices where props[j].kind == .drum && props[j].state == .intact && simd_distance(props[j].center, p.center) <= r {
                        if rng.float() < pc {
                            ignitionsFromSparks += 1
                            arm(j, delay: 0.1, reason: "spark ignition")
                        }
                    }
                }
            default:
                break
            }
        }
    }

    private func explode(_ i: Int, fx: FXSink?, sound: SoundSink?) {
        props[i].state = .exploded
        explodedCount += 1
        let p = props[i]
        log.append(String(format: "%.2f EXPLODE %@", time, p.id))
        let fireball = drum?.explosion.fireballRadiusM ?? 2.2
        let blast = drum?.explosion.blastRadiusM ?? 4
        let dmg = drum?.explosion.damageHpAtCenter ?? 160
        fx?.emitExplosion(at: p.center, power: fireball / 3)
        fx?.emitFire(at: p.center, size: fireball * 0.8)
        fx?.addLight(at: p.center, color: SIMD3(1, 0.91, 0.69), intensity: 14, radius: blast * 2)
        sound?.playAt(.drumBlast, position: p.center, volume: 1)
        fires.append(FireZone(center: p.center, radius: 1.6, time: drum?.explosion.secondaryFireSec ?? 6))
        // voxel dig radius 1.6 m (fireball core), blast effects to 4 m
        onExplode?(p.center, 1.6, dmg)
        notifyBlast(at: p.center, radius: blast)
    }

    func reset() {
        for i in props.indices {
            props[i].state = .intact
            props[i].destroyed = 0
            props[i].timer = 0
            props[i].fireExposure = 0
            props[i].wet = false
            props[i].ignitionBudget = 0
        }
        fires.removeAll()
        explodedCount = 0; burstCount = 0; sparkingCount = 0; ignitionsFromSparks = 0
        log.removeAll()
    }

    var activeCount: Int { props.filter { $0.state == .armed || $0.state == .bursting || $0.state == .sparking }.count }
}
