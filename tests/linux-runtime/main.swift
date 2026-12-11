import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures: [String] = []
func check(_ c: Bool, _ msg: String) { print((c ? "  PASS " : "  FAIL ") + msg); if !c { failures.append(msg) } }
func ms(_ t: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(t) * 1000) }

let art = ArtCatalog.loadBundled()
var t0 = Date()
let core = SimCore(art: art, highTier: false)
print("== T1 tower generation (\(ms(t0)))")
let w = core.world
guard let tower = core.tower, let mg = core.members else { print("no tower"); exit(1) }
print("  grid \(w.sizeX)x\(w.sizeY)x\(w.sizeZ) s=\(w.s) groundY=\(w.groundY) painted=\(tower.paintedVoxels) parts=\(tower.parts.count) members=\(mg.count)")
let o0 = tower.originCell
let solidTower = w.countMaterials(x0: o0.x, y0: o0.y, z0: o0.z, x1: o0.x + 159, y1: o0.y + 299, z1: o0.z + 159) { _ in true }
check(solidTower == 1871484, "tower solid voxels == JSON stats 1,871,484 (got \(solidTower))")
let o = tower.originCell
func cnt(_ m: Int32) -> Int { w.countMaterials(x0: o.x, y0: o.y, z0: o.z, x1: o.x + 159, y1: o.y + 299, z1: o.z + 159) { $0 == UInt8(m) } }
let expect: [(Int32, Int)] = [(MR_MAT_REBAR, 151003), (MR_MAT_CONC_CORE, 94560), (MR_MAT_CONC_SKIN, 791345), (MR_MAT_GLASS_CURTAIN, 100832), (MR_MAT_WIN_FRAME, 210504), (MR_MAT_BRICK_PART, 123424), (MR_MAT_WOOD_FLOOR, 163840), (MR_MAT_WOOD_FURN, 135296), (MR_MAT_TRIM, 71128), (MR_MAT_DRUM, 10080), (MR_MAT_PIPE, 4864), (MR_MAT_EBOX, 2016), (MR_MAT_WIRE, 832), (MR_MAT_ROOF_HVAC, 11760)]
var matOK = true
for (m, n) in expect { let c = cnt(m); if c != n { matOK = false; print("   mat \(m): \(c) vs \(n)") } }
check(matOK, "per-material counts match the JSON stats (14 materials)")
let sp = core.spawnPoint
let spc = w.cell(at: sp)
check(!w.boxOverlapsSolid(min: sp + SIMD3(-0.3, 0.01, -0.3), max: sp + SIMD3(0.3, 1.8, 0.3)), "spawn \(sp) is clear (player capsule box)")
check(spc.y == w.groundY + 1, "spawn stands on the paving top (cell y \(spc.y))")
// glass alignment: every curtain pane voxel is 1 thick and sits on a frame / slab below or glass
var misaligned = 0, panes = 0
for (mn, mx) in tower.glassBoxes {
    panes += 1
    let thin = (mx.x == mn.x) || (mx.z == mn.z)
    if !thin { misaligned += 1; continue }
    let below = w.get(mn.x, mn.y - 1, mn.z)
    if below == 0 { misaligned += 1 }
}
check(panes == 510 && misaligned == 0, "510 curtain panes, 1 voxel thick, seated (no gaps below): panes=\(panes) bad=\(misaligned)")
check(tower.originCell.y == w.groundY + 1, "tower base sits on the ground top (MR_DEMO_GROUND_TOP_M)")
let ch = core.chain!
check(ch.drumCount == 35 && ch.pipeCount == 32 && ch.eboxCount == 32, "props: drums \(ch.drumCount)/35 pipes \(ch.pipeCount)/32 electrical \(ch.eboxCount)/32")
print("  member solve \(String(format: "%.3f", mg.lastSolveMs)) ms; max ratio \(mg.maxRatio)")

