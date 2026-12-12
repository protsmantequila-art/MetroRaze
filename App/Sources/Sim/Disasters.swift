import Foundation
#if canImport(simd)
import simd
#endif

/// Natural disasters (v3): earthquake (M4.0..9.5), tornado, meteor shower.
final class DisasterSystem {
    enum Kind: Int, CaseIterable {
        case quake, tornado, meteor
        var title: String { ["QUAKE", "TORNADO", "METEORS"][rawValue] }
    }

    // MARK: Earthquake
    struct Quake {
        var magnitude: Float
        var pga: Float           // g
        var duration: Float
        var time: Float = 0
        var phase: Float = 0
        var dir = SIMD3<Float>(1, 0, 0)
    }
    private(set) var quake: Quake?
    /// Debug slider value (UI): M4.0 .. 9.5.
    var quakeMagnitude: Float = 7.0
    private(set) var currentPGA: Float = 0
    private(set) var groundOffset = SIMD3<Float>(0, 0, 0)

    /// PGA (g) by magnitude: 4.0 -> 0.03, 5 -> 0.10, 6 -> 0.25, 7 -> 0.5, 8 -> 0.9, 9.5 -> 1.5.
    static func pga(magnitude m: Float) -> Float {
        let table: [(Float, Float)] = [(4.0, 0.03), (5.0, 0.10), (6.0, 0.25), (7.0, 0.5), (8.0, 0.9), (9.5, 1.5)]
        if m <= table[0].0 { return table[0].1 }
        for i in 1..<table.count where m <= table[i].0 {
            let a = table[i - 1], b = table[i]
            return a.1 + (b.1 - a.1) * (m - a.0) / (b.0 - a.0)
        }
        return table.last!.1
    }

    static func quakeDuration(magnitude m: Float) -> Float { 6 + max(0, m - 4) * 3 }

    // MARK: Tornado
    struct Tornado {
        var base: SIMD3<Float>
        var velocity: SIMD3<Float>
        var coreRadius: Float
        var peak: Float
        var updraft: Float
        var height: Float
        var time: Float = 0
        var duration: Float = 45
        var stripBudget: Float = 0
    }
    private(set) var tornado: Tornado?
    private(set) var liftedBodies = Set<Int>()
    let maxLifted = 60

    // MARK: Meteors
    struct Meteor {
        var target: SIMD3<Float>
        var spawnTime: Float      // warning starts
        var impactTime: Float
        var start: SIMD3<Float>
        var radius: Float
        var done = false
    }
    private(set) var meteors: [Meteor] = []
    private(set) var meteorImpacts = 0
    let meteorWarning: Float = 2.0

    private var rng = SimRandom(seed: 0xD15A57E5)
    private(set) var clock: Float = 0
    private(set) var log: [String] = []

    var active: Bool { quake != nil || tornado != nil || meteors.contains { !$0.done } }
    var activeKinds: [Kind] {
        var k: [Kind] = []
        if quake != nil { k.append(.quake) }
        if tornado != nil { k.append(.tornado) }
        if meteors.contains(where: { !$0.done }) { k.append(.meteor) }
        return k
    }

    func reset() {
        quake = nil; tornado = nil; meteors.removeAll(); liftedBodies.removeAll()
        currentPGA = 0; groundOffset = .zero; meteorImpacts = 0; log.removeAll()
    }

    // MARK: - Start

    func startQuake(magnitude m: Float) {
        let mm = max(4.0, min(9.5, m))
        let ang = rng.range(0, 2 * .pi)
        quake = Quake(magnitude: mm, pga: DisasterSystem.pga(magnitude: mm), duration: DisasterSystem.quakeDuration(magnitude: mm),
                      dir: SIMD3(cos(ang), 0, sin(ang)))
        log.append(String(format: "quake M%.1f pga %.2fg", mm, quake!.pga))
    }

    func startTornado(core: SimCore, focus: SIMD3<Float>) {
        let demo = core.scene == .demolition
        let size = core.world.spec.sizeM
        // spawn upwind at the edge of the playable area, travel across the focus
        let ang = rng.range(0, 2 * .pi)
        let dist: Float = demo ? 9 : 120
        var base = focus + SIMD3(cos(ang), 0, sin(ang)) * dist
        base.x = max(1, min(size.x - 1, base.x)); base.z = max(1, min(size.z - 1, base.z))
        base.y = core.world.groundTopM
        let to = focus - base
        let speed: Float = demo ? 0.45 : 5
        let v = simd_length(SIMD3(to.x, 0, to.z)) > 0.1 ? simd_normalize(SIMD3(to.x, 0, to.z)) * speed : SIMD3(speed, 0, 0)
        tornado = demo
            ? Tornado(base: base, velocity: v, coreRadius: 4, peak: 45, updraft: 18, height: 40)
            : Tornado(base: base, velocity: v, coreRadius: 12, peak: 55, updraft: 25, height: 120)
        liftedBodies.removeAll()
        log.append("tornado start")
    }

