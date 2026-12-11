import UIKit
import simd

enum HUDAccent { case steel, amber, fire, teal }

final class HUDChipLabel: UILabel {
    override init(frame: CGRect) {
        super.init(frame: frame)
        font = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        textColor = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderColor = UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1).cgColor
        layer.borderWidth = 1
        layer.cornerRadius = 6
        clipsToBounds = true
        textAlignment = .center
        adjustsFontSizeToFitWidth = true
        minimumScaleFactor = 0.7
    }
    required init?(coder: NSCoder) { fatalError() }
    override func drawText(in rect: CGRect) { super.drawText(in: rect.insetBy(dx: 6, dy: 0)) }
}

class HUDBigButton: UIButton {
    private let caption = UILabel()
    private let icon = UIImageView()
    init(title: String, systemImage: String, accent: HUDAccent = .steel) {
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderWidth = 1
        layer.cornerRadius = 6
        clipsToBounds = true
        setAccent(accent)
        let cfg = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        tintColor = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
        icon.image = UIImage(systemName: systemImage, withConfiguration: cfg)
        icon.tintColor = tintColor
        icon.contentMode = .center
        icon.isUserInteractionEnabled = false
        addSubview(icon)
        caption.text = title.uppercased()
        caption.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        caption.textColor = tintColor
        caption.textAlignment = .center
        caption.isUserInteractionEnabled = false
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.6
        addSubview(caption)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        caption.frame = CGRect(x: 2, y: bounds.height - 16, width: bounds.width - 4, height: 14)
        icon.frame = CGRect(x: 0, y: 2, width: bounds.width, height: max(0, bounds.height - 20))
    }
    override var isHighlighted: Bool {
        didSet { backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: isHighlighted ? 0.55 : 0.86) }
    }
    func setTitle(_ t: String) {
        let u = t.uppercased()
        if caption.text != u { caption.text = u }
    }
    func setAccent(_ a: HUDAccent) {
        switch a {
        case .steel: layer.borderColor = UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1).cgColor
        case .amber: layer.borderColor = UIColor(red: 1.0, green: 0.69, blue: 0.0, alpha: 1).cgColor
        case .fire: layer.borderColor = UIColor(red: 1.0, green: 0.48, blue: 0.42, alpha: 1).cgColor
        case .teal: layer.borderColor = UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 1).cgColor
        }
    }
}

final class CrosshairView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        c.setStrokeColor(UIColor.white.cgColor)
        c.setLineWidth(2)
        let m = bounds.midX, n = bounds.midY, g: CGFloat = 6, L: CGFloat = 8
        c.move(to: CGPoint(x: m, y: n - g - L)); c.addLine(to: CGPoint(x: m, y: n - g))
        c.move(to: CGPoint(x: m, y: n + g)); c.addLine(to: CGPoint(x: m, y: n + g + L))
        c.move(to: CGPoint(x: m - g - L, y: n)); c.addLine(to: CGPoint(x: m - g, y: n))
        c.move(to: CGPoint(x: m + g, y: n)); c.addLine(to: CGPoint(x: m + g + L, y: n))
        c.strokePath()
        c.setFillColor(UIColor(red: 1, green: 0.69, blue: 0, alpha: 1).cgColor)
        c.fillEllipse(in: CGRect(x: m - 1.5, y: n - 1.5, width: 3, height: 3))
    }
}

