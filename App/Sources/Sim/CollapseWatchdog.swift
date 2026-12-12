import Foundation
#if canImport(simd)
import simd
#endif

/// P0-5: collapse watchdog.
///
/// Every `scanInterval` seconds it sweeps every dynamic rigid body (and flags stuck
/// kinematic telegraphs) and checks whether it has a support path below it:
///   * unsupported + slow + grounded-contact for `wakeAfter`   -> force wake (nudge, reset sleep),
///     so a chunk resting on nothing cannot sit frozen or sleep-bake into floating voxels;
///   * unsupported + stationary for `shatterAfter`             -> force shatter (or remove
///     tiny fragments), guaranteeing nothing hovers forever;
///   * telegraph tilt that overruns its own duration by `telegraphGrace` -> released
///     immediately as a dynamic body (no more endless leaning slabs).
///
/// Counters and per-body states feed the debug view + HUD floating counter.
final class CollapseWatchdog {
    struct Config {
        var scanInterval: Float = 0.5
        var wakeAfter: Float = 1.5
        var shatterAfter: Float = 3.0
        var minChunkVoxels: Int = 27          // 3x3x3 voxels at 10 cm: below this -> particles
        var telegraphGrace: Float = 1.0
        var slowSpeed: Float = 0.35
        var slowOmega: Float = 0.6
        var supportProbeDepth: Float = 0.35   // metres below the body's AABB to look for support
    }
    var config = Config()

    enum BodyState { case supported, telegraph, floating, sleeping }

    private(set) var forcedWakes = 0
    private(set) var forceShatters = 0
    private(set) var removedFragments = 0
    private(set) var timedOutTelegraphs = 0
    private(set) var floatingBodies = 0
    private(set) var lastScanAt: Float = -1
    /// Body ids currently judged floating (debug view colours them red).
    private(set) var floatingIDs = Set<Int>()
    /// Bodies force-released by the watchdog telegraph timeout (debug view).
    private(set) var timedOutBodyIDs = Set<Int>()

    private var timer: Float = 0
    private var unsupportedTime: [Int: Float] = [:]
    private var stationTime: [Int: Float] = [:]
    private var lastPos: [Int: SIMD3<Float>] = [:]

    func reset() {
        timer = 0
        unsupportedTime.removeAll(keepingCapacity: true)
        stationTime.removeAll(keepingCapacity: true)
        lastPos.removeAll(keepingCapacity: true)
        floatingIDs.removeAll()
        timedOutBodyIDs.removeAll()
        floatingBodies = 0
    }

    func state(of b: RigidBody) -> BodyState {
        if b.kinematic { return .telegraph }
        if floatingIDs.contains(b.id) { return .floating }
        if b.sleepTimer > 0.2 { return .sleeping }
        return .supported
    }

    /// True when there is solid support (voxel slab, other body, or analytic ground) under the
    /// given world AABB. `otherBoxes` are precomputed AABBs of the other dynamic bodies
    /// (index-matched with `otherIDs`, the caller's own entry skipped).
    static func hasSupportBelow(lo: SIMD3<Float>, hi: SIMD3<Float>, world: VoxelWorld,
                                otherBoxes: [(SIMD3<Float>, SIMD3<Float>)], selfIndex: Int,
                                probeDepth: Float, supportedFlags: [Bool]? = nil) -> Bool {
        // NaN/inf AABB (physics blow-up): treat as unsupported, the watchdog cleans it up
        for v in [lo.x, lo.y, lo.z, hi.x, hi.y, hi.z] where !(v.isFinite) { return false }
        // analytic ground
        if !world.spec.hasWater && lo.y <= world.groundTopM + 0.02 { return true }
        let s = world.s
        func cellFloor(_ v: Float) -> Int {                 // v already checked finite, but may be huge
            let c = v / s
            if !(c.isFinite) || c < -1e9 { return -1 }
            if c > 1e9 { return 1_000_000_000 }
            return Int(c)
        }
        let x0 = max(0, cellFloor(lo.x))
        let x1 = min(world.sizeX - 1, cellFloor(hi.x))
        let z0 = max(0, cellFloor(lo.z))
        let z1 = min(world.sizeZ - 1, cellFloor(hi.z))
        // P0-WD3: a footprint fully outside the grid has no voxel support, but body-body
        // contact support must still be evaluated (chunks resting outside the paved area).
        if x1 < x0 || z1 < z0 {
            return Self.bodySupportUnder(lo: lo, hi: hi, otherBoxes: otherBoxes, selfIndex: selfIndex,
                                         probeDepth: probeDepth, supportedFlags: supportedFlags)
        }
        let yTop = min(world.sizeY - 1, cellFloor(lo.y))
        var yProbe = max(0, cellFloor(lo.y - probeDepth))
        if yProbe < 0 { yProbe = 0 }
        // voxel support: any solid voxel in the slab directly under the footprint
        if yTop >= 0 && yProbe <= yTop {
            for y in yProbe...yTop {
                for z in z0...z1 {
                    let base = world.index(0, y, z)
                    for x in x0...x1 where world.voxels[base + x] != 0 { return true }
                }
            }
        }
        // support from other bodies underneath
        if Self.bodySupportUnder(lo: lo, hi: hi, otherBoxes: otherBoxes, selfIndex: selfIndex,
                                 probeDepth: probeDepth, supportedFlags: supportedFlags) { return true }
        return false
    }

