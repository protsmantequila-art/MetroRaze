import Foundation
import simd
import UIKit

final class GameSession {
    let world: VoxelWorld
    let art: ArtCatalog
    let audio: AudioEngine
    let input = InputState()
    let weapons = WeaponSystem()

    private(set) var mode: PlayerMode = .onFoot
    private(set) var weapon: WeaponKind = .hammer
    private weak var renderer: Renderer?

    private var foot: OnFootState
    private var tank: TankState
    private var jet: FighterState
    private var debrisEntities: [EntityInstanceGPU] = []

    var destructionRatio: Float { world.destructionRatio }
    var isPaused: Bool = false

    init(world: VoxelWorld, art: ArtCatalog, audio: AudioEngine) {
        self.world = world
        self.art = art
        self.audio = audio
        let s = art.city.spawns
        foot = OnFootState(
            position: SIMD3(s.onFoot.position[0], s.onFoot.position[1], s.onFoot.position[2]),
            yaw: s.onFoot.yawDeg * .pi / 180,
            pitch: -0.1
        )
        tank = TankState(
            position: SIMD3(s.tank.position[0], s.tank.position[1], s.tank.position[2]),
            yaw: s.tank.yawDeg * .pi / 180,
            turretYaw: s.tank.yawDeg * .pi / 180
        )
        jet = FighterState(
            position: SIMD3(s.fighter.position[0], s.fighter.position[1] + 2, s.fighter.position[2]),
            yaw: s.fighter.yawDeg * .pi / 180,
            pitch: 0, roll: 0, speed: 0, airborne: false
        )
    }

    func attach(renderer: Renderer) {
        self.renderer = renderer
        applyCamera(to: renderer)
    }

    func update(dt: Float) {
        input.beginFrame()
        if input.pauseToggle { isPaused.toggle() }
        renderer?.paused = isPaused
        if isPaused { return }

        if input.cycleModeRequest {
            let all = PlayerMode.allCases
            mode = all[(mode.rawValue + 1) % all.count]
            audio.play(.switchMode)
        } else if let req = input.modeSwitchRequest {
            mode = req
            audio.play(.switchMode)
        }
        if input.qualityToggle, let r = renderer {
            r.setQuality(r.quality == .high ? .medium : .high)
        }
        weapon = WeaponKind(rawValue: input.weaponIndex) ?? .hammer

        switch mode {
        case .onFoot: updateFoot(dt: dt)
        case .tank: updateTank(dt: dt)
        case .fighter: updateFighter(dt: dt)
        }

        enforceAirWall()
        if let renderer { weapons.update(dt: dt, world: world, renderer: renderer, audio: audio) }
        syncRenderer()
        input.endFrame()
    }

    private func updateFoot(dt: Float) {
        foot.yaw += input.lookDelta.x * 0.004
        foot.pitch = max(-1.2, min(1.2, foot.pitch - input.lookDelta.y * 0.003))
        let forward = SIMD3<Float>(sin(foot.yaw), 0, cos(foot.yaw))
        let right = SIMD3<Float>(forward.z, 0, -forward.x)
        let speed: Float = input.sprintHeld ? 14 : 8
        let wish = (forward * input.move.y + right * input.move.x) * speed
        foot.velocity.x = wish.x
        foot.velocity.z = wish.z
        if input.jumpPressed { foot.velocity.y = 7 }
        foot.velocity.y -= 20 * dt
        foot.position += foot.velocity * dt
        let ground = Float(art.city.coordinateSystem?.roadBaseY ?? 4) + foot.eyeHeight
        if foot.position.y < ground {
            foot.position.y = ground
            foot.velocity.y = 0
        }
        let lookDir = aimDirection()
        if let renderer {
            if input.fireHeld || input.firePressed {
                weapons.fire(kind: weapon, origin: foot.position, direction: lookDir, world: world, renderer: renderer, audio: audio, dt: dt)
            }
            if input.altPressed { weapons.detonateAllC4(world: world, renderer: renderer, audio: audio) }
        }
    }

    private func updateTank(dt: Float) {
        tank.yaw += input.move.x * dt * 1.4
        tank.turretYaw += input.lookDelta.x * 0.004
        let forward = SIMD3<Float>(sin(tank.yaw), 0, cos(tank.yaw))
        tank.speed = input.move.y * 18
        tank.position += forward * tank.speed * dt
        tank.position.y = Float(art.city.coordinateSystem?.roadBaseY ?? 4) + 1.0
        let aim = SIMD3<Float>(sin(tank.turretYaw), -0.05, cos(tank.turretYaw))
        if input.firePressed {
            weapons.projectiles.append(Projectile(
                kind: .cannon,
                position: tank.position + SIMD3(0, 1.5, 0) + aim * 4,
                velocity: aim * 120,
                life: 3, damage: 1600, radius: 9
            ))
            audio.play(.cannon)
            renderer?.flash = 0.4
        }
        if input.fireHeld && !input.firePressed {
            // coax MG
            weapons.projectiles.append(Projectile(
                kind: .bullet,
                position: tank.position + SIMD3(0, 1.2, 0) + aim * 3,
                velocity: aim * 160 + SIMD3(Float.random(in: -2...2), Float.random(in: -1...1), Float.random(in: -2...2)),
                life: 1.2, damage: 80, radius: 1.2
            ))
            audio.play(.mg)
        }
    }

