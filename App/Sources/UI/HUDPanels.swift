import UIKit
import simd

private let hudText = UIColor(red: 0.96, green: 0.97, blue: 0.97, alpha: 1)
private let hudPanel = UIColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.9)
private let hudAmber = UIColor(red: 1.0, green: 0.69, blue: 0.0, alpha: 1)
private let hudTeal = UIColor(red: 0.24, green: 0.95, blue: 0.69, alpha: 1)

/// Small flat button used inside drawers.
final class HUDPanelButton: UIButton {
    var onTap: (() -> Void)?
    init(_ title: String) {
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        titleLabel?.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.6
        titleLabel?.numberOfLines = 2
        titleLabel?.textAlignment = .center
        setTitleColor(hudText, for: .normal)
        setTitleColor(UIColor(white: 0.5, alpha: 1), for: .disabled)
        backgroundColor = UIColor(red: 0.12, green: 0.14, blue: 0.16, alpha: 1)
        layer.cornerRadius = 5
        layer.borderWidth = 1
        layer.borderColor = UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1).cgColor
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tapped() { onTap?() }
    func setText(_ t: String) { if title(for: .normal) != t { setTitle(t, for: .normal) } }
    func setActive(_ on: Bool) { layer.borderColor = (on ? hudAmber : UIColor(red: 0.36, green: 0.40, blue: 0.44, alpha: 1)).cgColor }
}

/// Labelled slider row (debug drawer).
final class HUDSliderRow: UIView {
    let slider = UISlider()
    private let label = UILabel()
    private let format: (Float) -> String
    var onChange: ((Float) -> Void)?
    init(min: Float, max: Float, value: Float, step: Float, format: @escaping (Float) -> String) {
        self.format = format
        super.init(frame: .zero)
        slider.minimumValue = min
        slider.maximumValue = max
        slider.value = value
        slider.minimumTrackTintColor = hudAmber
        slider.addTarget(self, action: #selector(changed), for: .valueChanged)
        self.step = step
        label.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        label.textColor = hudText
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        label.text = format(value)
        addSubview(label)
        addSubview(slider)
    }
    private var step: Float = 1
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let lw = bounds.width * 0.36
        label.frame = CGRect(x: 0, y: 0, width: lw, height: bounds.height)
        slider.frame = CGRect(x: lw + 2, y: 0, width: bounds.width - lw - 2, height: bounds.height)
    }
    @objc private func changed() {
        let v = (slider.value / step).rounded() * step
        label.text = format(v)
        onChange?(v)
    }
    func set(_ v: Float) { slider.value = v; label.text = format(v) }
}

/// One of the four mutually exclusive left drawers (Vehicles / Disasters / Scenes & Levels / Debug).
final class HUDDrawerView: UIView {
    enum Kind: Int, CaseIterable { case vehicles, disasters, scenes, debug
        var title: String { ["VEHICLES", "DISASTERS", "SCENES & LEVELS", "DEBUG"][rawValue] }
    }
    let kind: Kind
    private let header = UILabel()
    private(set) var rows: [UIView] = []
    /// rows laid out in a grid: each entry = number of columns of that row
    private var rowColumns: [Int] = []
    var lastInteraction: CFTimeInterval = CACurrentMediaTime()

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        backgroundColor = hudPanel
        layer.cornerRadius = 8
        layer.borderWidth = 1
        layer.borderColor = hudAmber.cgColor
        header.text = kind.title
        header.font = UIFont.systemFont(ofSize: 11, weight: .bold)
        header.textColor = hudAmber
        header.adjustsFontSizeToFitWidth = true
        header.minimumScaleFactor = 0.6
        addSubview(header)
    }
    required init?(coder: NSCoder) { fatalError() }

    func addRow(_ views: [UIView]) {
        for v in views { addSubview(v); rows.append(v) }
        rowColumns.append(views.count)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad: CGFloat = 6
        let hh: CGFloat = 18
        header.frame = CGRect(x: pad, y: 4, width: bounds.width - 2 * pad, height: hh)
        let n = CGFloat(max(1, rowColumns.count))
        let gap: CGFloat = 4
        let top = hh + 8
        let rh = (bounds.height - top - pad - gap * (n - 1)) / n
        var idx = 0
        for (r, cols) in rowColumns.enumerated() {
            let y = top + CGFloat(r) * (rh + gap)
            let cw = (bounds.width - 2 * pad - gap * CGFloat(cols - 1)) / CGFloat(cols)
            for c in 0..<cols {
                rows[idx].frame = CGRect(x: pad + CGFloat(c) * (cw + gap), y: y, width: cw, height: rh)
                idx += 1
            }
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        if v != nil { lastInteraction = CACurrentMediaTime() }
        return v
    }
}

