import Foundation
import simd

/// Game state + per-frame simulation. Coordinate conventions (v1-audit C1-C6):
/// yaw forward = (sin yaw, 0, cos yaw); yaw INCREASES when turning LEFT; right = (-cos yaw, 0, sin yaw).
/// Touch/mouse look: dragging right turns right => yaw -= look.x * k; dragging up looks up => pitch -= look.y * k.
final class GameSession {
    let world: VoxelWorld
    let art: ArtCatalog
    let audio: AudioEngine
    let input = InputState()
    private(set) weak var renderer: Renderer?

    let weapons = WeaponSystem()
    let structural = StructuralSolver()
    let debris = DebrisSystem()

    private(set) var mode: PlayerMode = .onFoot
    var foot: OnFootState
    var tank: TankState
    var jet: FighterState
    private let jetSpawn: FighterState

    private(set) var isPaused = false
    private(set) var contextAction: String?
    private(set) var statusMessage: String?
    private var statusTimer: Float = 0
    private var mgShots = 0
    private var jetShots = 0
    private var missileSide: Float = 1
    private var camPos = SIMD3<Float>(200, 20, 180)
    private var camTarget = SIMD3<Float>(200, 20, 160)
    private var camInitialised = false
    private var time: Float = 0
    private var aimPoint = SIMD3<Float>(0, 0, 0)

    private let gravity: Float = 22
    private let stepUp: Float = 1.05

    var weapon: WeaponKind { WeaponKind(rawValue: input.weaponIndex) ?? .hammer }

    init(world: VoxelWorld, art: ArtCatalog, audio: AudioEngine) {
        self.world = world
        self.art = art
        self.audio = audio
        let s = art.city.spawns
        func ground(_ x: Float, _ z: Float) -> Float { world.groundHeight(x: x, z: z, fromY: 30) }
        let fp = s.onFoot.position
        foot = OnFootState(position: SIMD3(fp[0], ground(fp[0], fp[2]), fp[2]), yaw: s.onFoot.yawDeg * .pi / 180, pitch: 0.05)
        let tp = s.tank.position
        let tyaw = s.tank.yawDeg * .pi / 180
        tank = TankState(position: SIMD3(tp[0], ground(tp[0], tp[2]), tp[2]), yaw: tyaw, turretYaw: tyaw)
        let jp = s.fighter.position
        jet = FighterState(position: SIMD3(jp[0], ground(jp[0], jp[2]) + 1.9, jp[2]), yaw: s.fighter.yawDeg * .pi / 180)
        jetSpawn = jet
    }

    func attach(renderer: Renderer) {
        self.renderer = renderer
        applyCamera(to: renderer, dt: 1)
        buildEntities(renderer)
    }

    private func flashStatus(_ s: String, _ seconds: Float = 2) {
        statusMessage = s
        statusTimer = seconds
    }

    // MARK: - Frame

    func update(dt rawDt: Float) {
        guard let r = renderer else { input.endFrame(); return }
        input.beginFrame()
        if input.pauseToggle {
            isPaused.toggle()
            r.paused = isPaused
            input.releaseAllTouches()
            audio.play(.switchMode, volume: 0.4)
        }
        if input.qualityToggle {
            r.setQuality(r.quality == .high ? .medium : .high)
        }
        if isPaused {
            // keep the HUD alive, never advance the world, ALWAYS clear one-shot input (P0 pause deadlock)
            input.endFrame()
            return
        }
        let dt = min(rawDt, 1.0 / 20.0)
        time += dt
        if statusTimer > 0 { statusTimer -= dt; if statusTimer <= 0 { statusMessage = nil } }

        updateContext()
        if input.enterExitPressed { toggleVehicle() }

        switch mode {
        case .onFoot: updateFoot(dt, r)
        case .tank: updateTank(dt, r)
        case .fighter: updateJet(dt, r)
        }
        if mode != .tank { settleParkedTank(dt) }
        if mode != .fighter { settleParkedJet(dt) }

        weapons.update(dt: dt, world: world, renderer: r, audio: audio)

        // structural collapse -> debris
        let clusters = structural.step(world: world)
        for c in clusters {
            if let center = debris.spawnCluster(c, world: world) {
                audio.play(.debris, volume: min(1, Float(c.count) / 400 + 0.3))
                r.emitDust(at: center, size: min(6, 1 + Float(c.count) / 300))
                r.addShake(min(0.8, Float(c.count) / 2000))
            }
        }
        for imp in debris.update(dt: dt, world: world) {
            if imp.water { r.emitSplash(at: imp.position, size: imp.size) }
            else if imp.size >= 1.5 { r.emitDust(at: imp.position, size: imp.size * 0.6) }
        }

        applyCamera(to: r, dt: dt)
        buildEntities(r)
        input.endFrame()
    }

