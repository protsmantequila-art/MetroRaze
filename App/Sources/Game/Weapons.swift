import Foundation
import simd

struct PlacedCharge {
    enum Kind { case c4, shapedHE, microNuke }
    var kind: Kind
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var fuse: Float?          // nil until detonated (C4) / armed countdown (HE)
    var cell: SIMD3<Int>
}

struct Projectile {
    enum Kind { case rpg, cannon, bullet, missile, bomb }
    var kind: Kind
    var position: SIMD3<Float>
    var velocity: SIMD3<Float>
    var life: Float
    var damage: Float
    var radius: Float
    var gravityScale: Float
    var tracer: Bool = false
}

/// Per-scene weapon tuning (metres). The 10 cm demolition field uses fp-weapons.json values scaled to
/// the 25.6 m site; the 1 m metropolis keeps the v2 city-scale numbers.
struct WeaponTuning {
    var hammerReach: Float, hammerRadius: Float, hammerDamage: Float
    var placeReach: Float
    var c4Radius: Float, c4Damage: Float
    var rpgSpeed: Float, rpgRadius: Float, rpgDamage: Float
    var laserRange: Float, laserRadius: Float, laserDps: Float
    var heRadius: Float, heDamage: Float
    var nukeRadius: Float, nukeDamage: Float
    var cannonSpeed: Float, cannonRadius: Float, cannonDamage: Float
    var bulletRadius: Float, bulletDamage: Float
    var missileRadius: Float, bombRadius: Float

    static let demolition = WeaponTuning(
        hammerReach: 2.4, hammerRadius: 0.5, hammerDamage: 140,
        placeReach: 3.0,
        c4Radius: 0.9, c4Damage: 700,
        rpgSpeed: 70, rpgRadius: 1.2, rpgDamage: 600,
        laserRange: 45, laserRadius: 0.16, laserDps: 900,
        heRadius: 2.0, heDamage: 1600,
        nukeRadius: 5.5, nukeDamage: 4000,
        cannonSpeed: 160, cannonRadius: 1.0, cannonDamage: 700,
        bulletRadius: 0.12, bulletDamage: 60,
        missileRadius: 1.6, bombRadius: 2.4)

    static let city = WeaponTuning(
        hammerReach: 3.5, hammerRadius: 1.4, hammerDamage: 450,
        placeReach: 4.0,
        c4Radius: 6, c4Damage: 1500,
        rpgSpeed: 70, rpgRadius: 4.5, rpgDamage: 900,
        laserRange: 160, laserRadius: 0.9, laserDps: 900,
        heRadius: 9, heDamage: 2500,
        nukeRadius: 26, nukeDamage: 5000,
        cannonSpeed: 220, cannonRadius: 3.5, cannonDamage: 1100,
        bulletRadius: 0.7, bulletDamage: 70,
        missileRadius: 6, bombRadius: 8)
}

/// v3.0 weapons. Every hit routes through SimCore (journal / replay, chain reactions, glass panes,
/// member graph, shake). GL-3: launchers / cannons fire from the muzzle toward the aim point found by the
/// EYE ray (`normalize(aimPoint - start)`), after an eye -> muzzle obstruction test so a weapon pressed
/// against a wall never spawns its projectile behind the glass.
final class WeaponSystem {
    var charges: [PlacedCharge] = []
    var projectiles: [Projectile] = []
    var laserHeat: Float = 0
    var laserLock: Float = 0
    var laserCharge: Float = 0
    var laserFireTime: Float = 0
    private(set) var laserBeam: (SIMD3<Float>, SIMD3<Float>)?
    private var laserSparkTimer: Float = 0
    var cooldowns: [WeaponKind: Float] = [:]
    var pendingHammer: Float = -1
    var rpgReload: Float = 0
    private(set) var lastExplosion: SIMD3<Float>?
    private var time: Float = 0
    private var beepTimer: Float = 0
    var tuning = WeaponTuning.city
    var onStatus: ((String) -> Void)?

    let maxCharges = 16
    let maxProjectiles = 400
    let laserChargeSec: Float = 1.2
    let laserMaxContinuous: Float = 4.0
    let laserOverheatCooldown: Float = 3.0
    let rpgReloadSec: Float = 2.5

