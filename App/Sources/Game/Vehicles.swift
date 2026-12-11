import Foundation
import simd

struct OnFootState {
    var position: SIMD3<Float>          // feet position
    var yaw: Float
    var pitch: Float
    var velocity: SIMD3<Float> = .zero
    var grounded: Bool = false
    var swimming: Bool = false
    let eyeHeight: Float = 1.7
    let halfWidth: Float = 0.3
    let height: Float = 1.8
    var eye: SIMD3<Float> { position + SIMD3(0, eyeHeight, 0) }
}

struct TankState {
    var position: SIMD3<Float>          // ground contact point under the hull centre
    var yaw: Float
    var pitch: Float = 0
    var roll: Float = 0
    var turretYaw: Float                // WORLD yaw of the turret
    var turretPitch: Float = 0.05
    var speed: Float = 0
    var trackPhase: Float = 0
    var cannonCooldown: Float = 0
    var mgCooldown: Float = 0
    var hullForward: SIMD3<Float> { MathUtil.forward(yaw: yaw) }
    /// Muzzle position in world space (barrel 4.8 m from the trunnion).
    var muzzle: SIMD3<Float> {
        let trunnion = position + SIMD3(0, 2.35, 0) + MathUtil.forward(yaw: turretYaw) * 1.4
        return trunnion + MathUtil.forward(yaw: turretYaw, pitch: turretPitch) * 4.9
    }
}

struct FighterState {
    var position: SIMD3<Float>
    var yaw: Float
    var pitch: Float = 0
    var roll: Float = 0
    var speed: Float = 0
    var throttle: Float = 0.0
    var airborne: Bool = false
    var crashTimer: Float = 0
    var cannonCooldown: Float = 0
    var missileCooldown: Float = 0
    var bombCooldown: Float = 0
    var forward: SIMD3<Float> { MathUtil.forward(yaw: yaw, pitch: pitch) }
    var velocity: SIMD3<Float> { forward * speed }
}

/// Micro-voxel (0.25 m) box-assembly models for the vehicles (shader-lookdev §6).
enum VehicleModels {
    private static func snap(_ v: Float) -> Float { (v * 4).rounded() / 4 }
    private static func snap(_ v: SIMD3<Float>) -> SIMD3<Float> { SIMD3(snap(v.x), snap(v.y), snap(v.z)) }

    private static func part(_ list: inout [EntityInstanceGPU], _ base: simd_float4x4,
                             _ center: SIMD3<Float>, _ size: SIMD3<Float>,
                             color: SIMD3<Float>, metal: Float = 0.6, rough: Float = 0.55, reflect: Float = 0.12,
                             pattern: Int32 = MR_PAT_PLAIN, emissive: SIMD3<Float> = .zero, param: Float = 0,
                             local: simd_float4x4 = matrix_identity_float4x4, snapSize: Bool = true) {
        let s = snapSize ? SIMD3(max(snap(size.x), 0.25), max(snap(size.y), 0.25), max(snap(size.z), 0.25)) : size
        let m = base * MathUtil.translation(snap(center)) * local * MathUtil.scale(s)
        list.append(EntityInstanceGPU(
            model: m,
            color: SIMD4(color.x, color.y, color.z, 1),
            material: SIMD4(metal, rough, reflect, Float(pattern)),
            emissive: SIMD4(emissive.x, emissive.y, emissive.z, param)))
    }

    // tank palette (linear)
    static let olive = SIMD3<Float>(0.105, 0.125, 0.085)
    static let dark = SIMD3<Float>(0.03, 0.033, 0.035)
    static let steel = SIMD3<Float>(0.08, 0.085, 0.09)
    static let rubber = SIMD3<Float>(0.02, 0.02, 0.022)