    // MARK: - Enter / exit

    private func updateContext() {
        contextAction = nil
        switch mode {
        case .onFoot:
            let dt = simd_distance(foot.position, tank.position)
            let dj = simd_distance(foot.position, jet.position)
            if dt <= 6 { contextAction = "ENTER TANK" }
            else if dj <= 9 && jet.crashTimer <= 0 { contextAction = "ENTER JET" }
        case .tank:
            contextAction = "EXIT"
        case .fighter:
            contextAction = (!jet.airborne && jet.speed < 8) ? "EXIT" : nil
        }
    }

    private func toggleVehicle() {
        guard let action = contextAction else { return }
        switch action {
        case "ENTER TANK":
            mode = .tank
            tank.turretYaw = tank.yaw
            audio.play(.switchMode)
            flashStatus("TANK — FIRE cannon · hold ALT machine gun · BOOST")
        case "ENTER JET":
            mode = .fighter
            jet.throttle = 0
            audio.play(.switchMode)
            flashStatus("JET — hold BOOST to take off (62 m/s) · ALT missile · BOMB")
        case "EXIT":
            let fromTank = mode == .tank
            let base = fromTank ? tank.position : jet.position
            let yaw = fromTank ? tank.yaw : jet.yaw
            let left = -MathUtil.right(yaw: yaw)
            var spot = base + left * (fromTank ? 3.2 : 6.5)
            var y = world.groundHeight(x: spot.x, z: spot.z, fromY: base.y + 3)
            if world.boxOverlapsSolid(min: SIMD3(spot.x - 0.3, y, spot.z - 0.3), max: SIMD3(spot.x + 0.3, y + 1.8, spot.z + 0.3)) {
                spot = base - MathUtil.forward(yaw: yaw) * (fromTank ? 5 : 10)
                y = world.groundHeight(x: spot.x, z: spot.z, fromY: base.y + 3)
            }
            foot.position = SIMD3(spot.x, y, spot.z)
            foot.velocity = .zero
            foot.yaw = yaw
            foot.pitch = 0
            mode = .onFoot
            audio.play(.switchMode)
        default:
            break
        }
    }

    // MARK: - On foot

    private func overlaps(_ p: SIMD3<Float>, _ f: OnFootState) -> Bool {
        world.boxOverlapsSolid(min: SIMD3(p.x - f.halfWidth, p.y, p.z - f.halfWidth),
                               max: SIMD3(p.x + f.halfWidth, p.y + f.height, p.z + f.halfWidth))
    }

