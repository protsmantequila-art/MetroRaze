import Foundation
#if canImport(simd)
import simd
#endif

/// Box of a composite rigid body (body-local, relative to the centre of mass).
struct BodyPart {
    var center: SIMD3<Float>
    var half: SIMD3<Float>
    var mat: UInt8
    var voxels: Int
    var glass: Bool { VoxelWorld.isGlass(mat) }
}

/// Composite rigid body (big chunks fall INTACT; fracture again on impact after >= 0.5 s).
final class RigidBody {
    let id: Int
    var parts: [BodyPart]
    var pos: SIMD3<Float>
    var rot: Quat = .identity
    var vel = SIMD3<Float>(0, 0, 0)
    var omega = SIMD3<Float>(0, 0, 0)
    var mass: Float = 1
    var invInertia: Float = 1
    var localMin = SIMD3<Float>(0, 0, 0)
    var localMax = SIMD3<Float>(0, 0, 0)
    var samples: [SIMD3<Float>] = []
    var age: Float = 0
    var generation = 0
    var sleepTimer: Float = 0
    var impactCooldown: Float = 0
    var lastImpactSpeed: Float = 0
    var touching = false
    var kinematic = false
    var lifted = false              // caught by the tornado
    var tower = false               // came from the test tower (pancake loads)
    // telegraph tilt (kinematic hinge)
    var pivot = SIMD3<Float>(0, 0, 0)
    var hingeAxis = SIMD3<Float>(1, 0, 0)
    var basePos = SIMD3<Float>(0, 0, 0)
    var baseRot: Quat = .identity
    var tiltAngle: Float = 0
    var warningID = 0
    var members: [Int] = []
    var seed: Float = 0

    init(id: Int, parts: [BodyPart], pos: SIMD3<Float>) {
        self.id = id
        self.parts = parts
        self.pos = pos
        recomputeShape()
    }

    func recomputeShape() {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var m: Float = 0
        for p in parts {
            lo = pointwiseMin(lo, p.center - p.half)
            hi = pointwiseMax(hi, p.center + p.half)
            m += Float(p.voxels)
        }
        localMin = lo; localMax = hi
        let e = hi - lo
        let mm = max(mass, 1)
        invInertia = 1 / max(mm * (e.x * e.x + e.y * e.y + e.z * e.z) / 18, 1e-3)
        // 26 contact samples: corners, edge midpoints, face centres of the local AABB
        samples.removeAll(keepingCapacity: true)
        for ix in 0...2 { for iy in 0...2 { for iz in 0...2 {
            if ix == 1 && iy == 1 && iz == 1 { continue }
            let t = SIMD3<Float>(Float(ix), Float(iy), Float(iz)) * 0.5
            samples.append(lo + (hi - lo) * t)
        } } }
        _ = m
    }

    var radius: Float { simd_length(localMax - localMin) * 0.5 }

    /// Conservative world-space AABB of the rotated composite (for broadphase + watchdog).
    func worldAABB() -> (SIMD3<Float>, SIMD3<Float>) {
        let ax = rot.axisX, ay = rot.axisY, az = rot.axisZ
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in parts {
            let e = SIMD3<Float>(abs(ax.x * p.half.x) + abs(ay.x * p.half.y) + abs(az.x * p.half.z),
                                 abs(ax.y * p.half.x) + abs(ay.y * p.half.y) + abs(az.y * p.half.z),
                                 abs(ax.z * p.half.x) + abs(ay.z * p.half.y) + abs(az.z * p.half.z))
            let c = pos + rot.rotate(p.center)
            lo = pointwiseMin(lo, c - e)
            hi = pointwiseMax(hi, c + e)
        }
        return (lo, hi)
    }
    var voxelTotal: Int { parts.reduce(0) { $0 + $1.voxels } }

    func worldPoint(_ local: SIMD3<Float>) -> SIMD3<Float> { pos + rot.rotate(local) }
}

/// Unified rigid-body debris: tower storeys / members, city flood-fill clusters, tornado chunks.
///  * cap 256 bodies (overflow bakes immediately), <= 32 children per split;
///  * contacts against the voxel grid + analytic ground, impulse + friction, 120 Hz substeps;
///  * sleep (v < 0.2, w < 0.3 for 0.5 s) -> bake back into voxels (FIFO, <= 20k voxels / frame),
///    never destroyed by lifetime (old bodies are force-baked).
final class RigidBodySystem {
    let maxBodies = 256
    let maxChildrenPerSplit = 32
    let bakeBudgetPerFrame = 20_000
    let substep: Float = 1.0 / 120.0
    let restBeforeBake: Float = 12.0   // seconds a body must rest (touching) before baking
    private(set) var bodies: [RigidBody] = []
    private var nextID = 1
    private var accumulator: Float = 0
    private var rng = SimRandom(seed: 0xB0D1E5)
    var gravity = SIMD3<Float>(0, -9.81, 0)
    /// Debug: fine-fragment (GPU particle) budget 200..3000, dust scale 0..2.
    var debrisCap: Int = 1500
    var dustScale: Float = 1
    private(set) var fragmentsAlive: Float = 0
    /// Permanent rubble entities outside the grid (cannot bake): render-only boxes.
    private(set) var outsideRubble: [(SIMD3<Float>, Quat, SIMD3<Float>, UInt8)] = []
    let maxOutsideRubble = 600