    var laserOverheated: Bool { laserLock > 0 }
    var c4Count: Int { charges.filter { $0.kind == .c4 }.count }
    var heCount: Int { charges.filter { $0.kind != .c4 }.count }

    func reset() {
        charges.removeAll(); projectiles.removeAll()
        laserHeat = 0; laserLock = 0; laserCharge = 0; laserFireTime = 0; laserBeam = nil
        cooldowns.removeAll(); pendingHammer = -1; rpgReload = 0
    }

    // MARK: - Frame update

    func update(dt: Float, sim: SimCore) {
        time += dt
        for k in WeaponKind.allCases { cooldowns[k, default: 0] = max(0, cooldowns[k, default: 0] - dt) }
        rpgReload = max(0, rpgReload - dt / rpgReloadSec)
        if laserLock > 0 {
            laserLock = max(0, laserLock - dt)
            if laserLock == 0 { laserHeat = 0.5 }
        } else if laserBeam == nil {
            laserHeat = max(0, laserHeat - dt * 0.35)
        }
        let world = sim.world
        // projectiles: swept collision along this frame's segment
        var next: [Projectile] = []
        next.reserveCapacity(projectiles.count)
        for var p in projectiles {
            p.life -= dt
            p.velocity.y -= 9.81 * dt * p.gravityScale
            let step = p.velocity * dt
            let dist = simd_length(step)
            if dist > 1e-5 {
                let r = world.raycast(origin: p.position, direction: step, maxDist: dist)
                if r.hit { impact(p, at: r, sim: sim); continue }
            }
            p.position += step
            if p.kind == .rpg || p.kind == .missile, let fx = sim.fx {
                let back = simd_normalize(p.velocity)
                fx.emitTrail(at: p.position - back * 0.6, fire: true)
                if Int(time * 60) % 2 == 0 { fx.emitTrail(at: p.position - back * 1.2, fire: false) }
            }
            let sz = world.spec.sizeM
            let outside = p.position.x < -50 || p.position.z < -50 || p.position.x > sz.x + 50 || p.position.z > sz.z + 50
            if p.life <= 0 || p.position.y < -5 || outside {
                if p.kind != .bullet && p.position.y > 0 && !outside {
                    sim.explode(at: p.position, radius: p.radius, damage: p.damage, source: source(for: p.kind))
                }
                continue
            }
            next.append(p)
        }
        projectiles = next

        // charges: C4 fuse chain after DETONATE, shaped HE / micro-nuke countdown
        beepTimer -= dt
        var keep: [PlacedCharge] = []
        for var c in charges {
            // charges fall when their surface is destroyed
            if !world.isSolid(c.cell.x, c.cell.y, c.cell.z) {
                c.position.y -= 3 * dt
                let below = world.cell(at: c.position - SIMD3(0, world.s * 0.6, 0))
                if world.isSolid(below.x, below.y, below.z) || c.position.y <= world.groundTopM {
                    c.position.y = max(c.position.y, world.groundTopM); c.cell = below; c.normal = SIMD3(0, 1, 0)
                }
            }
            guard var fuse = c.fuse else { keep.append(c); continue }
            fuse -= dt
            if c.kind != .c4 && beepTimer <= 0 {
                sim.sound?.playAt(.nukeBeep, position: c.position, volume: 0.7)
            }
            if fuse <= 0 {
                detonateCharge(c, sim: sim)
            } else {
                c.fuse = fuse
                keep.append(c)
            }
        }
        if beepTimer <= 0 {
            let soonest = charges.compactMap { $0.kind != .c4 ? $0.fuse : nil }.min() ?? 3
            beepTimer = max(0.12, min(1.0, soonest / 3))     // 1 Hz -> 8 Hz while counting down
        }
        charges = keep
    }

    private func source(for k: Projectile.Kind) -> SimCore.Source {
        switch k {
        case .rpg: return .rpg
        case .cannon: return .tank
        case .missile: return .jet
        case .bomb: return .bomb
        case .bullet: return .other
        }
    }