    private func updateFighter(dt: Float) {
        jet.yaw += input.move.x * dt * 1.6
        jet.pitch = max(-0.9, min(0.9, jet.pitch + input.move.y * dt * 0.9))
        jet.roll = simd_mix(jet.roll, -input.move.x * 0.6, 5 * dt)
        let throttle: Float = input.sprintHeld ? 1.4 : (0.55 + 0.45 * max(0, input.move.y))
        let targetSpeed: Float = jet.airborne ? (70 * throttle) : (input.sprintHeld ? 55 : 0)
        jet.speed = simd_mix(jet.speed, targetSpeed, min(1, dt * 1.5))
        if jet.speed > 50 { jet.airborne = true }
        let forward = simd_normalize(SIMD3<Float>(
            sin(jet.yaw) * cos(jet.pitch),
            sin(jet.pitch),
            cos(jet.yaw) * cos(jet.pitch)
        ))
        jet.position += forward * jet.speed * dt
        if !jet.airborne {
            jet.position.y = Float(art.city.coordinateSystem?.roadBaseY ?? 4) + 3
        } else {
            jet.position.y = max(jet.position.y, art.seaLevel + 2)
            // mild auto-stability
            jet.pitch *= (1.0 - dt * 0.15)
        }
        let muzzle = jet.position + forward * 8
        if input.fireHeld {
            weapons.projectiles.append(Projectile(kind: .bullet, position: muzzle, velocity: forward * 280, life: 1.5, damage: 60, radius: 1.0))
            audio.play(.mg)
        }
        if input.firePressed {
            weapons.projectiles.append(Projectile(kind: .missile, position: muzzle, velocity: forward * 130, life: 4, damage: 1100, radius: 8))
            audio.play(.missile)
        }
        if input.altPressed {
            for i in 0..<4 {
                let o = jet.position + SIMD3(Float(i) * 2 - 3, -2, 0)
                weapons.projectiles.append(Projectile(kind: .bomb, position: o, velocity: forward * 20 + SIMD3(0, -5, 0), life: 6, damage: 1000, radius: 10))
            }
            audio.play(.bomb)
        }
    }

    private func aimDirection() -> SIMD3<Float> {
        let cp = cos(foot.pitch)
        return simd_normalize(SIMD3(sin(foot.yaw) * cp, sin(foot.pitch), cos(foot.yaw) * cp))
    }

    private func enforceAirWall() {
        let center = SIMD3<Float>(255.5, 0, 255.5)
        let half = art.airWallHalf
        let hard = art.airWallHard
        func clampPos(_ p: inout SIMD3<Float>) {
            let d = SIMD2(p.x - center.x, p.z - center.z)
            let m = max(abs(d.x), abs(d.y))
            if m > hard {
                let scale = hard / m
                p.x = center.x + d.x * scale
                p.z = center.z + d.y * scale
            } else if m > half {
                // soft push inward
                let push = (m - half) / max(hard - half, 1)
                p.x -= d.x / m * push * 0.5
                p.z -= d.y / m * push * 0.5
            }
        }
        clampPos(&foot.position)
        clampPos(&tank.position)
        clampPos(&jet.position)
    }

    private func syncRenderer() {
        guard let r = renderer else { return }
        applyCamera(to: r)
        var ents: [EntityInstanceGPU] = debrisEntities
        if let v = VehicleFactory.makeEntity(mode: mode, foot: foot, tank: tank, jet: jet) {
            ents.append(v)
        }
        // C4 markers
        for c in weapons.c4Charges {
            let m = MathUtil.translation(c.position) * MathUtil.scale(SIMD3(0.4, 0.25, 0.4))
            ents.append(EntityInstanceGPU(model: m, color: SIMD4(0.9, 0.15, 0.1, 0.8), material: SIMD4(0.2, 0.4, 0.1, 0)))
        }
        r.entities = ents
    }

    private func applyCamera(to r: Renderer) {
        switch mode {
        case .onFoot:
            r.cameraPos = foot.position
            r.cameraTarget = foot.position + aimDirection() * 10
            r.cameraFov = 70
        case .tank:
            let back = SIMD3<Float>(-sin(tank.yaw), 0, -cos(tank.yaw))
            r.cameraPos = tank.position + back * 16 + SIMD3(0, 6, 0)
            r.cameraTarget = tank.position + SIMD3(sin(tank.turretYaw), 0.1, cos(tank.turretYaw)) * 20
            r.cameraFov = 65
        case .fighter:
            let forward = simd_normalize(SIMD3<Float>(sin(jet.yaw) * cos(jet.pitch), sin(jet.pitch), cos(jet.yaw) * cos(jet.pitch)))
            r.cameraPos = jet.position - forward * 24 + SIMD3(0, 7, 0)
            r.cameraTarget = jet.position + forward * 30
            r.cameraFov = 75
        }
    }

    func playerPosition() -> SIMD3<Float> {
        switch mode {
        case .onFoot: return foot.position
        case .tank: return tank.position
        case .fighter: return jet.position
        }
    }

    func playerYaw() -> Float {
        switch mode {
        case .onFoot: return foot.yaw
        case .tank: return tank.yaw
        case .fighter: return jet.yaw
        }
    }

    var qualityLabel: String { renderer?.quality.title ?? "HIGH" }
    var fps: Int { Int((renderer?.fps ?? 0).rounded()) }
    var rtEnabled: Bool { renderer?.capabilities.usingHardwareRT ?? false }
    var metalFXEnabled: Bool { renderer?.capabilities.usingMetalFX ?? false }
    var airWallDistance: Float {
        let p = playerPosition()
        let c = SIMD2<Float>(255.5, 255.5)
        let d = max(abs(p.x - c.x), abs(p.z - c.y))
        return art.airWallHalf - d
    }
}