    private func updateFoot(_ dt: Float, _ r: Renderer) {
        var f = foot
        let look = input.lookDelta
        f.yaw -= look.x * 0.0055                         // C1: drag right -> turn right
        f.pitch = MathUtil.clamp(f.pitch - look.y * 0.0045, -1.45, 1.45)   // drag up -> look up
        f.yaw = MathUtil.wrapAngle(f.yaw)
        let fwd = MathUtil.forward(yaw: f.yaw)
        let right = MathUtil.right(yaw: f.yaw)
        let wish = fwd * input.move.y + right * input.move.x   // C2: stick right -> strafe right
        let inWater = world.isWaterAt(f.position) && f.position.y < world.waterY + 0.2
        f.swimming = inWater
        let speed: Float = inWater ? 3.2 : (input.sprintHeld ? 9.5 : 5.5)
        let target = wish * speed
        let accel: Float = f.grounded ? 40 : (inWater ? 10 : 8)
        let k = min(1, accel * dt / max(speed, 1))
        f.velocity.x += (target.x - f.velocity.x) * min(1, k * 2)
        f.velocity.z += (target.z - f.velocity.z) * min(1, k * 2)
        if inWater {
            f.velocity.y += (-gravity * 0.15) * dt
            f.velocity.y *= (1 - min(1, 3 * dt))
            if input.jumpPressed { f.velocity.y = 3.5 }
            let minY = world.waterY - 1.3
            if f.position.y < minY { f.position.y = minY; f.velocity.y = max(f.velocity.y, 0) }
        } else {
            f.velocity.y -= gravity * dt
            if input.jumpPressed && f.grounded { f.velocity.y = 7.5; f.grounded = false }
        }
        let maxStep: Float = inWater ? 3.5 : stepUp   // swimmers can haul out over the 1 m quay parapet
        // axis-separated AABB moves with step-up (P0-G2)
        for axis in [0, 2] {
            let d = f.velocity[axis] * dt
            if abs(d) < 1e-6 { continue }
            var p = f.position
            p[axis] += d
            if !overlaps(p, f) { f.position = p; continue }
            var stepped = false
            if f.grounded || inWater {
                let up = floor(f.position.y + 1e-3) + 1 - f.position.y
                var h = up
                while h <= maxStep + 1e-3 {
                    var q = p
                    q.y += h
                    if !overlaps(q, f) && !overlaps(f.position + SIMD3(0, h, 0), f) {
                        f.position = q
                        stepped = true
                        break
                    }
                    h += 1
                }
            }
            if !stepped { f.velocity[axis] = 0 }
        }
        var p = f.position
        p.y += f.velocity.y * dt
        if overlaps(p, f) {
            if f.velocity.y < 0 {
                p.y = floor(p.y) + 1
                if overlaps(p, f) { p.y = f.position.y }
                f.grounded = true
            } else {
                p.y = f.position.y
            }
            f.velocity.y = 0
        } else {
            f.grounded = overlaps(p - SIMD3(0, 0.05, 0), f)
        }
        f.position = p
        f.position.x = MathUtil.clamp(f.position.x, -60, 571)
        f.position.z = MathUtil.clamp(f.position.z, -60, 571)
        if f.position.y < world.waterY - 1.3 && !world.isWaterAt(f.position) {
            // fell into a hole below the water line on land: keep above bedrock
            f.position.y = max(f.position.y, 2)
        }
        if f.position.y < 0 { f.position.y = world.groundHeight(x: f.position.x, z: f.position.z, fromY: 120) }
        foot = f

        // weapons (aim = eye forward)
        let aim = MathUtil.forward(yaw: foot.yaw, pitch: foot.pitch)
        if input.detonatePressed || (weapon == .c4 && input.altPressed) {
            if weapons.detonateC4() { audio.play(.beep) }
        }
        weapons.fireFoot(kind: weapon, eye: foot.eye, aim: aim, held: input.fireHeld, pressed: input.firePressed, dt: dt,
                         world: world, renderer: r, audio: audio)
    }

    // MARK: - Tank

    private func tankHeights(_ pos: SIMD3<Float>, yaw: Float) -> (front: Float, back: Float, left: Float, right: Float, maxH: Float) {
        let fwd = MathUtil.forward(yaw: yaw)
        let left = -MathUtil.right(yaw: yaw)
        let from = pos.y + 2.6
        func h(_ o: SIMD3<Float>) -> Float {
            let q = pos + o
            return world.groundHeight(x: q.x, z: q.z, fromY: from)
        }
        let fl = h(fwd * 3.2 + left * 1.5), fr = h(fwd * 3.2 - left * 1.5)
        let bl = h(-fwd * 3.2 + left * 1.5), br = h(-fwd * 3.2 - left * 1.5)
        return ((fl + fr) * 0.5, (bl + br) * 0.5, (fl + bl) * 0.5, (fr + br) * 0.5, max(max(fl, fr), max(bl, br)))
    }

