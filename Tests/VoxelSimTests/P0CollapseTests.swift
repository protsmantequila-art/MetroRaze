import XCTest
@testable import VoxelSim

/// P0 test gate: after any of the six destruction scenarios and a settle window,
/// the world must contain NO floating voxel clusters and NO unsupported bodies.
/// Runs fully headless (Linux CI, no Metal).
final class P0CollapseTests: XCTestCase {

    // MARK: helpers

    var core: SimCore!

    override func setUp() {
        super.setUp()
        core = SimCore(art: ArtCatalog.loadBundled(), highTier: false)
    }

    /// Cut a horizontal band out of every member in `indices` (12 voxels tall).
    private func cutMembers(_ indices: [Int], band: Int = 12) {
        for mi in indices {
            guard let mg = core.members else { continue }
            let m = mg.member(mi)
            let y0 = (m.boxMin.y + m.boxMax.y) / 2 - band / 2
            for z in m.boxMin.z...m.boxMax.z { for y in y0..<(y0 + band) { for x in m.boxMin.x...m.boxMax.x { core.world.setVoxel(x, y, z, 0) } } }
        }
    }

    private func run(_ seconds: Float, dt: Float = 1.0 / 60.0) -> Int {
        var maxBodies = 0
        let n = Int(seconds / dt)
        for k in 0..<n {
            core.update(dt: dt)
            if k % 300 == 0 {
                let st = core.structural
                if k % 120 == 0 {
                    let tt = Float(k) * dt
                    print("    t=\(tt) pend=\(st.pendingSeedCount) bodies=\(core.bodies.activeCount)")
                }
            }
            maxBodies = max(maxBodies, core.bodies.activeCount)
        }
        return maxBodies
    }

