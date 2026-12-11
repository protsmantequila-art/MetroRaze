import Foundation
import simd

/// v3.0 game session. SimCore is authoritative for the world (voxels, member graph, collapse, bodies,
/// disasters, levels, replay, shake); this class owns the player / vehicles / camera / weapons and the
/// toolbar features (slow-mo, free cam, collapse replay, instant reset, debug parameters).
final class GameSession {
    let art: ArtCatalog
    let audio: AudioEngine
    let sim: SimCore
    let input = InputState()
    weak var renderer: Renderer?
    let weapons = WeaponSystem()
    let viewmodel = FPViewModel()

    enum Placement: Equatable { case vehicle(PlayerMode), tornado, meteor }
    enum ReplayCam: Int, CaseIterable { case orbit = 0, top, player
        var title: String { ["ORBIT", "TOP", "PLAYER"][rawValue] }
    }

    private(set) var mode: PlayerMode = .onFoot
    var foot: OnFootState
    private(set) var tank: TankState?
    private(set) var jet: FighterState?

    private(set) var isPaused = false
    private(set) var contextAction: String?
    private(set) var statusMessage: String?
    private var statusTimer: Float = 0
    private var mgShots = 0
    private var jetShots = 0
    private var missileSide: Float = 1
    private var time: Float = 0
    private(set) var aimPoint = SIMD3<Float>(0, 0, 0)
    private(set) var aimHit = false

    // camera (already shaken, GL-4): weapon rays use exactly this basis
    private(set) var camPos = SIMD3<Float>(0, 0, 0)
    private(set) var camFwd = SIMD3<Float>(0, 0, 1)
    private(set) var camUp = SIMD3<Float>(0, 1, 0)
    private(set) var camRight = SIMD3<Float>(-1, 0, 0)
    private var camSmoothPos = SIMD3<Float>(0, 0, 0)
    private var camInitialised = false
    private var camFov: Float = 70

    // toolbar
    private(set) var timeScale: Float = 1
    private(set) var freeCam = false
    private var freePos = SIMD3<Float>(0, 0, 0)
    private var freeYaw: Float = 0
    private var freePitch: Float = 0
    private(set) var replayCam: ReplayCam = .orbit
    private var replayAngle: Float = 0
    private(set) var placement: Placement?
    private(set) var placementPoint = SIMD3<Float>(0, 0, 0)
    private(set) var placementValid = false
    private(set) var summonCooldown: [PlayerMode: Float] = [:]
    private(set) var lastResetMs: Double = 0

    // debug parameters (HUD sliders)
    var shakeScale: Float = 1 { didSet { sim.shake.scale = shakeScale } }
    var dustScale: Float = 1 { didSet { sim.dustScale = dustScale; renderer?.dustScale = dustScale } }
    var collapseDelay: Float = 0 { didSet { sim.collapseDelay = collapseDelay } }
    var debrisCap: Int = 1500 { didSet { sim.debrisCap = debrisCap } }
    var quakeMagnitude: Float = 7.0 { didSet { sim.disasters.quakeMagnitude = quakeMagnitude } }

    /// Called after a scene / level switch (HUD rebuilds radar footprints, drawers).
    var onSceneChanged: (() -> Void)?

    private let gravity: Float = 9.81

    var world: VoxelWorld { sim.world }
    var isDemo: Bool { sim.scene == .demolition }
    var weapon: WeaponKind { WeaponKind(rawValue: input.weaponIndex) ?? .hammer }
    var level: LevelSession? { sim.level }
    /// Tower / city sandbox: everything unlocked, short cooldowns. Levels: JSON loadout + earned unlocks.
    var freeMode: Bool { sim.level == nil }

    init(sim: SimCore, art: ArtCatalog, audio: AudioEngine) {
        self.sim = sim
        self.art = art
        self.audio = audio
        foot = OnFootState(position: sim.spawnPoint, yaw: sim.spawnYaw, pitch: 0)
        sim.sound = audio
        weapons.onStatus = { [weak self] s in self?.flashStatus(s) }
        applySceneTuning()
        respawnPlayer()
    }

    func attach(renderer: Renderer) {
        self.renderer = renderer
        sim.fx = renderer
        renderer.dustScale = dustScale
        updateCamera(dt: 1)
        pushFrame(renderer)
    }

    func flashStatus(_ s: String, _ seconds: Float = 2) {
        statusMessage = s
        statusTimer = seconds
    }

    private func applySceneTuning() {
        weapons.tuning = isDemo ? .demolition : .city
        audio.referenceDistance = isDemo ? 6 : 20
        sim.shake.scale = shakeScale
        sim.dustScale = dustScale
        sim.debrisCap = debrisCap
        sim.collapseDelay = collapseDelay
        sim.disasters.quakeMagnitude = quakeMagnitude
    }

    private func respawnPlayer() {
        foot = OnFootState(position: sim.spawnPoint, yaw: sim.spawnYaw, pitch: 0)
        foot.grounded = true
        mode = .onFoot
        tank = nil
        jet = nil
        camInitialised = false
        freeCam = false
        placement = nil
    }

    // MARK: - Scene / level switching (8F tower, L1-L3, 1 m city)

    func load(scene: SceneKind, content: DemoContent) {
        if case .level(let i) = content, !LevelProgress.isUnlocked(level: i) {
            flashStatus("LEVEL \(i + 1) LOCKED — clear level \(i) first", 2.5)
            return
        }
        sim.stopReplay()
        audio.stopAll()
        sim.load(scene: scene, content: content)
        weapons.reset()
        summonCooldown.removeAll()
        timeScale = 1
        applySceneTuning()
        respawnPlayer()
        if let r = renderer {
            r.setWorld(sim.world)
            r.clearEffects()
            r.timeScale = 1
        }
        audio.timeScale = 1
        if let lv = sim.level, !lv.allowedWeapons.contains(weapon), let first = WeaponKind.allCases.first(where: { lv.allowedWeapons.contains($0) }) {
            input.weaponIndex = first.rawValue
        }
        lastResetMs = sim.lastResetMs
        flashStatus("\(scene == .city ? "1 m METROPOLIS" : content.title) — loaded in \(Int(sim.lastResetMs)) ms", 2.5)
        onSceneChanged?()
    }

