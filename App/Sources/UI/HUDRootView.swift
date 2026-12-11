import UIKit
import simd

/// Landscape industrial-military HUD overlay (see Art/hud-spec.md).
final class HUDRootView: UIView {
    let fpsLabel = HUDChipLabel()
    let qualityButton = HUDBigButton(title: "HIGH", systemImage: "dial.high")
    let modeFoot = HUDBigButton(title: "FOOT", systemImage: "figure.walk")
    let modeTank = HUDBigButton(title: "TANK", systemImage: "shield.fill")
    let modeJet = HUDBigButton(title: "JET", systemImage: "airplane")
    let fireButton = HUDBigButton(title: "FIRE", systemImage: "flame.fill", accent: .fire)
    let altButton = HUDBigButton(title: "ALT", systemImage: "bolt.fill", accent: .amber)
    let jumpButton = HUDBigButton(title: "JUMP", systemImage: "arrow.up", accent: .teal)
    let detonateButton = HUDBigButton(title: "DETONATE", systemImage: "burst.fill", accent: .fire)
    let radarView = RadarView()
    let crosshair = CrosshairView()
    let statusBanner = HUDChipLabel()
    let weaponBar = WeaponBarView()
    let stickView = VirtualStickView()

    var onFireChanged: ((Bool) -> Void)?
    var onAlt: (() -> Void)?
    var onJump: (() -> Void)?
    var onDetonate: (() -> Void)?
    var onQuality: (() -> Void)?
    var onMode: ((PlayerMode) -> Void)?
    var onWeapon: ((Int) -> Void)?
    var onMove: ((SIMD2<Float>) -> Void)?
    var onLook: ((SIMD2<Float>) -> Void)?