    /// P0-WD2: contact support from other dynamic bodies. A body wedged INSIDE another
    /// (unresolved penetration) used to read as "not below" and got watchdog-shattered.
    /// Any AABB contact or overlap with an already-supported body counts as a support path;
    /// flags cascade up from voxel/ground-anchored bodies (callers sweep in ascending lo.y
    /// order), so two overlapping bodies floating in mid-air still count as unsupported.
    static func bodySupportUnder(lo: SIMD3<Float>, hi: SIMD3<Float>, otherBoxes: [(SIMD3<Float>, SIMD3<Float>)],
                                 selfIndex: Int, probeDepth: Float, supportedFlags: [Bool]?) -> Bool {
        for k in 0..<otherBoxes.count where k != selfIndex {
            if let flags = supportedFlags, !flags[k] { continue }
            let (olo, ohi) = otherBoxes[k]
            let horiz = ohi.x >= lo.x && olo.x <= hi.x && ohi.z >= lo.z && olo.z <= hi.z
            if !horiz { continue }
            let resting = ohi.y <= lo.y + 0.05 && ohi.y >= lo.y - probeDepth - 0.05
            let wedged = ohi.y > lo.y && olo.y < hi.y        // interpenetrating: still contact
            if resting || wedged { return true }
        }
        return false
    }