func cutMember(_ mi: Int, band: Int = 12) {
    let m = core.members!.member(mi)
    let y0 = (m.boxMin.y + m.boxMax.y) / 2 - band / 2
    for z in m.boxMin.z...m.boxMax.z { for y in y0..<(y0 + band) { for x in m.boxMin.x...m.boxMax.x { core.world.setVoxel(x, y, z, 0) } } }
}
struct RunStats { var frames = 0; var maxFrameMs = 0.0; var totalMs = 0.0; var maxBodies = 0 }
func run(_ seconds: Float, dt: Float = 1.0 / 60.0, quietLog: Bool = false) -> RunStats {
    var st = RunStats()
    let n = Int(seconds / dt)
    for _ in 0..<n {
        let t = Date()
        core.update(dt: dt)
        let e = Date().timeIntervalSince(t) * 1000
        st.frames += 1; st.totalMs += e; st.maxFrameMs = max(st.maxFrameMs, e); st.maxBodies = max(st.maxBodies, core.bodies.activeCount)
    }
    return st
}
func summary(_ name: String, _ st: RunStats) {
    let mg = core.members!
    print("  [\(name)] failed \(mg.failedCount)/\(mg.count) telegraphs \(core.telegraphsStarted) cancelled \(core.telegraphsCancelled) bodies now \(core.bodies.activeCount) max \(st.maxBodies) splits \(core.bodies.splitCount) impacts \(core.bodies.impactCount) baked \(core.bodies.bakedVoxels) vox / \(core.bodies.bakedJobs) jobs, pending \(core.bodies.pendingBakeJobs), rebar hangers \(core.rebar.hangers.count) torn \(core.rebar.tornCount)")
    print(String(format: "     frame avg %.2f ms max %.1f ms; member solve max %.3f ms", st.totalMs / Double(max(st.frames, 1)), st.maxFrameMs, mg.maxSolveMs))
}
func logTail(_ k: Int = 12) { for l in core.collapseLog.suffix(k) { print("     | " + l) } }

print("== T2 collapse chain")
// S1: one corner column (storey 1) removed -> must hold
core.reset()
var mgr = core.members!
cutMember(mgr.columnIndex(storey: 1, a: 0, b: 0))
var st = run(6)
summary("S1 corner column", st)
logTail()
check(core.members!.failedCount <= 1, "S1: one corner column removed -> no collapse (failed \(core.members!.failedCount))")

// S2: two adjacent columns (south row) -> telegraph then collapse
core.reset(); mgr = core.members!
print(String(format: "  reset in %.1f ms", core.lastResetMs))
cutMember(mgr.columnIndex(storey: 1, a: 0, b: 0)); cutMember(mgr.columnIndex(storey: 1, a: 1, b: 0))
st = run(3)
let telegraphSeen = core.telegraphsStarted > 0
let tiltBodies = core.bodies.bodies.filter { $0.kinematic }.count
st = run(9)
summary("S2 two adjacent", st)
logTail(16)
check(telegraphSeen, "S2: telegraph started (\(core.telegraphsStarted))")
check(core.members!.failedCount > 6, "S2: partial collapse after telegraph (failed \(core.members!.failedCount))")

// S3: all storey-1 columns -> full cascade
core.reset(); mgr = core.members!
for a in 0..<4 { for b in 0..<4 { cutMember(mgr.columnIndex(storey: 1, a: a, b: b)) } }
let mcore = mgr.coreIndex(storey: 1); cutMember(mcore, band: 14)
st = run(14)
summary("S3 all storey-1", st)
logTail(10)
check(core.members!.failedCount > 300, "S3: full cascade (failed \(core.members!.failedCount)/400)")
let left = core.world.countMaterials(x0: o.x, y0: o.y + 40, z0: o.z, x1: o.x + 159, y1: o.y + 299, z1: o.z + 159) { LevelSession.isTowerMaterial($0) }
print("  tower material above 4 m remaining: \(left)")

// rubble baking: let the S3 cascade settle completely
var settleT: Float = 0
while settleT < 40 && (core.bodies.activeCount > 0 || core.bodies.pendingBakeJobs > 0) { _ = run(0.5); settleT += 0.5 }
print("== T3 rubble baking")
print("  settled after +\(settleT) s: bodies \(core.bodies.activeCount) pending bakes \(core.bodies.pendingBakeJobs) baked \(core.bodies.bakedVoxels) vox in \(core.bodies.bakedJobs) jobs, overflow \(core.bodies.overflowBakes)")
check(core.bodies.bakedVoxels > 500_000, "debris baked back into the voxel grid as static rubble (\(core.bodies.bakedVoxels) vox)")
check(core.bodies.activeCount == 0 && core.bodies.pendingBakeJobs == 0, "all rigid bodies settled and baked (bodies \(core.bodies.activeCount))")
let solidNow = core.world.countSolidAboveGround()
let rubbleMat = core.world.countMaterials(x0: 0, y0: w.groundY + 1, z0: 0, x1: w.sizeX - 1, y1: w.sizeY - 1, z1: w.sizeZ - 1) { $0 == UInt8(MR_MAT_RUBBLE) }
let pileTop = (w.groundY + 1..<w.sizeY).last { y in core.world.countMaterials(x0: o.x - 40, y0: y, z0: o.z - 40, x1: o.x + 199, y1: y, z1: o.z + 199) { $0 != 0 } > 2000 } ?? 0
check(Float(solidNow) > 0.6 * Float(core.world.totalSolidAtStart), "mass kept as rubble: \(solidNow)/\(core.world.totalSolidAtStart) solid voxels above ground (\(rubbleMat) RUBBLE), dense pile top \(String(format: "%.1f", Float(pileTop - w.groundY) * w.s)) m")

