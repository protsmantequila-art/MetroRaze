import Foundation
import simd

struct PlacedC4 {
    var position: SIMD3<Float>
    var fuse: Float? // nil until detonate command
}

struct PendingStrike {
    var target: SIMD3<Float>
    var missilesLeft: Int
    var timer: Float
}

struct Projectile {
    enum Kind { case rpg, grenade, cannon, bullet, missile, bomb }
    var kind: Kind
    var position: SIMD3<Float>
    var velocity: SIMD3<Float>
    var life: Float
    var damage: Float
    var radius: Float
}

final class WeaponSystem {
    var c4Charges: [PlacedC4] = []
    var projectiles: [Projectile] = []
    var strikes: [PendingStrike] = []
    var laserHeat: Float = 0
    var cooldowns: [WeaponKind: Float] = [:]

    func update(dt: Float, world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        for k in WeaponKind.allCases {
            cooldowns[k, default: 0] = max(0, cooldowns[k, default: 0] - dt)
        }
        laserHeat = max(0, laserHeat - dt * 0.35)

        // Projectiles
        var next: [Projectile] = []
        for var p in projectiles {
            p.life -= dt
            p.velocity.y -= 9.8 * dt * (p.kind == .bullet ? 0.05 : 1)
            p.position += p.velocity * dt
            let cell = SIMD3<Int>(Int(p.position.x), Int(p.position.y), Int(p.position.z))
            let hitSolid = world.get(cell.x, cell.y, cell.z) != 0
            let hitGround = p.position.y < 1
            if p.life <= 0 || hitSolid || hitGround {
                detonate(at: p.position, radius: p.radius, damage: p.damage, world: world, renderer: renderer, audio: audio)
            } else {
                next.append(p)
            }
        }
        projectiles = next

        // C4 fuses
        c4Charges = c4Charges.compactMap { c in
            guard var fuse = c.fuse else { return c }
            fuse -= dt
            if fuse <= 0 {
                detonate(at: c.position, radius: 6, damage: 900, world: world, renderer: renderer, audio: audio)
                return nil
            }
            var n = c; n.fuse = fuse; return n
        }

        // Airstrike waves
        var nextStrikes: [PendingStrike] = []
        for var s in strikes {
            s.timer -= dt
            if s.timer <= 0 && s.missilesLeft > 0 {
                let jitter = SIMD3<Float>(Float.random(in: -8...8), 0, Float.random(in: -8...8))
                let spawn = s.target + SIMD3<Float>(0, 120, 0) + jitter
                projectiles.append(Projectile(kind: .missile, position: spawn,
                                              velocity: simd_normalize(s.target - spawn) * 90,
                                              life: 4, damage: 1200, radius: 10))
                audio.play(.missile)
                s.missilesLeft -= 1
                s.timer = 0.35
            }
            if s.missilesLeft > 0 { nextStrikes.append(s) }
        }
        strikes = nextStrikes
    }

    func detonate(at p: SIMD3<Float>, radius: Float, damage: Float, world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        let triggered = world.digSphere(center: p, radius: radius, damage: damage)
        renderer.emitExplosion(at: p, power: max(0.6, radius / 6))
        audio.play(.explosion)
        // Chain oil tanks with delay via more C4-like pending
        for t in triggered.prefix(8) {
            let pos = SIMD3<Float>(Float(t.x)+0.5, Float(t.y)+0.5, Float(t.z)+0.5)
            c4Charges.append(PlacedC4(position: pos, fuse: Float.random(in: 0.25...0.7)))
        }
    }

    func fire(kind: WeaponKind, origin: SIMD3<Float>, direction: SIMD3<Float>,
              world: VoxelWorld, renderer: Renderer, audio: AudioEngine, dt: Float) {
        let dir = simd_normalize(direction)
        switch kind {
        case .hammer:
            guard cooldowns[.hammer, default: 0] <= 0 else { return }
            cooldowns[.hammer] = 0.35
            let hit = origin + dir * 3.2
            _ = world.digSphere(center: hit, radius: 1.6, damage: 500)
            renderer.emitExplosion(at: hit, power: 0.25)
            audio.play(.hammer)
        case .c4:
            guard cooldowns[.c4, default: 0] <= 0, c4Charges.count < 8 else { return }
            cooldowns[.c4] = 0.25
            let place = origin + dir * 2.5
            c4Charges.append(PlacedC4(position: place, fuse: nil))
            audio.play(.beep)
        case .rpg:
            guard cooldowns[.rpg, default: 0] <= 0 else { return }
            cooldowns[.rpg] = 0.9
            projectiles.append(Projectile(kind: .rpg, position: origin + dir * 1.5,
                                          velocity: dir * 70, life: 4, damage: 900, radius: 7))
            audio.play(.rpg)
        case .laser:
            laserHeat = min(1, laserHeat + dt * 0.4)
            world.digRay(origin: origin, direction: dir, maxDist: 80, radius: 0.55, damagePerMeter: 180, dt: dt)
            audio.playLaser()
        case .airstrike:
            guard cooldowns[.airstrike, default: 0] <= 0 else { return }
            cooldowns[.airstrike] = 6
            let target = origin + dir * 80
            let clamped = SIMD3<Float>(min(max(target.x, 8), 504), 4, min(max(target.z, 8), 504))
            strikes.append(PendingStrike(target: clamped, missilesLeft: 5, timer: 0.1))
            audio.play(.radio)
        }
    }

    func detonateAllC4(world: VoxelWorld, renderer: Renderer, audio: AudioEngine) {
        for i in c4Charges.indices where c4Charges[i].fuse == nil {
            c4Charges[i].fuse = 0.05
        }
        audio.play(.beep)
    }
}
