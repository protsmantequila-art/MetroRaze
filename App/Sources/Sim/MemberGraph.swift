import Foundation
#if canImport(simd)
import simd
#endif

/// v3.0 member-graph structural solver for the 10 cm test tower (~400 nodes, 20 Hz, budget <= 0.3 ms).
///
/// Nodes per storey L (1..8): 16 columns, 12 x-beams + 12 z-beams (top of the storey, carrying slab L+1),
/// 1 concrete core, 9 slab panels of slab L+1. Load path: panel -> its edge beams (+ core for the
/// centre panel) -> beam end columns -> column below. A column whose support was removed is "bridged"
/// (Vierendeel) by a live beam at its base joint to a grounded column; otherwise it hangs and its joint
/// loads become dead-end cantilever loads.
/// capacity = design (intact) demand x safety factor x integrity (min cross-section left).
/// Demand / capacity > 0.85 starts the 1-3 s TELEGRAPH (cracks, dust, groan, micro tilt); if the ratio
/// is still >= 1 when it expires the member fails and its parts are released as rigid bodies.
final class MemberGraph {
    enum Kind: Int { case column, beamX, beamZ, core, panel }
    enum State: Int { case alive, warning, failed }

    struct Member {
        var kind: Kind
        var storey: Int           // 1..8 (panel: storey below its slab, slab = storey + 1)
        var a: Int
        var b: Int
        var boxMin: SIMD3<Int>    // world cells (critical region)
        var boxMax: SIMD3<Int>
        var parts: [Int] = []
        var ownMass: Float = 0
        var design: Float = 1
        var capacity: Float = 1
        var safety: Float = 1.8
        var integrity: Float = 1
        var initialSection: Int = 1
        var load: Float = 0
        var ratio: Float = 0
        var lateralRatio: Float = 0
        var grounded = true
        var unsupported = false
        var state: State = .alive
        var extracted = false
        var warnTime: Float = 0
        var warnDuration: Float = 0
        var impact: Float = 0
        /// Ratio at which a telegraph expired without failure (hysteresis: re-warn only if it rises 0.1+).
        var holdRatio: Float = 0
        var center: SIMD3<Float> = .zero
    }

    /// Events consumed by SimCore (rigid-body release, telegraph FX, tilt).
    enum Event {
        case warningStarted(id: Int, trigger: Int, atRisk: [Int], duration: Float)
        case warningCancelled(id: Int)
        case warningExpired(id: Int, failed: Bool)
        case released([Int])
    }

    struct Warning {
        var id: Int
        var trigger: Int
        var atRisk: [Int]
        var time: Float
        var duration: Float
    }

    private(set) var members: [Member] = []
    let tower: TowerModel
    let voxelSize: Float
    private(set) var events: [Event] = []
    private(set) var warnings: [Warning] = []
    private var nextWarningID = 1
    private var accumulator: Float = 0
    let tickHz: Float = 20
    /// Debug slider: extra telegraph delay (s), 0..3.
    var extraDelay: Float = 0
    /// P0-8: how many consecutive hanging storeys a top-beam cantilever may hold.
    var maxHangStoreys: Float = 3
    /// Earthquake peak ground acceleration (g) currently applied (0 = none).
    var lateralPGA: Float = 0
    /// Soft-storey factor (storey 1 = 0.6 per spec, others 1.0).
    let softFactor: [Float] = [0, 0.6, 1, 1, 1, 1, 1, 1, 1]
    private(set) var lastSolveMs: Double = 0
    private(set) var maxSolveMs: Double = 0
    private(set) var solveCount = 0

    // indices
    private var colIdx: [Int] = []    // [L][a][b]
    private var bxIdx: [Int] = []     // [L][a 0..2][b 0..3]
    private var bzIdx: [Int] = []     // [L][a 0..3][b 0..2]
    private var coreIdx: [Int] = []   // [L]
    private var panIdx: [Int] = []    // [L][i][j]
    private var brickMembers: [Int: [Int16]] = [:]
    private var dirty = Set<Int>()

