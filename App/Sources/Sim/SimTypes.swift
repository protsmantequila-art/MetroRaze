import Foundation
#if canImport(simd)
import simd
#endif

// MARK: - Scenes / grid

/// Two scenes share ONE resident voxel grid (only the active scene is allocated).
enum SceneKind: Int, CaseIterable {
    case demolition = 1   // Scene 1 (default launch): 10 cm demolition field
    case city = 0         // Scene 2: 1 m metropolis

    var title: String { self == .demolition ? "DEMO FIELD 10cm" : "METROPOLIS 1m" }
}

/// Runtime grid description. Mirrored into FrameUniforms.gridDims / gridInfo for the shaders.
struct VoxelGridSpec: Equatable {
    var kind: SceneKind
    var sizeX: Int
    var sizeY: Int
    var sizeZ: Int
    var voxelSize: Float
    var groundTopM: Float
    /// Analytic water plane (metres); < -100 means "no water" (demolition field).
    var waterY: Float

    /// Top ground voxel row (city 4, demolition 9).
    var groundY: Int { Int((groundTopM / voxelSize).rounded()) - 1 }
    var voxelCount: Int { sizeX * sizeY * sizeZ }
    var sizeM: SIMD3<Float> { SIMD3<Float>(Float(sizeX), Float(sizeY), Float(sizeZ)) * voxelSize }
    var hasWater: Bool { waterY > -100 }
    var megabytes: Float { Float(voxelCount) / (1024 * 1024) }

    static let city = VoxelGridSpec(kind: .city, sizeX: Int(MR_CITY_X), sizeY: Int(MR_CITY_Y), sizeZ: Int(MR_CITY_Z),
                                    voxelSize: MR_CITY_VOXEL_M, groundTopM: 5.0, waterY: MR_WATER_Y)

    /// B tier 256 x 320 x 256 (20 MiB) / A tier 384 x 320 x 384 (45 MiB) at 0.10 m.
    static func demolition(highTier: Bool) -> VoxelGridSpec {
        VoxelGridSpec(kind: .demolition,
                      sizeX: highTier ? Int(MR_DEMO_X_HI) : Int(MR_DEMO_X),
                      sizeY: Int(MR_DEMO_Y),
                      sizeZ: highTier ? Int(MR_DEMO_Z_HI) : Int(MR_DEMO_Z),
                      voxelSize: MR_DEMO_VOXEL_M, groundTopM: MR_DEMO_GROUND_TOP_M, waterY: -1000)
    }

    /// A tier when the device reports >= 8 GB class memory (iOS reports ~7.5 GB for 8 GB parts)
    /// or runs an M-series SoC.
    static func useHighTier(physicalMemory: UInt64, isMSeries: Bool) -> Bool {
        return isMSeries || physicalMemory >= 7_500_000_000
    }
}

// MARK: - Quaternion (portable: no simd_quatf so the sim core also builds on Linux)

struct Quat: Equatable {
    var v: SIMD3<Float>
    var w: Float

    static let identity = Quat(v: .zero, w: 1)

    init(v: SIMD3<Float>, w: Float) { self.v = v; self.w = w }

    init(axis: SIMD3<Float>, angle: Float) {
        let l = simd_length(axis)
        let a = l > 1e-6 ? axis / l : SIMD3<Float>(0, 1, 0)
        v = a * sin(angle * 0.5)
        w = cos(angle * 0.5)
    }

    static func * (a: Quat, b: Quat) -> Quat {
        Quat(v: a.w * b.v + b.w * a.v + simd_cross(a.v, b.v), w: a.w * b.w - simd_dot(a.v, b.v))
    }

    var conjugate: Quat { Quat(v: -v, w: w) }

    var normalized: Quat {
        let n = sqrt(simd_dot(v, v) + w * w)
        return n > 1e-8 ? Quat(v: v / n, w: w / n) : .identity
    }

    func rotate(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let t = 2 * simd_cross(v, p)
        return p + w * t + simd_cross(v, t)
    }

    /// Integrate a world-space angular velocity over dt.
    func integrated(omega: SIMD3<Float>, dt: Float) -> Quat {
        let ang = simd_length(omega) * dt
        if ang < 1e-7 { return self }
        return (Quat(axis: omega, angle: ang) * self).normalized
    }

    /// Rotation angle (radians, 0..pi).
    var angle: Float { 2 * acos(min(1, abs(w))) }

    var axisX: SIMD3<Float> { rotate(SIMD3<Float>(1, 0, 0)) }
    var axisY: SIMD3<Float> { rotate(SIMD3<Float>(0, 1, 0)) }
    var axisZ: SIMD3<Float> { rotate(SIMD3<Float>(0, 0, 1)) }
}

// MARK: - Deterministic RNG (tests are reproducible)

struct SimRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func float() -> Float { Float(next() % 1_000_000) / 1_000_000 }
    mutating func range(_ a: Float, _ b: Float) -> Float { a + (b - a) * float() }
    mutating func int(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
    mutating func unitVector() -> SIMD3<Float> {
        for _ in 0..<8 {
            let v = SIMD3<Float>(range(-1, 1), range(-1, 1), range(-1, 1))
            let l = simd_length(v)
            if l > 0.05 && l <= 1 { return v / l }
        }
        return SIMD3<Float>(0, 1, 0)
    }
}

// MARK: - Sound / FX sinks (Renderer + AudioEngine on iOS, recorders in the Linux harness)