    struct BakeJob {
        var center: SIMD3<Float>
        var rot: Quat
        var half: SIMD3<Float>
        var mat: UInt8
        var target: Int
    }
    private var bakeQueue: [BakeJob] = []
    private var bakeHead = 0
    private(set) var bakedVoxels = 0
    private(set) var bakedJobs = 0
    private(set) var splitCount = 0
    private(set) var impactCount = 0
    private(set) var overflowBakes = 0
    /// Weighted deposit of baked rubble (for the collapse-sector test): sum(pos * n), sum(n).
    var depositSum = SIMD3<Float>(0, 0, 0)
    var depositCount: Float = 0
    var depositFilter: ((SIMD3<Float>) -> Bool)?

    /// Hooks (set by SimCore).
    var onImpact: ((RigidBody, SIMD3<Float>, Float) -> Void)?       // body, point, speed
    var windField: ((SIMD3<Float>) -> SIMD3<Float>)?
    var groundAccel: SIMD3<Float> = .zero                            // earthquake ground motion

    var activeCount: Int { bodies.count }
    var pendingBakeJobs: Int { bakeQueue.count - bakeHead }
    var dynamicCount: Int { bodies.filter { !$0.kinematic }.count }

    func reset() {
        bodies.removeAll()
        bakeQueue.removeAll(); bakeHead = 0
        outsideRubble.removeAll()
        fragmentsAlive = 0
        depositSum = .zero; depositCount = 0
        bakedVoxels = 0; bakedJobs = 0; splitCount = 0; impactCount = 0; overflowBakes = 0
    }

    // MARK: - Creation

    /// Build a body from blueprint parts (tower). Removes their voxels from the world.
    /// `original` collects (index, raw) for an exact restore if a telegraph is cancelled.
    /// P0-2: optional cell-ownership filter. When a member job carves its part boxes out of the
/// grid, overlapping boxes of NEIGHBOURING live members (beam/column joints, re-voxelise cells
/// wider than the actual voxels) used to be destroyed silently. The filter keeps cells that are
/// still owned by a live member outside this job.
func makeBody(fromParts parts: [TowerPart], world: VoxelWorld, original: inout [(Int32, UInt8)], voxelFilter: ((SIMD3<Int>) -> Bool)? = nil) -> RigidBody? {
        var boxes: [(SIMD3<Float>, SIMD3<Float>, UInt8, Int)] = []   // world center, half, mat, voxels
        let s = world.s
        for part in parts {
            var n = 0
            var counts: [UInt8: Int] = [:]
            let lo = pointwiseMax(part.minC, SIMD3(0, 0, 0))
            let hi = pointwiseMin(part.maxC, SIMD3(world.sizeX - 1, world.sizeY - 1, world.sizeZ - 1))
            if hi.x < lo.x || hi.y < lo.y || hi.z < lo.z { continue }
            for z in lo.z...hi.z { for y in lo.y...hi.y {
                let base = world.index(0, y, z)
                for x in lo.x...hi.x {
                    guard voxelFilter?(SIMD3(x, y, z)) ?? true else { continue }
                    let v = world.voxels[base + x]
                    if v != 0 { n += 1; counts[v & UInt8(MR_MAT_MASK), default: 0] += 1 }
                }
            } }
            if n == 0 { continue }
            let vol = part.volumeCells
            let dominant = counts.max { $0.value < $1.value }?.key ?? part.mat
            if Float(n) >= Float(vol) * 0.8 || vol < 64 {
                let c = (SIMD3<Float>(Float(lo.x + hi.x + 1), Float(lo.y + hi.y + 1), Float(lo.z + hi.z + 1)) * 0.5) * s
                let h = SIMD3<Float>(Float(hi.x - lo.x + 1), Float(hi.y - lo.y + 1), Float(hi.z - lo.z + 1)) * 0.5 * s
                boxes.append((c, h, dominant, n))
            } else {
                // damaged part: re-voxelise into coarse cells that are at least half full
                let ext = hi &- lo &+ 1
                let cell = max(2, Int(ceil(cbrt(Float(vol) / 24))))
                for cz in stride(from: lo.z, through: hi.z, by: cell) {
                    for cy in stride(from: lo.y, through: hi.y, by: cell) {
                        for cx in stride(from: lo.x, through: hi.x, by: cell) {
                            let ex = min(cx + cell - 1, hi.x), ey = min(cy + cell - 1, hi.y), ez = min(cz + cell - 1, hi.z)
                            let k = world.countMaterials(x0: cx, y0: cy, z0: cz, x1: ex, y1: ey, z1: ez) { _ in true }
                            let cv = (ex - cx + 1) * (ey - cy + 1) * (ez - cz + 1)
                            if k * 2 < cv { continue }
                            let c = SIMD3<Float>(Float(cx + ex + 1), Float(cy + ey + 1), Float(cz + ez + 1)) * 0.5 * s
                            let h = SIMD3<Float>(Float(ex - cx + 1), Float(ey - cy + 1), Float(ez - cz + 1)) * 0.5 * s
                            boxes.append((c, h, dominant, k))
                        }
                    }
                }
                _ = ext
            }
            // remove the voxels (journaled) and remember the originals
            for z in lo.z...hi.z { for y in lo.y...hi.y { for x in lo.x...hi.x {
                guard voxelFilter?(SIMD3(x, y, z)) ?? true else { continue }
                let i = world.index(x, y, z)
                let v = world.voxels[i]
                if v != 0 {
                    original.append((Int32(i), v))
                    world.setVoxel(x, y, z, 0)
                }
            } } }
        }
        return makeBody(boxes: boxes, world: world)
    }