    static let colSF: Float = 1.9
    static let beamSF: Float = 2.6
    static let panelSF: Float = 1.8
    static let coreSF: Float = 2.5
    static let warnThreshold: Float = 0.85
    static let creepLoss: Float = 0.18

    @inline(__always) func col(_ L: Int, _ a: Int, _ b: Int) -> Int { colIdx[(L * 4 + a) * 4 + b] }
    @inline(__always) func bx(_ L: Int, _ a: Int, _ b: Int) -> Int { bxIdx[(L * 3 + a) * 4 + b] }
    @inline(__always) func bz(_ L: Int, _ a: Int, _ b: Int) -> Int { bzIdx[(L * 4 + a) * 3 + b] }
    @inline(__always) func core(_ L: Int) -> Int { coreIdx[L] }
    @inline(__always) func panel(_ L: Int, _ i: Int, _ j: Int) -> Int { panIdx[(L * 3 + i) * 3 + j] }

    var count: Int { members.count }
    var failedCount: Int { members.filter { $0.state == .failed }.count }
    var activeWarnings: Int { warnings.count }

    init(tower: TowerModel, world: VoxelWorld) {
        self.tower = tower
        self.voxelSize = world.s
        build(world: world)
    }

    // MARK: - Build

    private func build(world: VoxelWorld) {
        let o = tower.originCell
        let fh = tower.floorHeight
        let cm = tower.columnMins
        colIdx = [Int](repeating: -1, count: 9 * 16)
        bxIdx = [Int](repeating: -1, count: 9 * 12)
        bzIdx = [Int](repeating: -1, count: 9 * 12)
        coreIdx = [Int](repeating: -1, count: 9)
        panIdx = [Int](repeating: -1, count: 9 * 9)
        for L in 1...tower.floors {
            let y0 = o.y + fh * (L - 1)
            for a in 0..<4 { for b in 0..<4 {
                var m = Member(kind: .column, storey: L, a: a, b: b,
                               boxMin: SIMD3(o.x + cm[a], y0, o.z + cm[b]), boxMax: SIMD3(o.x + cm[a] + 5, y0 + fh - 1, o.z + cm[b] + 5))
                m.safety = MemberGraph.colSF
                colIdx[(L * 4 + a) * 4 + b] = members.count; members.append(m)
            } }
            for a in 0..<3 { for b in 0..<4 {
                var m = Member(kind: .beamX, storey: L, a: a, b: b,
                               boxMin: SIMD3(o.x + cm[a] + 6, y0 + fh - 6, o.z + cm[b] + 1), boxMax: SIMD3(o.x + cm[a + 1] - 1, y0 + fh - 1, o.z + cm[b] + 4))
                m.safety = MemberGraph.beamSF
                bxIdx[(L * 3 + a) * 4 + b] = members.count; members.append(m)
            } }
            for a in 0..<4 { for b in 0..<3 {
                var m = Member(kind: .beamZ, storey: L, a: a, b: b,
                               boxMin: SIMD3(o.x + cm[a] + 1, y0 + fh - 6, o.z + cm[b] + 6), boxMax: SIMD3(o.x + cm[a] + 4, y0 + fh - 1, o.z + cm[b + 1] - 1))
                m.safety = MemberGraph.beamSF
                bzIdx[(L * 4 + a) * 3 + b] = members.count; members.append(m)
            } }
            var c = Member(kind: .core, storey: L, a: 0, b: 0,
                           boxMin: SIMD3(o.x + 66, y0 + 3, o.z + 66), boxMax: SIMD3(o.x + 93, y0 + fh - 1, o.z + 93))
            c.safety = MemberGraph.coreSF
            coreIdx[L] = members.count; members.append(c)
            let sy = o.y + fh * L      // slab L+1 bottom
            for i in 0..<3 { for j in 0..<3 {
                let bi = tower.bayBounds[i], bj = tower.bayBounds[j]
                var p = Member(kind: .panel, storey: L, a: i, b: j,
                               boxMin: SIMD3(o.x + bi.0, sy, o.z + bj.0), boxMax: SIMD3(o.x + bi.1, sy + 2, o.z + bj.1))
                p.safety = MemberGraph.panelSF
                panIdx[(L * 3 + i) * 3 + j] = members.count; members.append(p)
            } }
        }
        // assign parts
        for (pi, part) in tower.parts.enumerated() {
            if let m = memberForPart(part) {
                members[m].parts.append(pi)
                members[m].ownMass += partMass(part)
            }
        }
        // spatial index (4^3 bricks) for removal -> member lookups
        for (mi, m) in members.enumerated() {
            let lo = m.boxMin / 4, hi = m.boxMax / 4
            for z in lo.z...hi.z { for y in lo.y...hi.y { for x in lo.x...hi.x {
                brickMembers[(z * 4096 + y) * 4096 + x, default: []].append(Int16(mi))
            } } }
            members[mi].center = (SIMD3<Float>(Float(m.boxMin.x + m.boxMax.x), Float(m.boxMin.y + m.boxMax.y), Float(m.boxMin.z + m.boxMax.z)) * 0.5 + 0.5) * voxelSize
        }
        for i in members.indices {
            members[i].initialSection = max(1, section(of: i, world: world).0)
            members[i].integrity = 1
        }
        // design loads: intact solve, then capacity = design * SF
        solveLoads()
        for i in members.indices {
            members[i].design = max(members[i].load, 1)
            members[i].capacity = members[i].design * members[i].safety
        }
        solveLoads()
        world.trackStructuralRemovals = true
        world.structuralRemovals.removeAll()
    }

