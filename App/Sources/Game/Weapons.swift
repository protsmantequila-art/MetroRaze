import Foundation
import simd

struct PlacedC4 {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var fuse: Float?          // nil until the detonate command
}

struct PendingStrike {
    var target: SIMD3<Float>
    var missilesLeft: Int
    var timer: Float
}

struct PendingChain {
    var position: SIMD3<Float>
    var timer: Float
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

/// v2.0 weapons: CPU-raycast aiming, swept projectile collision, per-weapon gravity, realistic
/// fire rates, bullets that only spark (no explosion / flash), laser overheat lock with a visible beam,
/// and a separate oil-tank chain-explosion queue (v1-audit weapon fixes).
final class WeaponSystem {
    var c4Charges: [PlacedC4] = []
    var projectiles: [Projectile] = []
    var strikes: [PendingStrike] = []
    var pendingChain: [PendingChain] = []
    var laserHeat: Float = 0
    var laserLock: Float = 0
    private(set) var laserBeam: (SIMD3<Float>, SIMD3<Float>)?
    private var laserSparkTimer: Float = 0
    var cooldowns: [WeaponKind: Float] = [:]
    private(set) var lastExplosion: SIMD3<Float>?
    private var time: Float = 0

    let maxC4 = 6
    let maxChain = 32
    let maxProjectiles = 400

    var laserOverheated: Bool { laserLock > 0 }

    func update(dt: Float, world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        time += dt
        for k in WeaponKind.allCases {
            cooldowns[k, default: 0] = max(0, cooldowns[k, default: 0] - dt)
        }
        if laserLock > 0 {
            laserLock = max(0, laserLock - dt)
            if laserLock == 0 { laserHeat = 0.6 }
        } else {
            laserHeat = max(0, laserHeat - dt * 0.35)
        }
        laserBeam = nil

        // projectiles: swept collision along this frame's segment
        var next: [Projectile] = []
        next.reserveCapacity(projectiles.count)
        for var p in projectiles {
            p.life -= dt
            p.velocity.y -= 9.8 * dt * p.gravityScale
            let step = p.velocity * dt
            let dist = simd_length(step)
            var hit: VoxelWorld.RayResult? = nil
            if dist > 1e-4 {
                let r = world.raycast(origin: p.position, direction: step, maxDist: dist)
                if r.hit { hit = r }
            }
            if let h = hit {
                impact(p, at: h, world: world, renderer: renderer, audio: audio)
                continue
            }
            p.position += step
            if p.kind == .rpg || p.kind == .missile {
                renderer.emitTrail(at: p.position - simd_normalize(p.velocity) * 0.6, fire: true)
                if Int(time * 60) % 2 == 0 { renderer.emitTrail(at: p.position - simd_normalize(p.velocity) * 1.2, fire: false) }
            }
            if p.life <= 0 || p.position.y < -5 {
                if p.kind != .bullet && p.position.y > 0 {
                    detonate(at: p.position, radius: p.radius, damage: p.damage, world: world, renderer: renderer, audio: audio)
                }
                continue
            }
            next.append(p)
        }
        projectiles = next

        // C4 fuses
        c4Charges = c4Charges.compactMap { c in
            guard var fuse = c.fuse else { return c }
            fuse -= dt
            if fuse <= 0 {
                detonate(at: c.position, radius: 6, damage: 1500, world: world, renderer: renderer, audio: audio)
                return nil
            }
            var n = c; n.fuse = fuse; return n
        }

        // oil-tank chain reactions (separate queue — never mixed with the player's C4)
        var chainNext: [PendingChain] = []
        for var c in pendingChain {
            c.timer -= dt
            if c.timer <= 0 {
                detonate(at: c.position, radius: 5, damage: 850, world: world, renderer: renderer, audio: audio, chainDepth: true)
            } else {
                chainNext.append(c)
            }
        }
        pendingChain = chainNext

        // airstrike waves
        var nextStrikes: [PendingStrike] = []
        for var s in strikes {
            s.timer -= dt
            if s.timer <= 0 && s.missilesLeft > 0 {
                let jitter = SIMD3<Float>(Float.random(in: -7...7), 0, Float.random(in: -7...7))
                let spawn = s.target + SIMD3<Float>(-40, 140, -30) + jitter
                let aim = s.target + jitter * 0.6
                addProjectile(Projectile(kind: .missile, position: spawn, velocity: simd_normalize(aim - spawn) * 110,
                                         life: 5, damage: 1500, radius: 7, gravityScale: 0))
                audio.play(.missile, volume: 0.7)
                s.missilesLeft -= 1
                s.timer = 0.3
            }
            if s.missilesLeft > 0 { nextStrikes.append(s) }
        }
        strikes = nextStrikes
    }

