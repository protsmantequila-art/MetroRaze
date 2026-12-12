import Foundation
#if canImport(simd)
import simd
#endif

/// Structural integrity: after voxels are destroyed, flood-fills (6-connected) from the solid
/// neighbours of the removed cells. A component that cannot reach the ground layer (y <= MR_GROUND_Y)
/// is detached and handed to the rigid-body system (v3: RigidBodySystem.makeBody(fromCells:)).
///
/// P0 hardening (stage 0):
///  * Seeds also come from ADDED voxels (baked rubble, telegraph-cancel restores), so a bake that
///    leaves voxels unsupported mid-air is re-checked and converted into a falling body.
///  * The old "bigger than maxCluster => anchored" shortcut is replaced by a bounded
///    column-sampling ground check: if any sampled column of the oversized component still
///    reaches the ground, it is anchored; otherwise it is detached. Unverified oversized
///    components are never cached as anchored.
final class StructuralSolver {
    /// Components larger than this run the sampled column check instead of an unlimited DFS.
    /// v3: 70k cells in the 1 m city, 20k cells in the 10 cm demolition field
    /// (the tower itself is handled by MemberGraph; the flood fill only catches loose pieces).
    let maxCluster: Int

    /// Columns sampled when an oversized component is checked (bounded cost per event).
    let maxSampledColumns = 256
    /// Distinct columns recorded during a DFS before we stop adding more.
    let maxTrackedColumns = 8192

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

    /// Explicit seeding (watchdog, bake bookkeeping, tests): re-check the structure around
    /// these cell indices.
    func seedAround(_ indices: [Int], world: VoxelWorld) {
        guard !indices.isEmpty else { return }
        seedFromCells(indices, world: world)
        anchoredCache.removeAll(keepingCapacity: true)
    }