    func partMass(_ p: TowerPart) -> Float {
        let v = voxelSize * voxelSize * voxelSize
        return Float(p.voxels) * v * ArtCatalog.density(p.mat)
    }

    /// Which member a blueprint part belongs to (released with it).
    func memberForPart(_ p: TowerPart) -> Int? {
        let o = tower.originCell
        let lmin = p.minC &- o
        let lmax = p.maxC &- o
        let cxL = (lmin.x + lmax.x) / 2, czL = (lmin.z + lmax.z) / 2
        let fh = tower.floorHeight
        switch p.layer {
        case .column:
            guard let a = tower.columnMins.firstIndex(of: lmin.x), let b = tower.columnMins.firstIndex(of: lmin.z) else { return nil }
            return col(p.storey, a, b)
        case .beamMain:
            let s = p.sizeCells
            if s.x > s.z {
                let a = max(0, min(2, (lmin.x - 17) / 44)), b = max(0, min(3, (lmin.z - 12) / 44))
                return bx(p.storey, a, b)
            } else {
                let a = max(0, min(3, (lmin.x - 12) / 44)), b = max(0, min(2, (lmin.z - 17) / 44))
                return bz(p.storey, a, b)
            }
        case .core:
            return core(p.storey)
        case .beamSecondary:
            return panel(p.storey, tower.bay(ofLocal: cxL), tower.bay(ofLocal: czL))
        case .slab, .finish:
            let k = p.storey      // slab index (finish of floor f sits on slab f)
            if k <= 1 { return nil }
            return panel(min(k - 1, tower.floors), tower.bay(ofLocal: cxL), tower.bay(ofLocal: czL))
        default:
            // contents stand on the slab at or below their base
            let k = lmin.y / fh + 1
            if k <= 1 { return nil }
            return panel(min(k - 1, tower.floors), tower.bay(ofLocal: cxL), tower.bay(ofLocal: czL))
        }
    }