    /// Instant reset (< 100 ms target): restores the voxel snapshot and every system.
    func instantReset() {
        sim.stopReplay()
        sim.reset()
        weapons.reset()
        audio.stopAll()
        renderer?.clearEffects()
        summonCooldown.removeAll()
        respawnPlayer()
        lastResetMs = sim.lastResetMs
        flashStatus(String(format: "RESET — %.0f ms", sim.lastResetMs), 1.5)
    }

    // MARK: - Toolbar

    func cycleSlowMo() {
        timeScale = timeScale >= 1 ? 0.5 : (timeScale >= 0.5 ? 0.25 : 1)
        renderer?.timeScale = timeScale
        audio.timeScale = timeScale
        if sim.replay.playing { sim.replay.speed = timeScale * 0.5 }
        flashStatus(timeScale >= 1 ? "SPEED 1x" : String(format: "SLOW-MO %.2gx", timeScale), 1)
    }

    func toggleFreeCam() {
        if sim.replay.playing { return }
        freeCam.toggle()
        placement = nil
        if freeCam {
            freePos = camPos
            freeYaw = atan2(camFwd.x, camFwd.z)
            freePitch = asin(max(-1, min(1, camFwd.y)))
            flashStatus("FREE CAM — sticks fly, UP / DOWN", 1.5)
        }
    }

    func startReplay() {
        guard !sim.replay.playing else { return }
        placement = nil
        freeCam = false
        if sim.startReplay(seconds: 10) {
            sim.replay.speed = timeScale * 0.5
            replayAngle = atan2(camFwd.x, camFwd.z) + .pi
            flashStatus("COLLAPSE REPLAY", 1.2)
        } else {
            flashStatus("NOTHING TO REPLAY YET", 1.5)
        }
    }

    func stopReplay() { sim.stopReplay() }
    func cycleReplayCam() { replayCam = ReplayCam(rawValue: (replayCam.rawValue + 1) % ReplayCam.allCases.count) ?? .orbit }

    // MARK: - Vehicles & disasters (drawers)

    func vehicleUnlocked(_ m: PlayerMode) -> Bool {
        if freeMode { return true }
        switch m {
        case .onFoot: return true
        case .tank: return LevelProgress.stars(level: 0) > 0
        case .fighter: return LevelProgress.stars(level: 1) > 0
        }
    }

    func disasterUnlocked(_ k: DisasterSystem.Kind) -> Bool {
        if freeMode { return true }
        switch k {
        case .quake: return LevelProgress.stars(level: 1) > 0
        case .tornado, .meteor: return LevelProgress.stars(level: 2) > 0
        }
    }

    func cooldownLeft(_ m: PlayerMode) -> Float { summonCooldown[m, default: 0] }

    func beginPlacement(_ p: Placement) {
        guard !sim.replay.playing else { return }
        switch p {
        case .vehicle(let m):
            guard vehicleUnlocked(m) else { flashStatus("LOCKED — clear the level that rewards it"); return }
            if cooldownLeft(m) > 0 { flashStatus("COOLDOWN \(Int(cooldownLeft(m).rounded(.up))) s"); return }
            if m == .fighter {
                // jets arrive airborne: no ground placement needed
                summonFighter()
                return
            }
        case .tornado:
            guard disasterUnlocked(.tornado) else { flashStatus("TORNADO LOCKED"); return }
        case .meteor:
            guard disasterUnlocked(.meteor) else { flashStatus("METEOR SHOWER LOCKED"); return }
        }
        freeCam = false
        placement = p
        flashStatus("AIM AND CONFIRM", 1.5)
    }

    func cancelPlacement() { placement = nil }

    func confirmPlacement() {
        guard let p = placement else { return }
        guard placementValid else { flashStatus("NO CLEAR SPACE THERE"); audio.play(.beep, volume: 0.3); return }
        placement = nil
        switch p {
        case .vehicle(let m):
            if m == .tank { summonTank(at: placementPoint) }
        case .tornado:
            sim.disasters.startTornado(core: sim, focus: placementPoint)
            flashStatus("TORNADO", 1.5)
        case .meteor:
            sim.disasters.startMeteors(core: sim, focus: placementPoint)
            flashStatus("METEOR SHOWER — impact markers", 2)
        }
    }

    func startQuake(magnitude m: Float) {
        guard disasterUnlocked(.quake) else { flashStatus("EARTHQUAKE LOCKED"); return }
        quakeMagnitude = m
        sim.disasters.startQuake(magnitude: m)
        flashStatus(String(format: "EARTHQUAKE M%.1f", m), 2)
    }

    func stopDisasters() {
        sim.disasters.reset()
        renderer?.setVortex(base: .zero, strength: 0, coreRadius: 1, peak: 0, updraft: 0, height: 1)
        audio.setRumble(0)
        flashStatus("DISASTERS STOPPED", 1)
    }

    private func tankFootprintClear(_ p: SIMD3<Float>) -> Bool {
        world.boxOverlapsSolid(min: SIMD3(p.x - 2.2, p.y + 0.4, p.z - 3.9), max: SIMD3(p.x + 2.2, p.y + 3.0, p.z + 3.9)) == false
    }

    /// Finds the ground spot for a tank near the aim point (or ahead of the player).
    private func tankSpot(near q: SIMD3<Float>) -> SIMD3<Float>? {
        let base = playerPosition()
        let fwd = MathUtil.forward(yaw: playerYaw())
        var cands: [SIMD3<Float>] = [q]
        for d in [Float(6), 9, 12] {
            for a in stride(from: Float(0), to: 2 * .pi, by: .pi / 4) {
                let dir = MathUtil.forward(yaw: playerYaw() + a)
                cands.append(base + dir * d)
            }
        }
        cands.append(base + fwd * 15)
        let sz = world.spec.sizeM
        for c0 in cands {
            var c = c0
            if isDemo { c.x = MathUtil.clamp(c.x, 4, sz.x - 4); c.z = MathUtil.clamp(c.z, 4, sz.z - 4) }
            let g = world.groundHeight(x: c.x, z: c.z, fromY: c.y + 4)
            let p = SIMD3<Float>(c.x, g, c.z)
            if world.isWaterAt(p + SIMD3(0, 0.2, 0)) { continue }
            if simd_distance(SIMD2(p.x, p.z), SIMD2(base.x, base.z)) < 4.5 && mode == .onFoot { continue }
            if tankFootprintClear(p) { return p }
        }
        return nil
    }

