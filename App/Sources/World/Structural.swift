import Foundation
import simd

/// Structural integrity: after voxels are destroyed, flood-fills (6-connected) from the solid
/// neighbours of the removed cells. A component that cannot reach the ground layer (y <= MR_GROUND_Y)
/// is detached and handed to the debris system (v1-audit P1 collapse physics).
final class StructuralSolver {
    /// Components larger than this are assumed anchored (bounded cost per frame).
    let maxCluster = 70_000
    /// Rough per-frame visit budget.
    let frameBudget = 140_000

    private var seeds: [Int] = []
    private var seedSet = Set<Int>()
    private var anchoredCache = Set<Int>()

    var pendingSeedCount: Int { seeds.count }

    func collectSeeds(world: VoxelWorld) {
        let removed = world.removedSinceLastCheck
        if removed.isEmpty { return }
        world.removedSinceLastCheck.removeAll(keepingCapacity: true)
        anchoredCache.removeAll(keepingCapacity: true)   // the world changed: cached anchors may be stale
        let X = world.sizeX, Y = world.sizeY
        let XY = X * Y
        for i in removed.suffix(30_000) {
            let c = world.coords(of: i)
            let nbs: [(Int, Int, Int, Int)] = [(1, 0, 0, 1), (-1, 0, 0, -1), (0, 1, 0, X), (0, -1, 0, -X), (0, 0, 1, XY), (0, 0, -1, -XY)]
            for (dx, dy, dz, off) in nbs {
                let x = c.x + dx, y = c.y + dy, z = c.z + dz
                if y <= world.groundY || !world.inBounds(x, y, z) { continue }
                let j = i + off
                if world.voxels[j] == 0 { continue }
                if seedSet.insert(j).inserted { seeds.append(j) }
            }
        }
        if seeds.count > 40_000 {
            // pathological: keep the most recent seeds only
            let keep = Array(seeds.suffix(40_000))
            seeds = keep
            seedSet = Set(keep)
        }
    }