    static func tank(_ t: TankState, time: Float, into list: inout [EntityInstanceGPU]) {
        let hull = MathUtil.translation(t.position) * MathUtil.rotationY(t.yaw)
            * MathUtil.rotationX(-t.pitch) * MathUtil.rotationZ(t.roll)
        let seed: Float = 3.7
        // tracks (x = +-1.55), 7 road wheels per side, return rollers
        for side in [Float(-1), Float(1)] {
            let x = 1.55 * side
            part(&list, hull, SIMD3(x, 0.5, 0), SIMD3(0.75, 1.0, 7.25), color: rubber, metal: 0.2, rough: 0.9,
                 pattern: MR_PAT_TRACK, param: t.trackPhase)
            for i in 0..<7 {
                let z = -2.7 + Float(i) * 0.9
                part(&list, hull, SIMD3(x + 0.05 * side, 0.5, z), SIMD3(0.5, 0.75, 0.75), color: dark, metal: 0.5, rough: 0.6,
                     pattern: MR_PAT_WHEEL)
            }
            part(&list, hull, SIMD3(x, 0.75, 3.45), SIMD3(0.5, 0.75, 0.75), color: steel, pattern: MR_PAT_WHEEL)   // drive sprocket
            // 8 skirt plates per side
            for i in 0..<8 {
                let z = -3.15 + Float(i) * 0.9
                part(&list, hull, SIMD3(1.95 * side, 1.15, z), SIMD3(0.25, 0.75, 0.75), color: olive,
                     pattern: MR_PAT_CAMO, param: seed)
            }
        }
        // hull body
        part(&list, hull, SIMD3(0, 1.25, -0.25), SIMD3(3.25, 1.0, 6.5), color: olive, pattern: MR_PAT_CAMO, param: seed)
        part(&list, hull, SIMD3(0, 0.75, 0), SIMD3(2.5, 0.5, 6.75), color: dark)
        // stair-step glacis (3 steps) with ERA tiles
        for k in 0..<3 {
            let kf = Float(k)
            part(&list, hull, SIMD3(0, 1.5 - kf * 0.25, 3.0 + kf * 0.25), SIMD3(3.0, 0.5, 0.5), color: olive,
                 pattern: MR_PAT_CAMO, param: seed)
        }
        for i in 0..<5 {
            part(&list, hull, SIMD3(-1.2 + Float(i) * 0.6, 1.75, 2.75), SIMD3(0.5, 0.25, 0.5), color: olive,
                 pattern: MR_PAT_ERA)
        }
        // rear: engine deck grille + warning stripes + tail lights
        part(&list, hull, SIMD3(0, 1.8, -2.5), SIMD3(2.5, 0.25, 1.5), color: dark, rough: 0.8)
        part(&list, hull, SIMD3(0, 1.25, -3.55), SIMD3(3.0, 0.5, 0.25), color: dark, pattern: MR_PAT_STRIPES)
        part(&list, hull, SIMD3(1.25, 1.5, -3.6), SIMD3(0.25, 0.25, 0.25), color: dark, pattern: MR_PAT_LENS,
             emissive: SIMD3(3, 0.15, 0.1))
        part(&list, hull, SIMD3(-1.25, 1.5, -3.6), SIMD3(0.25, 0.25, 0.25), color: dark, pattern: MR_PAT_LENS,
             emissive: SIMD3(3, 0.15, 0.1))
        // headlights
        part(&list, hull, SIMD3(1.25, 1.5, 3.55), SIMD3(0.25, 0.25, 0.25), color: dark, pattern: MR_PAT_LENS,
             emissive: SIMD3(4, 3.2, 2.2))
        part(&list, hull, SIMD3(-1.25, 1.5, 3.55), SIMD3(0.25, 0.25, 0.25), color: dark, pattern: MR_PAT_LENS,
             emissive: SIMD3(4, 3.2, 2.2))

        // turret (rotates with the WORLD turret yaw)
        let relYaw = t.turretYaw - t.yaw
        let turret = hull * MathUtil.translation(SIMD3(0, 2.25, -0.25)) * MathUtil.rotationY(relYaw)
        part(&list, turret, SIMD3(0, 0, -0.25), SIMD3(2.75, 0.75, 3.5), color: olive, pattern: MR_PAT_CAMO, param: seed + 1)
        part(&list, turret, SIMD3(0, 0.25, -2.25), SIMD3(2.25, 0.5, 1.0), color: olive, pattern: MR_PAT_CAMO, param: seed + 1) // bustle
        for i in 0..<4 {
            part(&list, turret, SIMD3(-0.9 + Float(i) * 0.6, 0.0, 1.6), SIMD3(0.5, 0.5, 0.25), color: olive, pattern: MR_PAT_ERA)
        }
        part(&list, turret, SIMD3(0.75, 0.6, -0.5), SIMD3(0.75, 0.5, 0.75), color: olive)                     // cupola
        part(&list, turret, SIMD3(0.75, 1.0, -0.25), SIMD3(0.25, 0.25, 1.0), color: dark, metal: 0.7)          // roof MG
        part(&list, turret, SIMD3(-1.0, 0.5, 0.75), SIMD3(0.5, 0.5, 0.25), color: dark, pattern: MR_PAT_LENS,
             emissive: SIMD3(5, 4.2, 3.0))                                                                     // searchlight lens
        part(&list, turret, SIMD3(-1.0, 0.5, 0.5), SIMD3(0.5, 0.5, 0.5), color: dark)
        part(&list, turret, SIMD3(-0.9, 0.75, -1.5), SIMD3(0.25, 1.5, 0.25), color: dark)                      // antenna
        // mantlet + barrel (pitch about the trunnion)
        let gun = turret * MathUtil.translation(SIMD3(0, 0.1, 1.65)) * MathUtil.rotationX(-t.turretPitch)
        part(&list, gun, SIMD3(0, 0, 0), SIMD3(1.0, 0.75, 0.5), color: olive, pattern: MR_PAT_CAMO, param: seed + 2)
        part(&list, gun, SIMD3(0, 0, 2.6), SIMD3(0.25, 0.25, 4.8), color: dark, metal: 0.7, rough: 0.45, snapSize: false)
        part(&list, gun, SIMD3(0, 0, 1.4), SIMD3(0.5, 0.5, 0.75), color: olive, pattern: MR_PAT_SLEEVE)        // thermal sleeve
        part(&list, gun, SIMD3(0, 0, 3.0), SIMD3(0.5, 0.5, 0.25), color: olive, pattern: MR_PAT_SLEEVE)
        part(&list, gun, SIMD3(0, 0, 4.75), SIMD3(0.5, 0.5, 0.5), color: dark, metal: 0.7)                     // muzzle brake
    }