    private func summonTank(at p: SIMD3<Float>) {
        let yaw = playerYaw()
        tank = TankState(position: p, yaw: yaw, turretYaw: yaw)
        summonCooldown[.tank] = freeMode ? 3 : 45
        audio.playAt(.rumble, position: p, volume: 0.8)
        renderer?.emitDust(at: p, size: 2)
        // board it (switch from the jet if needed)
        mode = .tank
        camInitialised = false
        flashStatus("TANK — FIRE cannon · hold MG · ENTER exits", 2)
    }

    private func summonFighter() {
        let yaw = playerYaw()
        let base = playerPosition()
        let fwd = MathUtil.forward(yaw: yaw)
        var p = base - fwd * 40
        p.y = isDemo ? max(base.y + 30, 40) : max(base.y + 40, 70)
        var j = FighterState(position: p, yaw: yaw)
        j.airborne = true
        j.speed = 80
        j.throttle = 0.55
        jet = j
        summonCooldown[.fighter] = freeMode ? 3 : 90
        mode = .fighter
        camInitialised = false
        audio.play(.jet, volume: 1)
        flashStatus("FIGHTER — cannon · ALT missile · BOMB · ENTER ejects", 2.5)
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
        if input.qualityToggle { r.setQuality(r.quality == .high ? .medium : .high) }
        if isPaused {
            // keep the HUD alive, never advance the world, ALWAYS clear one-shot input (P0 pause deadlock)
            input.endFrame()
            return
        }
        if input.slowMoPressed { cycleSlowMo() }
        if input.freeCamPressed { toggleFreeCam() }
        if input.replayPressed { sim.replay.playing ? stopReplay() : startReplay() }
        if input.resetPressed { instantReset() }

        let dt = min(rawDt, 1.0 / 20.0)
        let simDt = dt * timeScale
        time += dt
        if statusTimer > 0 { statusTimer -= dt; if statusTimer <= 0 { statusMessage = nil } }
        for k in summonCooldown.keys { summonCooldown[k] = max(0, summonCooldown[k, default: 0] - dt) }

        if sim.replay.playing {
            sim.updateReplay(dt: dt)
            if !sim.replay.playing { flashStatus("REPLAY END", 1) }
            updateCamera(dt: dt)
            pushFrame(r)
            input.endFrame()
            return
        }

        if freeCam {
            updateFreeCam(dt)
        } else {
            updateContext()
            if input.enterExitPressed {
                if placement != nil { cancelPlacement() } else { toggleVehicle() }
            }
            switch mode {
            case .onFoot: updateFoot(dt)
            case .tank: updateTank(dt)
            case .fighter: updateJet(dt)
            }
            if mode != .tank { settleParkedTank(dt) }
        }

        // keep the player and vehicles out of baked rubble
        var keep: [(SIMD3<Float>, SIMD3<Float>)] = []
        if mode == .onFoot { keep.append((foot.position - SIMD3(0.5, 0, 0.5), foot.position + SIMD3(0.5, 2, 0.5))) }
        if let t = tank { keep.append((t.position - SIMD3(2.2, 0, 3.9), t.position + SIMD3(2.2, 3, 3.9))) }
        world.keepClear = keep

        sim.update(dt: simDt)
        weapons.update(dt: simDt, sim: sim)
        viewmodel.c4Placed = weapons.c4Count
        viewmodel.rpgReload = weapons.rpgReload
        viewmodel.laserCharge = weapons.laserCharge
        viewmodel.laserFiring = weapons.laserBeam != nil
        viewmodel.laserOverheat = weapons.laserOverheated ? weapons.laserLock / weapons.laserOverheatCooldown : 0
        viewmodel.heArming = weapons.heCount > 0 ? 1 : 0
        viewmodel.select(weapon)
        viewmodel.visible = mode == .onFoot && !freeCam
        viewmodel.update(dt: dt, moveSpeed: simd_length(SIMD2(foot.velocity.x, foot.velocity.z)), grounded: foot.grounded)
        audio.setRumble(min(1, sim.disasters.currentPGA * 1.5 + sim.shake.trauma * 0.4))

        updateCamera(dt: dt)
        updatePlacement()
        pushFrame(r)
        audio.setListener(position: camPos, right: camRight)
        audio.update(dt: dt)
        if let lv = sim.level {
            switch lv.outcome {
            case .success(let st): if statusMessage == nil { flashStatus("LEVEL CLEAR — \(st) ★", 4) }
            case .failed(let why): if statusMessage == nil { flashStatus("FAILED — \(why)", 4) }
            default: break
            }
        }
        input.endFrame()
    }

    // MARK: - Enter / exit / switch

    private func updateContext() {
        contextAction = nil
        if placement != nil { contextAction = "CANCEL"; return }
        switch mode {
        case .onFoot:
            if let t = tank, simd_distance(foot.position, t.position) <= 6 { contextAction = "ENTER TANK" }
            else if let j = jet, !j.airborne, simd_distance(foot.position, j.position) <= 9 { contextAction = "ENTER JET" }
        case .tank:
            contextAction = "EXIT"
        case .fighter:
            contextAction = (jet?.airborne ?? false) ? "EJECT" : "EXIT"
        }
    }