    private func addProjectile(_ p: Projectile) {
        if projectiles.count >= maxProjectiles { projectiles.removeFirst() }
        projectiles.append(p)
    }

    private func impact(_ p: Projectile, at h: VoxelWorld.RayResult, world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        if p.kind == .bullet {
            if h.water {
                renderer.emitSplash(at: h.position, size: 0.3)
            } else {
                renderer.emitImpactSpark(at: h.position, normal: h.normal)
                _ = world.digSphere(center: h.position - h.normal * 0.5, radius: 0.7, damage: p.damage, scorch: false)
                audio.play(.impact, volume: 0.35)
            }
            return
        }
        if h.water { renderer.emitSplash(at: h.position, size: 2.5); audio.play(.splash) }
        let c = h.water ? h.position : h.position - h.normal * 0.4
        detonate(at: c, radius: p.radius, damage: p.damage, world: world, renderer: renderer, audio: audio)
    }

    func detonate(at p: SIMD3<Float>, radius: Float, damage: Float, world: VoxelWorld, renderer: Renderer,
                  audio: AudioEngine, chainDepth: Bool = false) {
        let triggered = world.digSphere(center: p, radius: radius, damage: damage)
        let power = max(0.6, radius / 5)
        renderer.emitExplosion(at: p, power: power)
        if !triggered.isEmpty { renderer.emitFire(at: p, size: min(4, radius * 0.6)) }
        let dist = simd_distance(p, renderer.cameraPos)
        audio.play(radius >= 6 ? .bigExplosion : .explosion, volume: max(0.25, 1 - dist / 400))
        lastExplosion = p
        // explosive voxels (oil drums / tanks) chain with short random delays
        var added = 0
        for t in triggered.shuffled() {
            if pendingChain.count >= maxChain || added >= 6 { break }
            let pos = SIMD3<Float>(Float(t.x) + 0.5, Float(t.y) + 0.5, Float(t.z) + 0.5)
            if simd_distance(pos, p) < radius * 0.5 { continue }
            if pendingChain.contains(where: { simd_distance($0.position, pos) < 3 }) { continue }
            pendingChain.append(PendingChain(position: pos, timer: Float.random(in: 0.15...0.6)))
            added += 1
        }
    }

    // MARK: - On-foot weapons