print("== T4 chain reactions")
core.reset()
let chn = core.chain!
// pick the drum with the most other drums within 2.5 m
var bestDrum = 0, bestN = -1
for (i, p) in chn.props.enumerated() where p.kind == .drum {
    let n = chn.props.filter { $0.kind == .drum && simd_distance($0.center, p.center) < 2.5 }.count
    if n > bestN { bestN = n; bestDrum = i }
}
let dc = chn.props[bestDrum].center
print("  igniting drum \(chn.props[bestDrum].id) at \(dc) (\(bestN - 1) drums within 2.5 m)")
core.explode(at: dc, radius: 0.35, damage: 400, source: .rpg)
_ = run(8)
print("  exploded \(chn.explodedCount) burst \(chn.burstCount) sparking \(chn.sparkingCount) ignitions-from-sparks \(chn.ignitionsFromSparks)")
for l in chn.log.prefix(10) { print("     | " + l) }
check(chn.explodedCount >= 2, "drum cook-off chain: \(chn.explodedCount) drums exploded from one hit")
// pipes / electrical: blast the storey-1 core zone with an RPG-size hit next to a pipe and an e-box
if let pipe = chn.props.firstIndex(where: { $0.kind == .pipe && $0.state == .intact }) {
    core.explode(at: chn.props[pipe].center, radius: 0.5, damage: 600, source: .rpg)
}
if let eb = chn.props.firstIndex(where: { $0.kind == .ebox && $0.state == .intact }) {
    core.explode(at: chn.props[eb].center, radius: 0.5, damage: 600, source: .rpg)
}
_ = run(3)
check(chn.burstCount >= 1, "water pipe burst into a jet (\(chn.burstCount))")
check(chn.sparkingCount >= 1 || chn.props.contains { ($0.kind == .ebox || $0.kind == .wire) && $0.state == .sparking }, "electrical box sparking (\(chn.sparkingCount))")

print("== T5 disasters")
func towerVox() -> Int { core.world.countMaterials(x0: o.x, y0: o.y, z0: o.z, x1: o.x + 159, y1: o.y + 299, z1: o.z + 159) { LevelSession.isTowerMaterial($0) } }
func glassVox() -> Int { core.world.countMaterials(x0: o.x, y0: o.y, z0: o.z, x1: o.x + 159, y1: o.y + 299, z1: o.z + 159) { $0 == UInt8(MR_MAT_GLASS_CURTAIN) } }
core.reset()
let g0 = glassVox()
core.disasters.startQuake(magnitude: 8.5)
var peak: Float = 0, maxLat: Float = 0
for _ in 0..<(30 * 60) { core.update(dt: 1.0 / 60.0); peak = max(peak, core.disasters.currentPGA); maxLat = max(maxLat, core.members!.lateralPGA) ; if core.disasters.quake == nil { break } }
_ = run(4)
let g1 = glassVox()
print("  quake M8.5: peak PGA \(peak) g, glass \(g0) -> \(g1), failed members \(core.members!.failedCount), telegraphs \(core.telegraphsStarted), log \(core.disasters.log)")
check(peak > 1.0 && core.disasters.quake == nil, "quake M8.5 ran its envelope (peak \(peak) g) and ended")
check(g1 < g0, "quake shook glass out of the curtain wall (\(g0 - g1) voxels)")
check(core.members!.failedCount > 0 || core.telegraphsStarted > 0, "quake lateral load reached the member graph (failed \(core.members!.failedCount), telegraphs \(core.telegraphsStarted))")

core.reset()
let tv0 = towerVox()
let focus = SIMD3<Float>(Float(o.x + 80), 0, Float(o.z + 80)) * w.s
core.disasters.startTornado(core: core, focus: focus)
var maxLift = 0, tornadoFrames = 0
for f in 0..<(25 * 60) { core.update(dt: 1.0 / 60.0); maxLift = max(maxLift, core.disasters.liftedBodies.count); tornadoFrames += 1
    if f % 240 == 0, let tn = core.disasters.tornado { print("   t=\(f / 60)s base \(tn.base) lifted \(core.disasters.liftedBodies.count) bodies \(core.bodies.activeCount) failed \(core.members!.failedCount)") } }