/// North-up tactical radar (v2: real content). Building footprints are rendered once into a cached
/// image; vehicles + player are redrawn at <= 10 Hz by HUDController.
final class RadarView: UIView {
    struct Snapshot {
        var player: SIMD3<Float> = .zero
        var yaw: Float = 0
        var tank: SIMD3<Float>?
        var jet: SIMD3<Float>?
        var mode: PlayerMode = .onFoot
        var markers: [SIMD3<Float>] = []
    }
    var snapshot = Snapshot() { didSet { setNeedsDisplay() } }
    private var footprints: [SIMD4<Int32>] = []
    private var cachedMap: UIImage?
    private var cachedSize: CGSize = .zero
    /// world range shown (metres); city -70..582 (bay + river), 10 cm field -4..sizeM+4
    private var minW: Float = -70, maxW: Float = 582
    private var cellScale: Float = 1
    private var worldExtent: Float = 512
    private var showRiver = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderColor = UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 1).cgColor
        layer.borderWidth = 1
        layer.cornerRadius = 6
        clipsToBounds = true
        isUserInteractionEnabled = false
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Scene switch: footprints are in voxel cells; `cellSize` converts them to metres.
    func configure(footprints f: [SIMD4<Int32>], cellSize: Float, extent: Float, city: Bool) {
        footprints = f
        cellScale = cellSize
        worldExtent = extent
        showRiver = city
        if city { minW = -70; maxW = 582 } else { minW = -4; maxW = extent + 4 }
        cachedMap = nil
        setNeedsDisplay()
    }

    func setFootprints(_ f: [SIMD4<Int32>]) {
        footprints = f
        cachedMap = nil
        setNeedsDisplay()
    }

    private func map(_ x: Float, _ z: Float) -> CGPoint {
        let w = Float(bounds.width), h = Float(bounds.height)
        return CGPoint(x: CGFloat((x - minW) / (maxW - minW) * w), y: CGFloat((z - minW) / (maxW - minW) * h))
    }

    private func buildMap() -> UIImage {
        let r = UIGraphicsImageRenderer(size: bounds.size)
        return r.image { ctx in
            let c = ctx.cgContext
            c.setFillColor(UIColor(red: 0.05, green: 0.12, blue: 0.18, alpha: 1).cgColor)
            c.fill(bounds)
            let a = map(0, 0), b = map(worldExtent, worldExtent)
            c.setFillColor(UIColor(red: 0.12, green: 0.14, blue: 0.15, alpha: 1).cgColor)
            c.fill(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y))
            if showRiver {
                let r0 = map(0, 200), r1 = map(512, 260)
                c.setFillColor(UIColor(red: 0.07, green: 0.20, blue: 0.28, alpha: 1).cgColor)
                c.fill(CGRect(x: r0.x, y: r0.y, width: r1.x - r0.x, height: r1.y - r0.y))
            }
            c.setFillColor(UIColor(red: 0.55, green: 0.60, blue: 0.64, alpha: 0.9).cgColor)
            for f in footprints {
                let p0 = map(Float(f.x) * cellScale, Float(f.y) * cellScale), p1 = map(Float(f.z) * cellScale, Float(f.w) * cellScale)
                c.fill(CGRect(x: p0.x, y: p0.y, width: max(1, p1.x - p0.x), height: max(1, p1.y - p0.y)))
            }
        }
    }

    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        if cachedMap == nil || cachedSize != bounds.size {
            cachedMap = buildMap()
            cachedSize = bounds.size
        }
        cachedMap?.draw(in: bounds)
        let s = snapshot
        func dot(_ p: SIMD3<Float>, _ color: UIColor, _ r: CGFloat) {
            let q = map(p.x, p.z)
            c.setFillColor(color.cgColor)
            c.fill(CGRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2))
        }
        for m in s.markers { dot(m, UIColor(red: 1, green: 0.3, blue: 0.15, alpha: 1), 3) }
        if let t = s.tank, s.mode != .tank { dot(t, UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 1), 2.5) }
        if let j = s.jet, s.mode != .fighter { dot(j, UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1), 2.5) }
        // player arrow (forward = (sin yaw, cos yaw) in x/z; screen y = +z)
        let p = map(s.player.x, s.player.z)
        let fx = CGFloat(sin(s.yaw)), fz = CGFloat(cos(s.yaw))
        let rx = -fz, rz = fx
        let tip = CGPoint(x: p.x + fx * 8, y: p.y + fz * 8)
        let l = CGPoint(x: p.x - fx * 4 + rx * 4, y: p.y - fz * 4 + rz * 4)
        let rr = CGPoint(x: p.x - fx * 4 - rx * 4, y: p.y - fz * 4 - rz * 4)
        c.setFillColor(UIColor(red: 1, green: 0.69, blue: 0, alpha: 1).cgColor)
        c.move(to: tip); c.addLine(to: l); c.addLine(to: rr); c.closePath(); c.fillPath()
        c.setStrokeColor(UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 0.5).cgColor)
        c.setLineWidth(1)
        c.stroke(bounds.insetBy(dx: 1, dy: 1))
    }
}

/// Hold-to-fire button (also drags to aim).
final class HUDFireButton: HUDBigButton {
    var onHold: ((Bool) -> Void)?
    var onDrag: ((SIMD2<Float>) -> Void)?
    private var last: CGPoint = .zero
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        last = touch.location(in: superview)
        onHold?(true)
        return super.beginTracking(touch, with: event)
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let p = touch.location(in: superview)
        onDrag?(SIMD2(Float(p.x - last.x), Float(p.y - last.y)))
        last = p
        _ = super.continueTracking(touch, with: event)
        return true
    }
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        onHold?(false)
    }
    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        onHold?(false)
    }
}

/// Hold-type button (SPRINT/BOOST, ALT): reports press and release.
final class HUDHoldButton: HUDBigButton {
    var onHold: ((Bool) -> Void)?
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        onHold?(true)
        return super.beginTracking(touch, with: event)
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        _ = super.continueTracking(touch, with: event)
        return true
    }
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        onHold?(false)
    }
    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        onHold?(false)
    }
}