    // jet palette (linear, from city-spec vehicles.fighter_jet.colors)
    static let fuselage = ArtCatalog.hexToLinear("#5C6670")
    static let belly = ArtCatalog.hexToLinear("#3E454D")
    static let intake = ArtCatalog.hexToLinear("#1B1F24")
    static let marking = ArtCatalog.hexToLinear("#E8E8E8")
    static let accent = ArtCatalog.hexToLinear("#FFB300")

    static func jet(_ j: FighterState, time: Float, into list: inout [EntityInstanceGPU]) {
        let base = MathUtil.translation(j.position) * MathUtil.rotationY(j.yaw)
            * MathUtil.rotationX(-j.pitch) * MathUtil.rotationZ(j.roll)
        let fm: (Float, Float, Float) = (0.65, 0.38, 0.35)
        // faceted fuselage (16 m): main body, spine, nose taper
        part(&list, base, SIMD3(0, 0, -0.5), SIMD3(1.75, 1.25, 10.0), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2)
        part(&list, base, SIMD3(0, 0.75, -1.0), SIMD3(1.0, 0.5, 7.0), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2)
        part(&list, base, SIMD3(0, -0.5, 0.5), SIMD3(1.5, 0.5, 6.0), color: belly, metal: 0.6, rough: 0.5)
        part(&list, base, SIMD3(0, 0, 5.25), SIMD3(1.25, 1.0, 1.5), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2)
        part(&list, base, SIMD3(0, -0.1, 6.5), SIMD3(0.75, 0.75, 1.0), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2)
        part(&list, base, SIMD3(0, -0.15, 7.5), SIMD3(0.5, 0.5, 1.0), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2)
        part(&list, base, SIMD3(0, -0.15, 8.1), SIMD3(0.25, 0.25, 0.5), color: marking, metal: 0.3)
        // gold canopy
        part(&list, base, SIMD3(0, 0.85, 4.0), SIMD3(0.75, 0.5, 2.5), color: SIMD3(0.4, 0.25, 0.05), metal: 0.9, rough: 0.08,
             reflect: 0.9, pattern: MR_PAT_CANOPY)
        // intakes
        for s in [Float(-1), Float(1)] {
            part(&list, base, SIMD3(1.1 * s, -0.25, 2.25), SIMD3(0.5, 0.75, 2.0), color: belly)
            part(&list, base, SIMD3(1.1 * s, -0.25, 3.3), SIMD3(0.5, 0.5, 0.25), color: intake, metal: 0.1, rough: 0.9)
        }
        // swept wings: 5 chord segments per side (span 10.5)
        for s in [Float(-1), Float(1)] {
            for k in 0..<5 {
                let kf = Float(k)
                let x = s * (1.25 + kf * 0.85)
                let chord = 4.5 - kf * 0.75
                let z = -0.5 - kf * 0.6
                part(&list, base, SIMD3(x, -0.1, z), SIMD3(0.85, 0.25, chord), color: fuselage, metal: fm.0, rough: fm.1, reflect: fm.2,
                     snapSize: false)
            }
            // wing marking + accent stripe
            part(&list, base, SIMD3(s * 3.4, 0.05, -1.6), SIMD3(0.75, 0.25, 0.5), color: marking, metal: 0.3, snapSize: false)
            part(&list, base, SIMD3(s * 2.2, 0.05, -1.4), SIMD3(0.5, 0.25, 0.25), color: accent, metal: 0.3, snapSize: false)
            // horizontal stabiliser
            part(&list, base, SIMD3(s * 1.75, -0.1, -5.25), SIMD3(1.75, 0.25, 1.75), color: fuselage, metal: fm.0, rough: fm.1,
                 reflect: fm.2, snapSize: false)
            // canted twin tails (27 deg outward)
            let cant = MathUtil.rotationZ(-s * 27 * .pi / 180)
            part(&list, base, SIMD3(s * 0.9, 1.4, -4.6), SIMD3(0.25, 2.25, 2.25), color: fuselage, metal: fm.0, rough: fm.1,
                 reflect: fm.2, local: cant)
            part(&list, base, SIMD3(s * 1.25, 2.3, -5.1), SIMD3(0.25, 0.5, 1.0), color: accent, metal: 0.3, local: cant)
            // twin nozzles
            part(&list, base, SIMD3(s * 0.5, 0, -6.0), SIMD3(0.75, 0.75, 1.0), color: SIMD3(0.04, 0.04, 0.045), metal: 0.85, rough: 0.3)
            // afterburner flame (length & intensity by throttle)
            if j.throttle > 0.05 {
                let len = 1.0 + 4.0 * j.throttle
                part(&list, base, SIMD3(s * 0.5, 0, -6.5 - len * 0.5), SIMD3(0.6, 0.6, len), color: .zero,
                     pattern: MR_PAT_FLAME, param: j.throttle, snapSize: false)
            }
        }
        // nav lights: port (left, +x) red, starboard (right, -x) green
        part(&list, base, SIMD3(5.25, -0.1, -2.5), SIMD3(0.25, 0.25, 0.25), color: .zero, pattern: MR_PAT_NAVLIGHT,
             emissive: SIMD3(3, 0.12, 0.12), param: 0)
        part(&list, base, SIMD3(-5.25, -0.1, -2.5), SIMD3(0.25, 0.25, 0.25), color: .zero, pattern: MR_PAT_NAVLIGHT,
             emissive: SIMD3(0.12, 3, 0.4), param: 0.5)
        // landing gear when on the ground
        if !j.airborne {
            for p in [SIMD3<Float>(0, -1.25, 5.0), SIMD3<Float>(1.25, -1.25, -1.5), SIMD3<Float>(-1.25, -1.25, -1.5)] {
                part(&list, base, p + SIMD3(0, 0.25, 0), SIMD3(0.25, 1.0, 0.25), color: steel)
                part(&list, base, p - SIMD3(0, 0.4, 0), SIMD3(0.25, 0.5, 0.5), color: rubber, pattern: MR_PAT_WHEEL)
            }
        }
    }