    /// Build a body from a detached voxel cluster (city flood fill). Removes the voxels.
    func makeBody(fromCells cells: [Int], world: VoxelWorld) -> RigidBody? {
        guard !cells.isEmpty else { return nil }
        var lo = SIMD3<Int>(Int.max, Int.max, Int.max), hi = SIMD3<Int>(Int.min, Int.min, Int.min)
        for i in cells { let c = world.coords(of: i); lo = pointwiseMin(lo, c); hi = pointwiseMax(hi, c) }
        let ext = hi &- lo &+ 1
        let vol = ext.x * ext.y * ext.z
        let cell = max(1, Int(ceil(cbrt(Float(vol) / 48))))
        var grid: [Int: (Int, [UInt8: Int])] = [:]
        for i in cells {
            let c = world.coords(of: i)
            let g = (c &- lo) / cell
            let key = (g.z * 4096 + g.y) * 4096 + g.x
            var e = grid[key] ?? (0, [:])
            e.0 += 1
            e.1[world.get(c.x, c.y, c.z), default: 0] += 1
            grid[key] = e
        }
        let s = world.s
        var boxes: [(SIMD3<Float>, SIMD3<Float>, UInt8, Int)] = []
        for (key, e) in grid {
            let gx = key % 4096, gy = (key / 4096) % 4096, gz = key / (4096 * 4096)
            let mn = lo &+ SIMD3(gx, gy, gz) &* cell
            let mx = pointwiseMin(mn &+ cell &- 1, hi)
            let cv = (mx.x - mn.x + 1) * (mx.y - mn.y + 1) * (mx.z - mn.z + 1)
            if e.0 * 4 < cv && cell > 1 { continue }   // sparse cells become fine fragments
            let mat = e.1.max { $0.value < $1.value }?.key ?? UInt8(MR_MAT_CONCRETE)
            let c = SIMD3<Float>(Float(mn.x + mx.x + 1), Float(mn.y + mx.y + 1), Float(mn.z + mx.z + 1)) * 0.5 * s
            let h = SIMD3<Float>(Float(mx.x - mn.x + 1), Float(mx.y - mn.y + 1), Float(mx.z - mn.z + 1)) * 0.5 * s
            boxes.append((c, h, mat, e.0))
        }
        for i in cells {
            let c = world.coords(of: i)
            world.setVoxel(c.x, c.y, c.z, 0)
        }
        return makeBody(boxes: boxes, world: world)
    }

    /// Small loose chunk (tornado pickup / torn hanging chunk).
    func makeChunk(at p: SIMD3<Float>, half: SIMD3<Float>, mat: UInt8, voxels: Int, world: VoxelWorld) -> RigidBody? {
        return makeBody(boxes: [(p, half, mat, voxels)], world: world)
    }