    /// (current min cross-section count, total solid) of a member's critical box.
    private func section(of i: Int, world: VoxelWorld) -> (Int, Int) {
        let m = members[i]
        var minSec = Int.max
        var total = 0
        switch m.kind {
        case .column, .core:
            for y in m.boxMin.y...m.boxMax.y {
                let n = world.countMaterials(x0: m.boxMin.x, y0: y, z0: m.boxMin.z, x1: m.boxMax.x, y1: y, z1: m.boxMax.z) { mat in
                    m.kind == .column || mat == UInt8(MR_MAT_CONC_CORE) || mat == UInt8(MR_MAT_CONC_SKIN) || mat == UInt8(MR_MAT_REBAR)
                }
                minSec = min(minSec, n); total += n
            }
        case .beamX:
            for x in m.boxMin.x...m.boxMax.x {
                let n = world.countMaterials(x0: x, y0: m.boxMin.y, z0: m.boxMin.z, x1: x, y1: m.boxMax.y, z1: m.boxMax.z) { _ in true }
                minSec = min(minSec, n); total += n
            }
        case .beamZ:
            for z in m.boxMin.z...m.boxMax.z {
                let n = world.countMaterials(x0: m.boxMin.x, y0: m.boxMin.y, z0: z, x1: m.boxMax.x, y1: m.boxMax.y, z1: z) { _ in true }
                minSec = min(minSec, n); total += n
            }
        case .panel:
            total = world.countMaterials(x0: m.boxMin.x, y0: m.boxMin.y, z0: m.boxMin.z, x1: m.boxMax.x, y1: m.boxMax.y, z1: m.boxMax.z) { _ in true }
            minSec = total
        }
        return (minSec == Int.max ? 0 : minSec, total)
    }

    func members(atCell c: SIMD3<Int>) -> [Int] {
        guard let list = brickMembers[((c.z / 4) * 4096 + (c.y / 4)) * 4096 + (c.x / 4)] else { return [] }
        var out: [Int] = []
        for mi16 in list {
            let mi = Int(mi16)
            let m = members[mi]
            if c.x >= m.boxMin.x && c.y >= m.boxMin.y && c.z >= m.boxMin.z && c.x <= m.boxMax.x && c.y <= m.boxMax.y && c.z <= m.boxMax.z {
                out.append(mi)
            }
        }
        return out
    }

    // MARK: - External inputs

    /// Falling mass hitting the structure (pancake / impact load), kg * dynamic factor.
    func addImpact(atCell c: SIMD3<Int>, load: Float) {
        var hit = members(atCell: c)
        if hit.isEmpty { hit = members(atCell: c &- SIMD3(0, 1, 0)) }
        for mi in hit where members[mi].state != .failed {
            members[mi].impact += load
            dirty.insert(mi)
        }
    }

    /// Force-fail (debug / tests): the member's voxels have been cut.
    func markDirty(_ mi: Int) { dirty.insert(mi) }

    func consumeEvents() -> [Event] {
        let e = events
        events.removeAll()
        return e
    }

    // MARK: - Tick