    private func updateTank(_ dt: Float, _ r: Renderer) {
        var t = tank
        let look = input.lookDelta
        t.turretYaw = MathUtil.wrapAngle(t.turretYaw - look.x * 0.004)          // C4
        t.turretPitch = MathUtil.clamp(t.turretPitch - look.y * 0.003, -0.15, 0.6)
        t.yaw = MathUtil.wrapAngle(t.yaw - input.move.x * dt * 1.4)              // C3: stick right -> turn right
        if input.move.x != 0 { t.turretYaw = MathUtil.wrapAngle(t.turretYaw - input.move.x * dt * 1.4) }
        let maxSpeed: Float = input.sprintHeld ? 19 : 13
        let targetSpeed = input.move.y * maxSpeed * (input.move.y < 0 ? 0.5 : 1)
        let accel: Float = abs(targetSpeed) > abs(t.speed) ? 7 : 12
        t.speed = MathUtil.approach(t.speed, targetSpeed, accel * dt)
        t.cannonCooldown = max(0, t.cannonCooldown - dt)
        t.mgCooldown = max(0, t.mgCooldown - dt)

        let fwd = MathUtil.forward(yaw: t.yaw)
        var candidate = t.position + fwd * (t.speed * dt)
        candidate.x = MathUtil.clamp(candidate.x, 2, 509)
        candidate.z = MathUtil.clamp(candidate.z, 2, 509)
        // look ahead at the leading edge (centre + both corners) for walls / water
        let dir: Float = t.speed >= 0 ? 1 : -1
        let side = -MathUtil.right(yaw: t.yaw)
        var blocked = false
        var crushed = false
        if abs(t.speed) > 0.01 {
            for o in [Float(0), 1.4, -1.4] {
                let probe = candidate + fwd * (3.6 * dir) + side * o
                let probeH = world.groundHeight(x: probe.x, z: probe.z, fromY: t.position.y + 3.0)
                if world.isWaterAt(SIMD3(probe.x, t.position.y, probe.z)) && probeH <= world.waterY + 0.5 {
                    blocked = true                                    // tanks don't swim
                    continue
                }
                if probeH - t.position.y <= 1.6 { continue }          // curb / rubble / ramp: climb it
                // obstacle taller than the hull can climb: crush soft material, stop on hard walls
                let py = Int(floor(t.position.y + 1.2))
                let m = world.get(Int(floor(probe.x)), py, Int(floor(probe.z)))
                let m2 = world.get(Int(floor(probe.x)), Int(floor(probeH - 0.5)), Int(floor(probe.z)))
                let mat = m != 0 ? m : m2
                if mat != 0 && art.hardness(for: mat) < 160 && abs(t.speed) > 2 {
                    if !crushed {
                        _ = world.digSphere(center: SIMD3(probe.x, t.position.y + 1.6, probe.z), radius: 2.2, damage: 260, scorch: false)
                        r.emitDust(at: SIMD3(probe.x, t.position.y + 1, probe.z), size: 1)
                        audio.play(.debris, volume: 0.5)
                        crushed = true
                    }
                } else {
                    blocked = true
                }
            }
        }
        if crushed { t.speed *= 0.9 }
        if blocked {
            if abs(t.speed) > 6 { r.addShake(0.2); audio.play(.impact, volume: 0.6) }
            t.speed = 0
        } else {
            t.position.x = candidate.x
            t.position.z = candidate.z
        }
        let hs = tankHeights(t.position, yaw: t.yaw)
        let groundY = (hs.front + hs.back) * 0.5
        if groundY < t.position.y - 0.05 {
            t.position.y = max(groundY, t.position.y - 12 * dt)   // fall / drive down
        } else {
            t.position.y = MathUtil.mix(t.position.y, groundY, min(1, 10 * dt))
        }
        let tp = atan2(hs.front - hs.back, 6.4)
        let tr = atan2(hs.left - hs.right, 3.0)
        t.pitch = MathUtil.mix(t.pitch, MathUtil.clamp(tp, -0.6, 0.6), min(1, 6 * dt))
        t.roll = MathUtil.mix(t.roll, MathUtil.clamp(tr, -0.5, 0.5), min(1, 6 * dt))
        t.trackPhase += t.speed * dt
        tank = t

        // aim: the camera centre ray decides the target point, the gun points at it (C5)
        let viewDir = simd_normalize(camTarget - camPos)
        let hit = world.raycast(origin: camPos, direction: viewDir, maxDist: 600)
        aimPoint = hit.hit ? hit.position : camPos + viewDir * 600
        let aim = simd_normalize(aimPoint - tank.muzzle)
        if (input.firePressed || input.fireHeld) && tank.cannonCooldown <= 0 {
            tank.cannonCooldown = 2.5
            _ = weapons.fireTankCannon(tank: tank, aim: aim, renderer: r, audio: audio)
            tank.speed -= 1.5
        }
        if input.altHeld && tank.mgCooldown <= 0 {
            tank.mgCooldown = 1.0 / 12.0
            mgShots += 1
            weapons.fireTankMG(tank: tank, aim: simd_normalize(aimPoint - (tank.position + SIMD3(0, 2.4, 0))), renderer: r, audio: audio, shot: mgShots)
        }
    }