    private func makeBody(boxes: [(SIMD3<Float>, SIMD3<Float>, UInt8, Int)], world: VoxelWorld) -> RigidBody? {
        guard !boxes.isEmpty else { return nil }
        let v3 = world.s * world.s * world.s
        var com = SIMD3<Float>(0, 0, 0)
        var mass: Float = 0
        for b in boxes {
            let m = Float(b.3) * v3 * ArtCatalog.density(b.2)
            com += b.0 * m
            mass += m
        }
        com /= max(mass, 1e-3)
        var parts = boxes.map { BodyPart(center: $0.0 - com, half: $0.1, mat: $0.2, voxels: $0.3) }
        parts.sort { ($0.half.x * $0.half.y * $0.half.z) > ($1.half.x * $1.half.y * $1.half.z) }
        let body = RigidBody(id: nextID, parts: parts, pos: com)
        nextID += 1
        body.mass = max(mass, 0.5)
        body.recomputeShape()
        body.seed = rng.float()
        if bodies.count >= maxBodies {
            // P0-2: baking the NEW body straight back at its spawn position wrote floating
            // voxels mid-air. Evict the oldest SETTLED dynamic body instead (it bakes on the
            // ground it rests on); the new body keeps falling normally.
            if let victim = bodies.first(where: { !$0.kinematic && $0.touching })
                ?? bodies.first(where: { !$0.kinematic && $0.pos.y < world.groundTopM + 0.5 }) {
                overflowBakes += 1
                enqueueBake(victim, world: world)
                remove(victim)
            } else if bodies.contains(where: { !$0.kinematic }) {
                // no settled victim: reject the creation (caller re-queues next frame)
                overflowBakes += 1
                return nil
            } else {
                // pathological: only kinematic telegraph bodies remain — bake the new one
                overflowBakes += 1
                enqueueBake(body, world: world)
                return nil
            }
        }
        bodies.append(body)
        return body
    }

    // MARK: - Kinematic telegraph tilt

    func setKinematicTilt(_ b: RigidBody, pivot: SIMD3<Float>, axis: SIMD3<Float>, warning: Int) {
        b.kinematic = true
        b.pivot = pivot
        b.hingeAxis = simd_normalize(axis)
        b.basePos = b.pos
        b.baseRot = b.rot
        b.tiltAngle = 0
        b.warningID = warning
    }

    func applyTilt(_ b: RigidBody, angle: Float) {
        let q = Quat(axis: b.hingeAxis, angle: angle)
        b.tiltAngle = angle
        b.rot = (q * b.baseRot).normalized
        b.pos = b.pivot + q.rotate(b.basePos - b.pivot)
    }

    /// Telegraph expired with failure: hinge bodies become dynamic, keeping the hinge rotation rate.
    func releaseKinematic(warning: Int, angularSpeed: Float) {
        for b in bodies where b.kinematic && b.warningID == warning {
            b.kinematic = false
            b.omega = b.hingeAxis * angularSpeed
            b.vel = simd_cross(b.omega, b.pos - b.pivot)
            b.age = 0
        }
    }

    func bodies(forWarning id: Int) -> [RigidBody] { bodies.filter { $0.warningID == id && $0.kinematic } }

    func remove(_ b: RigidBody) { bodies.removeAll { $0 === b } }

    // MARK: - Simulation

    func update(dt: Float, world: VoxelWorld, fx: FXSink?) {
        accumulator += dt
        var steps = 0
        while accumulator >= substep && steps < 8 {
            accumulator -= substep
            steps += 1
            step(substep, world: world, fx: fx)
        }
        if steps == 8 { accumulator = 0 }
        fragmentsAlive *= exp(-dt / 2.5)
    }

