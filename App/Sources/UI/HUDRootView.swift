import UIKit
import simd

/// Landscape industrial-military HUD overlay (Art/hud-spec.md, v2 touch layout).
/// Layout rules: every control lives inside the safe area, controls never overlap and keep >= 12 pt gaps.
///  top-left  : status chips (fps/quality/reflection/upscaler, mode+weapon+damage+air wall, telemetry)
///  top-right : radar, quality, pause
///  left      : JUMP + ENTER/EXIT above the move stick
///  right     : FIRE (drag = aim), ALT, SPRINT/BOOST, DETONATE/BOMB
///  bottom    : weapon bar (on foot) between stick and right cluster
final class HUDRootView: UIView {
    let fpsLabel = HUDChipLabel()
    let statusLabel = HUDChipLabel()
    let telemetryLabel = HUDChipLabel()
    let messageLabel = HUDChipLabel()
    let qualityButton = HUDBigButton(title: "HIGH", systemImage: "dial.high")
    let pauseButton = HUDBigButton(title: "PAUSE", systemImage: "pause.fill")
    let fireButton = HUDFireButton(title: "FIRE", systemImage: "flame.fill", accent: .fire)
    let altButton = HUDHoldButton(title: "ALT", systemImage: "bolt.fill", accent: .amber)
    let sprintButton = HUDHoldButton(title: "SPRINT", systemImage: "hare.fill", accent: .teal)
    let actionButton = HUDBigButton(title: "DETONATE", systemImage: "burst.fill", accent: .fire)
    let jumpButton = HUDBigButton(title: "JUMP", systemImage: "arrow.up", accent: .teal)
    let enterButton = HUDBigButton(title: "ENTER", systemImage: "car.fill", accent: .amber)
    let radarView = RadarView()
    let crosshair = CrosshairView()
    let weaponBar = WeaponBarView()
    let stickView = VirtualStickView()
    let pauseOverlay = PauseOverlayView()

    var onFireChanged: ((Bool) -> Void)?
    var onAltChanged: ((Bool) -> Void)?
    var onSprintChanged: ((Bool) -> Void)?
    var onAction: (() -> Void)?
    var onJump: (() -> Void)?
    var onEnterExit: (() -> Void)?
    var onQuality: (() -> Void)?
    var onPause: (() -> Void)?
    var onWeapon: ((Int) -> Void)?
    var onMove: ((SIMD2<Float>) -> Void)?
    var onLook: ((SIMD2<Float>) -> Void)?

    private var lookTouch: UITouch?
    private var lastLook: CGPoint = .zero