    func fireFoot(kind: WeaponKind, eye: SIMD3<Float>, aim: SIMD3<Float>, held: Bool, pressed: Bool, dt: Float,
                  world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        let dir = simd_normalize(aim)
        switch kind {
        case .hammer:
            guard pressed || held, cooldowns[.hammer, default: 0] <= 0 else { return }
            cooldowns[.hammer] = 0.35
            let r = world.raycast(origin: eye, direction: dir, maxDist: 3.5, hitWater: false)
            if r.hit {
                _ = world.digSphere(center: r.position - r.normal * 0.5, radius: 1.4, damage: 450, scorch: false)
                renderer.emitImpactSpark(at: r.position, normal: r.normal)
                renderer.emitDust(at: r.position, size: 0.6)
                renderer.addShake(0.15)
                audio.play(.hammer)
            } else {
                audio.play(.switchMode, volume: 0.3)
            }
        case .c4:
            guard pressed, cooldowns[.c4, default: 0] <= 0 else { return }
            cooldowns[.c4] = 0.3
            let r = world.raycast(origin: eye, direction: dir, maxDist: 4.0, hitWater: false)
            guard r.hit else { audio.play(.beep, volume: 0.3); return }
            if c4Charges.count >= maxC4 { c4Charges.removeFirst() }
            c4Charges.append(PlacedC4(position: r.position + r.normal * 0.15, normal: r.normal, fuse: nil))
            audio.play(.beep)
        case .rpg:
            guard pressed, cooldowns[.rpg, default: 0] <= 0 else { return }
            cooldowns[.rpg] = 1.2
            let start = eye + dir * 1.0 + MathUtil.right(yaw: atan2(dir.x, dir.z)) * 0.3 - SIMD3(0, 0.2, 0)
            addProjectile(Projectile(kind: .rpg, position: start, velocity: dir * 70, life: 6, damage: 900, radius: 4.5, gravityScale: 0.15))
            renderer.emitMuzzle(at: start, direction: dir, big: false)
            audio.play(.rpg)
        case .laser:
            guard held, laserLock <= 0 else { return }
            let start = eye + MathUtil.right(yaw: atan2(dir.x, dir.z)) * 0.25 - SIMD3(0, 0.3, 0)
            let r = world.raycast(origin: eye, direction: dir, maxDist: 160)
            let end = r.hit ? r.position : eye + dir * 160
            laserBeam = (start, end)
            laserHeat += dt * 0.5
            if laserHeat >= 1 {
                laserHeat = 1
                laserLock = 1.5            // overheated: locked out for 1.5 s
                audio.play(.beep)
            }
            if r.hit && !r.water {
                _ = world.digSphere(center: r.position - r.normal * 0.4, radius: 0.9, damage: 900 * dt, scorch: false)
                laserSparkTimer -= dt
                if laserSparkTimer <= 0 {
                    laserSparkTimer = 0.05
                    renderer.emitImpactSpark(at: r.position, normal: r.normal)
                }
                renderer.addLight(at: r.position + r.normal * 0.5, color: SIMD3(1, 0.25, 0.1), intensity: 6, radius: 6)
            }
            audio.playLaser()
        case .airstrike:
            guard pressed, cooldowns[.airstrike, default: 0] <= 0 else { return }
            let r = world.raycast(origin: eye, direction: dir, maxDist: 600)
            guard r.hit else { audio.play(.beep, volume: 0.3); return }
            cooldowns[.airstrike] = 8
            strikes.append(PendingStrike(target: r.position, missilesLeft: 6, timer: 1.2))
            audio.play(.radio)
        }
    }

    func detonateC4() -> Bool {
        guard !c4Charges.isEmpty else { return false }
        for i in c4Charges.indices where c4Charges[i].fuse == nil {
            c4Charges[i].fuse = 0.1 + Float(i) * 0.12
        }
        return true
    }

    // MARK: - Vehicle weapons

    func fireTankCannon(tank: TankState, aim: SIMD3<Float>, renderer: Renderer, audio: AudioEngine) -> Bool {
        let muzzle = tank.muzzle
        addProjectile(Projectile(kind: .cannon, position: muzzle, velocity: simd_normalize(aim) * 220, life: 4,
                                 damage: 1100, radius: 3.5, gravityScale: 0.3))
        renderer.emitMuzzle(at: muzzle, direction: simd_normalize(aim), big: true)
        renderer.addShake(0.5)
        audio.play(.cannon)
        return true
    }