    private func impact(_ p: Projectile, at h: VoxelWorld.RayResult, sim: SimCore) {
        let world = sim.world
        if p.kind == .bullet {
            if h.water {
                sim.fx?.emitSplash(at: h.position, size: 0.3)
            } else if VoxelWorld.isPaneGlass(h.material) {
                sim.hammerHit(cell: h.cell, normal: h.normal, radius: tuning.bulletRadius, damage: p.damage)
            } else {
                sim.fx?.emitImpactSpark(at: h.position, normal: h.normal)
                world.digSphere(center: world.center(of: h.cell), radius: tuning.bulletRadius, damage: p.damage, scorch: false)
                sim.sound?.playAt(.impact, position: h.position, volume: 0.35)
            }
            return
        }
        if h.water { sim.fx?.emitSplash(at: h.position, size: 2.5); sim.sound?.playAt(.splash, position: h.position, volume: 1) }
        // explode just inside the struck surface (centred on the hit cell side)
        let c = h.water ? h.position : h.position - h.normal * min(p.radius * 0.25, world.s * 2)
        lastExplosion = c
        sim.explode(at: c, radius: p.radius, damage: p.damage, source: source(for: p.kind))
    }

    private func detonateCharge(_ c: PlacedCharge, sim: SimCore) {
        let w = sim.world
        switch c.kind {
        case .c4:
            sim.explode(at: c.position - c.normal * w.s, radius: tuning.c4Radius, damage: tuning.c4Damage, source: .c4)
        case .shapedHE:
            // directional: main charge + jet driven into the surface along -normal (cone 35 deg)
            let p = c.position - c.normal * w.s
            sim.explode(at: p, radius: tuning.heRadius * 0.6, damage: tuning.heDamage, source: .nuke)
            sim.explode(at: p - c.normal * tuning.heRadius * 0.7, radius: tuning.heRadius * 0.55, damage: tuning.heDamage * 0.8, source: .nuke)
            sim.explode(at: p - c.normal * tuning.heRadius * 1.3, radius: tuning.heRadius * 0.4, damage: tuning.heDamage * 0.6, source: .nuke)
        case .microNuke:
            sim.explode(at: c.position, radius: tuning.nukeRadius, damage: tuning.nukeDamage, source: .nuke)
            sim.fx?.addLight(at: c.position + SIMD3(0, 3, 0), color: SIMD3(0.4, 1.0, 0.75), intensity: 200, radius: tuning.nukeRadius * 4)
            sim.fx?.emitDustSurge(at: SIMD3(c.position.x, w.groundTopM, c.position.z), radius: tuning.nukeRadius, speed: tuning.nukeRadius * 0.8, count: 1500)
        }
        lastExplosion = c.position
    }

    private func addProjectile(_ p: Projectile) {
        if projectiles.count >= maxProjectiles { projectiles.removeFirst() }
        projectiles.append(p)
    }

    /// GL-3: is the straight segment eye -> muzzle blocked? Returns the first hit (the muzzle would be
    /// behind it) so the shot resolves at the obstruction instead of tunnelling through.
    static func muzzleObstruction(eye: SIMD3<Float>, muzzle: SIMD3<Float>, world: VoxelWorld) -> VoxelWorld.RayResult? {
        let d = muzzle - eye
        let len = simd_length(d)
        guard len > 1e-3 else { return nil }
        let r = world.raycast(origin: eye, direction: d, maxDist: len, hitWater: false)
        return r.hit ? r : nil
    }

    /// GL-3: launch direction from the muzzle toward the eye-ray aim point (never parallel to the eye ray).
    static func launchDirection(muzzle: SIMD3<Float>, aimPoint: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let d = aimPoint - muzzle
        let l = simd_length(d)
        if l < 0.3 { return simd_normalize(fallback) }
        return d / l
    }

    // MARK: - On-foot weapons

    struct AimInfo {
        var eye: SIMD3<Float>
        var dir: SIMD3<Float>         // eye ray (shake-rotated, shared with the camera — GL-4)
        var right: SIMD3<Float>
        var up: SIMD3<Float>
        var hit: VoxelWorld.RayResult // eye ray hit (aim point)
        var aimPoint: SIMD3<Float>
    }

