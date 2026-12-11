import UIKit
import simd

/// v3.0 landscape HUD (art v3-vfx-hud.md §3). Frames come from HUDLayout (reference 852 x 393 table,
/// left / right / centre anchoring, SE scaling, iPad margins). Every HUD state shows a fixed set of
/// controls with zero overlap and >= 12 pt gaps (HUDLayout.selfCheck, scripts/verify_project.py).
/// Slots are reused by mode: FIRE slot = FIRE / MAIN GUN / GUN / CONFIRM / EXIT REPLAY / EXIT CAM,
/// ENTER slot = ENTER / EXIT / CANCEL / CAM, JUMP slot = JUMP / BOMB / UP, weapon bar = replay scrubber.
final class HUDRootView: UIView {
    // left column
    let fpsLabel = HUDChipLabel()
    let qualityButton = HUDBigButton(title: "HIGH", systemImage: "dial.high")
    let pauseButton = HUDBigButton(title: "PAUSE", systemImage: "pause.fill")
    let scenesButton = HUDBigButton(title: "SCENES", systemImage: "building.2.fill", accent: .amber)
    let hullIndicator = HullIndicatorView()
    // drawers entries
    let vehicleEntry = HUDBigButton(title: "VEH", systemImage: "car.fill", accent: .teal)
    let disasterEntry = HUDBigButton(title: "DIS", systemImage: "tornado", accent: .fire)
    // top centre / right
    let banner = HUDChipLabel()
    let radarView = RadarView()
    let objectiveLabel = HUDChipLabel()
    let slowMoButton = HUDBigButton(title: "1x", systemImage: "tortoise.fill")
    let freeCamButton = HUDBigButton(title: "CAM", systemImage: "video.fill")
    let replayButton = HUDBigButton(title: "REPLAY", systemImage: "gobackward")
    let resetButton = HUDBigButton(title: "RESET", systemImage: "arrow.counterclockwise", accent: .fire)
    let debugButton = HUDBigButton(title: "DEBUG", systemImage: "slider.horizontal.3")
    let stopButton = HUDBigButton(title: "STOP", systemImage: "stop.fill", accent: .fire)
    // play controls
    let stickView = VirtualStickView()
    let sprintButton = HUDHoldButton(title: "SPRINT", systemImage: "hare.fill", accent: .teal)
    let weaponBar = WeaponBarView()
    let scrubber = ReplayScrubberView()
    let fireButton = HUDFireButton(title: "FIRE", systemImage: "flame.fill", accent: .fire)
    let mainGunButton = HUDFireButton(title: "MAIN GUN", systemImage: "scope", accent: .fire)
    let detonateButton = HUDBigButton(title: "DETONATE", systemImage: "burst.fill", accent: .fire)
    let missileButton = HUDHoldButton(title: "MISSILE", systemImage: "paperplane.fill", accent: .amber)
    let jumpButton = HUDHoldButton(title: "JUMP", systemImage: "arrow.up", accent: .teal)
    let enterButton = HUDHoldButton(title: "ENTER", systemImage: "car.fill", accent: .amber)
    let mgButton = HUDHoldButton(title: "MG", systemImage: "bolt.fill", accent: .amber)
    let ammoToggle = HUDBigButton(title: "AP", systemImage: "circle.grid.cross.fill", accent: .amber)
    let crosshair = CrosshairView()
    let pauseOverlay = PauseOverlayView()
    let resultView = LevelResultView()

    // drawers (max one open)
    let drawers: [HUDDrawerView] = HUDDrawerView.Kind.allCases.map { HUDDrawerView(kind: $0) }
    private(set) var openDrawer: HUDDrawerView.Kind?

    /// Current HUD state key (HUDLayout.states) — decides which controls are visible.
    private(set) var stateKey = "foot"

    var onLook: ((SIMD2<Float>) -> Void)?
    private var lookTouch: UITouch?
    private var lastLook: CGPoint = .zero