let tv1 = towerVox()
let windAtCore = core.disasters.tornado.map { simd_length(core.disasters.vortexWind(at: $0.base + SIMD3($0.coreRadius, 2, 0))) } ?? 0
print("  tornado 25 s: tower voxels \(tv0) -> \(tv1), max lifted bodies \(maxLift), wind at core radius \(windAtCore) m/s")
check(tv1 < tv0, "tornado stripped voxels from the tower (\(tv0 - tv1))")
check(maxLift > 0, "tornado lifted debris bodies (max \(maxLift))")
core.disasters.reset()

core.reset()
let tv2 = towerVox()
core.disasters.startMeteors(core: core, focus: focus)
_ = run(14)
let tv3 = towerVox()
print("  meteors: impacts \(core.disasters.meteorImpacts), in flight \(core.disasters.meteors.count), tower voxels \(tv2) -> \(tv3)")
check(core.disasters.meteorImpacts == 8 && core.disasters.meteors.isEmpty && tv3 < tv2, "meteor shower: all 8 meteors impacted after the 2 s warning")

print("== T6 levels L1-L3 (stars, unlocks, UserDefaults)")
LevelProgress.defaults = UserDefaults(suiteName: "mrv3-test")!
LevelProgress.reset()
check(LevelProgress.isUnlocked(level: 0) && !LevelProgress.isUnlocked(level: 1) && !LevelProgress.isUnlocked(level: 2), "fresh profile: only L1 unlocked")
for i in 0..<3 {
    t0 = Date()
    core.load(scene: .demolition, content: .level(i))
    guard let lv = core.level else { check(false, "L\(i + 1) level session"); continue }
    let lo = lv.def.loadout
    print("  L\(i + 1) \(lv.def.name): load \(ms(t0)), buildings \(lv.layout.buildings.map { $0.name }), loadout c4 \(lo.c4Charges) rpg \(lo.rpgRockets) he \(lo.shapedHeCharges) budget \(lo.explosiveBudgetUnits), weapons \(lv.allowedWeapons.map { "\($0)" }.sorted()), limit \(lv.def.timeLimitSec) s, sector \(lv.def.safeCollapseSector.azimuthDeg)±\(lv.def.safeCollapseSector.halfAngleDeg)°")
    check(lv.layout.buildings.count == lv.def.protectedBuildings.count, "L\(i + 1): \(lv.layout.buildings.count) protected buildings placed")
    let sp = core.spawnPoint
    check(!core.world.boxOverlapsSolid(min: sp + SIMD3(-0.3, 0.01, -0.3), max: sp + SIMD3(0.3, 1.8, 0.3)), "L\(i + 1): spawn clear")
    let _ = lv.forceEvaluate(world: core.world, deposit: (core.bodies.depositSum, core.bodies.depositCount))
    check(lv.demolitionPct < 0.5 && lv.worstCollateral < 0.5, "L\(i + 1): intact start (demolition \(lv.demolitionPct)% collateral \(lv.worstCollateral)%)")
    // spend explosives like a player: 2 C4 (or HE) units
    var used = 0
    for _ in 0..<2 where lv.consume(.c4) { used += 1 }
    check(lv.remainingUnits == lo.explosiveBudgetUnits - used, "L\(i + 1): explosive budget \(lo.explosiveBudgetUnits) -> \(lv.remainingUnits) after \(used) C4")
    // take the tower down: storey-1 columns + core
    let mgL = core.members!
    for a in 0..<4 { for b in 0..<4 { let m = mgL.member(mgL.columnIndex(storey: 1, a: a, b: b)); let y0 = (m.boxMin.y + m.boxMax.y) / 2 - 6
        for z in m.boxMin.z...m.boxMax.z { for y in y0..<(y0 + 12) { for x in m.boxMin.x...m.boxMax.x { core.world.setVoxel(x, y, z, 0) } } } } }
    let mc = mgL.member(mgL.coreIndex(storey: 1)); let yc = (mc.boxMin.y + mc.boxMax.y) / 2 - 7
    for z in mc.boxMin.z...mc.boxMax.z { for y in yc..<(yc + 14) { for x in mc.boxMin.x...mc.boxMax.x { core.world.setVoxel(x, y, z, 0) } } }
    var tt: Float = 0
    while tt < 90 { _ = run(0.5); tt += 0.5; if case .running = lv.outcome { continue }; if case .settling = lv.outcome { continue }; break }
    print("     outcome after \(tt) s: \(lv.outcome); demolition \(String(format: "%.1f", lv.demolitionPct))% collateral \(lv.collateral.mapValues { Int($0) }) sector dev \(String(format: "%.0f", lv.sectorDeviationDeg))° stars \(lv.stars()) saved \(LevelProgress.stars(level: i))")
    switch lv.outcome {
    case .success(let st): check(st >= 1 && LevelProgress.stars(level: i) == st, "L\(i + 1): cleared with \(st) star(s), persisted to UserDefaults")
    case .failed(let r): check(r.contains("collateral") || r.contains("stars"), "L\(i + 1): resolved as a fail (\(r)) by the level rules")
    default: check(false, "L\(i + 1): outcome resolved (still \(lv.outcome))")
    }
    if LevelProgress.stars(level: i) == 0 { LevelProgress.record(level: i, stars: 1) }   // unlock the next one for the sweep
    if i < 2 { check(LevelProgress.isUnlocked(level: i + 1), "L\(i + 2) unlocked after L\(i + 1) cleared") }
}
LevelProgress.reset()