enum SFX: String, CaseIterable {
    case explosion, bigExplosion, hammer, rpg, cannon, mg, missile, bomb, beep, radio, switchMode, laser, impact, splash, debris, jet
    // v3.0 layered destruction audio
    case rumble, concreteCrack, steelGroan, glassBreak, glassRain, waterJet, spark, meteor, meteorWarn, nukeBeep
    case woodSnap, brickFall, collapse, quake, tornado, drumBlast
}

protocol SoundSink: AnyObject {
    /// 2D (UI / first-person) sound.
    func play(_ sfx: SFX, volume: Float)
    /// Positional sound: delayed by distance / 340 m/s, attenuated ~1/d (layered audio).
    func playAt(_ sfx: SFX, position: SIMD3<Float>, volume: Float)
    func playLaser()
    /// Sub-bass rumble bed (0..1), driven by collapse mass / quakes.
    func setRumble(_ level: Float)
}

protocol FXSink: AnyObject {
    var cameraPos: SIMD3<Float> { get }
    func emitExplosion(at p: SIMD3<Float>, power: Float)
    func emitImpactSpark(at p: SIMD3<Float>, normal: SIMD3<Float>)
    func emitDust(at p: SIMD3<Float>, size: Float)
    func emitSplash(at p: SIMD3<Float>, size: Float)
    func emitMuzzle(at p: SIMD3<Float>, direction: SIMD3<Float>, big: Bool)
    func emitTrail(at p: SIMD3<Float>, fire: Bool)
    func emitFire(at p: SIMD3<Float>, size: Float)
    func addLight(at p: SIMD3<Float>, color: SIMD3<Float>, intensity: Float, radius: Float)
    // v3.0
    func emitGlassShards(at p: SIMD3<Float>, normal: SIMD3<Float>, count: Int, spread: Float)
    func emitDustSurge(at p: SIMD3<Float>, radius: Float, speed: Float, count: Int)
    func emitSparks(at p: SIMD3<Float>, count: Int, speed: Float)
    func emitWaterJet(at p: SIMD3<Float>, direction: SIMD3<Float>, speed: Float, cone: Float, count: Int)
    func emitDebrisBits(at p: SIMD3<Float>, color: SIMD3<Float>, count: Int, speed: Float, size: Float)
    func emitFunnel(at base: SIMD3<Float>, radius: Float, count: Int)
    func emitSmoke(at p: SIMD3<Float>, size: Float, count: Int)
    func setVortex(base: SIMD3<Float>, strength: Float, coreRadius: Float, peak: Float, updraft: Float, height: Float)
}

// MARK: - Rotation-only trauma camera shake (GL-4): owned by the sim, applied by GameSession

final class CameraShake {
    private(set) var trauma: Float = 0
    /// Debug slider 0..2 (100% = 1).
    var scale: Float = 1
    private var t: Float = 0
    /// Current rotational offsets (radians): yaw, pitch, roll.
    private(set) var offset = SIMD3<Float>(0, 0, 0)
    let maxYaw: Float = 0.045
    let maxPitch: Float = 0.035
    let maxRoll: Float = 0.03

    func add(_ amount: Float) {
        trauma = min(1, trauma + max(0, amount) * scale)
    }

    /// Collapse / impact shake: scales with mass^(1/3) and falls off with distance.
    func addImpact(massKg: Float, distance: Float) {
        let m = pow(max(massKg, 1), 1.0 / 3.0)
        let k = m / 40 / (1 + max(distance, 0) / 12)
        add(min(0.8, k))
    }

    func update(dt: Float) {
        t += dt
        trauma = max(0, trauma - dt * 0.9)
        let s = trauma * trauma
        offset = SIMD3<Float>(
            maxYaw * s * CameraShake.noise(t * 23.0, 1.3),
            maxPitch * s * CameraShake.noise(t * 27.0, 7.1),
            maxRoll * s * CameraShake.noise(t * 19.0, 3.7))
    }

    func reset() { trauma = 0; offset = .zero }

    private static func noise(_ x: Float, _ seed: Float) -> Float {
        return sin(x + seed) * 0.6 + sin(x * 1.7 + seed * 2.3) * 0.4
    }
}

/// Null sinks (used by tests / when audio is unavailable).
final class NullSound: SoundSink {
    func play(_ sfx: SFX, volume: Float) {}
    func playAt(_ sfx: SFX, position: SIMD3<Float>, volume: Float) {}
    func playLaser() {}
    func setRumble(_ level: Float) {}
}

/// Render-facing box produced by the pure sim (GameSession converts these to EntityInstanceGPU).
struct SimEntity {
    var center: SIMD3<Float>
    var half: SIMD3<Float>
    var rot: Quat = .identity
    var color: SIMD3<Float>
    var emissive: Float = 0
    var pattern: Int32 = 0
    var metal: Float = 0
    var rough: Float = 0.8
    var alpha: Float = 1
}

/// Selectable tools (v3: STRIKE replaced by NUKE).
enum WeaponKind: Int, CaseIterable {
    case hammer = 0, c4, rpg, laser, nuke
    var title: String {
        switch self {
        case .hammer: return "HAMMER"
        case .c4: return "C4"
        case .rpg: return "RPG"
        case .laser: return "LASER"
        case .nuke: return "NUKE"
        }
    }
}

enum PlayerMode: Int, CaseIterable {
    case onFoot = 0
    case tank = 1
    case fighter = 2
    var title: String {
        switch self {
        case .onFoot: return "FOOT"
        case .tank: return "TANK"
        case .fighter: return "JET"
        }
    }
}