    func startMeteors(core: SimCore, focus: SIMD3<Float>) {
        let demo = core.scene == .demolition
        let n = demo ? 8 : 12
        let spread: Float = demo ? 9 : 90
        let size = core.world.spec.sizeM
        for i in 0..<n {
            let t0 = clock + Float(i) * (8.0 / Float(n)) + rng.range(0, 0.3)
            var tgt = focus + SIMD3(rng.range(-spread, spread), 0, rng.range(-spread, spread))
            tgt.x = max(0.5, min(size.x - 0.5, tgt.x)); tgt.z = max(0.5, min(size.z - 0.5, tgt.z))
            // land on the first surface below the sky
            let top = SIMD3<Float>(tgt.x, size.y + 5, tgt.z)
            let hit = core.world.raycast(origin: top, direction: SIMD3(0, -1, 0), maxDist: size.y + 20, hitWater: true)
            tgt.y = hit.hit ? hit.position.y : core.world.groundTopM
            let dirIn = simd_normalize(SIMD3<Float>(rng.range(-0.5, 0.5), -1, rng.range(-0.5, 0.5)))
            let speed: Float = demo ? 90 : 220
            let travel: Float = demo ? 1.2 : 1.5
            meteors.append(Meteor(target: tgt, spawnTime: t0, impactTime: t0 + meteorWarning,
                                  start: tgt - dirIn * speed * travel, radius: demo ? 1.5 : 5))
        }
        log.append("meteor shower \(n)")
    }

    // MARK: - Update

    func update(dt: Float, core: SimCore) {
        clock += dt
        updateQuake(dt, core)
        updateTornado(dt, core)
        updateMeteors(dt, core)
    }

    private func updateQuake(_ dt: Float, _ core: SimCore) {
        guard var q = quake else {
            currentPGA = 0; groundOffset = .zero
            core.members?.lateralPGA = 0
            core.bodies.groundAccel = .zero
            return
        }
        q.time += dt
        let t = q.time
        // envelope: 1.2 s rise, strong phase, exponential coda
        let strong = q.duration * 0.55
        let env: Float = t < 1.2 ? t / 1.2 : (t < strong ? 1 : exp(-(t - strong) / max(q.duration * 0.18, 0.5)))
        currentPGA = q.pga * env
        let f: Float = q.magnitude > 7 ? 1.4 : 2.4       // big quakes = longer periods
        q.phase += dt * f * 2 * .pi
        let side = SIMD3<Float>(-q.dir.z, 0, q.dir.x)
        let a = (q.dir * sin(q.phase) + side * 0.6 * sin(q.phase * 1.37 + 1.1)) * (currentPGA * 9.81)
        core.bodies.groundAccel = a + SIMD3(0, 0.3 * currentPGA * 9.81 * sin(q.phase * 2.1), 0)
        groundOffset = (q.dir * sin(q.phase) + side * 0.6 * sin(q.phase * 1.37)) * (currentPGA * 0.08)
        core.members?.lateralPGA = currentPGA
        core.shake.add(min(0.9, currentPGA * 1.6) * dt * 6)
        core.sound?.setRumble(min(1, currentPGA * 1.4))
        // shaking glass out of frames (both scenes) and loose city voxels
        if currentPGA > 0.15 {
            let rate = (currentPGA - 0.15) * (core.scene == .city ? 60 : 30)
            var n = Int(rate * dt + rng.float())
            while n > 0 {
                n -= 1
                core.quakeDamageSample(pga: currentPGA, rng: &rng)
            }
        }
        if q.time >= q.duration {
            quake = nil
            core.sound?.setRumble(0)
            core.members?.lateralPGA = 0
            core.bodies.groundAccel = .zero
            log.append("quake end")
        } else {
            quake = q
        }
    }

    /// Rankine vortex wind (m/s) at p — CPU twin of the GPU `mr_vortex_wind`.
    func vortexWind(at p: SIMD3<Float>) -> SIMD3<Float> {
        guard let t = tornado else { return .zero }
        let strength = tornadoStrength(t)
        let d = SIMD3<Float>(p.x - t.base.x, 0, p.z - t.base.z)
        let r = max(simd_length(d), 0.05)
        let h = p.y - t.base.y
        if h > t.height * 1.2 || h < -2 { return .zero }
        let rc = t.coreRadius
        let vt = r < rc ? t.peak * r / rc : t.peak * rc / r
        if r > rc * 8 { return .zero }
        let tang = SIMD3<Float>(-d.z, 0, d.x) / r
        let radial = -d / r * (r > rc ? 0.35 * vt : -0.15 * vt)
        let upd = r < rc * 1.6 ? t.updraft * (1 - min(1, h / t.height)) : 0
        return (tang * vt + radial + SIMD3(0, upd, 0)) * strength
    }

    private func tornadoStrength(_ t: Tornado) -> Float {
        min(1, t.time / 3) * min(1, max(0, (t.duration - t.time) / 4))
    }