    /// Returns detached clusters (lists of voxel indices), at most a few per frame.
    func step(world: VoxelWorld) -> [[Int]] {
        collectSeeds(world: world)
        var budget = frameBudget
        var out: [[Int]] = []
        let X = world.sizeX, Y = world.sizeY, Z = world.sizeZ
        let XY = X * Y
        let gy = world.groundY
        var claimed = Set<Int>()   // cells already returned this step (removed by the caller afterwards)
        while budget > 0, let seed = seeds.popLast() {
            seedSet.remove(seed)
            if world.voxels[seed] == 0 || anchoredCache.contains(seed) || claimed.contains(seed) { continue }
            var visited = Set<Int>()
            visited.reserveCapacity(1024)
            var stack: [Int] = [seed]
            visited.insert(seed)
            var anchored = false
            while let i = stack.popLast() {
                let x = i % X
                let t = i / X
                let y = t % Y
                let z = t / Y
                if y <= gy { anchored = true; break }
                if anchoredCache.contains(i) { anchored = true; break }
                if visited.count > maxCluster { anchored = true; break }
                // push order: up, sideways, down LAST so the DFS dives toward the ground first
                if y + 1 < Y { let j = i + X; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if x + 1 < X { let j = i + 1; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if x > 0 { let j = i - 1; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if z + 1 < Z { let j = i + XY; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if z > 0 { let j = i - XY; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if y > 0 { let j = i - X; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
            }
            budget -= visited.count
            if anchored {
                if visited.count < 200_000 { anchoredCache.formUnion(visited) }
            } else {
                out.append(Array(visited))
                claimed.formUnion(visited)
                for j in visited { seedSet.remove(j) }
            }
            if out.count >= 3 { break }
        }
        if seeds.isEmpty { anchoredCache.removeAll(keepingCapacity: true) }
        return out
    }
}

struct DebrisChunk {
    var position: SIMD3<Float>
    var velocity: SIMD3<Float>
    var rotation: SIMD3<Float>
    var angularVelocity: SIMD3<Float>
    var size: Float
    var material: UInt8
    var color: SIMD3<Float>
    var mass: Int
    var age: Float
    var seed: Float
}

/// Falling debris chunks from detached clusters; on landing they become rubble voxels.
final class DebrisSystem {
    let maxActive = 700
    private(set) var chunks: [DebrisChunk] = []

    struct Impact { let position: SIMD3<Float>; let size: Float; let water: Bool }

    /// Removes the cluster from the world and spawns ≤ 250 chunks for it. Returns the cluster centre.
    @discardableResult
    func spawnCluster(_ cells: [Int], world: VoxelWorld) -> SIMD3<Float>? {
        guard !cells.isEmpty else { return nil }
        var lo = SIMD3<Int>(Int.max, Int.max, Int.max), hi = SIMD3<Int>(Int.min, Int.min, Int.min)
        var sum = SIMD3<Float>(0, 0, 0)
        for i in cells {
            let c = world.coords(of: i)
            lo = pointwiseMin(lo, c); hi = pointwiseMax(hi, c)
            sum += SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
        }
        let center = sum / Float(cells.count) + SIMD3<Float>(repeating: 0.5)
        let room = max(0, maxActive - chunks.count)
        let target = min(250, max(1, room))
        var s = 1
        var groups: [Int: (count: Int, hist: [UInt8: Int])] = [:]
        while true {
            groups.removeAll(keepingCapacity: true)
            for i in cells {
                let c = world.coords(of: i)
                let key = ((c.z / s) * 4096 + (c.y / s)) * 4096 + (c.x / s)
                var g = groups[key] ?? (0, [:])
                g.count += 1
                if g.hist.count < 6 || g.hist[world.voxels[i]] != nil { g.hist[world.voxels[i], default: 0] += 1 }
                groups[key] = g
            }
            if groups.count <= target || s >= 8 { break }
            s += 1
        }
        // remove the voxels (not counted as fresh collapse seeds)
        let before = world.removedSinceLastCheck.count
        for i in cells {
            let c = world.coords(of: i)
            world.setVoxel(c.x, c.y, c.z, 0)
        }
        if world.removedSinceLastCheck.count > before {
            world.removedSinceLastCheck.removeLast(world.removedSinceLastCheck.count - before)
        }
        if room == 0 { return center }
        var spawned = 0
        for (key, g) in groups {
            if spawned >= target { break }
            let gx = key % 4096, gy = (key / 4096) % 4096, gz = key / (4096 * 4096)
            let mat = g.hist.max(by: { $0.value < $1.value })?.key ?? UInt8(MR_MAT_CONCRETE)
            let fill = Float(g.count) / Float(s * s * s)
            let size = Float(s) * max(0.55, cbrt(fill))
            let pos = SIMD3<Float>(Float(gx * s), Float(gy * s), Float(gz * s)) + SIMD3<Float>(repeating: Float(s) * 0.5)
            var outward = pos - center
            outward.y = 0
            let ol = simd_length(outward)
            let push = ol > 1e-3 ? outward / ol * Float.random(in: 0.5...2.5) : .zero
            chunks.append(DebrisChunk(
                position: pos,
                velocity: push + SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -0.5...1.5), Float.random(in: -1...1)),
                rotation: .zero,
                angularVelocity: SIMD3<Float>(Float.random(in: -2...2), Float.random(in: -2...2), Float.random(in: -2...2)),
                size: size, material: mat, color: world.art.albedo(for: mat), mass: g.count, age: 0,
                seed: Float.random(in: 0...100)))
            spawned += 1
        }
        return center
    }

    /// Integrates chunks; landed chunks are written back as rubble. Returns impacts for FX/audio.
    func update(dt: Float, world: VoxelWorld) -> [Impact] {
        var impacts: [Impact] = []
        var keep: [DebrisChunk] = []
        keep.reserveCapacity(chunks.count)
        for var c in chunks {
            c.age += dt
            c.velocity.y -= 9.8 * dt
            c.velocity *= (1 - 0.05 * dt)
            c.position += c.velocity * dt
            c.rotation += c.angularVelocity * dt
            let bottom = c.position.y - c.size * 0.5
            let ix = Int(floor(c.position.x)), iz = Int(floor(c.position.z))
            let below = Int(floor(bottom))
            var landed = false
            var inWater = false
            if world.isWaterColumn(ix, iz) && bottom <= world.waterY && world.get(ix, world.groundY, iz) == 0 {
                landed = true; inWater = true
            } else if bottom <= 0.5 || world.isSolid(ix, below, iz)
                        || world.isSolid(ix, Int(floor(c.position.y)), iz) || c.age > 12 {
                landed = true
            }
            if !landed {
                // out of the grid: just drop it
                if c.position.x < -50 || c.position.z < -50 || c.position.x > 562 || c.position.z > 562 { continue }
                keep.append(c)
                continue
            }
            if inWater {
                impacts.append(Impact(position: SIMD3(c.position.x, world.waterY, c.position.z), size: c.size, water: true))
                continue
            }
            // rubble: a small pile on top of the landing column
            let s = max(1, min(3, Int(c.size.rounded())))
            let top = Int(world.groundHeight(x: c.position.x, z: c.position.z, fromY: c.position.y + 1))
            let x0 = ix - s / 2, z0 = iz - s / 2
            for dz in 0..<s {
                for dx in 0..<s {
                    let x = x0 + dx, z = z0 + dz
                    let h = Int(world.groundHeight(x: Float(x) + 0.5, z: Float(z) + 0.5, fromY: Float(top + 2)))
                    let y = max(h, 1)
                    if y >= world.sizeY || world.isSolid(x, y, z) { continue }
                    if abs(y - top) > 3 { continue }
                    let r = Float.random(in: 0...1)
                    let m: UInt8 = r < 0.5 ? c.material : (r < 0.75 ? UInt8(MR_MAT_SCORCH) : UInt8(MR_MAT_CONCRETE))
                    world.setVoxel(x, y, z, m)
                }
            }
            if c.size >= 2.5 && simd_length(c.velocity) > 8 {
                _ = world.digSphere(center: SIMD3(c.position.x, Float(top), c.position.z), radius: min(c.size * 0.6, 2.5),
                                    damage: 40 * c.size, scorch: false)
            }
            impacts.append(Impact(position: SIMD3(c.position.x, Float(top), c.position.z), size: c.size, water: false))
        }
        chunks = keep
        return impacts
    }

    func appendEntities(into list: inout [EntityInstanceGPU], limit: Int) {
        for c in chunks {
            if list.count >= limit { return }
            let m = MathUtil.translation(c.position)
                * MathUtil.rotationY(c.rotation.y) * MathUtil.rotationX(c.rotation.x) * MathUtil.rotationZ(c.rotation.z)
                * MathUtil.scale(SIMD3<Float>(repeating: c.size * 0.96))
            list.append(EntityInstanceGPU(
                model: m,
                color: SIMD4<Float>(c.color.x, c.color.y, c.color.z, 1),
                material: SIMD4<Float>(0, 0.85, 0.05, Float(MR_PAT_DEBRIS)),
                emissive: SIMD4<Float>(0, 0, 0, c.seed)))
        }
    }

    var activeCount: Int { chunks.count }
}