    /// `sim` is SimCore (same module). Runs the telegraph check every frame and the body
    /// sweep every `scanInterval` seconds.
    func update(dt: Float, sim: SimCore) {
        let cfg = config
        // 1) telegraph hard timeout (every frame, cheap)
        if !sim.telegraphs.isEmpty {
            var timedOut: [Int] = []
            for (id, tg) in sim.telegraphs where tg.time > tg.duration + cfg.telegraphGrace {
                timedOut.append(id)
            }
            for id in timedOut {
                let bodyIDs = sim.telegraphs[id]?.bodyIDs ?? []
                sim.forceReleaseTelegraph(id: id, byWatchdog: true)
                timedOutTelegraphs += 1
                timedOutBodyIDs.formUnion(bodyIDs)
            }
        }
        timer += dt
        guard timer >= cfg.scanInterval else { return }
        timer = 0
        lastScanAt = sim.time
        // 2) dynamic body sweep
        let w = sim.world
        let bodies = sim.bodies.bodies
        // precompute AABBs once (O(n) instead of O(n^2) part loops)
        var boxes: [(SIMD3<Float>, SIMD3<Float>)] = []
        boxes.reserveCapacity(bodies.count)
        for b in bodies { boxes.append(b.worldAABB()) }
        // P0-WD2: sweep bottom-up so support flags cascade from voxel/ground-anchored bodies
        let order = Array(bodies.indices).sorted { boxes[$0].0.y < boxes[$1].0.y }
        var supportedFlags = [Bool](repeating: false, count: bodies.count)
        var aliveIDs = Set<Int>()
        var floating = 0
        for bi in order {   // P0-WD2: bottom-up cascade
            let b = bodies[bi]
            if b.kinematic { supportedFlags[bi] = true; continue }   // voxel-backed telegraph counts as support
            if b.lifted { supportedFlags[bi] = true }
            aliveIDs.insert(b.id)
            if !(b.pos.x.isFinite && b.pos.y.isFinite && b.pos.z.isFinite)
                || !(b.vel.x.isFinite && b.vel.y.isFinite && b.vel.z.isFinite) {
                // physics blow-up: remove outright (a NaN body can never re-enter the sim)
                sim.fx?.emitDebrisBits(at: SIMD3<Float>(0, w.groundTopM + 2, 0), color: SIMD3(0.32, 0.31, 0.29), count: 8, speed: 2.5, size: max(w.s * 0.6, 0.05))
                sim.bodies.forceRemove(b)
                removedFragments += 1
                continue
            }
            let (blo, bhi) = boxes[bi]
            let baseSupported = Self.hasSupportBelow(lo: blo, hi: bhi, world: w, otherBoxes: [], selfIndex: bi, probeDepth: cfg.supportProbeDepth, supportedFlags: nil)
            var supported = baseSupported
            if !supported {
                supported = Self.hasSupportBelow(lo: blo, hi: bhi, world: w, otherBoxes: boxes, selfIndex: bi, probeDepth: cfg.supportProbeDepth, supportedFlags: supportedFlags)
            }
            supportedFlags[bi] = supported
            let slow = simd_length(b.vel) < cfg.slowSpeed && simd_length(b.omega) < cfg.slowOmega
            if b.lifted { unsupportedTime[b.id] = nil; continue }   // tornado-lifted: legitimately airborne
            if !supported {
                floating += 1
                floatingIDs.insert(b.id)
                let t = (unsupportedTime[b.id] ?? 0) + cfg.scanInterval
                unsupportedTime[b.id] = t
                if t >= cfg.shatterAfter && b.voxelTotal < 400 {
                    // P0-WD: perpetual faller. A small fragment that has had no support path for
                    // the full shatter timeout while still moving is tunnelling or wedged in a
                    // pile void; it will never land, never bake, and never satisfy the "slow"
                    // rules. Convert it to debris particles so nothing survives unsupported.
                    sim.fx?.emitDebrisBits(at: b.pos, color: SIMD3(0.32, 0.31, 0.29), count: 10, speed: 2.5, size: max(w.s * 0.7, 0.05))
                    sim.bodies.forceRemove(b)
                    removedFragments += 1
                    forceShatters += 1
                    unsupportedTime[b.id] = nil
                    stationTime[b.id] = nil
                    continue
                }
                if slow {
                    let st = (stationTime[b.id] ?? 0) + cfg.scanInterval
                    stationTime[b.id] = st
                    if t >= cfg.wakeAfter && st >= cfg.wakeAfter && !b.touching {
                        // force wake: it is resting mid-air (or wedged) and must keep falling
                        b.sleepTimer = 0
                        b.vel += SIMD3<Float>(0, -0.6, 0)
                        b.omega += SIMD3<Float>(0.15, 0.05, -0.1)
                        forcedWakes += 1
                    }
                    if t >= cfg.wakeAfter && b.touching {
                        // touching but NOT supported: resting on a sliver / edge that will not
                        // hold. Nudge so contact resolution re-evaluates.
                        b.sleepTimer = 0
                        b.vel += SIMD3<Float>(0, -0.25, 0)
                        b.omega += SIMD3<Float>(0.2, 0, 0)
                        forcedWakes += 1
                    }
                    if st >= cfg.shatterAfter {
                        if b.voxelTotal >= cfg.minChunkVoxels {
                            sim.bodies.forceShatter(b, world: w, fx: sim.fx)
                        } else {
                            sim.fx?.emitDebrisBits(at: b.pos, color: SIMD3(0.32, 0.31, 0.29), count: 8, speed: 2.5, size: max(w.s * 0.6, 0.05))
                            sim.bodies.forceRemove(b)
                            removedFragments += 1
                        }
                        forceShatters += 1
                        unsupportedTime[b.id] = nil
                        stationTime[b.id] = nil
                    }
                } else {
                    stationTime[b.id] = 0
                }
            } else {
                floatingIDs.remove(b.id)
                unsupportedTime[b.id] = nil
                stationTime[b.id] = nil
            }
        }
        for (id, _) in lastPos where !aliveIDs.contains(id) { lastPos.removeValue(forKey: id) }
        for id in unsupportedTime.keys where !aliveIDs.contains(id) { unsupportedTime.removeValue(forKey: id) }
        for id in stationTime.keys where !aliveIDs.contains(id) { stationTime.removeValue(forKey: id) }
        for id in floatingIDs where !aliveIDs.contains(id) { floatingIDs.remove(id) }
        for id in timedOutBodyIDs where !aliveIDs.contains(id) { timedOutBodyIDs.remove(id) }
        floatingBodies = floating
    }
}