    private func toggleVehicle() {
        guard let action = contextAction else { return }
        switch action {
        case "ENTER TANK":
            mode = .tank
            if var t = tank { t.turretYaw = t.yaw; tank = t }
            camInitialised = false
            audio.play(.switchMode)
        case "ENTER JET":
            mode = .fighter
            camInitialised = false
            audio.play(.switchMode)
        case "EXIT", "EJECT":
            let fromTank = mode == .tank
            if !fromTank, let j = jet, j.airborne {
                // eject: back to the spawn point, jet removed
                jet = nil
                foot.position = sim.spawnPoint
                foot.velocity = .zero
                foot.yaw = j.yaw
                mode = .onFoot
                camInitialised = false
                flashStatus("EJECTED", 1.5)
                audio.play(.switchMode)
                return
            }
            let base = fromTank ? (tank?.position ?? foot.position) : (jet?.position ?? foot.position)
            let yaw = fromTank ? (tank?.yaw ?? 0) : (jet?.yaw ?? 0)
            let left = -MathUtil.right(yaw: yaw)
            var spot = base + left * (fromTank ? 3.2 : 6.5)
            var y = world.groundHeight(x: spot.x, z: spot.z, fromY: base.y + 3)
            if world.boxOverlapsSolid(min: SIMD3(spot.x - 0.3, y, spot.z - 0.3), max: SIMD3(spot.x + 0.3, y + 1.8, spot.z + 0.3)) {
                spot = base - MathUtil.forward(yaw: yaw) * (fromTank ? 5 : 10)
                y = world.groundHeight(x: spot.x, z: spot.z, fromY: base.y + 3)
            }
            foot.position = SIMD3(spot.x, y, spot.z)
            clampFoot(&foot)
            foot.velocity = .zero
            foot.yaw = yaw
            foot.pitch = 0
            mode = .onFoot
            camInitialised = false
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

    private func clampFoot(_ f: inout OnFootState) {
        if isDemo {
            let sz = world.spec.sizeM
            f.position.x = MathUtil.clamp(f.position.x, 0.4, sz.x - 0.4)
            f.position.z = MathUtil.clamp(f.position.z, 0.4, sz.z - 0.4)
            if f.position.y < world.groundTopM { f.position.y = world.groundTopM; f.velocity.y = max(0, f.velocity.y); f.grounded = true }
        } else {
            f.position.x = MathUtil.clamp(f.position.x, -60, 571)
            f.position.z = MathUtil.clamp(f.position.z, -60, 571)
        }
    }

    private func updateFoot(_ dt: Float) {
        var f = foot
        let s = world.s
        let look = input.lookDelta
        f.yaw = MathUtil.wrapAngle(f.yaw - look.x * 0.0055)                    // C1: drag right -> turn right
        f.pitch = MathUtil.clamp(f.pitch - look.y * 0.0045, -1.45, 1.45)     // drag up -> look up
        let fwd = MathUtil.forward(yaw: f.yaw)
        let right = MathUtil.right(yaw: f.yaw)
        let wish = fwd * input.move.y + right * input.move.x                 // C2: stick right -> strafe right
        let inWater = world.spec.hasWater && world.isWaterAt(f.position) && f.position.y < world.waterY + 0.2
        f.swimming = inWater
        let speed: Float = inWater ? 3.2 : (input.sprintHeld ? (isDemo ? 6.5 : 9.5) : (isDemo ? 4.0 : 5.5))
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
            if input.jumpPressed && f.grounded { f.velocity.y = isDemo ? 5.2 : 7.5; f.grounded = false }
        }
        // quake: the ground shoves the player a little
        if sim.disasters.currentPGA > 0.05 && f.grounded {
            f.velocity.x += sim.disasters.groundOffset.x * 6 * dt
            f.velocity.z += sim.disasters.groundOffset.z * 6 * dt
        }
        let stepUp: Float = isDemo ? 0.45 : 1.05
        let maxStep: Float = inWater ? 3.5 : stepUp
        // axis-separated AABB moves with step-up (P0-G2), step increments = 1 voxel
        for axis in [0, 2] {
            let d = f.velocity[axis] * dt
            if abs(d) < 1e-6 { continue }
            var p = f.position
            p[axis] += d
            if !overlaps(p, f) { f.position = p; continue }
            var stepped = false
            if f.grounded || inWater {
                var h = (floor(f.position.y / s + 1e-3) + 1) * s - f.position.y
                while h <= maxStep + 1e-3 {
                    var q = p
                    q.y += h
                    if !overlaps(q, f) && !overlaps(f.position + SIMD3(0, h, 0), f) {
                        f.position = q
                        stepped = true
                        break
                    }
                    h += s
                }
            }
            if !stepped { f.velocity[axis] = 0 }
        }
        var p = f.position
        p.y += f.velocity.y * dt
        if overlaps(p, f) {
            if f.velocity.y < 0 {
                p.y = (floor(p.y / s) + 1) * s
                if overlaps(p, f) { p.y = f.position.y }
                f.grounded = true
            } else {
                p.y = f.position.y
            }
            f.velocity.y = 0
        } else {
            f.grounded = overlaps(p - SIMD3(0, 0.05, 0), f) || (isDemo && p.y <= world.groundTopM + 0.01)
        }
        f.position = p
        clampFoot(&f)
        if !isDemo {
            if f.position.y < world.waterY - 1.3 && !world.isWaterAt(f.position) { f.position.y = max(f.position.y, 2) }
            if f.position.y < 0 { f.position.y = world.groundHeight(x: f.position.x, z: f.position.z, fromY: 120) }
        }
        foot = f

        // weapons: aim = shaken eye ray (computed by the previous camera update)
        if placement != nil {
            if input.firePressed { confirmPlacement() }
            return
        }
        let eye = foot.eye
        let (cf, cu, cr) = shakenBasis(yaw: foot.yaw, pitch: foot.pitch)
        let hit = world.raycast(origin: eye, direction: cf, maxDist: isDemo ? 120 : 600)
        aimHit = hit.hit
        aimPoint = hit.hit ? hit.position : eye + cf * (isDemo ? 120 : 600)
        if input.detonatePressed || (weapon == .c4 && input.altPressed) {
            if weapons.detonateC4() { viewmodel.triggerDetonate(); audio.play(.beep) }
        }
        let aim = WeaponSystem.AimInfo(eye: eye, dir: cf, right: cr, up: cu, hit: hit, aimPoint: aimPoint)
        weapons.fireFoot(kind: weapon, aim: aim, held: input.fireHeld, pressed: input.firePressed, dt: dt * timeScale, sim: sim,
                         vm: viewmodel, level: sim.level, freeMode: freeMode)
    }

    /// Camera basis for a yaw / pitch with the rotation-only shake applied (GL-4).
    private func shakenBasis(yaw: Float, pitch: Float) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        let o = sim.shake.offset
        let y = yaw + o.x
        let p = MathUtil.clamp(pitch + o.y, -1.5, 1.5)
        let f = MathUtil.forward(yaw: y, pitch: p)
        var r = MathUtil.right(yaw: y)
        var u = simd_normalize(simd_cross(r, f))
        let c = cos(o.z), sn = sin(o.z)
        let u2 = u * c + r * sn
        r = r * c - u * sn
        u = u2
        return (f, u, r)
    }

    // MARK: - Free cam

