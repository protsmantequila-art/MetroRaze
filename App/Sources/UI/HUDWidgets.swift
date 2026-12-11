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
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class HUDBigButton: UIButton {
    private let caption = UILabel()
    init(title: String, systemImage: String, accent: HUDAccent = .steel) {
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderWidth = 1
        layer.cornerRadius = 6
        clipsToBounds = true
        setAccent(accent)
        let cfg = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        setImage(UIImage(systemName: systemImage, withConfiguration: cfg), for: .normal)
        tintColor = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
        caption.text = title.uppercased()
        caption.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        caption.textColor = tintColor
        caption.textAlignment = .center
        caption.translatesAutoresizingMaskIntoConstraints = false
        addSubview(caption)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        caption.frame = CGRect(x: 2, y: bounds.height - 16, width: bounds.width - 4, height: 14)
        imageEdgeInsets = UIEdgeInsets(top: -8, left: 0, bottom: 8, right: 0)
    }
    func setTitle(_ t: String) { caption.text = t.uppercased() }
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

final class RadarView: UIView {
    var playerYaw: Float = 0
    var playerPos: SIMD3<Float> = .zero {
        didSet { setNeedsDisplay() }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.86)
        layer.borderColor = UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 1).cgColor
        layer.borderWidth = 1
        layer.cornerRadius = 6
        clipsToBounds = true
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        let teal = UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 0.7).cgColor
        c.setStrokeColor(teal)
        c.setLineWidth(1)
        c.strokeEllipse(in: bounds.insetBy(dx: 8, dy: 8))
        // city square
        let city = bounds.insetBy(dx: 18, dy: 18)
        c.setStrokeColor(UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1).cgColor)
        c.stroke(city)
        // player
        let nx = CGFloat(playerPos.x / 512.0)
        let nz = CGFloat(playerPos.z / 512.0)
        let px = city.minX + nx * city.width
        let py = city.minY + nz * city.height
        c.setFillColor(UIColor(red: 1, green: 0.69, blue: 0, alpha: 1).cgColor)
        c.fillEllipse(in: CGRect(x: px - 3, y: py - 3, width: 6, height: 6))
        let dx = CGFloat(sin(playerYaw)) * 10
        let dy = CGFloat(cos(playerYaw)) * 10
        c.setStrokeColor(UIColor.white.cgColor)
        c.move(to: CGPoint(x: px, y: py))
        c.addLine(to: CGPoint(x: px + dx, y: py + dy))
        c.strokePath()
    }
}

final class WeaponBarView: UIView {
    var onSelect: ((Int) -> Void)?
    private var buttons: [UIButton] = []
    private let titles = ["HAMMER", "C4", "RPG", "LASER", "STRIKE"]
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