    private var lookTouch: UITouch?
    private var lastLook: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        [fpsLabel, qualityButton, modeFoot, modeTank, modeJet, fireButton, altButton,
         jumpButton, detonateButton, radarView, crosshair, statusBanner, weaponBar, stickView].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        stickView.onMove = { [weak self] v in self?.onMove?(v) }
        qualityButton.addTarget(self, action: #selector(tapQuality), for: .touchUpInside)
        modeFoot.addTarget(self, action: #selector(tapFoot), for: .touchUpInside)
        modeTank.addTarget(self, action: #selector(tapTank), for: .touchUpInside)
        modeJet.addTarget(self, action: #selector(tapJet), for: .touchUpInside)
        fireButton.addTarget(self, action: #selector(fireDown), for: .touchDown)
        fireButton.addTarget(self, action: #selector(fireUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        altButton.addTarget(self, action: #selector(tapAlt), for: .touchUpInside)
        jumpButton.addTarget(self, action: #selector(tapJump), for: .touchUpInside)
        detonateButton.addTarget(self, action: #selector(tapDetonate), for: .touchUpInside)
        weaponBar.onSelect = { [weak self] i in self?.onWeapon?(i) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = safeAreaLayoutGuide.layoutFrame
        let m: CGFloat = traitCollection.horizontalSizeClass == .regular ? 24 : 16
        fpsLabel.frame = CGRect(x: safe.minX + m, y: safe.minY + m, width: 150, height: 28)
        qualityButton.frame = CGRect(x: fpsLabel.frame.maxX + 8, y: safe.minY + m, width: 72, height: 56)
        let modeY = safe.minY + m
        let modeX = safe.midX - 120
        modeFoot.frame = CGRect(x: modeX, y: modeY, width: 72, height: 56)
        modeTank.frame = CGRect(x: modeX + 84, y: modeY, width: 72, height: 56)
        modeJet.frame = CGRect(x: modeX + 168, y: modeY, width: 72, height: 56)
        statusBanner.frame = CGRect(x: safe.midX - 120, y: safe.minY + 68, width: 240, height: 24)
        radarView.frame = CGRect(x: safe.maxX - m - 112, y: safe.minY + m, width: 112, height: 112)
        crosshair.frame = CGRect(x: bounds.midX - 24, y: bounds.midY - 24, width: 48, height: 48)
        fireButton.frame = CGRect(x: safe.maxX - m - 72, y: safe.maxY - m - 160, width: 72, height: 72)
        altButton.frame = CGRect(x: fireButton.frame.minX - 84, y: fireButton.frame.minY + 8, width: 72, height: 72)
        detonateButton.frame = CGRect(x: fireButton.frame.minX, y: fireButton.frame.minY - 84, width: 72, height: 72)
        jumpButton.frame = CGRect(x: safe.minX + m + 130, y: safe.maxY - m - 72, width: 72, height: 72)
        stickView.frame = CGRect(x: safe.minX + m, y: safe.maxY - m - 140, width: 140, height: 140)
        weaponBar.frame = CGRect(x: safe.midX - 160, y: safe.maxY - m - 44, width: 320, height: 40)
    }

    @objc private func tapQuality() { onQuality?() }
    @objc private func tapFoot() { onMode?(.onFoot) }
    @objc private func tapTank() { onMode?(.tank) }
    @objc private func tapJet() { onMode?(.fighter) }
    @objc private func fireDown() { onFireChanged?(true) }
    @objc private func fireUp() { onFireChanged?(false) }
    @objc private func tapAlt() { onAlt?() }
    @objc private func tapJump() { onJump?() }
    @objc private func tapDetonate() { onDetonate?() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for t in touches {
            let p = t.location(in: self)
            if p.x > bounds.midX && lookTouch == nil && !hitButton(at: p) {
                lookTouch = t
                lastLook = p
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) {
            let p = lookTouch.location(in: self)
            let dx = Float(p.x - lastLook.x)
            let dy = Float(p.y - lastLook.y)
            lastLook = p
            onLook?(SIMD2(dx, dy))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) { self.lookTouch = nil }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        if let lookTouch, touches.contains(lookTouch) { self.lookTouch = nil }
        onFireChanged?(false)
    }

    private func hitButton(at p: CGPoint) -> Bool {
        [qualityButton, modeFoot, modeTank, modeJet, fireButton, altButton, jumpButton, detonateButton, weaponBar, stickView, radarView]
            .contains { $0.frame.insetBy(dx: -8, dy: -8).contains(p) }
    }
}

final class HUDController {
    private let view: HUDRootView
    private let session: GameSession

    init(view: HUDRootView, session: GameSession) {
        self.view = view
        self.session = session
        view.onMove = { [weak session] v in session?.input.setTouchMove(v) }
        view.onLook = { [weak session] d in session?.input.lookDelta += d }
        view.onFireChanged = { [weak session] held in
            session?.input.fireHeld = held
            if held { session?.input.firePressed = true }
        }
        view.onAlt = { [weak session] in session?.input.altPressed = true }
        view.onJump = { [weak session] in session?.input.jumpPressed = true }
        view.onDetonate = { [weak session] in session?.input.altPressed = true }
        view.onQuality = { [weak session] in session?.input.qualityToggle = true }
        view.onMode = { [weak session] m in session?.input.requestMode(m) }
        view.onWeapon = { [weak session] i in session?.input.weaponIndex = i }
    }

    func sync() {
        let fps = session.fps
        let rt = session.rtEnabled ? "RT" : "DDA"
        let fx = session.metalFXEnabled ? "FX" : "BL"
        view.fpsLabel.text = String(format: "%3d FPS  %@  %@", fps, rt, fx)
        view.qualityButton.setTitle(session.qualityLabel)
        view.statusBanner.text = String(format: "%@  %@  DMG %.0f%%  AIR %.0fm",
                                        session.mode.title, session.weapon.title,
                                        session.destructionRatio * 100, session.airWallDistance)
        view.radarView.playerYaw = session.playerYaw()
        view.radarView.playerPos = session.playerPosition()
        view.weaponBar.select(session.weapon.rawValue)
        view.jumpButton.isHidden = session.mode != .onFoot
        view.detonateButton.isHidden = session.mode != .onFoot
        view.altButton.setTitle(session.mode == .fighter ? "BOMBS" : (session.mode == .tank ? "MG" : "ALT"))
        view.isUserInteractionEnabled = !session.isPaused
        if session.isPaused {
            view.statusBanner.text = "PAUSED — TAP / ESC"
        }
    }
}