    /// Point in the eye frame (viewmodel anchor -> world).
    static func offset(_ a: AimInfo, right r: Float, up u: Float, forward f: Float) -> SIMD3<Float> {
        let side: SIMD3<Float> = a.right * r
        let vert: SIMD3<Float> = a.up * u
        let fwd: SIMD3<Float> = a.dir * f
        return a.eye + side + vert + fwd
    }

    /// Returns true when an action happened (animation trigger).
    func fireFoot(kind: WeaponKind, aim: AimInfo, held: Bool, pressed: Bool, dt: Float, sim: SimCore,
                  vm: FPViewModel, level: LevelSession?, freeMode: Bool) {
        let world = sim.world
        if let lv = level, !lv.allowedWeapons.contains(kind) {
            if pressed { onStatus?("\(kind.title) LOCKED IN THIS LEVEL") }
            laserBeam = nil; laserCharge = 0
            return
        }
        if kind != .laser { laserBeam = nil; laserCharge = max(0, laserCharge - dt * 2); laserFireTime = 0 }
        // delayed hammer impact (fp-weapons impactAtT)
        if pendingHammer >= 0 {
            pendingHammer -= dt
            if pendingHammer < 0 {
                let r = world.raycast(origin: aim.eye, direction: aim.dir, maxDist: tuning.hammerReach, hitWater: false)
                if r.hit && !r.ground {
                    sim.hammerHit(cell: r.cell, normal: r.normal, radius: tuning.hammerRadius, damage: tuning.hammerDamage)
                    vm.triggerRecoil(.hammer, scale: 0.8)
                } else if r.hit {
                    sim.fx?.emitDust(at: r.position, size: 0.3)
                    sim.sound?.playAt(.impact, position: r.position, volume: 0.4)
                }
            }
        }
        switch kind {
        case .hammer:
            guard (pressed || held), cooldowns[.hammer, default: 0] <= 0, pendingHammer < 0 else { return }
            cooldowns[.hammer] = vm.cooldown(for: .hammer)
            vm.triggerSwing(.hammer)
            pendingHammer = vm.swingDuration(for: .hammer) * vm.impactAt(for: .hammer)
            sim.sound?.play(.switchMode, volume: 0.15)
        case .c4:
            guard pressed, cooldowns[.c4, default: 0] <= 0 else { return }
            cooldowns[.c4] = vm.cooldown(for: .c4)
            let r = world.raycast(origin: aim.eye, direction: aim.dir, maxDist: tuning.placeReach, hitWater: false)
            guard r.hit else { sim.sound?.play(.beep, volume: 0.3); onStatus?("NO SURFACE IN REACH"); return }
            if charges.count >= maxCharges { onStatus?("CHARGE LIMIT \(maxCharges)"); return }
            if let lv = level, !lv.consume(.c4) { onStatus?("NO C4 LEFT"); return }
            vm.triggerSwing(.c4)
            charges.append(PlacedCharge(kind: .c4, position: r.position + r.normal * 0.03, normal: r.normal, fuse: nil, cell: r.cell))
            sim.sound?.play(.beep, volume: 0.6)
        case .rpg:
            guard pressed, cooldowns[.rpg, default: 0] <= 0 else { return }
            if let lv = level, !lv.consume(.rpg) { onStatus?("NO ROCKETS LEFT"); return }
            cooldowns[.rpg] = rpgReloadSec
            rpgReload = 1
            vm.triggerSwing(.rpg); vm.triggerRecoil(.rpg)
            // muzzle from the viewmodel anchor (0.18 right, -0.20 up, 0.6 + 0.8 forward)
            let muzzle = WeaponSystem.offset(aim, right: 0.18, up: -0.2, forward: 1.0)
            if let block = WeaponSystem.muzzleObstruction(eye: aim.eye, muzzle: muzzle, world: world) {
                // point blank: resolve at the obstruction on the player's side (GL-3)
                lastExplosion = block.position
                sim.explode(at: block.position - block.normal * world.s, radius: tuning.rpgRadius, damage: tuning.rpgDamage, source: .rpg)
            } else {
                let dir = WeaponSystem.launchDirection(muzzle: muzzle, aimPoint: aim.aimPoint, fallback: aim.dir)
                addProjectile(Projectile(kind: .rpg, position: muzzle, velocity: dir * tuning.rpgSpeed, life: 6,
                                         damage: tuning.rpgDamage, radius: tuning.rpgRadius, gravityScale: 0))
                sim.fx?.emitMuzzle(at: muzzle, direction: dir, big: false)
                // back-blast
                sim.fx?.emitSmoke(at: aim.eye - aim.dir * 1.2 + aim.right * 0.2, size: 0.6, count: 24)
            }
            sim.sound?.play(.rpg, volume: 1)
            sim.shake.add(0.12)
        case .laser:
            guard held, laserLock <= 0 else {
                laserBeam = nil; laserFireTime = 0
                laserCharge = max(0, laserCharge - dt * 2)
                return
            }
            if laserCharge < 1 {
                laserCharge = min(1, laserCharge + dt / laserChargeSec)
                laserBeam = nil
                if Int(time * 10) % 3 == 0 { sim.sound?.play(.spark, volume: 0.15 + 0.3 * laserCharge) }
                return
            }
            laserFireTime += dt
            let start = WeaponSystem.offset(aim, right: 0.22, up: -0.24, forward: 0.95)
            let r = world.raycast(origin: aim.eye, direction: aim.dir, maxDist: tuning.laserRange)
            var end = r.hit ? r.position : aim.eye + aim.dir * tuning.laserRange
            // the visible beam is occluded by anything between the emitter and the target (GL-3 twin)
            if let block = WeaponSystem.muzzleObstruction(eye: aim.eye, muzzle: start, world: world) { end = block.position }
            laserBeam = (start, end)
            laserHeat = min(1, laserFireTime / laserMaxContinuous)
            if laserFireTime >= laserMaxContinuous {
                laserLock = laserOverheatCooldown
                laserFireTime = 0; laserCharge = 0
                sim.sound?.play(.beep, volume: 0.8)
                sim.fx?.emitSmoke(at: start, size: 0.3, count: 20)
                onStatus?("LASER OVERHEAT — \(Int(laserOverheatCooldown)) s")
            }
            if r.hit && !r.water {
                sim.laserDig(at: r.position, normal: r.normal, radius: tuning.laserRadius, damage: tuning.laserDps * dt)
                laserSparkTimer -= dt
                if laserSparkTimer <= 0 {
                    laserSparkTimer = 0.05
                    sim.fx?.emitImpactSpark(at: r.position, normal: r.normal)
                }
                sim.fx?.addLight(at: r.position + r.normal * 0.3, color: SIMD3(1, 0.4, 0.1), intensity: 6, radius: 6)
            }
            sim.sound?.playLaser()
        case .nuke:
            guard pressed, cooldowns[.nuke, default: 0] <= 0 else { return }
            let micro = sim.scene == .city && (freeMode || LevelProgress.stars(level: 2) > 0)
            let r = world.raycast(origin: aim.eye, direction: aim.dir, maxDist: tuning.placeReach, hitWater: false)
            guard r.hit else { sim.sound?.play(.beep, volume: 0.3); onStatus?("PLANT ON A SURFACE IN REACH"); return }
            if heCount >= 2 { onStatus?("MAX 2 ARMED CHARGES"); return }
            if let lv = level, !lv.consume(.nuke) { onStatus?("NO SHAPED CHARGES LEFT"); return }
            cooldowns[.nuke] = vm.cooldown(for: .nuke)
            vm.triggerSwing(.nuke)
            // arm 0.8 s + countdown 3.0 s (fp-weapons armSequence)
            charges.append(PlacedCharge(kind: micro ? .microNuke : .shapedHE, position: r.position + r.normal * 0.05,
                                        normal: r.normal, fuse: 3.8, cell: r.cell))
            onStatus?(micro ? "MICRO-NUKE ARMED — 3.8 s, GET CLEAR" : "SHAPED HE ARMED — 3.8 s")
            sim.sound?.play(.nukeBeep, volume: 0.8)
        }
    }