    private func settleParkedTank(_ dt: Float) {
        // parked tanks keep their place but follow the ground if it is destroyed beneath them
        let hs = tankHeights(tank.position, yaw: tank.yaw)
        let g = (hs.front + hs.back) * 0.5
        if g < tank.position.y - 0.05 { tank.position.y = max(g, tank.position.y - 12 * dt) }
        tank.speed = 0
    }

    // MARK: - Jet

    private func updateJet(_ dt: Float, _ r: Renderer) {
        var j = jet
        if j.crashTimer > 0 {
            j.crashTimer -= dt
            if j.crashTimer <= 0 {
                j = jetSpawn
                flashStatus("JET RESPAWNED ON RUNWAY")
            }
            jet = j
            return
        }
        j.cannonCooldown = max(0, j.cannonCooldown - dt)
        j.missileCooldown = max(0, j.missileCooldown - dt)
        j.bombCooldown = max(0, j.bombCooldown - dt)
        let look = input.lookDelta
        let boost = input.sprintHeld
        if !j.airborne {
            // ground roll: BOOST = full throttle, stick forward = 70 %, otherwise brake
            j.throttle = boost ? 1 : (input.move.y > 0.2 ? 0.7 : 0)
            let accel: Float = j.throttle > 0 ? 26 * j.throttle : -18
            j.speed = max(0, j.speed + accel * dt)
            j.yaw = MathUtil.wrapAngle(j.yaw - input.move.x * dt * 0.7 - look.x * 0.002)
            j.pitch = MathUtil.mix(j.pitch, 0, min(1, 5 * dt))
            j.roll = MathUtil.mix(j.roll, 0, min(1, 5 * dt))
            if j.speed >= 62 {
                // rotate and lift off
                j.pitch = 0.18
                j.airborne = true
                audio.play(.jet)
                flashStatus("AIRBORNE")
            }
        } else {
            let target: Float = boost ? 1.0 : (input.move.y < -0.6 ? 0.25 : 0.55)
            j.throttle = MathUtil.approach(j.throttle, target, dt * 0.8)
            j.yaw = MathUtil.wrapAngle(j.yaw - input.move.x * dt * 1.6 - look.x * 0.0025)   // C6
            let rollTarget = input.move.x * 0.6                                             // bank into the turn
            j.roll = MathUtil.mix(j.roll, rollTarget, min(1, 4 * dt))
            j.pitch = MathUtil.clamp(j.pitch - look.y * 0.003 + input.move.y * dt * 0.9 * (input.move.y > 0 ? 1 : 0.6), -1.2, 1.2)
            let cruise: Float = 80, maxS: Float = 140
            let throttleSpeed = j.throttle <= 0.55 ? MathUtil.mix(45, cruise, j.throttle / 0.55)
                                                   : MathUtil.mix(cruise, maxS, (j.throttle - 0.55) / 0.45)
            let gravityAlong = -sin(j.pitch) * 9.8
            j.speed = MathUtil.clamp(j.speed + ((throttleSpeed - j.speed) * 0.6 + gravityAlong) * dt, 0, 160)
            if j.speed < 35 {
                j.pitch = max(-1.0, j.pitch - dt * 0.6)       // stall: nose drops
                if Int(time * 2) % 2 == 0 { flashStatus("STALL", 0.6) }
            }
            if j.position.y > 240 { j.pitch = min(j.pitch, MathUtil.mix(j.pitch, -0.2, min(1, (j.position.y - 240) / 40 * dt * 4))) }
            // air wall: steer back toward the city centre
            let c = SIMD2<Float>(255.5, 255.5)
            let d = max(abs(j.position.x - c.x), abs(j.position.z - c.y))
            if d > art.airWallHalf {
                let want = atan2(c.x - j.position.x, c.y - j.position.z)
                let diff = MathUtil.wrapAngle(want - j.yaw)
                j.yaw = MathUtil.wrapAngle(j.yaw + MathUtil.clamp(diff, -1, 1) * dt * 1.2)
            }
        }
        let prev = j.position
        var move = j.forward * j.speed * dt
        if j.airborne && j.speed < 35 { move.y -= (35 - j.speed) * 0.25 * dt }
        let next = prev + move
        // landing / collisions
        let groundTop = world.groundHeight(x: next.x, z: next.z, fromY: max(prev.y, next.y) + 1)
        if j.airborne && next.y - 1.9 <= groundTop + 0.05 && j.forward.y > -0.3 && abs(j.roll) < 0.45 && j.speed < 95
            && !world.isWaterAt(next) && !world.boxOverlapsSolid(min: SIMD3(next.x - 1, groundTop + 0.5, next.z - 1), max: SIMD3(next.x + 1, groundTop + 3, next.z + 1)) {
            j.airborne = false
            j.position = SIMD3(next.x, groundTop + 1.9, next.z)
            j.pitch = 0
            flashStatus("TOUCHDOWN")
        } else {
            let len = simd_length(move)
            var crashed = false
            if len > 1e-4 {
                let hit = world.raycast(origin: prev, direction: move, maxDist: len + 4, hitWater: true)
                if hit.hit && (j.airborne || !hit.water) {
                    // on the runway only real obstacles count: ignore the ground right below the gear
                    let groundContact = !j.airborne && hit.normal.y > 0.5
                    if !groundContact {
                        crashed = true
                        crash(&j, at: hit.position, water: hit.water, r: r)
                    }
                }
            }
            if !crashed {
                j.position = next
                if !j.airborne {
                    let g = world.groundHeight(x: j.position.x, z: j.position.z, fromY: j.position.y + 1)
                    if g < j.position.y - 1.9 - 1.0 { j.airborne = true }          // rolled off an edge
                    else { j.position.y = g + 1.9 }
                }
                let hard = art.airWallHard
                j.position.x = MathUtil.clamp(j.position.x, 255.5 - hard, 255.5 + hard)
                j.position.z = MathUtil.clamp(j.position.z, 255.5 - hard, 255.5 + hard)
                j.position.y = min(j.position.y, 300)
            }
        }
        jet = j
        guard jet.crashTimer <= 0 else { return }

        if input.fireHeld && jet.cannonCooldown <= 0 {
            jet.cannonCooldown = 1.0 / 20.0
            jetShots += 1
            weapons.fireJetCannon(jet: jet, renderer: r, audio: audio, shot: jetShots)
        }
        if input.altPressed && jet.missileCooldown <= 0 {
            jet.missileCooldown = 1.0
            missileSide = -missileSide
            weapons.fireJetMissile(jet: jet, side: missileSide, renderer: r, audio: audio)
        }
        if input.bombPressed && jet.bombCooldown <= 0 && jet.airborne {
            jet.bombCooldown = 3.0
            weapons.dropBomb(jet: jet, audio: audio)
        }
    }

