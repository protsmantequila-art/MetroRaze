import Foundation
#if canImport(simd)
import simd
#endif

/// Bent rebar with hanging, swaying concrete chunks (10 cm detail).
/// Each hanger is a damped spherical pendulum (damping 0.35, max swing 25 deg) at the end of
/// a bent bar; it tears off (becomes a rigid body) when its speed exceeds 3.5 m/s after its
/// random hold time (0.4..1.2 s after a disturbance), or after a strong nearby blast.
final class RebarFX {
    struct Hanger {
        var anchor: SIMD3<Float>
        var bend: SIMD3<Float>       // knee of the bent bar (world)
        var length: Float
        var theta = SIMD2<Float>(0, 0)   // swing angles about x / z
        var omega = SIMD2<Float>(0, 0)
        var chunkHalf: SIMD3<Float>
        var mat: UInt8
        var holdTime: Float
        var age: Float = 0
        var torn = false
        var bars: Int
    }
    let maxHangers = 256
    let damping: Float = 0.35
    let maxSwing: Float = 25 * .pi / 180
    let tearSpeed: Float = 3.5
    private(set) var hangers: [Hanger] = []
    private(set) var tornCount = 0
    private var rng = SimRandom(seed: 0xBE4D)

    func reset() { hangers.removeAll(); tornCount = 0 }

    /// Spawn 1..n hangers dangling from a broken member end face (`at`, outward `dir`).
    func spawn(at p: SIMD3<Float>, outward dir: SIMD3<Float>, count: Int, voxelSize s: Float) {
        for _ in 0..<count {
            if hangers.count >= maxHangers { hangers.removeFirst() }
            let jitter = SIMD3<Float>(rng.range(-1, 1), rng.range(-0.3, 0.3), rng.range(-1, 1)) * (s * 2)
            let a = p + jitter
            let d = simd_length(dir) > 1e-3 ? simd_normalize(dir) : SIMD3<Float>(1, 0, 0)
            let bend = a + d * rng.range(0.15, 0.4) + SIMD3(0, -rng.range(0.05, 0.2), 0)
            let len = rng.range(0.4, 1.1)
            let cs = rng.range(1.5, 3.5) * s
            let h = Hanger(anchor: a, bend: bend, length: len,
                           theta: SIMD2(rng.range(-0.25, 0.25), rng.range(-0.25, 0.25)),
                           omega: SIMD2(rng.range(-1.5, 1.5), rng.range(-1.5, 1.5)),
                           chunkHalf: SIMD3(cs, cs * rng.range(0.6, 1.1), cs * rng.range(0.7, 1.2)),
                           mat: UInt8(MR_MAT_CONC_CORE), holdTime: rng.range(0.4, 1.2), bars: 1 + rng.int(3))
            hangers.append(h)
        }
    }

    func chunkPosition(_ h: Hanger) -> SIMD3<Float> {
        let dx = sin(h.theta.x) * h.length, dz = sin(h.theta.y) * h.length
        let dy = -sqrt(max(0.01, h.length * h.length - dx * dx - dz * dz))
        return h.bend + SIMD3(dx, dy, dz)
    }

    /// Disturb hangers near a blast / impact (adds angular velocity).
    func disturb(at p: SIMD3<Float>, strength: Float, radius: Float) {
        for i in hangers.indices {
            let d = simd_distance(hangers[i].bend, p)
            if d > radius { continue }
            let k = strength * (1 - d / radius)
            let dir = hangers[i].bend - p
            hangers[i].omega += SIMD2(dir.z, -dir.x) * 0 + SIMD2(rng.range(-1, 1), rng.range(-1, 1)) * k
            hangers[i].age = 0
        }
    }