    func fireTankMG(tank: TankState, aim: SIMD3<Float>, renderer: Renderer, audio: AudioEngine, shot: Int) {
        let right = MathUtil.right(yaw: tank.turretYaw)
        let origin = tank.position + SIMD3(0, 2.4, 0) + MathUtil.forward(yaw: tank.turretYaw) * 1.8 + right * 0.45
        let spread = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -1...1), Float.random(in: -1...1)) * 0.008
        let d = simd_normalize(simd_normalize(aim) + spread)
        addProjectile(Projectile(kind: .bullet, position: origin, velocity: d * 400, life: 2, damage: 70, radius: 0,
                                 gravityScale: 0.05, tracer: shot % 3 == 0))
        renderer.emitMuzzle(at: origin + d * 0.4, direction: d, big: false)
        audio.play(.mg, volume: 0.5)
    }

    func fireJetCannon(jet: FighterState, renderer: Renderer, audio: AudioEngine, shot: Int) {
        let f = jet.forward
        let origin = jet.position + f * 7 + MathUtil.right(yaw: jet.yaw) * 0.8
        let spread = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -1...1), Float.random(in: -1...1)) * 0.006
        let d = simd_normalize(f + spread)
        addProjectile(Projectile(kind: .bullet, position: origin, velocity: d * (650 + jet.speed), life: 1.6, damage: 90,
                                 radius: 0, gravityScale: 0.05, tracer: shot % 2 == 0))
        renderer.emitMuzzle(at: origin, direction: d, big: false)
        audio.play(.mg, volume: 0.45)
    }

    func fireJetMissile(jet: FighterState, side: Float, renderer: Renderer, audio: AudioEngine) {
        let base = MathUtil.translation(jet.position) * MathUtil.rotationY(jet.yaw) * MathUtil.rotationX(-jet.pitch) * MathUtil.rotationZ(jet.roll)
        let off = base * SIMD4<Float>(2.4 * side, -0.6, 0, 1)
        let start = SIMD3<Float>(off.x, off.y, off.z)
        addProjectile(Projectile(kind: .missile, position: start, velocity: jet.forward * (jet.speed + 140), life: 5,
                                 damage: 1300, radius: 6, gravityScale: 0))
        audio.play(.missile)
    }

    func dropBomb(jet: FighterState, audio: AudioEngine) {
        let base = MathUtil.translation(jet.position) * MathUtil.rotationY(jet.yaw) * MathUtil.rotationX(-jet.pitch) * MathUtil.rotationZ(jet.roll)
        for side in [Float(-1), Float(1)] {
            let off = base * SIMD4<Float>(1.2 * side, -1.4, -0.5, 1)
            addProjectile(Projectile(kind: .bomb, position: SIMD3(off.x, off.y, off.z), velocity: jet.velocity,
                                     life: 20, damage: 2000, radius: 8, gravityScale: 1))
        }
        audio.play(.bomb, volume: 0.4)
    }

    // MARK: - Rendering

    func appendEntities(into list: inout [EntityInstanceGPU], limit: Int) {
        for c in c4Charges where list.count + 2 <= limit {
            let blink = c.fuse != nil ? true : (Int(time * 2) % 2 == 0)
            VehicleModels.c4(at: c.position, blink: blink, into: &list)
        }
        for p in projectiles where list.count < limit {
            switch p.kind {
            case .rpg:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.2, 0.2, 1.0),
                                         color: SIMD3(0.12, 0.14, 0.1), glow: .zero, into: &list)
            case .missile:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.3, 0.3, 2.4),
                                         color: SIMD3(0.6, 0.6, 0.58), glow: .zero, into: &list)
            case .bomb:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.45, 0.45, 2.0),
                                         color: SIMD3(0.08, 0.1, 0.07), glow: .zero, into: &list)
            case .cannon:
                VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.18, 0.18, 2.5),
                                         color: .zero, glow: SIMD3(6, 3.5, 1.2), into: &list)
            case .bullet:
                if p.tracer {
                    VehicleModels.projectile(at: p.position, velocity: p.velocity, size: SIMD3(0.07, 0.07, 3.0),
                                             color: .zero, glow: SIMD3(8, 4, 1.2), into: &list)
                }
            }
        }
        if let (a, b) = laserBeam, list.count < limit {
            VehicleModels.beam(from: a, to: b, into: &list)
        }
    }
}