/// Tank hull integrity ring.
final class HullIndicatorView: UIView {
    var value: Float = 1 { didSet { setNeedsDisplay() } }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        let r = min(bounds.width, bounds.height) * 0.5 - 4
        let ctr = CGPoint(x: bounds.midX, y: bounds.midY)
        c.setFillColor(hudPanel.cgColor)
        c.fillEllipse(in: CGRect(x: ctr.x - r - 3, y: ctr.y - r - 3, width: 2 * r + 6, height: 2 * r + 6))
        c.setLineWidth(5)
        c.setStrokeColor(UIColor(white: 0.25, alpha: 1).cgColor)
        c.addArc(center: ctr, radius: r - 2, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        c.strokePath()
        c.setStrokeColor((value > 0.35 ? hudTeal : UIColor.red).cgColor)
        c.addArc(center: ctr, radius: r - 2, startAngle: -.pi / 2, endAngle: -.pi / 2 + .pi * 2 * CGFloat(max(0, min(1, value))), clockwise: false)
        c.strokePath()
        let s = "RLD" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: hudText]
        let sz = s.size(withAttributes: attrs)
        s.draw(at: CGPoint(x: ctr.x - sz.width / 2, y: ctr.y - sz.height / 2), withAttributes: attrs)
    }
}

/// Replay scrubber (weapon-bar slot): progress + camera / speed captions.
final class ReplayScrubberView: UIView {
    private let bar = UIProgressView(progressViewStyle: .bar)
    private let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = hudPanel
        layer.cornerRadius = 6
        layer.borderWidth = 1
        layer.borderColor = hudAmber.cgColor
        bar.progressTintColor = hudAmber
        bar.trackTintColor = UIColor(white: 0.2, alpha: 1)
        label.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = hudText
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        addSubview(bar)
        addSubview(label)
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: 8, y: 4, width: bounds.width - 16, height: bounds.height * 0.5)
        bar.frame = CGRect(x: 10, y: bounds.height * 0.62, width: bounds.width - 20, height: 6)
    }
    func set(progress: Float, text: String) {
        bar.progress = progress
        if label.text != text { label.text = text }
    }
}

/// Level result card (stars) — shown only once a level has ended.
final class LevelResultView: UIView {
    private let title = UILabel()
    private let detail = UILabel()
    let retryButton = HUDPanelButton("RETRY")
    let nextButton = HUDPanelButton("NEXT LEVEL")
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = hudPanel
        layer.cornerRadius = 10
        layer.borderWidth = 1
        layer.borderColor = hudAmber.cgColor
        title.font = UIFont.systemFont(ofSize: 22, weight: .heavy)
        title.textColor = hudAmber
        title.textAlignment = .center
        detail.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        detail.textColor = hudText
        detail.numberOfLines = 0
        detail.textAlignment = .center
        [title, detail, retryButton, nextButton].forEach { addSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 8, y: 8, width: bounds.width - 16, height: 30)
        detail.frame = CGRect(x: 8, y: 40, width: bounds.width - 16, height: bounds.height - 96)
        let bw = (bounds.width - 36) / 2
        retryButton.frame = CGRect(x: 12, y: bounds.height - 48, width: bw, height: 36)
        nextButton.frame = CGRect(x: 24 + bw, y: bounds.height - 48, width: bw, height: 36)
    }
    func set(title t: String, detail d: String, canAdvance: Bool) {
        title.text = t
        detail.text = d
        nextButton.isHidden = !canAdvance
    }
}