    private func updateFreeCam(_ dt: Float) {
        let look = input.lookDelta
        freeYaw = MathUtil.wrapAngle(freeYaw - look.x * 0.005)
        freePitch = MathUtil.clamp(freePitch - look.y * 0.004, -1.5, 1.5)
        let f = MathUtil.forward(yaw: freeYaw, pitch: freePitch)
        let r = MathUtil.right(yaw: freeYaw)
        let speed: Float = (isDemo ? 6 : 30) * (input.sprintHeld ? 3 : 1)
        var v = f * input.move.y + r * input.move.x
        if input.ascendHeld { v.y += 1 }
        if input.descendHeld { v.y -= 1 }
        freePos += v * speed * dt
        let sz = world.spec.sizeM
        let pad: Float = isDemo ? 30 : 200
        freePos.x = MathUtil.clamp(freePos.x, -pad, sz.x + pad)
        freePos.z = MathUtil.clamp(freePos.z, -pad, sz.z + pad)
        freePos.y = MathUtil.clamp(freePos.y, world.groundTopM + 0.2, isDemo ? 120 : 400)
    }

    // MARK: - Tank

    private func tankHeights(_ pos: SIMD3<Float>, yaw: Float) -> (front: Float, back: Float, left: Float, right: Float) {
        let fwd = MathUtil.forward(yaw: yaw)
        let left = -MathUtil.right(yaw: yaw)
        let from = pos.y + 2.6
        func h(_ o: SIMD3<Float>) -> Float {
            let q = pos + o
            return world.groundHeight(x: q.x, z: q.z, fromY: from)
        }
        let fl = h(fwd * 3.2 + left * 1.5), fr = h(fwd * 3.2 - left * 1.5)
        let bl = h(-fwd * 3.2 + left * 1.5), br = h(-fwd * 3.2 - left * 1.5)
        return ((fl + fr) * 0.5, (bl + br) * 0.5, (fl + bl) * 0.5, (fr + br) * 0.5)
    }

    private func updateTank(_ dt: Float) {
        guard var t = tank else { mode = .onFoot; return }
        let look = input.lookDelta
        t.turretYaw = MathUtil.wrapAngle(t.turretYaw - look.x * 0.004)          // C4
        t.turretPitch = MathUtil.clamp(t.turretPitch - look.y * 0.003, -0.15, 0.6)
        t.yaw = MathUtil.wrapAngle(t.yaw - input.move.x * dt * 1.4)              // C3
        if input.move.x != 0 { t.turretYaw = MathUtil.wrapAngle(t.turretYaw - input.move.x * dt * 1.4) }
        let maxSpeed: Float = isDemo ? (input.sprintHeld ? 9 : 6) : (input.sprintHeld ? 19 : 13)
        let targetSpeed = input.move.y * maxSpeed * (input.move.y < 0 ? 0.5 : 1)
        let accel: Float = abs(targetSpeed) > abs(t.speed) ? 7 : 12
        t.speed = MathUtil.approach(t.speed, targetSpeed, accel * dt)
        t.cannonCooldown = max(0, t.cannonCooldown - dt * timeScale)
        t.mgCooldown = max(0, t.mgCooldown - dt * timeScale)

        let fwd = MathUtil.forward(yaw: t.yaw)
        var candidate = t.position + fwd * (t.speed * dt)
        let sz = world.spec.sizeM
        if isDemo {
            candidate.x = MathUtil.clamp(candidate.x, 3.5, sz.x - 3.5)
            candidate.z = MathUtil.clamp(candidate.z, 3.5, sz.z - 3.5)
        } else {
            candidate.x = MathUtil.clamp(candidate.x, 2, 509)
            candidate.z = MathUtil.clamp(candidate.z, 2, 509)
        }
        let dir: Float = t.speed >= 0 ? 1 : -1
        let side = -MathUtil.right(yaw: t.yaw)
        var blocked = false
        var crushed = false
        if abs(t.speed) > 0.01 {
            for o in [Float(0), 1.4, -1.4] {
                let probe = candidate + fwd * (3.6 * dir) + side * o
                let probeH = world.groundHeight(x: probe.x, z: probe.z, fromY: t.position.y + 3.0)
                if world.spec.hasWater && world.isWaterAt(SIMD3(probe.x, t.position.y, probe.z)) && probeH <= world.waterY + 0.5 {
                    blocked = true
                    continue
                }
                if probeH - t.position.y <= (isDemo ? 0.8 : 1.6) { continue }   // curb / rubble / ramp: climb it
                let c = world.cell(at: SIMD3(probe.x, t.position.y + 1.2, probe.z))
                let c2 = world.cell(at: SIMD3(probe.x, probeH - world.s * 0.5, probe.z))
                let m = world.get(c.x, c.y, c.z)
                let m2 = world.get(c2.x, c2.y, c2.z)
                let mat = m != 0 ? m : m2
                if mat != 0 && art.hardness(for: mat) < 160 && abs(t.speed) > 2 {
                    if !crushed {
                        world.digSphere(center: SIMD3(probe.x, t.position.y + 1.6, probe.z), radius: isDemo ? 1.1 : 2.2, damage: 260, scorch: false)
                        renderer?.emitDust(at: SIMD3(probe.x, t.position.y + 1, probe.z), size: 1)
                        audio.playAt(.debris, position: probe, volume: 0.5)
                        crushed = true
                    }
                } else {
                    blocked = true
                }
            }
        }
        if crushed { t.speed *= 0.9 }
        if blocked {
            if abs(t.speed) > 4 { sim.shake.add(0.2); audio.play(.impact, volume: 0.6) }
            t.speed = 0
        } else {
            t.position.x = candidate.x
            t.position.z = candidate.z
        }
        let hs = tankHeights(t.position, yaw: t.yaw)
        let groundY = (hs.front + hs.back) * 0.5
        if groundY < t.position.y - 0.05 {
            t.position.y = max(groundY, t.position.y - 12 * dt)
        } else {
            t.position.y = MathUtil.mix(t.position.y, groundY, min(1, 10 * dt))
        }
        t.pitch = MathUtil.mix(t.pitch, MathUtil.clamp(atan2(hs.front - hs.back, 6.4), -0.6, 0.6), min(1, 6 * dt))
        t.roll = MathUtil.mix(t.roll, MathUtil.clamp(atan2(hs.left - hs.right, 3.0), -0.5, 0.5), min(1, 6 * dt))
        t.trackPhase += t.speed * dt
        tank = t

        // GL-3: aim point from the (shaken) camera centre ray; the gun points at it
        let hit = world.raycast(origin: camPos, direction: camFwd, maxDist: isDemo ? 200 : 600)
        aimHit = hit.hit
        aimPoint = hit.hit ? hit.position : camPos + camFwd * (isDemo ? 200 : 600)
        if placement != nil {
            if input.firePressed { confirmPlacement() }
            return
        }
        let eyeLike = t.position + SIMD3(0, 2.6, 0)
        if (input.firePressed || input.fireHeld) && t.cannonCooldown <= 0 {
            tank?.cannonCooldown = 2.5
            weapons.fireTankCannon(muzzle: t.muzzle, eye: eyeLike, aimPoint: aimPoint, fallback: MathUtil.forward(yaw: t.turretYaw, pitch: t.turretPitch), sim: sim)
            tank?.speed -= 1.5
        }
        if input.altHeld && t.mgCooldown <= 0 {
            tank?.mgCooldown = 1.0 / 12.0
            mgShots += 1
            weapons.fireTankMG(origin: t.position + SIMD3(0, 3.3, 0) + MathUtil.forward(yaw: t.turretYaw) * 0.8,
                               aimPoint: aimPoint, fallback: MathUtil.forward(yaw: t.turretYaw), shot: mgShots, sim: sim)
        }
    }

