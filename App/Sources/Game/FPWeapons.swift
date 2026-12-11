import Foundation
import simd

// MARK: - fp-weapons.json (art v3-spec, bundled in Resources/Art)

struct FPWeaponFile: Decodable {
    struct Anchor: Decodable {
        let positionM: [Float]
        let eulerDeg: [Float]
    }
    struct Part: Decodable {
        let name: String
        let offset: [Float]
        let size: [Float]
        let rotationDeg: [Float]
        let hex: String
        let roughness: Float
        let metalness: Float
        let emissive: String?
        let emissiveIntensity: Float?
        let anchor: String?
    }
    struct Key: Decodable {
        let t: Float
        let offsetM: [Float]
        let rotationDeg: [Float]
    }
    struct Idle: Decodable {
        let breathHz: Float
        let breathAmpM: Float
        let swayHz: Float
        let swayAmpDeg: Float
    }
    struct Swing: Decodable {
        let durationSec: Float
        let cooldownSec: Float
        let easing: String
        let impactAtT: Float?
        let keyframes: [Key]
    }
    struct Recoil: Decodable {
        let kickBackM: Float
        let pitchDeg: Float
        let returnDurationSec: Float?
        let jitterHz: Float?
        let jitterAmpDeg: Float?
    }
    struct Anims: Decodable {
        let idle: Idle
        let swingOrFire: Swing
        let recoil: Recoil
    }
    struct Weapon: Decodable {
        let id: String
        let name: String
        let viewmodelAnchor: Anchor
        let viewmodelAnchorLeft: Anchor?
        let parts: [Part]
        let animations: Anims
    }
    let schema: String
    let weapons: [Weapon]

    static func loadBundled() throws -> FPWeaponFile {
        try ArtCatalog.loadResource(FPWeaponFile.self, name: "fp-weapons")
    }

    static func id(for k: WeaponKind) -> String {
        switch k {
        case .hammer: return "sledgehammer"
        case .c4: return "c4_detonator_charge"
        case .rpg: return "rpg_launcher"
        case .laser: return "demolition_laser"
        case .nuke: return "shaped_he_micronuke"
        }
    }
}

/// First-person micro-voxel viewmodels (fp-weapons.json): one OBB instance per part, authored in
/// CAMERA space (x right, y up, -z forward; the JSON uses +z forward and is mirrored here), drawn by the
/// renderer after the world with viewport depth range [0, 0.02] so the weapon never clips into walls.
/// Animation: idle breathing + sway, keyframed swing / fire (JSON easing), spring recoil, walk bob,
/// weapon-specific extras (laser charge + jitter, C4 detonator raise + press, RPG reload, HE arm timer).
final class FPViewModel {
    struct Model {
        let kind: WeaponKind
        let def: FPWeaponFile.Weapon
        let colors: [SIMD3<Float>]
        let emissive: [SIMD3<Float>]
    }
    private(set) var models: [WeaponKind: Model] = [:]
    let loaded: Bool

    // animation state
    private var time: Float = 0
    private var swingT: Float = -1           // normalised 0..1 while a swing / fire animation plays
    private var swingKind: WeaponKind = .hammer
    private var recoil: Float = 0            // 0..1 spring amount
    private var recoilKind: WeaponKind = .hammer
    private var equipT: Float = 1            // 0..1 raise after switching
    private var current: WeaponKind = .hammer
    private var detonatorRaise: Float = 0
    private var detonatePress: Float = -1
    private var bobPhase: Float = 0
    private var bobAmount: Float = 0
    var laserCharge: Float = 0              // 0..1 (set by the weapon system)
    var laserFiring = false
    var laserOverheat: Float = 0
    var c4Placed = 0
    var rpgReload: Float = 0                // 0..1 remaining
    var heArming: Float = 0                 // 0..1 progress of the arm sequence
    var visible = true

    init() {
        if let file = try? FPWeaponFile.loadBundled() {
            for k in WeaponKind.allCases {
                guard let w = file.weapons.first(where: { $0.id == FPWeaponFile.id(for: k) }) else { continue }
                let cols = w.parts.map { ArtCatalog.hexToLinear($0.hex) }
                let ems = w.parts.map { p -> SIMD3<Float> in
                    let i = p.emissiveIntensity ?? 0
                    guard i > 0, let h = p.emissive else { return .zero }
                    return ArtCatalog.hexToLinear(h) * i
                }
                models[k] = Model(kind: k, def: w, colors: cols, emissive: ems)
            }
        }
        loaded = models.count == WeaponKind.allCases.count
    }