    private func step(_ h: Float, world: VoxelWorld, fx: FXSink?) {
        var toSplit: [RigidBody] = []
        var toBake: [RigidBody] = []
        var toRemove: [RigidBody] = []
        for b in bodies {
            if b.kinematic { continue }
            b.age += h
            b.impactCooldown = max(0, b.impactCooldown - h)
            var a = gravity
            if let wf = windField {
                let w = wf(b.pos)
                if simd_length_squared(w) > 0.01 {
                    // drag toward the wind velocity, stronger for small bodies (tornado lift)
                    let k = min(6, 40 / max(pow(b.mass, 0.33), 1))
                    a += (w - b.vel) * k * 0.15
                }
            }
            b.vel += a * h
            if b.touching && simd_length_squared(groundAccel) > 0 { b.vel += groundAccel * h }
            // P0-CCD: clamp terminal velocity so per-substep displacement stays under half a
            // voxel (0.05 m at 1/120 s substep, 0.1 m voxels). Without it small fragments
            // tunnel straight through the rubble pile: contact samples miss, `touching` never
            // sets, nothing ever bakes, and the watchdog waits forever for a "slow" body.
            let v2 = simd_length_squared(b.vel)
            if v2 > 36.0 { b.vel *= 6.0 / v2.squareRoot() }
            b.pos += b.vel * h
            b.rot = b.rot.integrated(omega: b.omega, dt: h)
            b.omega *= exp(-0.05 * h)
            // contacts
            var maxImpact: Float = 0
            var impactPoint = b.pos
            var touching = false
            var correction = SIMD3<Float>(0, 0, 0)
            let invM = 1 / b.mass
            for sl in b.samples {
                let r = b.rot.rotate(sl)
                let p = b.pos + r
                guard let (n, depth) = contact(p, world: world) else { continue }
                touching = true
                let vp = b.vel + simd_cross(b.omega, r)
                let vn = simd_dot(vp, n)
                if vn < 0 {
                    if -vn > maxImpact { maxImpact = -vn; impactPoint = p }
                    let rn = simd_cross(r, n)
                    let k = invM + simd_dot(rn, rn) * b.invInertia
                    let e: Float = -vn > 3 ? 0.12 : 0.02
                    let j = -(1 + e) * vn / k
                    b.vel += n * (j * invM)
                    b.omega += rn * (j * b.invInertia)
                    let vp2 = b.vel + simd_cross(b.omega, r)
                    let vt = vp2 - n * simd_dot(vp2, n)
                    let vtl = simd_length(vt)
                    if vtl > 1e-4 {
                        let t = vt / vtl
                        let rt = simd_cross(r, t)
                        let kt = invM + simd_dot(rt, rt) * b.invInertia
                        let jt = min(0.7 * j, vtl / kt)
                        b.vel -= t * (jt * invM)
                        b.omega -= rt * (jt * b.invInertia)
                    }
                }
                let corr = n * (depth * 0.6)
                correction = SIMD3<Float>(abs(corr.x) > abs(correction.x) ? corr.x : correction.x,
                                          abs(corr.y) > abs(correction.y) ? corr.y : correction.y,
                                          abs(corr.z) > abs(correction.z) ? corr.z : correction.z)
            }
            b.pos += correction
            b.touching = touching
            if touching {
                b.omega *= exp(-2.0 * h)
                b.vel.x *= exp(-0.8 * h); b.vel.z *= exp(-0.8 * h)
            }
            if maxImpact > 2.0 && b.impactCooldown <= 0 {
                b.impactCooldown = 0.25
                b.lastImpactSpeed = maxImpact
                impactCount += 1
                onImpact?(b, impactPoint, maxImpact)
                if b.parts.contains(where: { $0.glass }) { shatterGlassParts(b, fx: fx) }
                if b.age >= 0.5 && maxImpact > 3.0 && b.generation < 3 && (b.parts.count > 1 || maxPartExtent(b) > 0.5) {
                    toSplit.append(b)
                    continue
                }
            }
            // out of the world
            if world.spec.hasWater && b.pos.y < world.waterY - 4 {
                fx?.emitSplash(at: SIMD3(b.pos.x, world.waterY, b.pos.z), size: min(6, b.radius))
                toRemove.append(b)
                continue
            }
            if b.pos.y < -50 { toRemove.append(b); continue }
            // sleep -> bake
            if touching && simd_length(b.vel) < 0.2 && simd_length(b.omega) < 0.3 {
                b.sleepTimer += h
            } else {
                b.sleepTimer = 0
            }
            // P0-4 + P0-#8: never bake an untouched (falling/stuck) body, and do not bake
            // bodies that just came to rest - chunks must stay as rigid bodies for a visible
            // while (stacking, later stages) before merging into the voxel grid.
            if touching && b.sleepTimer >= restBeforeBake { toBake.append(b) }
        }
        for b in toSplit { split(b, world: world, fx: fx) }
        for b in toBake { enqueueBake(b, world: world); remove(b) }
        for b in toRemove { remove(b) }
        resolveBodyContacts()
    }