    private var controls: [UIView] {
        [qualityButton, pauseButton, fireButton, altButton, sprintButton, actionButton, jumpButton, enterButton,
         weaponBar, stickView, radarView]
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        [radarView, crosshair, fpsLabel, statusLabel, telemetryLabel, messageLabel, stickView, weaponBar,
         qualityButton, pauseButton, fireButton, altButton, sprintButton, actionButton, jumpButton, enterButton,
         pauseOverlay].forEach { addSubview($0) }
        messageLabel.isHidden = true
        pauseOverlay.isHidden = true
        crosshair.isUserInteractionEnabled = false
        [fpsLabel, statusLabel, telemetryLabel, messageLabel].forEach { $0.isUserInteractionEnabled = false }
        stickView.onMove = { [weak self] v in self?.onMove?(v) }
        fireButton.onHold = { [weak self] h in self?.onFireChanged?(h) }
        fireButton.onDrag = { [weak self] d in self?.onLook?(d) }
        altButton.onHold = { [weak self] h in self?.onAltChanged?(h) }
        sprintButton.onHold = { [weak self] h in self?.onSprintChanged?(h) }
        qualityButton.addTarget(self, action: #selector(tapQuality), for: .touchUpInside)
        pauseButton.addTarget(self, action: #selector(tapPause), for: .touchUpInside)
        pauseOverlay.resumeButton.addTarget(self, action: #selector(tapPause), for: .touchUpInside)
        actionButton.addTarget(self, action: #selector(tapAction), for: .touchDown)
        jumpButton.addTarget(self, action: #selector(tapJump), for: .touchDown)
        enterButton.addTarget(self, action: #selector(tapEnter), for: .touchUpInside)
        weaponBar.onSelect = { [weak self] i in self?.onWeapon?(i) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = safeAreaLayoutGuide.layoutFrame
        let regular = traitCollection.horizontalSizeClass == .regular
        let m: CGFloat = regular ? 24 : 16
        let gap: CGFloat = 12
        let small: CGFloat = regular ? 64 : 56
        let fireSize: CGFloat = regular ? 96 : 84
        let stickSize: CGFloat = regular ? 170 : 140

        // top-left chips
        let chipW: CGFloat = regular ? 300 : 236
        fpsLabel.frame = CGRect(x: safe.minX + m, y: safe.minY + m, width: chipW, height: 26)
        statusLabel.frame = CGRect(x: safe.minX + m, y: fpsLabel.frame.maxY + 6, width: chipW, height: 26)
        telemetryLabel.frame = CGRect(x: safe.minX + m, y: statusLabel.frame.maxY + 6, width: chipW, height: 26)

        // top-right: radar, quality, pause
        let radarSize: CGFloat = regular ? 150 : 112
        radarView.frame = CGRect(x: safe.maxX - m - radarSize, y: safe.minY + m, width: radarSize, height: radarSize)
        qualityButton.frame = CGRect(x: radarView.frame.minX - gap - small, y: safe.minY + m, width: small, height: small)
        pauseButton.frame = CGRect(x: qualityButton.frame.minX - gap - small, y: safe.minY + m, width: small, height: small)

        // left: stick + JUMP / ENTER above it
        stickView.frame = CGRect(x: safe.minX + m, y: safe.maxY - m - stickSize, width: stickSize, height: stickSize)
        jumpButton.frame = CGRect(x: safe.minX + m, y: stickView.frame.minY - gap - small, width: small, height: small)
        enterButton.frame = CGRect(x: jumpButton.frame.maxX + gap, y: jumpButton.frame.minY, width: small + 16, height: small)

        // right cluster
        fireButton.frame = CGRect(x: safe.maxX - m - fireSize, y: safe.maxY - m - fireSize, width: fireSize, height: fireSize)
        altButton.frame = CGRect(x: fireButton.frame.minX - gap - small, y: fireButton.frame.maxY - small, width: small, height: small)
        sprintButton.frame = CGRect(x: altButton.frame.minX, y: altButton.frame.minY - gap - small, width: small, height: small)
        actionButton.frame = CGRect(x: fireButton.frame.midX - small / 2, y: fireButton.frame.minY - gap - small, width: small, height: small)

        // bottom: weapon bar in the gap between stick and the right cluster
        let barLeft = stickView.frame.maxX + gap
        let barRight = altButton.frame.minX - gap
        let barW = max(0, min(340, barRight - barLeft))
        weaponBar.frame = CGRect(x: barLeft + (barRight - barLeft - barW) / 2, y: safe.maxY - m - 40, width: barW, height: 40)

        crosshair.frame = CGRect(x: bounds.midX - 24, y: bounds.midY - 24, width: 48, height: 48)
        let msgW = min(420, safe.width - 2 * m)
        messageLabel.frame = CGRect(x: bounds.midX - msgW / 2, y: crosshair.frame.minY - 44, width: msgW, height: 28)
        pauseOverlay.frame = bounds
        // keep the pause button usable above the overlay
        bringSubviewToFront(pauseButton)
    }

    @objc private func tapQuality() { onQuality?() }
    @objc private func tapPause() { onPause?() }
    @objc private func tapAction() { onAction?() }
    @objc private func tapJump() { onJump?() }
    @objc private func tapEnter() { onEnterExit?() }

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
        controls.contains { !$0.isHidden && $0.frame.insetBy(dx: -6, dy: -6).contains(p) }
    }

    /// Debug/verification helper: true when any two visible controls overlap or sit closer than `minGap`.
    func layoutViolations(minGap: CGFloat = 12) -> [String] {
        let vis = controls.filter { !$0.isHidden }
        var out: [String] = []
        for i in 0..<vis.count {
            for j in (i + 1)..<vis.count where vis[i].frame.insetBy(dx: -minGap / 2 + 0.01, dy: -minGap / 2 + 0.01)
                .intersects(vis[j].frame.insetBy(dx: -minGap / 2 + 0.01, dy: -minGap / 2 + 0.01)) {
                out.append("\(type(of: vis[i])) <-> \(type(of: vis[j]))")
            }
        }
        return out
    }
}

final class HUDController {
    private let view: HUDRootView
    private let session: GameSession
    private var radarTimer: CFTimeInterval = 0
    private var lastWeapon = -1

    init(view: HUDRootView, session: GameSession) {
        self.view = view
        self.session = session
        view.radarView.setFootprints(session.world.footprints)
        view.onMove = { [weak session] v in session?.input.setTouchMove(v) }
        view.onLook = { [weak session] d in session?.input.lookDelta += d }
        view.onFireChanged = { [weak session] held in session?.input.setTouchFire(held) }
        view.onAltChanged = { [weak session] held in session?.input.setTouchAlt(held) }
        view.onSprintChanged = { [weak session] held in session?.input.setTouchSprint(held) }
        view.onAction = { [weak session] in
            guard let s = session else { return }
            if s.mode == .fighter { s.input.bombPressed = true } else { s.input.detonatePressed = true }
        }
        view.onJump = { [weak session] in session?.input.jumpPressed = true }
        view.onEnterExit = { [weak session] in session?.input.enterExitPressed = true }
        view.onQuality = { [weak session] in session?.input.qualityToggle = true }
        view.onPause = { [weak self] in
            self?.session.input.pauseToggle = true
            self?.view.cancelLook()
        }
        view.onWeapon = { [weak session] i in session?.input.weaponIndex = i }
    }

    func sync() {
        let s = session
        let fx = s.metalFXEnabled ? "FX" : "BL"
        view.fpsLabel.text = String(format: "%3d FPS · %@ · %@ · %@", s.fps, s.qualityLabel, s.reflectionLabel, fx)
        view.qualityButton.setTitle(s.qualityLabel)
        let weaponPart = s.mode == .onFoot ? s.weapon.title : (s.mode == .tank ? "CANNON" : "GUN")
        view.statusLabel.text = String(format: "%@ · %@ · DMG %.1f%% · WALL %.0fm",
                                       s.mode.title, weaponPart, s.destructionRatio * 100, max(0, s.airWallDistance))
        switch s.mode {
        case .onFoot:
            var t = String(format: "SPD %d km/h", s.speedKmh)
            if s.weapon == .laser { t += String(format: " · HEAT %d%%%@", Int(s.laserHeat * 100), s.laserOverheated ? " LOCK" : "") }
            if s.c4Count > 0 { t += " · C4 ×\(s.c4Count)" }
            view.telemetryLabel.text = t
        case .tank:
            view.telemetryLabel.text = String(format: "SPD %d km/h · RELOAD %d%%", s.speedKmh, Int(max(0, min(1, s.reloadFraction)) * 100))
        case .fighter:
            view.telemetryLabel.text = String(format: "SPD %d · ALT %d m · THR %d%%%@", s.speedKmh, s.altitude, Int(s.throttle * 100),
                                              s.jetAirborne ? "" : " · GROUND")
        }

        // messages: status flash > air wall warning > context hint
        var msg: String? = s.statusMessage
        var color = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
        if msg == nil, s.airWallDistance < 60 {
            msg = s.airWallDistance < 0 ? "AIR WALL — TURN BACK" : String(format: "APPROACHING AIR WALL %.0fm", s.airWallDistance)
            color = UIColor(red: 1, green: 0.48, blue: 0.42, alpha: 1)
        }
        view.messageLabel.isHidden = msg == nil
        view.messageLabel.text = msg
        view.messageLabel.textColor = color

        // per-mode controls
        view.jumpButton.isHidden = s.mode != .onFoot
        view.weaponBar.isHidden = s.mode != .onFoot
        view.sprintButton.setTitle(s.mode == .onFoot ? "SPRINT" : "BOOST")
        switch s.mode {
        case .onFoot:
            view.altButton.isHidden = true
            view.actionButton.isHidden = s.c4Count == 0 && s.weapon != .c4
            view.actionButton.setTitle("DETONATE")
            view.fireButton.setTitle("FIRE")
        case .tank:
            view.altButton.isHidden = false
            view.altButton.setTitle("MG")
            view.actionButton.isHidden = true
            view.fireButton.setTitle("CANNON")
        case .fighter:
            view.altButton.isHidden = false
            view.altButton.setTitle("MISSILE")
            view.actionButton.isHidden = false
            view.actionButton.setTitle("BOMB")
            view.fireButton.setTitle("GUN")
        }
        if let ctx = s.contextAction {
            view.enterButton.isHidden = false
            view.enterButton.setTitle(ctx)
        } else {
            view.enterButton.isHidden = true
        }
        if lastWeapon != s.weapon.rawValue {
            lastWeapon = s.weapon.rawValue
            view.weaponBar.select(lastWeapon)
        }

        // radar at 10 Hz
        let now = CACurrentMediaTime()
        if now - radarTimer >= 0.1 {
            radarTimer = now
            view.radarView.snapshot = RadarView.Snapshot(player: s.playerPosition(), yaw: s.playerYaw(),
                                                         tank: s.tankPosition, jet: s.jetPosition, mode: s.mode,
                                                         airWallHalf: s.art.airWallHalf)
        }

        // pause: overlay shown, HUD stays interactive (pause/quality/resume)
        view.pauseOverlay.isHidden = !s.isPaused
        view.pauseButton.setTitle(s.isPaused ? "RESUME" : "PAUSE")
        if s.isPaused { view.bringSubviewToFront(view.pauseButton); view.bringSubviewToFront(view.qualityButton) }
    }
}