    private func settleParkedTank(_ dt: Float) {
        guard var t = tank else { return }
        let hs = tankHeights(t.position, yaw: t.yaw)
        let g = (hs.front + hs.back) * 0.5
        if g < t.position.y - 0.05 { t.position.y = max(g, t.position.y - 12 * dt) }
        t.speed = 0
        tank = t
    }

    // MARK: - Jet

    private var airCentre: SIMD2<Float> {
        let sz = world.spec.sizeM
        return SIMD2(sz.x * 0.5, sz.z * 0.5)
    }
    private var airWallHalf: Float { isDemo ? 110 : art.airWallHalf }

    private func updateJet(_ dt: Float) {
        guard var j = jet else { mode = .onFoot; return }
        let st = dt * timeScale
        j.cannonCooldown = max(0, j.cannonCooldown - st)
        j.missileCooldown = max(0, j.missileCooldown - st)
        j.bombCooldown = max(0, j.bombCooldown - st)
        let look = input.lookDelta
        let boost = input.sprintHeld
        if !j.airborne {
            j.throttle = boost ? 1 : (input.move.y > 0.2 ? 0.7 : 0)
            let accel: Float = j.throttle > 0 ? 26 * j.throttle : -18
            j.speed = max(0, j.speed + accel * dt)
            j.yaw = MathUtil.wrapAngle(j.yaw - input.move.x * dt * 0.7 - look.x * 0.002)
            j.pitch = MathUtil.mix(j.pitch, 0, min(1, 5 * dt))
            j.roll = MathUtil.mix(j.roll, 0, min(1, 5 * dt))
            if j.speed >= 62 { j.pitch = 0.18; j.airborne = true; audio.play(.jet); flashStatus("AIRBORNE") }
        } else {
            let target: Float = boost ? 1.0 : (input.move.y < -0.6 ? 0.25 : 0.55)
            j.throttle = MathUtil.approach(j.throttle, target, dt * 0.8)
            j.yaw = MathUtil.wrapAngle(j.yaw - input.move.x * dt * 1.6 - look.x * 0.0025)   // C6
            j.roll = MathUtil.mix(j.roll, input.move.x * 0.6, min(1, 4 * dt))
            j.pitch = MathUtil.clamp(j.pitch - look.y * 0.003 + input.move.y * dt * 0.9 * (input.move.y > 0 ? 1 : 0.6), -1.2, 1.2)
            let cruise: Float = isDemo ? 55 : 80, maxS: Float = isDemo ? 95 : 140, minS: Float = isDemo ? 35 : 45
            let throttleSpeed = j.throttle <= 0.55 ? MathUtil.mix(minS, cruise, j.throttle / 0.55)
                                                   : MathUtil.mix(cruise, maxS, (j.throttle - 0.55) / 0.45)
            let gravityAlong = -sin(j.pitch) * 9.8
            j.speed = MathUtil.clamp(j.speed + ((throttleSpeed - j.speed) * 0.6 + gravityAlong) * dt, 0, 160)
            if j.speed < 30 {
                j.pitch = max(-1.0, j.pitch - dt * 0.6)
                if Int(time * 2) % 2 == 0 { flashStatus("STALL", 0.6) }
            }
            let ceiling: Float = isDemo ? 120 : 240
            if j.position.y > ceiling { j.pitch = min(j.pitch, MathUtil.mix(j.pitch, -0.2, min(1, (j.position.y - ceiling) / 40 * dt * 4))) }
            // soft air wall: steer back toward the scene centre
            let c = airCentre
            let d = max(abs(j.position.x - c.x), abs(j.position.z - c.y))
            if d > airWallHalf {
                let want = atan2(c.x - j.position.x, c.y - j.position.z)
                let diff = MathUtil.wrapAngle(want - j.yaw)
                j.yaw = MathUtil.wrapAngle(j.yaw + MathUtil.clamp(diff, -1, 1) * dt * 1.2)
            }
        }
        let prev = j.position
        var move = j.forward * j.speed * dt
        if j.airborne && j.speed < 35 { move.y -= (35 - j.speed) * 0.25 * dt }
        let next = prev + move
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
                let belowGround = isDemo && next.y < world.groundTopM + 1.0 && j.airborne
                if (hit.hit && (j.airborne || !hit.water) && !( !j.airborne && hit.normal.y > 0.5)) || belowGround {
                    crashed = true
                    let p = hit.hit ? hit.position : SIMD3(next.x, world.groundTopM, next.z)
                    if hit.water { renderer?.emitSplash(at: p, size: 4); audio.playAt(.splash, position: p, volume: 1) }
                    sim.explode(at: p, radius: isDemo ? 2.5 : 7, damage: 1600, source: .jet)
                    jet = nil
                    foot.position = sim.spawnPoint
                    foot.velocity = .zero
                    mode = .onFoot
                    camInitialised = false
                    flashStatus("JET DESTROYED", 2.5)
                    return
                }
            }
            if !crashed {
                j.position = next
                if !j.airborne {
                    let g = world.groundHeight(x: j.position.x, z: j.position.z, fromY: j.position.y + 1)
                    if g < j.position.y - 1.9 - 1.0 { j.airborne = true } else { j.position.y = g + 1.9 }
                }
                let hard = airWallHalf + 40
                let c = airCentre
                j.position.x = MathUtil.clamp(j.position.x, c.x - hard, c.x + hard)
                j.position.z = MathUtil.clamp(j.position.z, c.y - hard, c.y + hard)
                j.position.y = min(j.position.y, isDemo ? 160 : 300)
            }
        }
        jet = j
        aimPoint = j.position + j.forward * 300
        aimHit = false
        if input.fireHeld && j.cannonCooldown <= 0 {
            jet?.cannonCooldown = 1.0 / 20.0
            jetShots += 1
            weapons.fireJetCannon(jet: j, shot: jetShots, sim: sim)
        }
        if input.altPressed && j.missileCooldown <= 0 {
            jet?.missileCooldown = 1.0
            missileSide = -missileSide
            weapons.fireJetMissile(jet: j, side: missileSide, sim: sim)
        }
        if input.bombPressed && j.bombCooldown <= 0 && j.airborne {
            jet?.bombCooldown = 3.0
            weapons.dropBomb(jet: j, sim: sim)
        }
    }

    // MARK: - Camera

    /// GL-6: third-person camera never sits inside / behind a wall: ray from the pivot plus a 4-way
    /// probe ring, pulled in by a margin; the near plane is 0.05 m in the demo field.
    private func clipCamera(pivot: SIMD3<Float>, desired: SIMD3<Float>) -> SIMD3<Float> {
        let d = desired - pivot
        let len = simd_length(d)
        guard len > 0.01 else { return desired }
        let dir = d / len
        let margin: Float = max(0.35, world.s * 3)
        var best = len
        let side = simd_normalize(simd_cross(dir, SIMD3(0, 1, 0)) + SIMD3(1e-4, 0, 0))
        let up = simd_cross(side, dir)
        for o in [SIMD3<Float>(0, 0, 0), side * 0.3, -side * 0.3, up * 0.3, -up * 0.3] {
            let hit = world.raycast(origin: pivot + o, direction: dir, maxDist: len, hitWater: false)
            if hit.hit { best = min(best, hit.t - margin) }
        }
        var p = pivot + dir * max(0.3, best)
        if isDemo { p.y = max(p.y, world.groundTopM + 0.3) }
        return p
    }

    private func towerFocus() -> SIMD3<Float> {
        if let t = sim.tower {
            let c = (SIMD3<Float>(Float(t.originCell.x), Float(t.originCell.y), Float(t.originCell.z))
                     + SIMD3<Float>(Float(t.sizeCells.x), Float(t.sizeCells.y) * 0.4, Float(t.sizeCells.z)) * 0.5) * world.s
            return c
        }
        return weapons.lastExplosion ?? playerPosition()
    }

    private func updateCamera(dt: Float) {
        var pos: SIMD3<Float>
        var fwd: SIMD3<Float>
        var up = SIMD3<Float>(0, 1, 0)
        var right: SIMD3<Float>
        var fov: Float = 70
        var smooth: Float = 1
        if sim.replay.playing {
            let focus = towerFocus()
            replayAngle += dt * 0.25
            switch replayCam {
            case .orbit:
                let r: Float = isDemo ? 28 : 120
                pos = focus + SIMD3(sin(replayAngle) * r, r * 0.45, cos(replayAngle) * r)
            case .top:
                pos = focus + SIMD3(0.01, isDemo ? 45 : 180, 0)
            case .player:
                pos = camPos
            }
            fwd = replayCam == .player ? camFwd : simd_normalize(focus - pos)
            right = simd_normalize(simd_cross(fwd, SIMD3(0, 1, 0)) + SIMD3(1e-5, 0, 0))
            up = simd_cross(right, fwd)
            setCamera(pos: pos, fwd: fwd, up: up, right: right, fov: 60, smooth: 1)
            return
        }
        if freeCam {
            let (f, u, r) = (MathUtil.forward(yaw: freeYaw, pitch: freePitch), SIMD3<Float>(0, 1, 0), MathUtil.right(yaw: freeYaw))
            let uu = simd_normalize(simd_cross(r, f))
            _ = u
            setCamera(pos: freePos, fwd: f, up: uu, right: r, fov: 70, smooth: 1)
            return
        }
        switch mode {
        case .onFoot:
            pos = foot.eye + sim.disasters.groundOffset
            (fwd, up, right) = shakenBasis(yaw: foot.yaw, pitch: foot.pitch)
            fov = 70
        case .tank:
            guard let t = tank else { return }
            let pivot = t.position + SIMD3(0, 3.2, 0)
            let (f, u, r) = shakenBasis(yaw: t.turretYaw, pitch: t.turretPitch * 0.7 - 0.1)
            let dist: Float = 14
            pos = clipCamera(pivot: pivot, desired: pivot - f * dist + SIMD3(0, 2.6, 0)) + sim.disasters.groundOffset
            fwd = f; up = u; right = r
            fov = 65
            smooth = 1 - exp(-14 * dt)
        case .fighter:
            guard let j = jet else { return }
            let f = j.forward
            let flat = simd_normalize(SIMD3(f.x, 0, f.z) + SIMD3(0, 1e-4, 0))
            let pivot = j.position
            pos = clipCamera(pivot: pivot, desired: pivot - simd_normalize(f * 0.7 + flat * 0.3) * 24 + SIMD3(0, 7, 0))
            let target = j.position + f * 600
            let (sf, su, sr) = shakenBasis(yaw: atan2(target.x - pos.x, target.z - pos.z),
                                           pitch: atan2(target.y - pos.y, simd_length(SIMD2(target.x - pos.x, target.z - pos.z))))
            fwd = sf; up = su; right = sr
            fov = 70 + min(10, max(0, j.speed - 80) * 0.15)
            smooth = 1 - exp(-10 * dt)
        }
        setCamera(pos: pos, fwd: fwd, up: up, right: right, fov: fov, smooth: smooth)
    }

    private func setCamera(pos: SIMD3<Float>, fwd: SIMD3<Float>, up: SIMD3<Float>, right: SIMD3<Float>, fov: Float, smooth: Float) {
        if !camInitialised || smooth >= 1 {
            camSmoothPos = pos
            camInitialised = true
        } else {
            camSmoothPos += (pos - camSmoothPos) * smooth
        }
        camPos = camSmoothPos
        camFwd = fwd
        camUp = up
        camRight = right
        camFov = fov
    }

    private func updatePlacement() {
        guard let p = placement else { return }
        let hit = world.raycast(origin: camPos, direction: camFwd, maxDist: isDemo ? 60 : 300, hitWater: false)
        var q = hit.hit ? hit.position : camPos + camFwd * (isDemo ? 12 : 40)
        switch p {
        case .vehicle:
            if let s = tankSpot(near: q) { placementPoint = s; placementValid = true } else { placementPoint = q; placementValid = false }
        case .tornado, .meteor:
            q.y = world.groundHeight(x: q.x, z: q.z, fromY: q.y + 1)
            placementPoint = q
            placementValid = hit.hit || q.y >= world.groundTopM - 0.5
        }
    }

    // MARK: - Entities / renderer feed

    static func instance(_ e: SimEntity) -> EntityInstanceGPU {
        let q = e.rot
        let rot = simd_float4x4(columns: (SIMD4(q.axisX, 0), SIMD4(q.axisY, 0), SIMD4(q.axisZ, 0), SIMD4(0, 0, 0, 1)))
        let m = MathUtil.translation(e.center) * rot * MathUtil.scale(e.half * 2)
        let glowing = e.pattern == MR_PAT_RING || e.pattern == MR_PAT_METEOR
        let em = glowing ? e.color * e.emissive : SIMD3<Float>(0, 0, 0)
        let reflect: Float = e.pattern == MR_PAT_GLASSY ? 0.8 : 0.1
        return EntityInstanceGPU(model: m, color: SIMD4(e.color.x, e.color.y, e.color.z, e.alpha),
                                 material: SIMD4(e.metal, e.rough, reflect, Float(e.pattern)),
                                 emissive: SIMD4(em.x, em.y, em.z, glowing ? 0 : e.emissive))
    }

    private func pushFrame(_ r: Renderer) {
        if r.world !== sim.world { r.setWorld(sim.world) }
        r.cameraPos = camPos
        r.cameraForward = camFwd
        r.cameraUp = camUp
        r.cameraFov = camFov
        let limit = Int(MR_MAX_ENTITIES)
        var ents: [EntityInstanceGPU] = []
        ents.reserveCapacity(limit)
        if let t = tank { VehicleModels.tank(t, time: time, into: &ents) }
        if let j = jet { VehicleModels.jet(j, time: time, into: &ents) }
        weapons.appendEntities(into: &ents, limit: limit)
        if placement != nil {
            let rr: Float = {
                switch placement {
                case .vehicle?: return 3.8
                case .tornado?: return isDemo ? 3 : 12
                default: return isDemo ? 2 : 8
                }
            }()
            let col: SIMD3<Float> = placementValid ? SIMD3(0.2, 1.0, 0.45) : SIMD3(1.0, 0.25, 0.1)
            ents.append(GameSession.instance(SimEntity(center: placementPoint + SIMD3(0, 0.06, 0), half: SIMD3(rr, 0.02, rr),
                                                       color: col, emissive: 3, pattern: Int32(MR_PAT_RING))))
        }
        let room = max(0, limit - ents.count)
        for e in sim.entities(budget: room) { ents.append(GameSession.instance(e)) }
        if ents.count > limit { ents.removeLast(ents.count - limit) }
        r.entities = ents
        r.viewmodel = viewmodel.visible ? viewmodel.instances() : []
    }

    // MARK: - HUD accessors

    func playerPosition() -> SIMD3<Float> {
        switch mode {
        case .onFoot: return foot.position
        case .tank: return tank?.position ?? foot.position
        case .fighter: return jet?.position ?? foot.position
        }
    }

    func playerYaw() -> Float {
        switch mode {
        case .onFoot: return foot.yaw
        case .tank: return tank?.turretYaw ?? foot.yaw
        case .fighter: return jet?.yaw ?? foot.yaw
        }
    }

    var qualityLabel: String { renderer?.quality.title ?? "HIGH" }
    var reflectionLabel: String { renderer?.reflectionLabel ?? "DDA REFL" }
    var fps: Int { Int((renderer?.fps ?? 0).rounded()) }
    var metalFXEnabled: Bool { renderer?.capabilities.usingMetalFX ?? false }
    var destructionRatio: Float { world.destructionRatio }
    var laserHeat: Float { weapons.laserHeat }
    var laserOverheated: Bool { weapons.laserOverheated }
    var c4Count: Int { weapons.c4Count }
    var replayPlaying: Bool { sim.replay.playing }
    var replayProgress: Float { sim.replay.progress }
    var disasterActive: Bool { sim.disasters.active }
    var speedKmh: Int {
        switch mode {
        case .onFoot: return Int(simd_length(SIMD2(foot.velocity.x, foot.velocity.z)) * 3.6)
        case .tank: return Int(abs(tank?.speed ?? 0) * 3.6)
        case .fighter: return Int((jet?.speed ?? 0) * 3.6)
        }
    }
    var altitude: Int { Int(max(0, playerPosition().y - world.groundTopM)) }
    var throttle: Float { jet?.throttle ?? 0 }
    var reloadFraction: Float {
        switch mode {
        case .tank: return 1 - (tank?.cannonCooldown ?? 0) / 2.5
        case .fighter: return 1 - min(1, jet?.missileCooldown ?? 0)
        case .onFoot: return 1 - min(1, weapons.cooldowns[weapon, default: 0] / max(viewmodel.cooldown(for: weapon), 0.1))
        }
    }
    var tankPosition: SIMD3<Float>? { tank?.position }
    var jetPosition: SIMD3<Float>? { jet?.position }
    var debrisCount: Int { sim.bodies.activeCount }
    var sceneTitle: String { sim.scene == .city ? "1 m METROPOLIS" : sim.content.title }
    var ammoText: String {
        if let lv = sim.level { return lv.ammoText(weapon) }
        return "∞"
    }

    /// Level objective line + star overlay data.
    struct LevelHUD {
        var title: String
        var objective: String
        var timeLeft: Float
        var demolitionPct: Float
        var collateralPct: Float
        var units: String
        var stars: Int
        var outcome: LevelSession.Outcome
    }
    var levelHUD: LevelHUD? {
        guard let lv = sim.level else { return nil }
        let minPct = lv.def.starThresholds["1"]?.minDemolitionPct ?? 70
        return LevelHUD(title: "L\(lv.index + 1) \(lv.def.name)",
                        objective: "DEMOLISH ≥\(Int(minPct))% · SECTOR \(Int(lv.def.safeCollapseSector.azimuthDeg))°±\(Int(lv.def.safeCollapseSector.halfAngleDeg))°",
                        timeLeft: lv.timeLeft, demolitionPct: lv.demolitionPct, collateralPct: lv.worstCollateral,
                        units: "\(lv.remainingUnits)/\(lv.budgetUnits) U", stars: lv.stars(), outcome: lv.outcome)
    }

    func requestPauseToggle() { input.pauseToggle = true }
}