    /// P0-6: minimal dynamic body-body contact (AABB overlap, axis of least penetration).
    /// Without this, falling chunks passed through each other and "stacked" rubble sank into
    /// one flat layer; chunks resting on other chunks now touch, slow down and sleep properly.
    private func resolveBodyContacts() {
        let n = bodies.count
        guard n > 1 else { return }
        var mins: [SIMD3<Float>] = []
        var maxs: [SIMD3<Float>] = []
        mins.reserveCapacity(n); maxs.reserveCapacity(n)
        for b in bodies {
            let (lo, hi) = b.worldAABB()
            mins.append(lo); maxs.append(hi)
        }
        for i in 0..<n {
            let a = bodies[i]
            if a.kinematic { continue }
            let amn = mins[i], amx = maxs[i]
            for j in (i + 1)..<n {
                let b = bodies[j]
                if b.kinematic { continue }
                if simd_length(a.pos - b.pos) > a.radius + b.radius { continue }
                let ox = min(amx.x, maxs[j].x) - max(amn.x, mins[j].x)
                if ox <= 0 { continue }
                let oy = min(amx.y, maxs[j].y) - max(amn.y, mins[j].y)
                if oy <= 0 { continue }
                let oz = min(amx.z, maxs[j].z) - max(amn.z, mins[j].z)
                if oz <= 0 { continue }
                // push direction for a (away from b) along the axis of least penetration
                let n3: SIMD3<Float>
                let depth: Float
                if oy <= ox && oy <= oz {
                    n3 = SIMD3(0, a.pos.y >= b.pos.y ? 1 : -1, 0); depth = oy
                } else if ox <= oz {
                    n3 = SIMD3(a.pos.x >= b.pos.x ? 1 : -1, 0, 0); depth = ox
                } else {
                    n3 = SIMD3(0, 0, a.pos.z >= b.pos.z ? 1 : -1); depth = oz
                }
                let wa = b.mass / (a.mass + b.mass), wb = a.mass / (a.mass + b.mass)
                a.pos += n3 * (depth * 0.6 * wa)
                b.pos -= n3 * (depth * 0.6 * wb)
                // refresh the moving AABBs roughly (cheap: shift by the correction)
                if abs(n3.x) > 0.5 { mins[i].x += depth * 0.6 * wa; maxs[i].x += depth * 0.6 * wa; mins[j].x -= depth * 0.6 * wb; maxs[j].x -= depth * 0.6 * wb }
                else if abs(n3.y) > 0.5 { mins[i].y += depth * 0.6 * wa; maxs[i].y += depth * 0.6 * wa; mins[j].y -= depth * 0.6 * wb; maxs[j].y -= depth * 0.6 * wb }
                else { mins[i].z += depth * 0.6 * wa; maxs[i].z += depth * 0.6 * wa; mins[j].z -= depth * 0.6 * wb; maxs[j].z -= depth * 0.6 * wb }
                let vrel = a.vel - b.vel
                let vn = simd_dot(vrel, n3)
                if vn < 0 {
                    let jimp = -1.05 * vn / (1 / a.mass + 1 / b.mass)
                    a.vel += n3 * (jimp / a.mass)
                    b.vel -= n3 * (jimp / b.mass)
                }
                if abs(n3.y) > 0.5 {
                    a.touching = true; b.touching = true
                    a.vel.x *= exp(-0.8 / 120); a.vel.z *= exp(-0.8 / 120)
                    b.vel.x *= exp(-0.8 / 120); b.vel.z *= exp(-0.8 / 120)
                }
            }
        }
    }

    private func maxPartExtent(_ b: RigidBody) -> Float {
        b.parts.reduce(0) { max($0, max($1.half.x, max($1.half.y, $1.half.z))) }
    }

    /// Contact normal + penetration depth at a world point (voxels, analytic field ground).
    private func contact(_ p: SIMD3<Float>, world: VoxelWorld) -> (SIMD3<Float>, Float)? {
        let s = world.s
        let c = world.cell(at: p)
        if !world.inBounds(c.x, c.y, c.z) {
            if !world.spec.hasWater && p.y < world.groundTopM {
                return (SIMD3<Float>(0, 1, 0), world.groundTopM - p.y)
            }
            return nil
        }
        guard world.voxels[world.index(c.x, c.y, c.z)] != 0 else { return nil }
        if !world.isSolid(c.x, c.y + 1, c.z) {
            return (SIMD3<Float>(0, 1, 0), (Float(c.y + 1) * s - p.y))
        }
        // side faces: choose the open neighbour with the smallest penetration
        var best: (SIMD3<Float>, Float)? = nil
        let local = p / s - SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
        let cands: [(SIMD3<Int>, SIMD3<Float>, Float)] = [
            (SIMD3(1, 0, 0), SIMD3(1, 0, 0), (1 - local.x) * s), (SIMD3(-1, 0, 0), SIMD3(-1, 0, 0), local.x * s),
            (SIMD3(0, 0, 1), SIMD3(0, 0, 1), (1 - local.z) * s), (SIMD3(0, 0, -1), SIMD3(0, 0, -1), local.z * s),
        ]
        for (d, n, depth) in cands where !world.isSolid(c.x + d.x, c.y, c.z + d.z) {
            if best == nil || depth < best!.1 { best = (n, depth) }
        }
        return best ?? (SIMD3<Float>(0, 1, 0), s)
    }

    private func shatterGlassParts(_ b: RigidBody, fx: FXSink?) {
        var keep: [BodyPart] = []
        for p in b.parts {
            if p.glass {
                // GL-7: falling glass becomes shards / glass rain, never re-baked as pane glass
                let wp = b.worldPoint(p.center)
                fx?.emitGlassShards(at: wp, normal: SIMD3(0, 1, 0), count: min(160, max(12, p.voxels / 3)), spread: max(p.half.x, max(p.half.y, p.half.z)))
            } else {
                keep.append(p)
            }
        }
        if keep.count != b.parts.count {
            b.parts = keep
            if keep.isEmpty { b.sleepTimer = 10 } else { b.recomputeShape() }
        }
    }