    func update(dt: Float, world: VoxelWorld) {
        // integrity updates for members touched by voxel removals
        if !world.structuralRemovals.isEmpty {
            for idx in world.structuralRemovals {
                let c = world.coords(of: Int(idx))
                for mi in members(atCell: c) { dirty.insert(mi) }
            }
            world.structuralRemovals.removeAll(keepingCapacity: true)
        }
        accumulator += dt
        let step = 1 / tickHz
        if accumulator < step { return }
        accumulator = min(accumulator - step, step)
        let t0 = DispatchTime.now().uptimeNanoseconds
        for mi in dirty where !members[mi].extracted && members[mi].state != .failed {
            let (sec, _) = section(of: mi, world: world)
            members[mi].integrity = min(1, Float(sec) / Float(members[mi].initialSection))
        }
        dirty.removeAll(keepingCapacity: true)
        tick(dt: step)
        // impact loads decay (~0.3 s)
        for i in members.indices where members[i].impact > 0 {
            members[i].impact *= 0.35
            if members[i].impact < 1 { members[i].impact = 0 }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        lastSolveMs = ms
        maxSolveMs = max(maxSolveMs, ms)
        solveCount += 1
    }

    private func tick(dt: Float) {
        simTime += dt
        solveLoads()
        // telegraph timers
        var keep: [Warning] = []
        for var w in warnings {
            w.time += dt
            let tm = members[w.trigger]
            if tm.state == .failed {
                events.append(.warningExpired(id: w.id, failed: true))
                release(w.atRisk)
                continue
            }
            // overload creep: an overloaded (0.85..1) member keeps cracking while the telegraph
            // runs and loses up to `creepLoss` of its capacity, so a clear overload ends in failure
            // and a marginal one (just above the threshold) holds with cracks only.
            let r0 = max(tm.ratio, tm.lateralRatio)
            if r0 >= MemberGraph.warnThreshold && r0 < 1 {
                let over = (r0 - MemberGraph.warnThreshold) / (1 - MemberGraph.warnThreshold)
                members[w.trigger].capacity *= 1 - MemberGraph.creepLoss * over * dt / max(w.duration, 0.1)
            }
            if r0 < 0.8 && !tm.unsupported {
                members[w.trigger].state = .alive
                for mi in w.atRisk where members[mi].state == .warning { members[mi].state = .alive }
                events.append(.warningCancelled(id: w.id))
                continue
            }
            if w.time >= w.duration {
                if max(tm.ratio, tm.lateralRatio) >= 1 || tm.unsupported {
                    events.append(.warningExpired(id: w.id, failed: true))
                    release([w.trigger] + w.atRisk)
                } else {
                    // cracks only: stays loaded but holds (no re-warning unless the load rises further)
                    members[w.trigger].state = .alive
                    members[w.trigger].holdRatio = max(tm.ratio, tm.lateralRatio)
                    for mi in w.atRisk where members[mi].state == .warning { members[mi].state = .alive }
                    events.append(.warningExpired(id: w.id, failed: false))
                }
                continue
            }
            keep.append(w)
        }
        warnings = keep
        // new failures / warnings
        var instant: [Int] = []
        for i in members.indices {
            let m = members[i]
            if m.state != .alive || m.extracted { continue }
            if m.kind == .panel && m.integrity < 0.35 { instant.append(i); continue }
            if m.integrity <= 0.02 { instant.append(i); continue }
            let r = max(m.ratio, m.lateralRatio)
            if r < m.holdRatio - 0.15 { members[i].holdRatio = 0 }
            if r >= max(MemberGraph.warnThreshold, m.holdRatio + 0.1) || m.unsupported {
                // a member already covered by an active warning's at-risk set just follows it
                if warnings.contains(where: { $0.atRisk.contains(i) }) { continue }
                if m.impact > 0 && r >= 1 { instant.append(i); continue }   // pancake impact: no telegraph
                // a cascade already in progress: physically falling, no second telegraph
                if (m.unsupported || r >= 1) && simTime - lastReleaseTime < 1.5 { instant.append(i); continue }
                startWarning(trigger: i, ratio: m.unsupported ? 10 : r)
            }
        }
        if !instant.isEmpty { release(instant) }
    }

    private var simTime: Float = 0
    private var lastReleaseTime: Float = -100

    /// Lead time: 3 s at ratio 0.85..1, down to 1 s at ratio >= 1.5, plus the debug delay.
    func leadTime(ratio: Float) -> Float {
        let k = min(max((ratio - 1) / 0.5, 0), 1)
        return 3 - 2 * k + extraDelay
    }

    private func startWarning(trigger: Int, ratio: Float) {
        let atRisk = predictCascade(removing: [trigger]).filter { $0 != trigger }
        let w = Warning(id: nextWarningID, trigger: trigger, atRisk: atRisk, time: 0, duration: leadTime(ratio: ratio))
        nextWarningID += 1
        members[trigger].state = .warning
        members[trigger].warnDuration = w.duration
        for mi in atRisk where members[mi].state == .alive { members[mi].state = .warning }
        warnings.append(w)
        events.append(.warningStarted(id: w.id, trigger: trigger, atRisk: atRisk, duration: w.duration))
    }

    /// Members that would fail if `removed` failed (instant rule, iterated to a fixed point).
    func predictCascade(removing removed: [Int]) -> [Int] {
        let saved = members
        for i in removed { members[i].state = .failed }
        var out = Set<Int>()
        for _ in 0..<16 {
            solveLoads()
            var changed = false
            for i in members.indices where members[i].state != .failed {
                let m = members[i]
                if m.unsupported || max(m.ratio, m.lateralRatio) >= 1 || (m.kind == .panel && m.integrity < 0.35) {
                    members[i].state = .failed
                    out.insert(i)
                    changed = true
                }
            }
            if !changed { break }
        }
        members = saved
        return Array(out).sorted()
    }

    private func release(_ list: [Int]) {
        var rel: [Int] = []
        for i in list where members[i].state != .failed {
            members[i].state = .failed
            members[i].load = 0
            rel.append(i)
        }
        if !rel.isEmpty {
            events.append(.released(rel))
            lastReleaseTime = simTime
        }
    }

    /// Mark members as extracted (their voxels became kinematic telegraph bodies).
    func setExtracted(_ list: [Int], _ v: Bool) {
        for i in list { members[i].extracted = v }
    }

    // MARK: - Load solve

    private func alive(_ i: Int) -> Bool { i >= 0 && members[i].state != .failed }

    func solveLoads() {
        let F = tower.floors
        // direct = continuous live columns down to the ground; grounded = direct OR bridged by a live
        // beam at the base joint whose other end column is grounded (one-bay Vierendeel action).
        var colD = [Bool](repeating: false, count: 9 * 16)
        var colG = [Bool](repeating: false, count: 9 * 16)
        var coreG = [Bool](repeating: false, count: 9)
        // P0-8: consecutive storeys hanging from their top beams (cantilever chains)
        var hangLen = [Float](repeating: 0, count: 9 * 16)
        for L in 1...F {
            var gcount = 0
            for a in 0..<4 { for b in 0..<4 {
                let ci = col(L, a, b)
                let ok = alive(ci) && members[ci].integrity > 0.02
                let k = (L * 4 + a) * 4 + b
                let d = ok && (L == 1 || colD[((L - 1) * 4 + a) * 4 + b])
                var g = d
                if ok && !d && L > 1 {
                    for (bi, other) in beamsAtJoint(L - 1, a, b) where alive(bi) {
                        if colG[((L - 1) * 4 + other.0) * 4 + other.1] { g = true; break }
                    }
                }
                colD[k] = d
                colG[k] = g
                members[ci].grounded = g
                if g { gcount += 1 }
            } }
            let c = core(L)
            coreG[L] = alive(c) && (L == 1 || coreG[L - 1]) && gcount >= 4
            members[c].grounded = coreG[L]
        }
        for i in members.indices { members[i].load = 0; members[i].unsupported = false; members[i].ratio = 0 }
        var colLoad = [Float](repeating: 0, count: 9 * 16)
        var jointLoad = [Float](repeating: 0, count: 9 * 16)   // bridged column loads to beams(L) at (a,b)
        var coreLoad = [Float](repeating: 0, count: 10)
        for L in stride(from: F, through: 1, by: -1) {
            // panels of slab L+1
            for i in 0..<3 { for j in 0..<3 {
                let pi = panel(L, i, j)
                if !alive(pi) { continue }
                let P = members[pi].ownMass + members[pi].impact
                let sup = [bx(L, i, j), bx(L, i, j + 1), bz(L, i, j), bz(L, i + 1, j)].filter { alive($0) && beamSupported($0, colG) }
                let coreShare: Float = (i == 1 && j == 1 && coreG[L]) ? 0.5 : 0
                members[pi].load = P
                if sup.isEmpty && coreShare == 0 {
                    members[pi].unsupported = true
                    members[pi].ratio = 10
                    continue
                }
                if coreShare > 0 { coreLoad[L] += P * coreShare }
                if !sup.isEmpty {
                    let share = P * (1 - coreShare) / Float(sup.count)
                    for b in sup { members[b].load += share }
                }
                let cant: Float = (sup.count >= 2 || coreShare > 0) ? 1 : 1.6
                members[pi].ratio = P * cant / max(members[pi].capacity * members[pi].integrity, 1e-3)
            } }
            // bridged columns of storey L+1 hand their (own storey) load to the beams(L) at their base joint
            for a in 0..<4 { for b in 0..<4 {
                let jl = jointLoad[(L * 4 + a) * 4 + b]
                if jl <= 0 { continue }
                let js = beamsAtJoint(L, a, b).filter { alive($0.0) && colG[(L * 4 + $0.1.0) * 4 + $0.1.1] }
                for (bj, _) in js { members[bj].load += jl / Float(max(js.count, 1)) }
            } }
            // beams of storey L
            for bi in beamIndices(L) {
                guard alive(bi) else { continue }
                members[bi].load += members[bi].ownMass + members[bi].impact
                // loads go to directly grounded end columns first; only a beam with no direct end
                // hands its load to bridged (Vierendeel) columns, which pass it down a storey
                let ends = beamEnds(bi)
                let gd = ends.filter { colD[(L * 4 + $0.0) * 4 + $0.1] }
                let g = gd.isEmpty ? ends.filter { colG[(L * 4 + $0.0) * 4 + $0.1] } : gd
                if g.isEmpty {
                    members[bi].unsupported = true
                    members[bi].ratio = 10
                    continue
                }
                let B = members[bi].load
                for e in g { colLoad[(L * 4 + e.0) * 4 + e.1] += B / Float(g.count) }
                let dead: Float = g.count == 1 ? 1.25 : 1
                members[bi].ratio = B * dead / max(members[bi].capacity * members[bi].integrity, 1e-3)
            }
            // columns of storey L
            for a in 0..<4 { for b in 0..<4 {
                let ci = col(L, a, b)
                guard alive(ci) else { continue }
                let k = (L * 4 + a) * 4 + b
                var C = members[ci].ownMass + members[ci].impact + colLoad[k]
                if L < F {
                    let up = col(L + 1, a, b)
                    if alive(up) && colD[((L + 1) * 4 + a) * 4 + b] { C += members[up].load }
                }
                members[ci].load = C
                if lateralPGA > 0 {
                    members[ci].lateralRatio = lateralPGA * 1.5 / max(softFactor[L] * members[ci].integrity, 1e-3)
                } else {
                    members[ci].lateralRatio = 0
                }
                if colD[k] {
                    members[ci].ratio = C / max(members[ci].capacity * members[ci].integrity, 1e-3)
                    hangLen[k] = 0
                } else if colG[k] {
                    // bridged: its storey load goes sideways into the beams of storey L-1 at the base joint
                    jointLoad[((L - 1) * 4 + a) * 4 + b] += C
                    members[ci].ratio = 0.5
                    hangLen[k] = 0
                } else {
                    // P0-8: hanging from its top-joint beams. A hanging column cantilevers from the
                    // beams; its effective load is its own mass PLUS the stacked hanging columns
                    // above, and a chain longer than maxHangStoreys cannot hold at all. The old
                    // code always answered ratio 0.3 while any top beam lived -- that is exactly
                    // how sliced/stair-cut structures stayed frozen mid-air forever.
                    let top = beamsAtJoint(L, a, b).contains { alive($0.0) }
                    if top {
                        var chainLoad = members[ci].ownMass + members[ci].impact
                        var hang: Float = 1
                        if L < F {
                            let up = col(L + 1, a, b)
                            if alive(up) && !colD[((L + 1) * 4 + a) * 4 + b] && !colG[((L + 1) * 4 + a) * 4 + b] {
                                chainLoad += members[up].load
                                hang = hangLen[((L + 1) * 4 + a) * 4 + b] + 1
                            }
                        }
                        hangLen[k] = hang
                        members[ci].load = max(members[ci].load, chainLoad)
                        members[ci].unsupported = hang > maxHangStoreys
                        // cantilever utilisation grows with the stacked load, never sits at 0.3
                        members[ci].ratio = (chainLoad * 2.0) / max(members[ci].capacity * members[ci].integrity, 1e-3)
                    } else {
                        hangLen[k] = 0
                        members[ci].unsupported = true
                        members[ci].ratio = 10
                    }
                }
            } }
            // core
            let c = core(L)
            if alive(c) {
                var C = members[c].ownMass + members[c].impact + coreLoad[L]
                if L < F && alive(core(L + 1)) && coreG[L + 1] { C += members[core(L + 1)].load }
                members[c].load = C
                members[c].unsupported = !coreG[L]
                members[c].ratio = coreG[L] ? C / max(members[c].capacity * members[c].integrity, 1e-3) : 10
                members[c].lateralRatio = lateralPGA > 0 ? lateralPGA * 1.2 / max(softFactor[L] * 1.6 * members[c].integrity, 1e-3) : 0
            }
        }
    }

    private func beamSupported(_ bi: Int, _ colG: [Bool]) -> Bool {
        let L = members[bi].storey
        return beamEnds(bi).contains { colG[(L * 4 + $0.0) * 4 + $0.1] }
    }

    private func beamIndices(_ L: Int) -> [Int] {
        var out: [Int] = []
        for a in 0..<3 { for b in 0..<4 { out.append(bx(L, a, b)) } }
        for a in 0..<4 { for b in 0..<3 { out.append(bz(L, a, b)) } }
        return out
    }

    private func beamEnds(_ bi: Int) -> [(Int, Int)] {
        let m = members[bi]
        return m.kind == .beamX ? [(m.a, m.b), (m.a + 1, m.b)] : [(m.a, m.b), (m.a, m.b + 1)]
    }

    /// Beams of storey L framing joint (a, b) with the column coords of their other end.
    private func beamsAtJoint(_ L: Int, _ a: Int, _ b: Int) -> [(Int, (Int, Int))] {
        var out: [(Int, (Int, Int))] = []
        if a > 0 { out.append((bx(L, a - 1, b), (a - 1, b))) }
        if a < 3 { out.append((bx(L, a, b), (a + 1, b))) }
        if b > 0 { out.append((bz(L, a, b - 1), (a, b - 1))) }
        if b < 3 { out.append((bz(L, a, b), (a, b + 1))) }
        return out
    }

    // MARK: - Queries for FX / UI / tests

    func member(_ i: Int) -> Member { members[i] }

    var maxRatio: Float {
        members.filter { $0.state != .failed }.map { max($0.ratio, $0.lateralRatio) }.max() ?? 0
    }

    func warningProgress(_ id: Int) -> Float? {
        guard let w = warnings.first(where: { $0.id == id }) else { return nil }
        return min(1, w.time / max(w.duration, 0.01))
    }

    var warningList: [Warning] { warnings }

    func columnIndex(storey L: Int, a: Int, b: Int) -> Int { col(L, a, b) }
    func coreIndex(storey L: Int) -> Int { core(L) }
    func panelIndex(storey L: Int, i: Int, j: Int) -> Int { panel(L, i, j) }
}