    /// Returns chunks that tore off (spawned as rigid bodies by the caller).
    func update(dt: Float, groundShake: Float) -> [(SIMD3<Float>, SIMD3<Float>, UInt8, SIMD3<Float>)] {
        var torn: [(SIMD3<Float>, SIMD3<Float>, UInt8, SIMD3<Float>)] = []
        let g: Float = 9.81
        for i in hangers.indices {
            var h = hangers[i]
            h.age += dt
            let w2 = g / max(h.length, 0.1)
            var acc = -w2 * SIMD2(sin(h.theta.x), sin(h.theta.y)) - damping * h.omega
            if groundShake > 0 { acc += SIMD2(rng.range(-1, 1), rng.range(-1, 1)) * groundShake * 6 }
            h.omega += acc * dt
            h.theta += h.omega * dt
            // bent bar limits the swing (inelastic stop at 25 deg)
            for a in 0..<2 where abs(h.theta[a]) > maxSwing {
                h.theta[a] = h.theta[a] > 0 ? maxSwing : -maxSwing
                h.omega[a] *= -0.3
            }
            let speed = simd_length(h.omega) * h.length
            if !h.torn && h.age >= h.holdTime && speed > tearSpeed {
                h.torn = true
                tornCount += 1
                let v = SIMD3<Float>(h.omega.x, 0, h.omega.y) * h.length
                torn.append((chunkPosition(h), h.chunkHalf, h.mat, v))
            }
            hangers[i] = h
        }
        hangers.removeAll { $0.torn }
        return torn
    }

    /// Hangers whose anchor lost its concrete (stump fell / was blasted) drop immediately.
    func detachUnanchored(isAnchored: (SIMD3<Float>) -> Bool) -> [(SIMD3<Float>, SIMD3<Float>, UInt8, SIMD3<Float>)] {
        var out: [(SIMD3<Float>, SIMD3<Float>, UInt8, SIMD3<Float>)] = []
        for i in hangers.indices where !hangers[i].torn && !isAnchored(hangers[i].anchor) {
            hangers[i].torn = true
            tornCount += 1
            out.append((chunkPosition(hangers[i]), hangers[i].chunkHalf, hangers[i].mat, SIMD3<Float>(hangers[i].omega.x, 0, hangers[i].omega.y) * hangers[i].length))
        }
        hangers.removeAll { $0.torn }
        return out
    }

    /// Bars (thin boxes) + chunks for rendering.
    func entities() -> [SimEntity] {
        var out: [SimEntity] = []
        let steel = SIMD3<Float>(0.36, 0.30, 0.25)
        for h in hangers {
            let c = chunkPosition(h)
            for k in 0..<h.bars {
                let off = SIMD3<Float>(Float(k) - Float(h.bars - 1) * 0.5, 0, 0) * 0.03
                out.append(Self.bar(from: h.anchor + off, to: h.bend + off, color: steel))
                out.append(Self.bar(from: h.bend + off, to: c + off + SIMD3(0, h.chunkHalf.y, 0), color: steel))
            }
            let rot = Quat(axis: SIMD3(1, 0, 0), angle: h.theta.y) * Quat(axis: SIMD3(0, 0, 1), angle: -h.theta.x)
            out.append(SimEntity(center: c, half: h.chunkHalf, rot: rot, color: SIMD3(0.55, 0.54, 0.50), pattern: Int32(MR_PAT_CONCRETE)))
        }
        return out
    }

    static func bar(from a: SIMD3<Float>, to b: SIMD3<Float>, color: SIMD3<Float>) -> SimEntity {
        let d = b - a
        let len = max(simd_length(d), 0.01)
        let dir = d / len
        // rotate +Y onto dir
        let up = SIMD3<Float>(0, 1, 0)
        let axis = simd_cross(up, dir)
        let al = simd_length(axis)
        let ang = acos(max(-1, min(1, simd_dot(up, dir))))
        let rot = al > 1e-5 ? Quat(axis: axis / al, angle: ang) : (dir.y < 0 ? Quat(axis: SIMD3(1, 0, 0), angle: .pi) : .identity)
        return SimEntity(center: (a + b) * 0.5, half: SIMD3(0.008, len * 0.5, 0.008), rot: rot, color: color,
                         pattern: Int32(MR_PAT_REBAR), metal: 0.8, rough: 0.55)
    }
}

