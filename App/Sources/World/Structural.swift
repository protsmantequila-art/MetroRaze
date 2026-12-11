import Foundation
import simd

/// Structural integrity: after voxels are destroyed, flood-fills (6-connected) from the solid
/// neighbours of the removed cells. A component that cannot reach the ground layer (y <= MR_GROUND_Y)
/// is detached and handed to the rigid-body system (v3: RigidBodySystem.makeBody(fromCells:)).
final class StructuralSolver {
    /// Components larger than this are assumed anchored (bounded cost per frame).
    /// v3: 70k cells in the 1 m city, 20k cells in the 10 cm demolition field
    /// (the tower itself is handled by MemberGraph; the flood fill only catches loose pieces).
    let maxCluster: Int

    init(maxCluster: Int = 70_000) { self.maxCluster = maxCluster }

    func reset() {
        seeds.removeAll(); seedSet.removeAll(); anchoredCache.removeAll()
    }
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