    private func crash(_ j: inout FighterState, at p: SIMD3<Float>, water: Bool, r: Renderer) {
        if water { r.emitSplash(at: p, size: 4); audio.play(.splash) }
        weapons.detonate(at: p, radius: 7, damage: 1600, world: world, renderer: r, audio: audio)
        j.crashTimer = 3
        j.speed = 0
        j.throttle = 0
        flashStatus("JET DESTROYED — respawning", 3)
    }

    private func settleParkedJet(_ dt: Float) {
        guard jet.crashTimer <= 0 else {
            jet.crashTimer -= dt
            if jet.crashTimer <= 0 { jet = jetSpawn }
            return
        }
        if jet.airborne {
            // abandoned in the air is impossible (exit only on the ground) — safety net
            jet = jetSpawn
        }
        let g = world.groundHeight(x: jet.position.x, z: jet.position.z, fromY: jet.position.y + 1)
        if g < jet.position.y - 1.9 - 0.05 { jet.position.y = max(g + 1.9, jet.position.y - 12 * dt) }
    }

    // MARK: - Camera

    private func clipCamera(pivot: SIMD3<Float>, desired: SIMD3<Float>) -> SIMD3<Float> {
        let d = desired - pivot
        let len = simd_length(d)
        guard len > 0.01 else { return desired }
        let hit = world.raycast(origin: pivot, direction: d, maxDist: len, hitWater: false)
        if hit.hit { return pivot + d / len * max(0.5, hit.t - 0.6) }
        return desired
    }