print("== T7 layered audio + speed of sound (AudioEngine pure helpers, verbatim)")
let lis = SIMD3<Float>(0, 1.7, 0), rgt = SIMD3<Float>(1, 0, 0)
for d: Float in [3.4, 34, 170, 340] {
    let (dl, g, pn) = AudioEngine.spatialize(source: SIMD3(d, 1.7, 0), listener: lis, right: rgt, reference: 6)
    print(String(format: "  source %5.1f m right: delay %.3f s gain %.3f pan %+.2f", d, dl, g, pn))
}
let (d340, _, _) = AudioEngine.spatialize(source: SIMD3(0, 1.7, -340), listener: lis, right: rgt, reference: 6)
check(abs(d340 - 1.0) < 1e-4, "340 m away -> 1.000 s delay (d / 340 m/s): \(d340)")
let (_, gNear, _) = AudioEngine.spatialize(source: SIMD3(1, 1.7, 0), listener: lis, right: rgt, reference: 6)
let (_, gFar, pFar) = AudioEngine.spatialize(source: SIMD3(-200, 1.7, 0), listener: lis, right: rgt, reference: 6)
check(gNear > 0.95 && gFar < 0.1 && pFar < -0.7, "inverse-distance gain near \(gNear) far \(gFar), left pan \(pFar)")
let layerMap: [(SFX, AudioEngine.Layer)] = [(.collapse, .sub), (.concreteCrack, .crack), (.steelGroan, .steel), (.glassBreak, .glass), (.explosion, .blast), (.waterJet, .water), (.spark, .electric), (.beep, .ui)]
check(layerMap.allSatisfy { AudioEngine.layer(for: $0.0) == $0.1 } && AudioEngine.Layer.allCases.count == 8, "8 mix layers (sub/crack/steel/glass/blast/water/electric/ui) routing")
check(AudioEngine.subWeight(.bigExplosion) == 1 && AudioEngine.subWeight(.beep) == 0, "heavy events add a sub-bass thump")

print("== T8 dual scene switch (10 cm demo <-> 1 m city)")
t0 = Date()
core.load(scene: .city, content: .sandbox)
let cw = core.world
print("  city: grid \(cw.sizeX)x\(cw.sizeY)x\(cw.sizeZ) s=\(cw.s) load \(ms(t0)) solid \(cw.totalSolidAtStart) spawn \(core.spawnPoint) tower \(core.tower == nil ? "none" : "?") members \(core.members == nil ? "none" : "?")")
check(cw.sizeX == 512 && cw.sizeY == 128 && cw.sizeZ == 512 && cw.s == 1, "city grid 512x128x512 @ 1 m")
check(core.tower == nil && core.members == nil && core.level == nil, "city: demolition-only systems are off")
let csp = core.spawnPoint
check(!cw.boxOverlapsSolid(min: csp + SIMD3(-0.3, 0.05, -0.3), max: csp + SIMD3(0.3, 1.8, 0.3)), "city spawn clear")
core.explode(at: csp + SIMD3(0, 0, 25), radius: 6, damage: 600, source: .rpg)
_ = run(2)
t0 = Date()
core.load(scene: .demolition, content: .sandbox)
check(core.world.s == Float(0.1) && core.world.sizeX == 256 && core.tower != nil && core.members!.failedCount == 0, "back to the 10 cm tower (grid \(core.world.sizeX)x\(core.world.sizeY)x\(core.world.sizeZ), \(ms(t0)))")
print("FAILURES: \(failures.count)")
for f in failures { print("  - " + f) }
exit(Int32(failures.count))