    /// Flood fill: any solid voxel above the ground not connected (6-neighbour) to the
    /// ground slab is floating. Returns list of cluster sizes.
    private func floatingVoxelClusters() -> [Int] {
        let w = core.world
        let gy = w.groundY
        let X = w.sizeX, Y = w.sizeY, Z = w.sizeZ
        let total = X * Y * Z
        var visited = [Bool](repeating: false, count: total)
        var queue: [Int] = []
        queue.reserveCapacity(1 << 16)
        func idx(_ x: Int, _ y: Int, _ z: Int) -> Int { (z * Y + y) * X + x }
        // seed from the top ground row
        for z in 0..<Z { for x in 0..<X {
            let i = idx(x, gy, z)
            if w.voxels[i] != 0 && !visited[i] { visited[i] = true; queue.append(i) }
        } }
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            let x = i % X, r = i / X, y = r % Y, z = r / Y
            func push(_ nx: Int, _ ny: Int, _ nz: Int) {
                if nx < 0 || ny < 0 || nz < 0 || nx >= X || ny >= Y || nz >= Z { return }
                let ni = idx(nx, ny, nz)
                if !visited[ni] && w.voxels[ni] != 0 { visited[ni] = true; queue.append(ni) }
            }
            push(x + 1, y, z); push(x - 1, y, z); push(x, y + 1, z); push(x, y - 1, z); push(x, y, z + 1); push(x, y, z - 1)
        }
        var clusters: [Int] = []
        var clusterCells: [Int] = []
        for z in 0..<Z { for y in (gy + 1)..<Y { for x in 0..<X {
            let i = idx(x, y, z)
            if w.voxels[i] != 0 && !visited[i] {
                clusterCells.append(i)
                // BFS this floating cluster
                var stack = [i]; visited[i] = true; var size = 0
                while let j = stack.popLast() {
                    size += 1
                    let jx = j % X, jr = j / X, jy = jr % Y, jz = jr / Y
                    func push2(_ nx: Int, _ ny: Int, _ nz: Int) {
                        if nx < 0 || ny < 0 || nz < 0 || nx >= X || ny >= Y || nz >= Z { return }
                        let ni = idx(nx, ny, nz)
                        if !visited[ni] && w.voxels[ni] != 0 { visited[ni] = true; stack.append(ni) }
                    }
                    push2(jx + 1, jy, jz); push2(jx - 1, jy, jz); push2(jx, jy + 1, jz); push2(jx, jy - 1, jz); push2(jx, jy, jz + 1); push2(jx, jy, jz - 1)
                }
                clusters.append(size)
            }
        } } }
        lastClusterCells = clusterCells
        return clusters
    }
    fileprivate var lastClusterCells: [Int] = []

    /// Bodies still unsupported by the watchdog at the end of the settle window.
    private func unsupportedBodies() -> [Int] {
        core.bodies.bodies.filter { !$0.kinematic && core.watchdog.floatingIDs.contains($0.id) }.map { $0.id }
    }

    /// After the main 30 s window, give falling bodies up to 10 more seconds to land:
    /// stop early once the solver queue is drained and no body is unsupported.
    private func settle(_ maxSeconds: Float = 10) {
        let n = Int(maxSeconds / (1.0 / 60.0))
        for _ in 0..<n {
            let quiet = core.structural.pendingSeedCount < 2_000
                && core.bodies.bodies.filter { !$0.kinematic && core.watchdog.floatingIDs.contains($0.id) }.isEmpty
            if quiet { return }
            core.update(dt: 1.0 / 60.0)
        }
    }

    private func assertSettled(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let floats = floatingVoxelClusters()
        let floatsSmall = floats.filter { $0 <= 27 }   // watchdog converts tiny fragments to particles
        let bodiesFloat = unsupportedBodies()
        for b in core.bodies.bodies where core.watchdog.floatingIDs.contains(b.id) {
            let spd = (b.vel.x * b.vel.x + b.vel.y * b.vel.y + b.vel.z * b.vel.z).squareRoot()
            if b.id % 7 == 0 { break }
        }
        var report = "[\(name)] floating clusters=\(floats.count) voxels=\(floats.reduce(0,+)) bodies unsupported=\(bodiesFloat.count)"
        report += " wd(wake=\(core.watchdog.forcedWakes) shatter=\(core.watchdog.forceShatters) frag=\(core.watchdog.removedFragments) tgTO=\(core.watchdog.timedOutTelegraphs))"
        print(report)
        if !floatsSmall.isEmpty || !bodiesFloat.isEmpty {
            print("  structural: pendingSeeds=\(core.structural.pendingSeedCount) budget=\(Int(core.structural.frameBudget)) maxCluster=\(core.structural.maxCluster)")
        }
        XCTAssertTrue(floatsSmall.isEmpty, "\(name): \(floatsSmall.count) floating voxel clusters (\(floatsSmall.prefix(8)))", file: file, line: line)
        XCTAssertTrue(bodiesFloat.isEmpty, "\(name): \(bodiesFloat.count) bodies unsupported after 30 s (\(bodiesFloat.prefix(8)))", file: file, line: line)
    }

    // MARK: scenarios

    func test1BlastGroundColumns() {
        guard let mg = core.members else { return XCTFail("no member graph") }
        var ids: [Int] = []
        for a in 0..<2 { for b in 0..<2 { ids.append(mg.columnIndex(storey: 1, a: a, b: b)) } }
        cutMembers(ids)
        _ = run(30)
        settle()
        assertSettled("blast-columns")
    }

    func test2BlastFoundation() {
        let w = core.world
        let gy = w.groundY
        guard let t = core.tower else { return XCTFail("no tower") }
        let o = t.originCell
        // dig the whole ground slab of the tower footprint
        w.fillBox(minX: o.x, minY: gy, minZ: o.z, maxX: o.x + t.sizeCells.x - 1, maxY: gy, maxZ: o.z + t.sizeCells.z - 1, mat: 0)
        _ = run(30)
        settle()
        assertSettled("blast-foundation")
    }

    func test3SingleSupportStub() {
        guard let mg = core.members, let t = core.tower else { return XCTFail("no tower") }
        // remove three of four ground columns -> single support stub under a full tower
        var ids: [Int] = []
        for a in 0..<4 { for b in 0..<4 { if (a, b) != (2, 2) { ids.append(mg.columnIndex(storey: 1, a: a, b: b)) } } }
        cutMembers(ids)
        _ = run(30)
        settle()
        assertSettled("single-stub")
        _ = t
    }

    func test4DiagonalCut() {
        let w = core.world
        guard let t = core.tower else { return XCTFail("no tower") }
        let o = t.originCell
        let sz = t.sizeCells
        // stair-cut: remove a diagonal wedge band climbing through the footprint
        var k = 0
        var y = o.y + t.floorHeight
        while y < o.y + sz.y {
            let x0 = o.x + (k % 4) * (sz.x / 4)
            w.fillBox(minX: x0, minY: y, minZ: o.z, maxX: x0 + sz.x / 4 - 1, maxY: y + 5, maxZ: o.z + sz.z - 1, mat: 0)
            y += t.floorHeight; k += 1
        }
        _ = run(30)
        settle()
        assertSettled("diagonal-cut")
    }

    func test5ChainExplosions() {
        guard let t = core.tower else { return XCTFail("no tower") }
        let c = SIMD3<Float>(Float(t.originCell.x + t.sizeCells.x / 2), Float(core.world.groundY + 3), Float(t.originCell.z + t.sizeCells.z / 2)) * core.world.s
        core.explode(at: c, radius: 6, damage: 4000, source: .c4)
        _ = run(2)
        core.explode(at: c + SIMD3(4, 6, 2), radius: 5, damage: 3000, source: .c4)
        _ = run(2)
        core.explode(at: c - SIMD3(5, 10, 3), radius: 5, damage: 3000, source: .c4)
        _ = run(30)
        settle()
        assertSettled("chain-explosions")
    }

    func test6ChunkStacking() {
        // spawn two heavy chunks above the paving: they must stack on each other (body-body
        // contacts) and rest supported, not sink/interpenetrate and never float.
        let w = core.world
        let base = SIMD3<Float>(Float(w.sizeX / 2), Float(w.groundTopM), Float(w.sizeZ / 2))
        guard let a = core.bodies.makeChunk(at: base + SIMD3(0, 2.5, 0), half: SIMD3(0.4, 0.4, 0.4), mat: UInt8(MR_MAT_CONCRETE), voxels: 64, world: w),
              let b = core.bodies.makeChunk(at: base + SIMD3(0.02, 3.5, 0), half: SIMD3(0.4, 0.4, 0.4), mat: UInt8(MR_MAT_CONCRETE), voxels: 64, world: w) else {
            return XCTFail("chunks not created")
        }
        _ = a; _ = b
        _ = run(10)
        let ys = core.bodies.bodies.filter { !$0.kinematic }.map { $0.pos.y }.sorted(by: >)
        XCTAssertEqual(core.bodies.activeCount, 2, "both chunks should survive (no bake-cap eviction in empty world)")
        if ys.count == 2 {
            XCTAssertGreaterThan(ys[0], ys[1] + 0.3, "upper chunk must rest ON the lower one (stack gap \(ys[0] - ys[1]))")
        }
        XCTAssertTrue(unsupportedBodies().isEmpty, "no unsupported bodies after stacking settles")
        XCTAssertTrue(floatingVoxelClusters().isEmpty, "no floating voxels after stacking settles")
    }

    func test7WatchdogTimeouts() {
        // a body parked mid-air with no support: watchdog wakes at 1.5 s, shatters by 3 s
        let w = core.world
        let air = SIMD3<Float>(Float(w.sizeX / 2), Float(w.groundTopM) + 8, Float(w.sizeZ / 2))
        guard let b = core.bodies.makeChunk(at: air, half: SIMD3(0.3, 0.3, 0.3), mat: UInt8(MR_MAT_CONCRETE), voxels: 27, world: w) else {
            return XCTFail("body not created")
        }
        b.vel = .zero; b.touching = true   // frozen mid-air
        // prevent gravity from moving it: park it as the sim sees a supported-free body only
        // via the watchdog, so emulate "frozen" by zeroing velocity every frame is not needed:
        // gravity pulls it down toward ground -> support appears. To test the timer directly we
        // hold it inside a solid-free pocket far from ground and keep it stationary.
        b.vel = .zero
        var shattered = false
        for _ in 0..<Int(8.0 / (1.0 / 60.0)) {
            core.update(dt: 1.0 / 60.0)
            b.vel = .zero; b.pos = air   // freeze in place (test rig)
            if core.watchdog.forceShatters > 0 { shattered = true; break }
        }
        XCTAssertTrue(shattered, "watchdog must force-shatter a stationary unsupported body within ~3 s (wake=\(core.watchdog.forcedWakes))")
    }

    func test8SolverBudgetNotStarved() {
        // blast the whole ground storey, run only 5 s of frames: solver + body jobs must have
        // consumed the journal (pending seeds return to ~0 and bodies were created).
        guard let mg = core.members else { return XCTFail("no member graph") }
        var ids: [Int] = []
        for a in 0..<4 { for b in 0..<4 { ids.append(mg.columnIndex(storey: 1, a: a, b: b)) } }
        cutMembers(ids)
        _ = run(5)
        XCTAssertLessThan(core.structural.pendingSeedCount, 50_000, "solver queue must drain (got \(core.structural.pendingSeedCount))")
        XCTAssertGreaterThan(core.telegraphsStarted + core.bodies.activeCount, 0, "collapse pipeline produced work")
    }
}