    private func seedFromCells(_ cells: [Int], world: VoxelWorld, includeSelf: Bool = false) {
        let X = world.sizeX, Y = world.sizeY
        let XY = X * Y
        for i in cells {
            // P0-9f: a freshly BAKED voxel that landed with only corner contact has no solid
            // 6-neighbours, so neighbour-seeding alone would never seed it and it would sit
            // unsupported forever. Added cells must seed THEMSELVES as well.
            if includeSelf, world.voxels[i] != 0, world.coords(of: i).y > world.groundY,
               seedSet.insert(i).inserted { seeds.append(i) }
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
        // P0-9b: no seed-window cap here either. Trimming to the "most recent" seeds starved
        // exactly the same way the journal windows did during mass collapses. The seed queue is
        // deduplicated via seedSet and drained under `frameBudget`, so pending seeds just wait
        // a frame or two instead of being silently dropped.
    }

    func collectSeeds(world: VoxelWorld) {
        let removed = world.removedSinceLastCheck
        let added = world.addedSinceCheck
        if removed.isEmpty && added.isEmpty { return }
        world.removedSinceLastCheck.removeAll(keepingCapacity: true)
        world.addedSinceCheck.removeAll(keepingCapacity: true)
        // P0-9c: evict only cache entries ADJACENT to removals. Nuking the whole cache whenever
        // the journals were non-empty (which is almost every frame during a collapse, because
        // baked debris writes voxels) made every seed re-flood the entire rubble pile and the
        // per-frame budget could not even drain one seed. Additions can only create new support
        // paths, so they never invalidate an anchor; a removal can only break paths that run
        // through one of its 6 neighbours, so evicting those is sufficient.
        if !removed.isEmpty && !anchoredCache.isEmpty {
            // A removal can sever support paths ANYWHERE in the components that ran through it
            // (not only the 6 adjacent cells), so the only sound invalidation is a full clear.
            // This is bounded and cheap now: the first flood of the frame rebuilds the cache for
            // its region, later seeds skip via cache, and frameBudget caps the total cost.
            anchoredCache.removeAll(keepingCapacity: true)
        }
        // P0-9: consume the FULL change journals. The old `suffix(30_000)` window silently
        // dropped seeds during heavy collapses (a single body job can destroy >200k voxels in
        // one frame), leaving wall slivers and debris that nothing ever re-checked -- frozen
        // mid-air forever. Seed collection is cheap (6 lookups per cell); the flood-fill budget
        // below is what bounds the per-frame cost.
        if !removed.isEmpty { seedFromCells(removed, world: world) }
        // P0-4: added voxels (bakes / restores) seed themselves and their solid neighbours so a
        // floating bake is caught by the next step.
        if !added.isEmpty { seedFromCells(added, world: world, includeSelf: true) }
    }

    /// Walk straight down a column until air or the ground layer. Returns true when the ground
    /// layer is reached (a support path in that column).
    private func columnReachesGround(from i: Int, world: VoxelWorld, X: Int, gy: Int) -> Bool {
        var j = i
        let Y = world.sizeY
        // vertical index layout: i = (z * Y + y) * X + x
        var y = (j / X) % Y
        while y > gy {
            let below = j - X
            if below < 0 { return false }
            if world.voxels[below] == 0 { return false }
            j = below
            y -= 1
        }
        return true
    }

    /// Returns detached clusters (lists of voxel indices), at most a few per frame.
    // P0 diagnostics (read from tests / debug export)
    public private(set) var lastPops = 0
    public private(set) var lastCachedSkips = 0
    public private(set) var lastFloodCells = 0
    public private(set) var lastDetachedCount = 0

    func step(world: VoxelWorld) -> [[Int]] {
        collectSeeds(world: world)
        lastPops = 0; lastCachedSkips = 0; lastFloodCells = 0; lastDetachedCount = 0
        var budget = frameBudget
        // P0-9d: the detach cap must throttle FLOODING, not queue draining. The old
        // `break` after 3 clusters left the rest of the seed queue (hundreds of thousands of
        // cached/free seeds plus older floating slivers) starved behind the newest churn.
        var detachBudget = 96
        var carry: [Int] = []
        var out: [[Int]] = []
        let X = world.sizeX, Y = world.sizeY, Z = world.sizeZ
        let XY = X * Y
        let gy = world.groundY
        var claimed = Set<Int>()   // cells already returned this step (removed by the caller afterwards)
        while budget > 0 {
            // P0-9d: the detach cap throttles FLOODING, not queue draining. The old
            // `break` after 3 clusters starved hundreds of thousands of cached/free seeds
            // behind the newest churn. Once the detach cap is hit we keep popping FREE
            // (cached/air) seeds and re-queue the first floodable one untouched.
            guard let seed = seeds.popLast() else { break }
            seedSet.remove(seed)
            lastPops += 1
            if world.voxels[seed] == 0 || anchoredCache.contains(seed) || claimed.contains(seed) { lastCachedSkips += 1; continue }
            if detachBudget <= 0 { carry.append(seed); continue }   // deferred, costs nothing
            var visited = Set<Int>()
            visited.reserveCapacity(1024)
            var stack: [Int] = [seed]
            visited.insert(seed)
            var anchored = false
            var capped = false
            var columns: [Int: Int] = [:]   // columnKey -> any visited cell in that column
            while let i = stack.popLast() {
                let x = i % X
                let t = i / X
                let y = t % Y
                let z = t / Y
                if y <= gy { anchored = true; break }
                if anchoredCache.contains(i) { anchored = true; break }
                if visited.count > maxCluster { capped = true; break }
                // push order: up, sideways, down LAST so the DFS dives toward the ground first
                if y + 1 < Y { let j = i + X; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if x + 1 < X { let j = i + 1; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if x > 0 { let j = i - 1; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if z + 1 < Z { let j = i + XY; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if z > 0 { let j = i - XY; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if y > 0 { let j = i - X; if world.voxels[j] != 0 && visited.insert(j).inserted { stack.append(j) } }
                if columns.count < maxTrackedColumns {
                    let key = (z << 20) | x
                    if columns[key] == nil { columns[key] = i }
                }
            }
            budget -= visited.count
            lastFloodCells += visited.count
            if anchored {
                if visited.count < 200_000 { anchoredCache.formUnion(visited) }
            } else if capped {
                // P0-3: oversized component. Verify with a bounded column-sample instead of
                // assuming it is anchored. If ANY sampled column still reaches the ground the
                // component stands; if none does, it is floating and must fall.
                var grounded = false
                var sampled = 0
                for (_, cell) in columns {
                    if sampled >= maxSampledColumns { break }
                    sampled += 1
                    if columnReachesGround(from: cell, world: world, X: X, gy: gy) { grounded = true; break }
                }
                if grounded {
                    // P0-9e: cache grounded oversized components. Re-flooding a 20k-cell rubble
                    // pile for every deferred seed starved the queue; invalidation is handled
                    // by eviction-on-removal in collectSeeds.
                    anchoredCache.formUnion(visited)
                } else {
                    out.append(Array(visited))
                    claimed.formUnion(visited)
                    for j in visited { seedSet.remove(j) }
                }
            } else {
                out.append(Array(visited))
                claimed.formUnion(visited)
                for j in visited { seedSet.remove(j) }
            }
            lastDetachedCount += 1
            detachBudget -= 1
        }
        if !carry.isEmpty { seeds.append(contentsOf: carry) }   // retried first next frame
        return out
    }
}