/// Pane registry / overpressure: shatters pane glass around a blast with a d/340 s delay
/// (meteor shockwave, nukes, drum blasts). At most 4000 pending pane seeds.
final class PaneRegistry {
    struct Pending { var cell: SIMD3<Int>; var normal: SIMD3<Float>; var time: Float }
    let maxPending = 4000
    private(set) var pending: [Pending] = []
    private(set) var shatteredPanes = 0
    private(set) var shatteredVoxels = 0
    private var clock: Float = 0

    func reset() { pending.removeAll(); shatteredPanes = 0; shatteredVoxels = 0 }

    /// Scan pane glass within `radius` m of `p` (per 4^3 brick: one seed) and schedule shatters.
    func shockwave(at p: SIMD3<Float>, radius: Float, world: VoxelWorld, now: Float) {
        clock = now
        let s = world.s
        let lo = world.cell(at: p - SIMD3(repeating: radius)), hi = world.cell(at: p + SIMD3(repeating: radius))
        let b = world.brick
        let r2 = radius * radius
        var seeds = 0
        var bz = max(0, lo.z) / b * b
        while bz <= min(world.sizeZ - 1, hi.z) {
            var by = max(world.groundY + 1, lo.y) / b * b
            while by <= min(world.sizeY - 1, hi.y) {
                var bx = max(0, lo.x) / b * b
                while bx <= min(world.sizeX - 1, hi.x) {
                    defer { bx += b }
                    if !world.brickOccupied(bx, by, bz) { continue }
                    let bc = (SIMD3<Float>(Float(bx), Float(by), Float(bz)) + Float(b) * 0.5) * s
                    let d2 = simd_length_squared(bc - p)
                    if d2 > r2 { continue }
                    // first pane voxel in the brick
                    var found: SIMD3<Int>? = nil
                    scan: for z in bz..<min(bz + b, world.sizeZ) { for y in by..<min(by + b, world.sizeY) { for x in bx..<min(bx + b, world.sizeX) {
                        if VoxelWorld.isPaneGlass(world.get(x, y, z)) { found = SIMD3(x, y, z); break scan }
                    } } }
                    guard let c = found else { continue }
                    if pending.count >= maxPending { return }
                    // pane normal = thin axis of the local glass
                    let gx = world.isPaneGlass(c.x + 1, c.y, c.z) || world.isPaneGlass(c.x - 1, c.y, c.z)
                    let gz = world.isPaneGlass(c.x, c.y, c.z + 1) || world.isPaneGlass(c.x, c.y, c.z - 1)
                    let n: SIMD3<Float> = (gx && !gz) ? SIMD3(0, 0, 1) : (gz && !gx ? SIMD3(1, 0, 0) : SIMD3(0, 0, 1))
                    pending.append(Pending(cell: c, normal: n, time: now + sqrt(d2) / 340))
                    seeds += 1
                }
                by += b
            }
            bz += b
        }
        _ = seeds
    }

    /// Fire due shatters. Returns world positions of shattered panes (for shard FX / sound).
    func update(now: Float, world: VoxelWorld) -> [(SIMD3<Float>, SIMD3<Float>, Int)] {
        clock = now
        var out: [(SIMD3<Float>, SIMD3<Float>, Int)] = []
        var keep: [Pending] = []
        let paneR = world.spec.kind == .city ? 3 : 14
        for p in pending {
            if p.time <= now {
                let cells = world.shatterGlass(cell: p.cell, normal: p.normal, radius: paneR, limit: world.spec.kind == .city ? 60 : 400)
                if !cells.isEmpty {
                    shatteredPanes += 1
                    shatteredVoxels += cells.count
                    out.append((world.center(of: p.cell), p.normal, cells.count))
                }
            } else {
                keep.append(p)
            }
        }
        pending = keep
        return out
    }
}

extension VoxelWorld {
    @inline(__always) func isPaneGlass(_ x: Int, _ y: Int, _ z: Int) -> Bool { VoxelWorld.isPaneGlass(get(x, y, z)) }
}