    func cooldown(for k: WeaponKind) -> Float { models[k]?.def.animations.swingOrFire.cooldownSec ?? 0.5 }
    func swingDuration(for k: WeaponKind) -> Float { models[k]?.def.animations.swingOrFire.durationSec ?? 0.4 }
    /// Fraction of the swing at which the hammer connects (impactAtT).
    func impactAt(for k: WeaponKind) -> Float { models[k]?.def.animations.swingOrFire.impactAtT ?? 0.5 }

    var swinging: Bool { swingT >= 0 }

    func select(_ k: WeaponKind) {
        if k != current { current = k; equipT = 0; swingT = -1 }
    }

    func triggerSwing(_ k: WeaponKind) { swingKind = k; swingT = 0 }
    func triggerRecoil(_ k: WeaponKind, scale: Float = 1) { recoilKind = k; recoil = min(1.5, recoil + scale) }
    func triggerDetonate() { detonatePress = 0 }

    func update(dt: Float, moveSpeed: Float, grounded: Bool) {
        time += dt
        equipT = min(1, equipT + dt / 0.25)
        if swingT >= 0 {
            swingT += dt / max(swingDuration(for: swingKind), 0.05)
            if swingT >= 1 { swingT = -1 }
        }
        let ret = models[recoilKind]?.def.animations.recoil.returnDurationSec ?? 0.25
        recoil = max(0, recoil - dt / max(ret, 0.05) * max(recoil, 0.2) * 2.2)
        detonatorRaise += ((c4Placed > 0 ? 1 : 0) - detonatorRaise) * min(1, dt / 0.3 * 3)
        if detonatePress >= 0 { detonatePress += dt / 0.45; if detonatePress >= 1 { detonatePress = -1 } }
        let targetBob: Float = grounded ? min(1, moveSpeed / 6) : 0
        bobAmount += (targetBob - bobAmount) * min(1, dt * 8)
        bobPhase += dt * (5 + moveSpeed * 0.9)
    }

    // MARK: easing / keyframes

    static func ease(_ name: String, _ x: Float) -> Float {
        let t = max(0, min(1, x))
        switch name {
        case "easeInOutCubic": return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        case "easeOutQuad": return 1 - (1 - t) * (1 - t)
        case "easeInOutQuad": return t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        case "easeOutExpo": return t >= 1 ? 1 : 1 - pow(2, -10 * t)
        default: return t
        }
    }

    static func sample(_ keys: [FPWeaponFile.Key], _ t: Float) -> (SIMD3<Float>, SIMD3<Float>) {
        guard let first = keys.first else { return (.zero, .zero) }
        if t <= first.t { return (v3(first.offsetM), v3(first.rotationDeg)) }
        for i in 1..<keys.count {
            let a = keys[i - 1], b = keys[i]
            if t <= b.t {
                let k = (t - a.t) / max(b.t - a.t, 1e-4)
                return (v3(a.offsetM) + (v3(b.offsetM) - v3(a.offsetM)) * k,
                        v3(a.rotationDeg) + (v3(b.rotationDeg) - v3(a.rotationDeg)) * k)
            }
        }
        let l = keys[keys.count - 1]
        return (v3(l.offsetM), v3(l.rotationDeg))
    }

    static func v3(_ a: [Float]) -> SIMD3<Float> {
        SIMD3<Float>(a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0)
    }

    /// JSON frame (+z forward) -> camera frame (-z forward): mirror z. A rotation R becomes S R S, i.e.
    /// pitch and yaw flip sign, roll keeps it. Order: yaw * pitch * roll.
    static func rotation(deg e: SIMD3<Float>) -> simd_float4x4 {
        let r = e * (.pi / 180)
        return MathUtil.rotationY(-r.y) * MathUtil.rotationX(-r.x) * MathUtil.rotationZ(r.z)
    }

    static func translation(json p: SIMD3<Float>) -> simd_float4x4 {
        MathUtil.translation(SIMD3(p.x, p.y, -p.z))
    }

    // MARK: instances