    /// Fracture on impact: clusters of parts (gen 0), single parts (gen 1), halves of big parts (gen 2+).
    func split(_ b: RigidBody, world: VoxelWorld, fx: FXSink?) {
        guard !b.parts.isEmpty else { remove(b); return }
        splitCount += 1
        var groups: [[BodyPart]] = []
        let ext = b.localMax - b.localMin
        if b.parts.count > maxChildrenPerSplit || (b.generation == 0 && b.parts.count > 4) {
            let cell = max(1.2, max(ext.x, max(ext.y, ext.z)) / 4)
            var map: [Int: [BodyPart]] = [:]
            for p in b.parts {
                let g = SIMD3<Int>(Int(floor((p.center.x - b.localMin.x) / cell)), Int(floor((p.center.y - b.localMin.y) / cell)), Int(floor((p.center.z - b.localMin.z) / cell)))
                map[(g.z * 64 + g.y) * 64 + g.x, default: []].append(p)
            }
            groups = Array(map.values)
            groups.sort { $0.count > $1.count }
            while groups.count > maxChildrenPerSplit {
                let last = groups.removeLast()
                groups[groups.count - 1].append(contentsOf: last)
            }
        } else if b.parts.count > 1 {
            groups = b.parts.map { [$0] }
        } else {
            // single big part: halve along its longest axis (slab panels -> pieces)
            let p = b.parts[0]
            let ax = (p.half.x >= p.half.y && p.half.x >= p.half.z) ? 0 : (p.half.y >= p.half.z ? 1 : 2)
            var h = p.half; h[ax] *= 0.5
            var o = SIMD3<Float>(0, 0, 0); o[ax] = h[ax]
            let n = p.voxels / 2
            groups = [[BodyPart(center: p.center - o, half: h, mat: p.mat, voxels: n)],
                      [BodyPart(center: p.center + o, half: h, mat: p.mat, voxels: p.voxels - n)]]
        }
        remove(b)
        let s = world.s
        for g in groups {
            // world-space boxes for the child, then rebuild COM-relative
            let boxes = g.map { (b.worldPoint($0.center), $0.half, $0.mat, $0.voxels) }
            guard let child = makeBodyRotated(boxes: boxes, rot: b.rot, world: world) else { continue }
            let r = child.pos - b.pos
            child.vel = b.vel + simd_cross(b.omega, r) + rng.unitVector() * rng.range(0.4, 1.8) * (1 + s)
            child.vel.y = max(child.vel.y, -2) * 0.4 + abs(rng.range(0, 1.2))
            child.omega = b.omega * 0.5 + rng.unitVector() * rng.range(0.5, 3.0)
            child.generation = b.generation + 1
            child.tower = b.tower
            child.age = 0
        }
        // fine fragments -> GPU particles (budgeted by the debris cap)
        let want = Int(min(Float(b.voxelTotal) / 40, 400))
        let room = max(0, debrisCap - Int(fragmentsAlive))
        let n = min(want, room)
        if n > 0 {
            fragmentsAlive += Float(n)
            let col = SIMD3<Float>(0.32, 0.31, 0.29)
            fx?.emitDebrisBits(at: b.pos, color: col, count: n, speed: 3.5, size: s * 0.8)
        }
    }

    private func makeBodyRotated(boxes: [(SIMD3<Float>, SIMD3<Float>, UInt8, Int)], rot: Quat, world: VoxelWorld) -> RigidBody? {
        guard !boxes.isEmpty else { return nil }
        let v3 = world.s * world.s * world.s
        var com = SIMD3<Float>(0, 0, 0)
        var mass: Float = 0
        for b in boxes {
            let m = Float(b.3) * v3 * ArtCatalog.density(b.2)
            com += b.0 * m; mass += m
        }
        com /= max(mass, 1e-3)
        let inv = rot.conjugate
        let parts = boxes.map { BodyPart(center: inv.rotate($0.0 - com), half: $0.1, mat: $0.2, voxels: $0.3) }
        let body = RigidBody(id: nextID, parts: parts, pos: com)
        nextID += 1
        body.rot = rot
        body.mass = max(mass, 0.5)
        body.recomputeShape()
        body.seed = rng.float()
        if bodies.count >= maxBodies {
            // P0-2: same eviction policy as makeBody (never bake at spawn mid-air)
            if let victim = bodies.first(where: { !$0.kinematic && $0.touching })
                ?? bodies.first(where: { !$0.kinematic && $0.pos.y < world.groundTopM + 0.5 }) {
                overflowBakes += 1
                enqueueBake(victim, world: world)
                remove(victim)
            } else if bodies.contains(where: { !$0.kinematic }) {
                overflowBakes += 1
                return nil
            } else {
                overflowBakes += 1
                enqueueBake(body, world: world)
                return nil
            }
        }
        bodies.append(body)
        return body
    }

    // MARK: - Baking (settled rubble becomes permanent voxels)