    private var keyed: [(String, UIView)] {
        [("fps_chip", fpsLabel), ("quality_switch", qualityButton), ("pause_btn", pauseButton), ("scenes_btn", scenesButton),
         ("hull_indicator", hullIndicator), ("entry_veh", vehicleEntry), ("entry_dis", disasterEntry), ("tc_banner", banner),
         ("radar", radarView), ("objective_line", objectiveLabel), ("tb_slowmo", slowMoButton), ("tb_freecam", freeCamButton),
         ("tb_replay", replayButton), ("tb_reset", resetButton), ("tb_debug", debugButton), ("tb_stop", stopButton),
         ("stick", stickView), ("sprint_btn", sprintButton), ("weapon_bar", weaponBar), ("weapon_bar", scrubber),
         ("fire_btn", fireButton), ("detonate_btn", detonateButton), ("detonate_btn", missileButton), ("jump_btn", jumpButton),
         ("enter_btn", enterButton), ("main_gun", mainGunButton), ("mg_btn", mgButton), ("ammo_toggle", ammoToggle)]
            + drawers.map { ("drawer", $0 as UIView) }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        addSubview(crosshair)
        for (_, v) in keyed { addSubview(v) }
        addSubview(resultView)
        addSubview(pauseOverlay)
        pauseOverlay.isHidden = true
        resultView.isHidden = true
        drawers.forEach { $0.isHidden = true }
        scrubber.isHidden = true
        crosshair.isUserInteractionEnabled = false
        [fpsLabel, banner, objectiveLabel].forEach { $0.isUserInteractionEnabled = false }
        banner.numberOfLines = 1
        objectiveLabel.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var isPad: Bool { traitCollection.userInterfaceIdiom == .pad }

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = safeAreaLayoutGuide.layoutFrame
        let (content, scale) = HUDLayout.content(bounds: bounds, safe: safe, pad: isPad)
        for (key, v) in keyed { v.frame = HUDLayout.frame(key, content: content, scale: scale) }
        crosshair.frame = CGRect(x: bounds.midX - 24, y: bounds.midY - 24, width: 48, height: 48)
        let rw = min(320, safe.width * 0.5), rh: CGFloat = 170
        resultView.frame = CGRect(x: bounds.midX - rw / 2, y: bounds.midY - rh / 2, width: rw, height: rh)
        pauseOverlay.frame = bounds
        bringSubviewToFront(pauseButton)
    }

    /// Applies a HUD state: shows exactly the controls listed for it (others hidden).
    func apply(state: String, visibleInSlot: Set<ObjectIdentifier>) {
        stateKey = state
        let keys = Set(HUDLayout.states.first(where: { $0.0 == state })?.1 ?? [])
        for (key, v) in keyed {
            if key == "drawer" { continue }
            v.isHidden = !(keys.contains(key) && visibleInSlot.contains(ObjectIdentifier(v)))
        }
        for d in drawers { d.isHidden = !(keys.contains("drawer") && openDrawer == d.kind) }
    }

    func toggleDrawer(_ k: HUDDrawerView.Kind) {
        openDrawer = openDrawer == k ? nil : k
        if let k = openDrawer { drawers[k.rawValue].lastInteraction = CACurrentMediaTime() }
    }

    func closeDrawers() { openDrawer = nil }

    // free-area look: any touch on the right 60 % of the screen not on a control
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard pauseOverlay.isHidden else { return }
        for t in touches {
            let p = t.location(in: self)
            if p.x > bounds.width * 0.4 && lookTouch == nil && !hitControl(at: p) {
                lookTouch = t
                lastLook = p
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) {
            let p = lookTouch.location(in: self)
            onLook?(SIMD2(Float(p.x - lastLook.x), Float(p.y - lastLook.y)))
            lastLook = p
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) { self.lookTouch = nil }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) { self.lookTouch = nil }
    }

    func cancelLook() { lookTouch = nil }

    private func hitControl(at p: CGPoint) -> Bool {
        keyed.contains { !$0.1.isHidden && $0.1.isUserInteractionEnabled && $0.1.frame.insetBy(dx: -6, dy: -6).contains(p) }
    }

    /// Verification helper: visible controls that overlap or sit closer than `minGap`.
    func layoutViolations(minGap: CGFloat = 12) -> [String] {
        let vis = keyed.filter { !$0.1.isHidden }
        var frames: [String: CGRect] = [:]
        var keys: [String] = []
        for (k, v) in vis { frames[k] = v.frame; keys.append(k) }
        return HUDLayout.violations(frames: frames, keys: keys, minGap: minGap)
    }
}