    /// Camera-space boxes for the current weapon (material.x = -(1 + metal) flags the viewmodel in entity_fs).
    func instances() -> [EntityInstanceGPU] {
        guard visible, let m = models[current] else { return [] }
        let def = m.def
        let an = def.animations
        // idle breathing + sway
        let breath = an.idle.breathAmpM * sin(2 * .pi * an.idle.breathHz * time)
        let sway = an.idle.swayAmpDeg * sin(2 * .pi * an.idle.swayHz * time)
        var animOff = SIMD3<Float>(0, breath, 0)
        var animRot = SIMD3<Float>(sway * 0.4, sway, sway * 0.3)
        // walk bob
        animOff += SIMD3(cos(bobPhase) * 0.012, -abs(sin(bobPhase)) * 0.018, 0) * bobAmount
        // equip raise
        animOff.y -= (1 - FPViewModel.ease("easeOutQuad", equipT)) * 0.25
        // swing / fire keyframes
        if swingT >= 0 && swingKind == current {
            let e = FPViewModel.ease(an.swingOrFire.easing, swingT)
            let (o, r) = FPViewModel.sample(an.swingOrFire.keyframes, e)
            animOff += o; animRot += r
        }
        // recoil: kick back (toward the camera = -z in JSON) and muzzle up (negative pitch)
        if recoil > 0 && recoilKind == current {
            animOff.z -= an.recoil.kickBackM * min(1, recoil)
            animRot.x -= an.recoil.pitchDeg * min(1, recoil)
        }
        if current == .laser && laserFiring, let hz = an.recoil.jitterHz, let amp = an.recoil.jitterAmpDeg {
            animRot += SIMD3(sin(time * hz * 6.28), cos(time * hz * 5.1), 0) * amp
        }
        if current == .rpg && rpgReload > 0 {
            // tube dips while reloading
            let k = sin(min(1, rpgReload) * .pi)
            animOff.y -= 0.08 * k; animRot.x += 10 * k
        }
        let anchor = def.viewmodelAnchor
        let base = FPViewModel.translation(json: FPViewModel.v3(anchor.positionM) + animOff)
            * FPViewModel.rotation(deg: FPViewModel.v3(anchor.eulerDeg) + animRot)
        var leftBase: simd_float4x4? = nil
        if let la = def.viewmodelAnchorLeft, detonatorRaise > 0.02 {
            var off = SIMD3<Float>(0, -0.2 * (1 - detonatorRaise) + breath, 0)
            if detonatePress >= 0 { off.y -= 0.012 * sin(min(1, detonatePress) * .pi) }
            leftBase = FPViewModel.translation(json: FPViewModel.v3(la.positionM) + off)
                * FPViewModel.rotation(deg: FPViewModel.v3(la.eulerDeg) + SIMD3(0, -sway, 0))
        }
        var out: [EntityInstanceGPU] = []
        out.reserveCapacity(def.parts.count)
        for (i, p) in def.parts.enumerated() {
            var b = base
            if p.anchor == "left" {
                guard let lb = leftBase else { continue }
                b = lb
            }
            var emis = m.emissive[i]
            var size = FPViewModel.v3(p.size)
            var offset = FPViewModel.v3(p.offset)
            switch (current, p.name) {
            case (.laser, "focus_lens"), (.laser, "charge_coil"):
                let k = laserFiring ? 1 : laserCharge
                emis = ArtCatalog.hexToLinear("#FF6A1A") * (0.2 + 4.8 * k)
                if p.name == "focus_lens" { size *= 1 + 0.25 * k }
            case (.laser, "heatsink"):
                if laserOverheat > 0 { emis = ArtCatalog.hexToLinear("#FF6A1A") * 3 * laserOverheat }
            case (.laser, "battery_gauge"):
                emis *= 0.6 + 0.4 * sin(time * 0.5 * 6.28)
            case (.rpg, "warhead"), (.rpg, "warhead_nose"):
                if rpgReload > 0 {
                    if rpgReload > 0.6 { continue }               // warhead gone right after the shot
                    offset.z -= 0.85 * (rpgReload / 0.6)         // slides back in from -0.3
                }
            case (.rpg, "backblast_glow"):
                emis = ArtCatalog.hexToLinear("#FF6A1A") * 6 * max(0, recoil - 0.4)
            case (.c4, "charge_led"), (.c4, "det_button"):
                let hz: Float = c4Placed > 0 ? 2 : 1
                emis *= (sin(time * hz * 6.28) > 0 ? 1 : 0.1)
            case (.nuke, "timer_display"):
                let hz: Float = heArming > 0 ? 8 : 1
                emis *= (sin(time * hz * 6.28) > 0 ? 1 : 0.15) * (heArming > 0 ? 3 : 1)
            case (.nuke, "core_window"):
                emis = ArtCatalog.hexToLinear("#3DF2B0") * (0.5 + 3.5 * (0.5 + 0.5 * sin(time * 1.2 * 6.28)))
            default:
                break
            }
            let model = b * FPViewModel.translation(json: offset) * FPViewModel.rotation(deg: FPViewModel.v3(p.rotationDeg))
                * MathUtil.scale(size)
            let c = m.colors[i]
            out.append(EntityInstanceGPU(model: model,
                                         color: SIMD4(c.x, c.y, c.z, 1),
                                         material: SIMD4(-(1 + p.metalness), p.roughness, 0.15, Float(MR_PAT_PLAIN)),
                                         emissive: SIMD4(emis.x, emis.y, emis.z, 0)))
        }
        return out
    }
}