    /// Simple walker silhouette (shown when the player is in a vehicle and has left it parked? no —
    /// used for the third-person-less first-person mode only as a shadow proxy; kept tiny).
    static func c4(at p: SIMD3<Float>, blink: Bool, into list: inout [EntityInstanceGPU]) {
        part(&list, matrix_identity_float4x4, p, SIMD3(0.5, 0.25, 0.5), color: SIMD3(0.25, 0.22, 0.12), metal: 0.1, rough: 0.8)
        part(&list, matrix_identity_float4x4, p + SIMD3(0, 0.2, 0), SIMD3(0.25, 0.25, 0.25), color: .zero,
             pattern: MR_PAT_LENS, emissive: blink ? SIMD3(6, 0.2, 0.1) : SIMD3(0.4, 0.02, 0.01), snapSize: false)
    }

    /// Visible laser beam from `a` to `b` (emissive, pattern BEAM).
    static func beam(from a: SIMD3<Float>, to b: SIMD3<Float>, width: Float = 0.12, into list: inout [EntityInstanceGPU]) {
        let d = b - a
        let len = simd_length(d)
        guard len > 0.1 else { return }
        let dir = d / len
        let yaw = atan2(dir.x, dir.z)
        let pitch = asin(max(-1, min(1, dir.y)))
        let m = MathUtil.translation((a + b) * 0.5) * MathUtil.rotationY(yaw) * MathUtil.rotationX(-pitch)
            * MathUtil.scale(SIMD3(width, width, len))
        list.append(EntityInstanceGPU(model: m, color: SIMD4(0, 0, 0, 1), material: SIMD4(0, 1, 0, Float(MR_PAT_BEAM)),
                                      emissive: SIMD4(14, 1.2, 0.6, 0)))
    }

    /// Projectile body (rocket / missile / bomb / shell).
    static func projectile(at p: SIMD3<Float>, velocity v: SIMD3<Float>, size: SIMD3<Float>, color: SIMD3<Float>,
                           glow: SIMD3<Float>, into list: inout [EntityInstanceGPU]) {
        let len = simd_length(v)
        let dir = len > 1e-3 ? v / len : SIMD3<Float>(0, 0, 1)
        let yaw = atan2(dir.x, dir.z)
        let pitch = asin(max(-1, min(1, dir.y)))
        let m = MathUtil.translation(p) * MathUtil.rotationY(yaw) * MathUtil.rotationX(-pitch) * MathUtil.scale(size)
        let pat = simd_length(glow) > 0 ? MR_PAT_LENS : MR_PAT_PLAIN
        list.append(EntityInstanceGPU(model: m, color: SIMD4(color.x, color.y, color.z, 1), material: SIMD4(0.5, 0.5, 0.1, Float(pat)),
                                      emissive: SIMD4(glow.x, glow.y, glow.z, 0)))
    }
}