/// Binds the HUD to the GameSession (input forwarding + per-frame sync).
final class HUDController {
    private let view: HUDRootView
    private let session: GameSession
    private var radarTimer: CFTimeInterval = 0
    private var lastWeapon = -1
    private var resetDown: CFTimeInterval?
    private var resetFired = false
    private var drawerRows: [String: HUDPanelButton] = [:]
    private var sliders: [String: HUDSliderRow] = [:]
    private var dismissedResult = false

    init(view: HUDRootView, session: GameSession) {
        self.view = view
        self.session = session
        configureRadar()
        session.onSceneChanged = { [weak self] in
            self?.configureRadar()
            self?.dismissedResult = false
            self?.view.closeDrawers()
        }
        view.onLook = { [weak session] d in session?.input.lookDelta += d }
        view.stickView.onMove = { [weak session] v in session?.input.setTouchMove(v) }
        view.fireButton.onHold = { [weak self] held in self?.firePressed(held) }
        view.fireButton.onDrag = { [weak session] d in session?.input.lookDelta += d }
        view.mainGunButton.onHold = { [weak session] held in session?.input.setTouchFire(held) }
        view.mainGunButton.onDrag = { [weak session] d in session?.input.lookDelta += d }
        view.mgButton.onHold = { [weak session] held in session?.input.setTouchAlt(held) }
        view.missileButton.onHold = { [weak session] held in session?.input.setTouchAlt(held) }
        view.sprintButton.onHold = { [weak session] held in session?.input.setTouchSprint(held) }
        view.jumpButton.onHold = { [weak self] held in self?.jumpSlot(held) }
        view.enterButton.onHold = { [weak self] held in self?.enterSlot(held) }
        view.detonateButton.addTarget(self, action: #selector(tapDetonate), for: .touchDown)
        view.qualityButton.addTarget(self, action: #selector(tapQuality), for: .touchUpInside)
        view.pauseButton.addTarget(self, action: #selector(tapPause), for: .touchUpInside)
        view.pauseOverlay.resumeButton.addTarget(self, action: #selector(tapPause), for: .touchUpInside)
        view.scenesButton.addTarget(self, action: #selector(tapScenes), for: .touchUpInside)
        view.vehicleEntry.addTarget(self, action: #selector(tapVehicles), for: .touchUpInside)
        view.disasterEntry.addTarget(self, action: #selector(tapDisasters), for: .touchUpInside)
        view.debugButton.addTarget(self, action: #selector(tapDebug), for: .touchUpInside)
        view.slowMoButton.addTarget(self, action: #selector(tapSlowMo), for: .touchUpInside)
        view.freeCamButton.addTarget(self, action: #selector(tapFreeCam), for: .touchUpInside)
        view.replayButton.addTarget(self, action: #selector(tapReplay), for: .touchUpInside)
        view.stopButton.addTarget(self, action: #selector(tapStop), for: .touchUpInside)
        view.ammoToggle.addTarget(self, action: #selector(tapAmmo), for: .touchUpInside)
        // RESET: long-press 0.8 s (spec) — tracked in sync()
        view.resetButton.addTarget(self, action: #selector(resetDownAction), for: .touchDown)
        view.resetButton.addTarget(self, action: #selector(resetUpAction), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        view.weaponBar.onSelect = { [weak session] i in session?.input.weaponIndex = i }
        view.resultView.retryButton.onTap = { [weak self] in self?.session.instantReset(); self?.dismissedResult = false }
        view.resultView.nextButton.onTap = { [weak self] in
            guard let s = self?.session, let lv = s.level else { return }
            s.load(scene: .demolition, content: lv.index < 2 ? .level(lv.index + 1) : .sandbox)
        }
        buildDrawers()
    }

    private func configureRadar() {
        let w = session.world
        view.radarView.configure(footprints: w.footprints, cellSize: w.s, extent: w.spec.sizeM.x, city: session.sim.scene == .city)
    }

    // MARK: drawers

    private func buildDrawers() {
        let s = session
        // vehicles
        let veh = view.drawers[HUDDrawerView.Kind.vehicles.rawValue]
        let tankB = HUDPanelButton("TANK"), jetB = HUDPanelButton("FIGHTER")
        tankB.onTap = { [weak self] in self?.session.beginPlacement(.vehicle(.tank)); self?.view.closeDrawers() }
        jetB.onTap = { [weak self] in self?.session.beginPlacement(.vehicle(.fighter)); self?.view.closeDrawers() }
        veh.addRow([tankB]); veh.addRow([jetB])
        drawerRows["tank"] = tankB; drawerRows["jet"] = jetB
        // disasters
        let dis = view.drawers[HUDDrawerView.Kind.disasters.rawValue]
        var quake: [HUDPanelButton] = []
        for m in [Float(5), 7, 9] {
            let b = HUDPanelButton("M\(Int(m))")
            b.onTap = { [weak self] in self?.session.startQuake(magnitude: m); self?.view.closeDrawers() }
            quake.append(b)
            drawerRows["quake\(Int(m))"] = b
        }
        dis.addRow(quake)
        let tor = HUDPanelButton("TORNADO"), met = HUDPanelButton("METEORS"), stop = HUDPanelButton("STOP ALL")
        tor.onTap = { [weak self] in self?.session.beginPlacement(.tornado); self?.view.closeDrawers() }
        met.onTap = { [weak self] in self?.session.beginPlacement(.meteor); self?.view.closeDrawers() }
        stop.onTap = { [weak self] in self?.session.stopDisasters() }
        dis.addRow([tor]); dis.addRow([met]); dis.addRow([stop])
        drawerRows["tornado"] = tor; drawerRows["meteor"] = met
        // scenes & levels
        let sc = view.drawers[HUDDrawerView.Kind.scenes.rawValue]
        let tower = HUDPanelButton("8F TOWER · 10 cm")
        tower.onTap = { [weak self] in self?.session.load(scene: .demolition, content: .sandbox); self?.view.closeDrawers() }
        sc.addRow([tower])
        var lv: [HUDPanelButton] = []
        for i in 0..<3 {
            let b = HUDPanelButton("L\(i + 1)")
            b.onTap = { [weak self] in self?.session.load(scene: .demolition, content: .level(i)); self?.view.closeDrawers() }
            lv.append(b)
            drawerRows["L\(i)"] = b
        }
        sc.addRow(lv)
        let city = HUDPanelButton("CITY SANDBOX · 1 m")
        city.onTap = { [weak self] in self?.session.load(scene: .city, content: .sandbox); self?.view.closeDrawers() }
        sc.addRow([city])
        let resetStars = HUDPanelButton("RESET STARS")
        resetStars.onTap = { LevelProgress.reset() }
        sc.addRow([resetStars])
        // debug
        let dbg = view.drawers[HUDDrawerView.Kind.debug.rawValue]
        let shake = HUDSliderRow(min: 0, max: 2, value: s.shakeScale, step: 0.05) { String(format: "SHAKE %d%%", Int(($0 * 100).rounded())) }
        shake.onChange = { [weak s] v in s?.shakeScale = v }
        let dust = HUDSliderRow(min: 0, max: 2, value: s.dustScale, step: 0.05) { String(format: "DUST %d%%", Int(($0 * 100).rounded())) }
        dust.onChange = { [weak s] v in s?.dustScale = v }
        let delay = HUDSliderRow(min: 0, max: 3, value: s.collapseDelay, step: 0.1) { String(format: "DELAY +%.1fs", $0) }
        delay.onChange = { [weak s] v in s?.collapseDelay = v }
        let cap = HUDSliderRow(min: 200, max: 3000, value: Float(s.debrisCap), step: 100) { "DEBRIS \(Int($0))" }
        cap.onChange = { [weak s] v in s?.debrisCap = Int(v) }
        let mag = HUDSliderRow(min: 4, max: 9.5, value: s.quakeMagnitude, step: 0.1) { String(format: "QUAKE M%.1f", $0) }
        mag.onChange = { [weak s] v in s?.quakeMagnitude = v }
        for r in [shake, dust, delay, cap, mag] { dbg.addRow([r]) }
        sliders = ["shake": shake, "dust": dust, "delay": delay, "cap": cap, "mag": mag]
    }

    // MARK: actions

    private func firePressed(_ held: Bool) {
        let s = session
        if s.replayPlaying { if held { s.stopReplay() }; return }
        if s.freeCam { if held { s.toggleFreeCam() }; return }
        if s.placement != nil { if held { s.confirmPlacement() }; return }
        s.input.setTouchFire(held)
    }

    private func jumpSlot(_ held: Bool) {
        let s = session
        if s.freeCam { s.input.setTouchAscend(held); return }
        if s.mode == .fighter { if held { s.input.bombPressed = true }; return }
        if held { s.input.jumpPressed = true }
    }

    private func enterSlot(_ held: Bool) {
        let s = session
        if s.freeCam { s.input.setTouchDescend(held); return }
        guard held else { return }
        if s.replayPlaying { s.cycleReplayCam(); return }
        if s.placement != nil { s.cancelPlacement(); return }
        s.input.enterExitPressed = true
    }

    @objc private func tapDetonate() {
        if session.mode == .fighter { session.input.bombPressed = true } else { session.input.detonatePressed = true }
    }
    @objc private func tapQuality() { session.input.qualityToggle = true }
    @objc private func tapPause() { session.input.pauseToggle = true; view.cancelLook() }
    @objc private func tapScenes() { view.toggleDrawer(.scenes) }
    @objc private func tapVehicles() { view.toggleDrawer(.vehicles) }
    @objc private func tapDisasters() { view.toggleDrawer(.disasters) }
    @objc private func tapDebug() { view.toggleDrawer(.debug) }
    @objc private func tapSlowMo() { session.cycleSlowMo() }
    @objc private func tapFreeCam() { view.closeDrawers(); session.toggleFreeCam() }
    @objc private func tapReplay() {
        view.closeDrawers()
        if session.replayPlaying { session.stopReplay() } else { session.startReplay() }
    }
    @objc private func tapStop() { session.stopDisasters() }
    @objc private func tapAmmo() { session.input.enterExitPressed = true }   // tank: EXIT lives in the ammo slot
    @objc private func resetDownAction() { resetDown = CACurrentMediaTime(); resetFired = false }
    @objc private func resetUpAction() {
        if !resetFired, resetDown != nil { session.flashStatus("HOLD RESET 0.8 s", 1) }
        resetDown = nil
    }

    // MARK: per-frame sync

    func sync() {
        let s = session
        let now = CACurrentMediaTime()
        if let d = resetDown, !resetFired, now - d >= 0.8 {
            resetFired = true
            s.instantReset()
            dismissedResult = false
        }
        // drawer auto-collapse after 5 s; placement / replay / free cam close all drawers
        if let k = view.openDrawer {
            if now - view.drawers[k.rawValue].lastInteraction > 5 || s.placement != nil || s.replayPlaying || s.freeCam {
                view.closeDrawers()
            }
        }

        let fx = s.metalFXEnabled ? "FX" : "BL"
        view.fpsLabel.text = String(format: "%3d FPS · %@ · %@", s.fps, s.qualityLabel, fx)
        view.qualityButton.setTitle(s.qualityLabel)
        view.slowMoButton.setTitle(s.timeScale >= 1 ? "1x" : String(format: "%.2gx", s.timeScale))
        view.slowMoButton.setAccent(s.timeScale < 1 ? .amber : .steel)
        view.freeCamButton.setAccent(s.freeCam ? .amber : .steel)
        view.replayButton.setAccent(s.replayPlaying ? .amber : .steel)

        // banner: status flash > scene / mode summary
        if let msg = s.statusMessage {
            view.banner.text = msg
            view.banner.textColor = UIColor(red: 1, green: 0.85, blue: 0.5, alpha: 1)
        } else {
            var t = "\(s.sceneTitle) · \(s.mode.title)"
            switch s.mode {
            case .onFoot:
                t += " · \(s.weapon.title) \(s.ammoText)"
                if s.weapon == .laser { t += String(format: " · HEAT %d%%%@", Int(s.laserHeat * 100), s.laserOverheated ? " LOCK" : "") }
                if s.c4Count > 0 { t += " · C4×\(s.c4Count)" }
            case .tank: t += String(format: " · %d km/h", s.speedKmh)
            case .fighter: t += String(format: " · %d km/h · ALT %d", s.speedKmh, s.altitude)
            }
            view.banner.text = t
            view.banner.textColor = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
        }

        // objective line (levels) / destruction meter (sandbox)
        if let lh = s.levelHUD {
            let stars = String(repeating: "★", count: lh.stars) + String(repeating: "☆", count: 3 - lh.stars)
            view.objectiveLabel.text = String(format: "%@ %d%% %d:%02d %@", stars, Int(lh.demolitionPct), Int(lh.timeLeft) / 60, Int(lh.timeLeft) % 60, lh.units)
        } else {
            view.objectiveLabel.text = String(format: "DMG %.1f%% · %d", s.destructionRatio * 100, s.debrisCount)
        }

        // state + per-slot visibility
        var state: String
        if s.replayPlaying { state = "replay" }
        else if s.freeCam { state = "freecam" }
        else if s.placement != nil { state = "placement" }
        else {
            switch s.mode {
            case .onFoot: state = "foot"
            case .tank: state = "tank"
            case .fighter: state = "fighter"
            }
            if view.openDrawer != nil && s.mode != .fighter { state += "+drawer" }
            if s.mode == .fighter && view.openDrawer != nil { view.closeDrawers() }
        }
        var slot = Set<ObjectIdentifier>()
        func on(_ v: UIView) { slot.insert(ObjectIdentifier(v)) }
        [view.fpsLabel, view.qualityButton, view.pauseButton, view.scenesButton, view.banner, view.radarView, view.objectiveLabel,
         view.slowMoButton, view.freeCamButton, view.replayButton, view.resetButton, view.debugButton, view.stickView].forEach(on)
        if s.disasterActive { on(view.stopButton) }
        switch state {
        case "replay":
            on(view.scrubber); on(view.fireButton); on(view.enterButton)
            view.fireButton.setTitle("EXIT"); view.enterButton.setTitle(s.replayCam.title)
            view.scrubber.set(progress: s.replayProgress, text: String(format: "REPLAY %.2gx · %@ CAM", s.timeScale * 0.5, s.replayCam.title))
        case "freecam":
            on(view.sprintButton); on(view.fireButton); on(view.jumpButton); on(view.enterButton)
            view.fireButton.setTitle("EXIT CAM"); view.jumpButton.setTitle("UP"); view.enterButton.setTitle("DOWN")
            view.sprintButton.setTitle("FAST")
        case "placement":
            on(view.fireButton); on(view.enterButton)
            view.fireButton.setTitle("CONFIRM"); view.enterButton.setTitle("CANCEL")
        default:
            if s.mode == .onFoot {
                on(view.vehicleEntry); on(view.disasterEntry); on(view.sprintButton); on(view.weaponBar); on(view.fireButton)
                on(view.jumpButton)
                if s.c4Count > 0 || s.weapon == .c4 { on(view.detonateButton) }
                if s.contextAction != nil { on(view.enterButton) }
                view.fireButton.setTitle(s.weapon == .hammer ? "SWING" : (s.weapon == .c4 || s.weapon == .nuke ? "PLACE" : "FIRE"))
                view.jumpButton.setTitle("JUMP")
                view.detonateButton.setTitle("DETONATE")
                view.sprintButton.setTitle("SPRINT")
            } else if s.mode == .tank {
                on(view.hullIndicator); on(view.vehicleEntry); on(view.disasterEntry); on(view.sprintButton)
                on(view.mainGunButton); on(view.mgButton); on(view.ammoToggle)
                view.sprintButton.setTitle("BOOST")
                view.hullIndicator.value = max(0, min(1, s.reloadFraction))
                view.ammoToggle.setTitle("EXIT")
            } else {
                on(view.vehicleEntry); on(view.sprintButton); on(view.fireButton); on(view.missileButton); on(view.jumpButton); on(view.enterButton)
                view.fireButton.setTitle("GUN"); view.jumpButton.setTitle("BOMB"); view.sprintButton.setTitle("BOOST")
            }
            if let ctx = s.contextAction { view.enterButton.setTitle(ctx) }
        }
        if state.hasPrefix("foot+") || state.hasPrefix("tank+") { slot.remove(ObjectIdentifier(view.stickView)); slot.remove(ObjectIdentifier(view.sprintButton)) }
        if state == "replay" { slot.remove(ObjectIdentifier(view.stickView)) }
        view.apply(state: state, visibleInSlot: slot)

        // weapon bar: loadout / ammo per level
        if s.mode == .onFoot {
            let lv = s.level
            let titles = WeaponKind.allCases.map { k -> String in
                guard let lv else { return k.title }
                return lv.allowedWeapons.contains(k) ? "\(k.title)\n\(lv.ammoText(k))" : k.title
            }
            let enabled = WeaponKind.allCases.map { lv?.allowedWeapons.contains($0) ?? true }
            view.weaponBar.configure(titles: titles, enabled: enabled)
            if lastWeapon != s.weapon.rawValue {
                lastWeapon = s.weapon.rawValue
                view.weaponBar.select(lastWeapon)
            }
        }

        // drawer captions (cooldowns / locks / stars)
        if view.openDrawer != nil {
            func vehCaption(_ m: PlayerMode, _ name: String) -> String {
                if !s.vehicleUnlocked(m) { return "\(name) 🔒" }
                let c = s.cooldownLeft(m)
                return c > 0 ? "\(name) \(Int(c.rounded(.up)))s" : "SUMMON \(name)"
            }
            drawerRows["tank"]?.setText(vehCaption(.tank, "TANK"))
            drawerRows["jet"]?.setText(vehCaption(.fighter, "FIGHTER"))
            for m in [5, 7, 9] { drawerRows["quake\(m)"]?.isEnabled = s.disasterUnlocked(.quake) }
            drawerRows["tornado"]?.isEnabled = s.disasterUnlocked(.tornado)
            drawerRows["meteor"]?.isEnabled = s.disasterUnlocked(.meteor)
            for i in 0..<3 {
                let st = LevelProgress.stars(level: i)
                let unlocked = LevelProgress.isUnlocked(level: i)
                drawerRows["L\(i)"]?.setText(unlocked ? "L\(i + 1)\n" + String(repeating: "★", count: st) + String(repeating: "☆", count: 3 - st) : "L\(i + 1) 🔒")
                drawerRows["L\(i)"]?.isEnabled = unlocked
            }
        }

        // level result card
        if let lh = s.levelHUD, !dismissedResult {
            switch lh.outcome {
            case .success(let st):
                view.resultView.isHidden = false
                view.resultView.set(title: String(repeating: "★", count: st) + String(repeating: "☆", count: 3 - st) + "  CLEAR",
                                    detail: String(format: "DEMOLITION %d%%\nCOLLATERAL %d%%\nEXPLOSIVES LEFT %@", Int(lh.demolitionPct), Int(lh.collateralPct), lh.units),
                                    canAdvance: true)
            case .failed(let why):
                view.resultView.isHidden = false
                view.resultView.set(title: "FAILED", detail: why.uppercased(), canAdvance: false)
            default:
                view.resultView.isHidden = true
            }
        } else {
            view.resultView.isHidden = true
        }

        // radar at 10 Hz
        if now - radarTimer >= 0.1 {
            radarTimer = now
            var markers: [SIMD3<Float>] = []
            if s.placement != nil { markers.append(s.placementPoint) }
            view.radarView.snapshot = RadarView.Snapshot(player: s.playerPosition(), yaw: s.playerYaw(), tank: s.tankPosition,
                                                         jet: s.jetPosition, mode: s.mode, markers: markers)
        }

        // pause: overlay shown, HUD stays interactive (pause/quality/resume)
        view.pauseOverlay.isHidden = !s.isPaused
        view.pauseButton.setTitle(s.isPaused ? "RESUME" : "PAUSE")
        if s.isPaused { view.bringSubviewToFront(view.pauseButton); view.bringSubviewToFront(view.qualityButton) }
    }
}