/// Pause overlay; the rest of the HUD stays interactive (pause button / ESC resume).
final class PauseOverlayView: UIView {
    let resumeButton = UIButton(type: .system)
    private let title = UILabel()
    private let help = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0, alpha: 0.45)
        title.text = "PAUSED"
        title.font = UIFont.monospacedSystemFont(ofSize: 30, weight: .bold)
        title.textColor = .white
        title.textAlignment = .center
        help.text = "WASD move · drag look · E/F fire · R alt · Shift sprint/boost · V enter/exit · B bomb · G detonate · 1-5 weapons · Q quality · T slow-mo · Y free cam · H replay · Backspace reset"
        help.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        help.textColor = UIColor(white: 0.85, alpha: 1)
        help.textAlignment = .center
        help.numberOfLines = 0
        resumeButton.setTitle("RESUME", for: .normal)
        resumeButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        resumeButton.setTitleColor(.black, for: .normal)
        resumeButton.backgroundColor = UIColor(red: 1, green: 0.69, blue: 0, alpha: 1)
        resumeButton.layer.cornerRadius = 8
        [title, help, resumeButton].forEach { addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 0, y: bounds.midY - 80, width: bounds.width, height: 40)
        help.frame = CGRect(x: bounds.width * 0.15, y: bounds.midY - 34, width: bounds.width * 0.7, height: 40)
        resumeButton.frame = CGRect(x: bounds.midX - 80, y: bounds.midY + 16, width: 160, height: 48)
    }
}

final class WeaponBarView: UIView {
    var onSelect: ((Int) -> Void)?
    private var buttons: [UIButton] = []
    private let titles = WeaponKind.allCases.map { $0.title }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderColor = UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1).cgColor
        layer.borderWidth = 1
        layer.cornerRadius = 6
        for (i, t) in titles.enumerated() {
            let b = UIButton(type: .system)
            b.tag = i
            b.setTitle(t, for: .normal)
            b.titleLabel?.font = UIFont.systemFont(ofSize: 10, weight: .semibold)
            b.titleLabel?.numberOfLines = 2
            b.titleLabel?.textAlignment = .center
            b.setTitleColor(.white, for: .normal)
            b.addTarget(self, action: #selector(tap(_:)), for: .touchUpInside)
            addSubview(b)
            buttons.append(b)
        }
        select(0)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width / CGFloat(buttons.count)
        for (i, b) in buttons.enumerated() {
            b.frame = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height)
        }
    }
    @objc private func tap(_ b: UIButton) {
        select(b.tag)
        onSelect?(b.tag)
    }
    /// Per-weapon caption (e.g. ammo left) and availability (level loadout).
    func configure(titles: [String], enabled: [Bool]) {
        for (i, b) in buttons.enumerated() {
            let t = i < titles.count ? titles[i] : ""
            if b.title(for: .normal) != t { b.setTitle(t, for: .normal) }
            let e = i < enabled.count ? enabled[i] : true
            b.isEnabled = e
            b.alpha = e ? 1 : 0.35
        }
    }

    func select(_ i: Int) {
        for (idx, b) in buttons.enumerated() {
            b.backgroundColor = idx == i ? UIColor(red: 1, green: 0.69, blue: 0, alpha: 0.35) : .clear
        }
    }
}

final class VirtualStickView: UIView {
    var onMove: ((SIMD2<Float>) -> Void)?
    private let base = UIView()
    private let thumb = UIView()
    private var touch: UITouch?
    private var origin = CGPoint.zero
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        base.backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.5)
        base.layer.borderColor = UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 0.7).cgColor
        base.layer.borderWidth = 2
        thumb.backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.9)
        thumb.layer.borderColor = UIColor(red: 1, green: 0.69, blue: 0, alpha: 1).cgColor
        thumb.layer.borderWidth = 2
        addSubview(base)
        addSubview(thumb)
        isMultipleTouchEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let s = min(bounds.width, bounds.height)
        base.frame = CGRect(x: (bounds.width - s) * 0.5, y: (bounds.height - s) * 0.5, width: s, height: s)
        base.layer.cornerRadius = s * 0.5
        let ts = s * 0.4
        if touch == nil {
            thumb.frame = CGRect(x: bounds.midX - ts * 0.5, y: bounds.midY - ts * 0.5, width: ts, height: ts)
        }
        thumb.layer.cornerRadius = ts * 0.5
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touch = touches.first
        origin = touch!.location(in: self)
        moveThumb(to: origin)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        moveThumb(to: t.location(in: self))
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touch = nil
        setNeedsLayout()
        onMove?(.zero)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }
    private func moveThumb(to p: CGPoint) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var dx = p.x - center.x, dy = p.y - center.y
        let maxR = min(bounds.width, bounds.height) * 0.35
        let len = max(0.001, hypot(dx, dy))
        if len > maxR { dx *= maxR / len; dy *= maxR / len }
        let ts = thumb.bounds.width > 0 ? thumb.bounds.width : 40
        thumb.center = CGPoint(x: center.x + dx, y: center.y + dy)
        thumb.bounds = CGRect(x: 0, y: 0, width: ts, height: ts)
        onMove?(SIMD2(Float(dx / maxR), Float(-dy / maxR)))
    }
}