    @discardableResult
    func detonateC4() -> Bool {
        var any = false
        var k: Float = 0
        for i in charges.indices where charges[i].kind == .c4 && charges[i].fuse == nil {
            charges[i].fuse = 0.1 + k * 0.12     // sequential (timed) firing
            k += 1; any = true
        }
        return any
    }

    // MARK: - Vehicle weapons

    func fireTankCannon(muzzle: SIMD3<Float>, eye: SIMD3<Float>, aimPoint: SIMD3<Float>, fallback: SIMD3<Float>, sim: SimCore) {
        let world = sim.world
        let dir = WeaponSystem.launchDirection(muzzle: muzzle, aimPoint: aimPoint, fallback: fallback)
        if let block = WeaponSystem.muzzleObstruction(eye: eye, muzzle: muzzle, world: world) {
            sim.explode(at: block.position - block.normal * world.s, radius: tuning.cannonRadius, damage: tuning.cannonDamage, source: .tank)
        } else {
            addProjectile(Projectile(kind: .cannon, position: muzzle, velocity: dir * tuning.cannonSpeed, life: 4,
                                     damage: tuning.cannonDamage, radius: tuning.cannonRadius, gravityScale: 0.3))
        }
        sim.fx?.emitMuzzle(at: muzzle, direction: dir, big: true)
        sim.shake.add(0.35)
        sim.sound?.play(.cannon, volume: 1)
    }