    private func applyCamera(to r: Renderer, dt: Float) {
        var pos: SIMD3<Float>
        var target: SIMD3<Float>
        var fov: Float
        var smooth: Float = 1
        switch mode {
        case .onFoot:
            pos = foot.eye
            target = pos + MathUtil.forward(yaw: foot.yaw, pitch: foot.pitch) * 10
            fov = 70
        case .tank:
            let pivot = tank.position + SIMD3(0, 3.2, 0)
            let dir = MathUtil.forward(yaw: tank.turretYaw, pitch: tank.turretPitch * 0.7 - 0.1)
            pos = clipCamera(pivot: pivot, desired: pivot - dir * 14 + SIMD3(0, 2.6, 0))
            target = pivot + dir * 40
            fov = 65
            smooth = 1 - exp(-14 * dt)
        case .fighter:
            let f = jet.forward
            let flat = simd_normalize(SIMD3(f.x, 0, f.z) + SIMD3(0, 1e-4, 0))
            let pivot = jet.position
            pos = clipCamera(pivot: pivot, desired: pivot - simd_normalize(f * 0.7 + flat * 0.3) * 24 + SIMD3(0, 7, 0))
            target = jet.position + f * 600
            fov = 70 + min(10, max(0, jet.speed - 80) * 0.15)
            smooth = 1 - exp(-10 * dt)
        }
        if !camInitialised || mode == .onFoot {
            camPos = pos
            camTarget = target
            camInitialised = true
        } else {
            camPos += (pos - camPos) * smooth
            camTarget += (target - camTarget) * min(1, smooth * 1.5)
        }
        r.cameraPos = camPos
        r.cameraTarget = camTarget
        r.cameraFov = fov
    }

    // MARK: - Entities

    private func buildEntities(_ r: Renderer) {
        let limit = Int(MR_MAX_ENTITIES)
        var ents: [EntityInstanceGPU] = []
        ents.reserveCapacity(min(limit, 400 + debris.activeCount))
        VehicleModels.tank(tank, time: time, into: &ents)
        if jet.crashTimer <= 0 { VehicleModels.jet(jet, time: time, into: &ents) }
        weapons.appendEntities(into: &ents, limit: limit)
        debris.appendEntities(into: &ents, limit: limit)
        if ents.count > limit { ents.removeLast(ents.count - limit) }
        r.entities = ents
    }

    // MARK: - HUD accessors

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
        case .tank: return tank.turretYaw
        case .fighter: return jet.yaw
        }
    }

    var qualityLabel: String { renderer?.quality.title ?? "HIGH" }
    var reflectionLabel: String { renderer?.reflectionLabel ?? "DDA REFL" }
    var fps: Int { Int((renderer?.fps ?? 0).rounded()) }
    var metalFXEnabled: Bool { renderer?.capabilities.usingMetalFX ?? false }
    var destructionRatio: Float { world.destructionRatio }
    var airWallDistance: Float {
        let p = playerPosition()
        let d = max(abs(p.x - 255.5), abs(p.z - 255.5))
        return art.airWallHalf - d
    }
    var laserHeat: Float { weapons.laserHeat }
    var laserOverheated: Bool { weapons.laserOverheated }
    var c4Count: Int { weapons.c4Charges.count }
    var speedKmh: Int {
        switch mode {
        case .onFoot: return Int(simd_length(SIMD2(foot.velocity.x, foot.velocity.z)) * 3.6)
        case .tank: return Int(abs(tank.speed) * 3.6)
        case .fighter: return Int(jet.speed * 3.6)
        }
    }
    var altitude: Int { Int(max(0, playerPosition().y - 5)) }
    var throttle: Float { jet.throttle }
    var jetAirborne: Bool { jet.airborne }
    var reloadFraction: Float {
        switch mode {
        case .tank: return 1 - tank.cannonCooldown / 2.5
        case .fighter: return 1 - jet.missileCooldown
        case .onFoot: return 1 - min(1, weapons.cooldowns[weapon, default: 0])
        }
    }
    var tankPosition: SIMD3<Float> { tank.position }
    var jetPosition: SIMD3<Float> { jet.position }
    var debrisCount: Int { debris.activeCount }

    func requestPauseToggle() { input.pauseToggle = true }
}