    private func updateTornado(_ dt: Float, _ core: SimCore) {
        guard var t = tornado else {
            core.bodies.windField = nil
            core.fx?.setVortex(base: .zero, strength: 0, coreRadius: 1, peak: 0, updraft: 0, height: 1)
            return
        }
        t.time += dt
        // wander + bounce inside the map
        let size = core.world.spec.sizeM
        let wob = SIMD3<Float>(sin(t.time * 0.37), 0, cos(t.time * 0.29)) * (core.scene == .demolition ? 0.15 : 1.5)
        t.base += (t.velocity + wob) * dt
        if t.base.x < 2 || t.base.x > size.x - 2 { t.velocity.x = -t.velocity.x }
        if t.base.z < 2 || t.base.z > size.z - 2 { t.velocity.z = -t.velocity.z }
        t.base.x = max(1, min(size.x - 1, t.base.x)); t.base.z = max(1, min(size.z - 1, t.base.z))
        tornado = t
        let strength = tornadoStrength(t)
        core.fx?.setVortex(base: t.base, strength: strength, coreRadius: t.coreRadius, peak: t.peak, updraft: t.updraft, height: t.height)
        core.fx?.emitFunnel(at: t.base, radius: t.coreRadius, count: Int(60 * dt * 60 * strength))
        core.shake.add(0.25 * dt * strength)
        core.sound?.setRumble(0.5 * strength)
        core.bodies.windField = { [weak self] p in self?.vortexWind(at: p) ?? .zero }
        // strip voxels inside the core (bounded per frame) and lift loose chunks
        t.stripBudget += dt * strength * (core.scene == .demolition ? 14 : 10)
        var picks = Int(t.stripBudget)
        tornado?.stripBudget = t.stripBudget - Float(picks)
        while picks > 0 {
            picks -= 1
            core.tornadoStrip(base: t.base, core: t.coreRadius, height: t.height, lifted: &liftedBodies, maxLifted: maxLifted, rng: &rng)
        }
        // eject lifted bodies near the top of the funnel (debris stripped off a 30 m roof must
        // still ride the vortex for a while instead of being thrown out on the first frame)
        let eject: Float = t.height * 0.8
        for b in core.bodies.bodies where liftedBodies.contains(b.id) {
            if b.pos.y - t.base.y > eject {
                let out = SIMD3<Float>(b.pos.x - t.base.x, 0, b.pos.z - t.base.z)
                let l = max(simd_length(out), 0.1)
                b.vel += out / l * (core.scene == .demolition ? 14 : 30) + SIMD3(0, 2, 0)
                liftedBodies.remove(b.id)
            }
        }
        if t.time >= t.duration {
            tornado = nil
            core.bodies.windField = nil
            core.sound?.setRumble(0)
            core.fx?.setVortex(base: .zero, strength: 0, coreRadius: 1, peak: 0, updraft: 0, height: 1)
            log.append("tornado end")
        }
    }

    private func updateMeteors(_ dt: Float, _ core: SimCore) {
        for i in meteors.indices where !meteors[i].done {
            let m = meteors[i]
            if clock >= m.spawnTime && clock - dt < m.spawnTime {
                core.sound?.playAt(.meteorWarn, position: m.target, volume: 0.6)
            }
            if clock >= m.impactTime {
                meteors[i].done = true
                meteorImpacts += 1
                core.meteorImpact(at: m.target, radius: m.radius)
            }
        }
        meteors.removeAll { $0.done && clock - $0.impactTime > 0.5 }
    }

    /// Render boxes: warning RING (pulsing, 2 s), meteor in flight (METEOR), funnel (FUNNEL).
    func entities() -> [SimEntity] {
        var out: [SimEntity] = []
        for m in meteors where !m.done && clock >= m.spawnTime {
            let k = (clock - m.spawnTime) / meteorWarning
            let r = m.radius * (1.6 - 0.6 * k)
            out.append(SimEntity(center: m.target + SIMD3(0, 0.05, 0), half: SIMD3(r, 0.02, r), color: SIMD3(1, 0.25, 0.1),
                                 emissive: 2 + 3 * k, pattern: Int32(MR_PAT_RING), alpha: 0.85))
            if k > 0.25 {
                let tt = (k - 0.25) / 0.75
                let p = m.start + (m.target - m.start) * tt
                let sz = m.radius * 0.35
                out.append(SimEntity(center: p, half: SIMD3(repeating: sz), color: SIMD3(1, 0.55, 0.2), emissive: 6,
                                     pattern: Int32(MR_PAT_METEOR)))
            }
        }
        if let t = tornado {
            let s = tornadoStrength(t)
            let segs = 10
            for i in 0..<segs {
                let f = Float(i) / Float(segs - 1)
                let h = t.height * f
                let r = t.coreRadius * (0.28 + 0.85 * f * f)
                let sway = SIMD3<Float>(sin(clock * 1.3 + f * 3), 0, cos(clock * 1.1 + f * 2.5)) * (t.coreRadius * 0.3 * f)
                out.append(SimEntity(center: t.base + SIMD3(0, h + t.height / Float(segs) * 0.5, 0) + sway,
                                     half: SIMD3(r, t.height / Float(segs) * 0.55, r),
                                     rot: Quat(axis: SIMD3(0, 1, 0), angle: clock * 3 + f * 2),
                                     color: SIMD3(0.42, 0.40, 0.38), pattern: Int32(MR_PAT_FUNNEL), alpha: 0.55 * s))
            }
        }
        return out
    }
}