    func fireTankMG(origin: SIMD3<Float>, aimPoint: SIMD3<Float>, fallback: SIMD3<Float>, shot: Int, sim: SimCore) {
        let spread = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -1...1), Float.random(in: -1...1)) * 0.008
        let d = simd_normalize(WeaponSystem.launchDirection(muzzle: origin, aimPoint: aimPoint, fallback: fallback) + spread)
        addProjectile(Projectile(kind: .bullet, position: origin, velocity: d * 400, life: 2, damage: tuning.bulletDamage, radius: 0,
                                 gravityScale: 0.05, tracer: shot % 3 == 0))
        // R4: tiny muzzle flash only (no full-screen flash)
        sim.fx?.emitMuzzle(at: origin + d * 0.4, direction: d, big: false)
        sim.sound?.play(.mg, volume: 0.5)
    }

    func fireJetCannon(jet: FighterState, shot: Int, sim: SimCore) {
        let f = jet.forward
        let origin = jet.position + f * 7 + MathUtil.right(yaw: jet.yaw) * 0.8
        let spread = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -1...1), Float.random(in: -1...1)) * 0.006
        let d = simd_normalize(f + spread)
        addProjectile(Projectile(kind: .bullet, position: origin, velocity: d * (650 + jet.speed), life: 1.6, damage: tuning.bulletDamage * 1.3,
                                 radius: 0, gravityScale: 0.05, tracer: shot % 2 == 0))
        sim.fx?.emitMuzzle(at: origin, direction: d, big: false)
        sim.sound?.play(.mg, volume: 0.45)
    }

    func fireJetMissile(jet: FighterState, side: Float, sim: SimCore) {
        let base = MathUtil.translation(jet.position) * MathUtil.rotationY(jet.yaw) * MathUtil.rotationX(-jet.pitch) * MathUtil.rotationZ(jet.roll)
        let off = base * SIMD4<Float>(2.4 * side, -0.6, 0, 1)
        addProjectile(Projectile(kind: .missile, position: SIMD3(off.x, off.y, off.z), velocity: jet.forward * (jet.speed + 140), life: 5,
                                 damage: 1300, radius: tuning.missileRadius, gravityScale: 0))
        sim.sound?.play(.missile, volume: 1)
    }

    func dropBomb(jet: FighterState, sim: SimCore) {
        let base = MathUtil.translation(jet.position) * MathUtil.rotationY(jet.yaw) * MathUtil.rotationX(-jet.pitch) * MathUtil.rotationZ(jet.roll)
        for side in [Float(-1), Float(1)] {
            let off = base * SIMD4<Float>(1.2 * side, -1.4, -0.5, 1)
            addProjectile(Projectile(kind: .bomb, position: SIMD3(off.x, off.y, off.z), velocity: jet.velocity,
                                     life: 20, damage: 2000, radius: tuning.bombRadius, gravityScale: 1))
        }
        sim.sound?.play(.bomb, volume: 0.4)
    }

    // MARK: - Rendering

    func appendEntities(into list: inout [EntityInstanceGPU], limit: Int) {
        for c in charges where list.count + 3 <= limit {
            WeaponSystem.chargeModel(c, time: time, into: &list)
        }
        for p in projectiles where list.count < limit {
            switch p.kind {
            case .rpg:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.12, 0.12, 0.7),
                                         color: SIMD3(0.12, 0.14, 0.1), glow: .zero, into: &list)
            case .missile:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.3, 0.3, 2.4),
                                         color: SIMD3(0.6, 0.6, 0.58), glow: .zero, into: &list)
            case .bomb:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.45, 0.45, 2.0),
                                         color: SIMD3(0.08, 0.1, 0.07), glow: .zero, into: &list)
            case .cannon:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.12, 0.12, 1.6),
                                         color: .zero, glow: SIMD3(6, 3.5, 1.2), into: &list)
            case .bullet:
                if p.tracer {
                    VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.05, 0.05, 2.0),
                                             color: .zero, glow: SIMD3(8, 4, 1.2), into: &list)
                }
            }
        }
        if let (a, b) = laserBeam, list.count < limit {
            VehicleModels.beam(from: a, to: b, width: 0.06, into: &list)
        }
    }

    /// Placed C4 block (0.19 x 0.05 x 0.09 m, fp-weapons) / shaped-HE canister, oriented to the surface.
    static func chargeModel(_ c: PlacedCharge, time: Float, into list: inout [EntityInstanceGPU]) {
        let n = simd_length(c.normal) > 0.1 ? simd_normalize(c.normal) : SIMD3<Float>(0, 1, 0)
        let ref: SIMD3<Float> = abs(n.y) > 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
        let t = simd_normalize(simd_cross(ref, n))
        let b = simd_cross(n, t)
        let basis = simd_float4x4(columns: (SIMD4(t.x, t.y, t.z, 0), SIMD4(n.x, n.y, n.z, 0), SIMD4(b.x, b.y, b.z, 0),
                                            SIMD4(c.position.x, c.position.y, c.position.z, 1)))
        func box(_ o: SIMD3<Float>, _ s: SIMD3<Float>, _ col: SIMD3<Float>, _ emis: SIMD3<Float> = .zero, pat: Int32 = MR_PAT_PLAIN, metal: Float = 0.1) {
            list.append(EntityInstanceGPU(model: basis * MathUtil.translation(o) * MathUtil.scale(s),
                                          color: SIMD4(col.x, col.y, col.z, 1), material: SIMD4(metal, 0.7, 0.05, Float(pat)),
                                          emissive: SIMD4(emis.x, emis.y, emis.z, 0)))
        }
        switch c.kind {
        case .c4:
            box(SIMD3(0, 0.025, 0), SIMD3(0.19, 0.05, 0.09), ArtCatalog.hexToLinear("#C9C3A8"))
            let on = c.fuse != nil || Int(time * 4) % 2 == 0
            box(SIMD3(-0.08, 0.055, 0.03), SIMD3(0.02, 0.02, 0.02), .zero, on ? SIMD3(6, 0.25, 0.1) : SIMD3(0.3, 0.02, 0.01), pat: MR_PAT_LENS)
        case .shapedHE, .microNuke:
            box(SIMD3(0, 0.15, 0), SIMD3(0.26, 0.3, 0.2), ArtCatalog.hexToLinear("#4A5057"), metal: 0.6)
            box(SIMD3(0, 0.31, 0), SIMD3(0.2, 0.012, 0.21), ArtCatalog.hexToLinear("#FFB000"))
            let hz: Float = (c.fuse ?? 9) < 1.5 ? 8 : 2
            let on = sin(time * hz * 6.28) > 0
            let glow = c.kind == .microNuke ? SIMD3<Float>(0.5, 4, 2.5) : SIMD3<Float>(5, 3, 0.2)
            box(SIMD3(0, 0.2, 0.105), SIMD3(0.11, 0.04, 0.01), .zero, on ? glow : glow * 0.1, pat: MR_PAT_LENS)
        }
    }
}