    func enqueueBake(_ b: RigidBody, world: VoxelWorld) {
        for p in b.parts {
            guard let mat = ArtCatalog.rubbleMaterial(for: p.mat) else { continue }   // GL-7
            let c = b.worldPoint(p.center)
            let g = world.cell(at: c)
            if g.x < 0 || g.z < 0 || g.x >= world.sizeX || g.z >= world.sizeZ {
                if outsideRubble.count < maxOutsideRubble { outsideRubble.append((c, b.rot, p.half, mat)) }
                continue
            }
            bakeQueue.append(BakeJob(center: c, rot: b.rot, half: p.half, mat: mat, target: p.voxels))
        }
    }

    /// Bake queued rubble, at most `budget` voxels per call (FIFO).
    @discardableResult
    func processBakes(world: VoxelWorld, budget: Int? = nil) -> Int {
        var left = budget ?? bakeBudgetPerFrame
        var placed = 0
        while left > 0 && bakeHead < bakeQueue.count {
            let job = bakeQueue[bakeHead]
            bakeHead += 1
            let n = bake(job, world: world)
            placed += n
            left -= max(n, 1)
            bakedJobs += 1
        }
        if bakeHead >= bakeQueue.count { bakeQueue.removeAll(keepingCapacity: true); bakeHead = 0 }
        bakedVoxels += placed
        return placed
    }

    private func bake(_ job: BakeJob, world: VoxelWorld) -> Int {
        let s = world.s
        let inv = job.rot.conjugate
        let ax = job.rot.axisX * job.half.x, ay = job.rot.axisY * job.half.y, az = job.rot.axisZ * job.half.z
        let ext = SIMD3<Float>(abs(ax.x) + abs(ay.x) + abs(az.x), abs(ax.y) + abs(ay.y) + abs(az.y), abs(ax.z) + abs(ay.z) + abs(az.z))
        let lo = world.cell(at: job.center - ext), hi = world.cell(at: job.center + ext)
        let x0 = max(0, lo.x), x1 = min(world.sizeX - 1, hi.x)
        let y0 = max(world.groundY + 1, lo.y), y1 = min(world.sizeY - 1, hi.y)
        let z0 = max(0, lo.z), z1 = min(world.sizeZ - 1, hi.z)
        if x0 > x1 || z0 > z1 { return 0 }
        let target = max(1, job.target)
        var placed = 0
        let inflate = s * 0.5
        let hh = job.half + inflate
        let clear = world.keepClear
        var ylo = y0
        if ylo > y1 { ylo = y1 }
        outer: for y in ylo...max(ylo, y1) {
            for z in z0...z1 {
                for x in x0...x1 {
                    if placed >= target { break outer }
                    let pc = (SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5) * s
                    let l = inv.rotate(pc - job.center)
                    if abs(l.x) > hh.x || abs(l.y) > hh.y || abs(l.z) > hh.z { continue }
                    // find a free cell at or just above (piles settle on top of each other)
                    var yy = y
                    while yy < min(world.sizeY, y + 6) && world.isSolid(x, yy, z) { yy += 1 }
                    if yy >= world.sizeY || world.isSolid(x, yy, z) { continue }
                    let wp = (SIMD3<Float>(Float(x), Float(yy), Float(z)) + 0.5) * s
                    var blocked = false
                    for (cmn, cmx) in clear where wp.x >= cmn.x && wp.y >= cmn.y && wp.z >= cmn.z && wp.x <= cmx.x && wp.y <= cmx.y && wp.z <= cmx.z {
                        blocked = true; break
                    }
                    if blocked { continue }
                    let crack = UInt8(rng.int(4))
                    let raw = job.mat == UInt8(MR_MAT_RUBBLE) || job.mat == UInt8(MR_MAT_BRICK_LOOSE) ? (job.mat | (crack << UInt8(MR_CRACK_SHIFT))) : job.mat
                    world.setRaw(index: world.index(x, yy, z), raw)
                    placed += 1
                    if let f = depositFilter, f(wp) { depositSum += wp; depositCount += 1 }
                }
            }
        }
        return placed
    }

    // MARK: - Watchdog hooks (P0-5)

    /// Force-fracture a stuck body regardless of impact conditions.
    func forceShatter(_ b: RigidBody, world: VoxelWorld, fx: FXSink?) {
        guard !b.parts.isEmpty else { remove(b); return }
        b.age = max(b.age, 0.5)
        b.generation = max(b.generation, 0)
        b.lastImpactSpeed = 9.9
        split(b, world: world, fx: fx)
    }

    /// Remove a tiny stuck fragment outright (the watchdog converts it to GPU debris).
    func forceRemove(_ b: RigidBody) { remove(b) }

    /// Bake everything immediately (tests / reset of a finished replay).
    func flushAll(world: VoxelWorld) {
        for b in bodies where !b.kinematic { enqueueBake(b, world: world) }
        bodies.removeAll { !$0.kinematic }
        while pendingBakeJobs > 0 { processBakes(world: world, budget: 1_000_000) }
    }
}
