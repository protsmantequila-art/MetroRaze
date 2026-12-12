import Foundation
#if canImport(simd)
import simd
#endif

// MARK: - test-tower-8f.json schema (Codable)

struct TowerPattern: Decodable {
    struct Cond: Decodable { let axis: String; let mod: Int; let rem: Int }
    let anyOf: [Cond]
}

struct TowerBox: Decodable {
    let mat: Int
    let min: [Int]
    let max: [Int]
    let embed: Bool?
    let pattern: TowerPattern?
}

struct TowerItem: Decodable {
    let kind: String
    let mat: Int?
    let min: [Int]?
    let max: [Int]?
    let embed: Bool?
    let pattern: TowerPattern?
    let floor: Int?
    let prefab: String?
    let origin: [Int]?
    let rotY: Int?
}

struct TowerLayer: Decodable {
    let name: String
    let items: [TowerItem]
}

struct TowerPrefab: Decodable {
    let size: [Int]
    let boxes: [TowerBox]
}

struct TowerMaterialDef: Decodable {
    let id: Int
    let name: String
    let hex: String
    let roughness: Float
    let metalness: Float
    let hp: Float
    let densityKgM3: Float
}

struct TowerPropInstance: Decodable {
    let id: String
    let floor: Int?
    let anchor: [Int]?
    let kind: String?
    let direction: String?
    let part: String?
    let boxes: [TowerBox]
    let embed: Bool?
    let burstAxis: String?
    let freeEnd: [Int]?
    let linkedBox: String?
}

struct DrumParams: Decodable {
    struct Explosion: Decodable {
        let delaySec: [Float]
        let fireballRadiusM: Float
        let blastRadiusM: Float
        let damageHpAtCenter: Float
        let shrapnelShards: Int?
        let secondaryFireSec: Float?
    }
    struct Chain: Decodable {
        let radiusM: Float
        let cookOffProbabilityByDistanceM: [[Float]]
    }
    struct Trigger: Decodable {
        let fireExposureSec: Float?
        let impactSpeedMps: Float?
        let blastOverpressure: Float?
    }
    let explosion: Explosion
    let chain: Chain
    let trigger: Trigger?
}

struct PipeParams: Decodable {
    struct Burst: Decodable { let durationSec: [String: Float] }
    struct Spray: Decodable { let coneHalfAngleDeg: Float; let speedMps: [Float]; let reachM: Float? }
    struct Particles: Decodable {
        struct Jet: Decodable { let ratePerSec: Float }
        let jetDroplets: Jet
    }
    let burst: Burst
    let spray: Spray
    let particles: Particles
}

struct EboxParams: Decodable {
    struct Sparks: Decodable {
        let burstCount: [Int]
        let repeatEverySec: [Float]
        let activeSec: Float
        let lightRadiusM: Float
        let lightIntensity: Float
    }
    struct Ignition: Decodable {
        let radiusM: Float
        let igniteOilDrumProbabilityPerSpark: Float
        let maxIgnitionChecksPerSec: Float
    }
    struct Trigger: Decodable { let wetWithin2_5m: Float? }
    let sparks: Sparks
    let ignition: Ignition
    let trigger: Trigger?
}

struct TowerProps: Decodable {
    struct Group<P: Decodable>: Decodable {
        let instances: [TowerPropInstance]
        let params: P
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            instances = try c.decode([TowerPropInstance].self, forKey: .instances)
            params = try P(from: decoder)
        }
        enum Key: String, CodingKey { case instances }
    }
    let oil_drum: Group<DrumParams>
    let water_pipe: Group<PipeParams>
    let electrical_box_and_wire: Group<EboxParams>
}

struct TowerBlueprintFile: Decodable {
    struct Grid: Decodable { let sizeVoxels: [Int] }
    struct Floors: Decodable { let count: Int; let floorHeightVoxels: Int }
    let name: String
    let voxelSizeMeters: Float
    let grid: Grid
    let floors: Floors
    let materials: [TowerMaterialDef]
    let prefabs: [String: TowerPrefab]
    let layers: [TowerLayer]
    let chainReactionProps: TowerProps

    static func loadBundled() throws -> TowerBlueprintFile {
        try ArtCatalog.loadResource(TowerBlueprintFile.self, name: "test-tower-8f")
    }
}

// MARK: - Painted tower model (parts index for the member graph / rigid bodies)

enum TowerLayerKind: Int {
    case slab, finish, beamMain, beamSecondary, column, curtainFrame, curtainGlass, core, partition, decor, roof, furniture, prop
}

/// One blueprint box (or prefab instance bounding box) in WORLD cells (inclusive).
struct TowerPart {
    var minC: SIMD3<Int>
    var maxC: SIMD3<Int>
    var mat: UInt8
    var layer: TowerLayerKind
    var storey: Int          // 1..8 (contents / members), slabs use their slab index 1..9
    var member: Int = -1     // owning member (MemberGraph index) — parts released together
    var voxels: Int = 0      // painted voxel count at generation
    var prop: Int = -1       // chain-reaction prop index (props layer)

    var sizeCells: SIMD3<Int> { maxC &- minC &+ 1 }
    var volumeCells: Int { let s = sizeCells; return s.x * s.y * s.z }
}

struct TowerModel {
    var originCell: SIMD3<Int>      // world cell of blueprint (0,0,0)
    var sizeCells: SIMD3<Int>
    var parts: [TowerPart] = []
    var floorHeight = 36
    var floors = 8
    var columnMins: [Int] = [11, 55, 99, 143]
    var bayBounds: [(Int, Int)] = [(7, 57), (58, 101), (102, 152)]
    var paintedVoxels = 0
    var glassBoxes: [(SIMD3<Int>, SIMD3<Int>)] = []
    var props: [TowerPropInstance] = []
    var propKinds: [String] = []
    var drumParams: DrumParams?
    var pipeParams: PipeParams?
    var eboxParams: EboxParams?

    /// Blueprint-local coords -> world cell.
    func world(_ l: SIMD3<Int>) -> SIMD3<Int> { l &+ originCell }

    func bay(ofLocal v: Int) -> Int {
        for (i, b) in bayBounds.enumerated() where v >= b.0 && v <= b.1 { return i }
        return v < bayBounds[0].0 ? 0 : 2
    }

    /// Storey (1..8) of a blueprint-local y.
    func storey(ofLocalY y: Int) -> Int { max(1, min(floors, y / floorHeight + 1)) }
}

/// Replicates validate_v3.py's expansion: inclusive boxes, anyOf patterns relative to the box min,
/// prefab rotY in 90 degree steps ((x,y,z) -> (z, y, sx-1-x), size -> (sz, sy, sx)), embed overwrites,
/// layers painted in order, then chain-reaction prop boxes.
enum TowerPainter {
    struct Stats { var painted = 0; var overlapsRejected = 0 }

    static func paint(_ bp: TowerBlueprintFile, into world: VoxelWorld, origin: SIMD3<Int>) -> TowerModel {
        var model = TowerModel(originCell: origin,
                               sizeCells: SIMD3(bp.grid.sizeVoxels[0], bp.grid.sizeVoxels[1], bp.grid.sizeVoxels[2]))
        model.floorHeight = bp.floors.floorHeightVoxels
        model.floors = bp.floors.count
        var stats = Stats()

        func paintBox(_ mn: SIMD3<Int>, _ mx: SIMD3<Int>, mat: Int, pattern: TowerPattern?, embed: Bool,
                      rot: Int = 0, prefabSize: SIMD3<Int> = .zero, offset: SIMD3<Int> = .zero) -> Int {
            let vid = ArtCatalog.voxelID(forTowerMaterial: mat)
            var n = 0
            for x in mn.x...mx.x {
                for y in mn.y...mx.y {
                    for z in mn.z...mx.z {
                        if let pat = pattern {
                            var keep = false
                            for c in pat.anyOf {
                                let v: Int
                                switch c.axis { case "x": v = x - mn.x; case "y": v = y - mn.y; default: v = z - mn.z }
                                if v % c.mod == c.rem { keep = true; break }
                            }
                            if !keep { continue }
                        }
                        var p = SIMD3<Int>(x, y, z)
                        var size = prefabSize
                        for _ in 0..<(rot / 90) {
                            p = SIMD3<Int>(p.z, p.y, size.x - 1 - p.x)
                            size = SIMD3<Int>(size.z, size.y, size.x)
                        }
                        let w = origin &+ offset &+ p
                        guard world.inBounds(w.x, w.y, w.z) else { continue }
                        let i = world.index(w.x, w.y, w.z)
                        if !embed && world.voxels[i] != 0 { stats.overlapsRejected += 1; continue }
                        world.voxels[i] = vid
                        n += 1
                    }
                }
            }
            stats.painted += n
            return n
        }

        func rotatedBounds(_ mn: SIMD3<Int>, _ mx: SIMD3<Int>, rot: Int, size: SIMD3<Int>) -> (SIMD3<Int>, SIMD3<Int>) {
            var a = mn, b = mx, sz = size
            for _ in 0..<(rot / 90) {
                let na = SIMD3<Int>(a.z, a.y, sz.x - 1 - b.x)
                let nb = SIMD3<Int>(b.z, b.y, sz.x - 1 - a.x)
                a = na; b = nb
                sz = SIMD3<Int>(sz.z, sz.y, sz.x)
            }
            return (a, b)
        }

        func layerKind(_ name: String, mat: Int?, prefab: String?) -> TowerLayerKind {
            switch name {
            case "slabs": return .slab
            case "finish": return .finish
            case "beams": return prefab == "beam_secondary_x" ? .beamSecondary : .beamMain
            case "columns": return .column
            case "curtainWall": return mat == 104 ? .curtainGlass : .curtainFrame
            case "coreWalls": return .core
            case "partitions": return .partition
            case "decor": return .decor
            case "roofEquipment": return .roof
            case "furniture": return .furniture
            default: return .decor
            }
        }

        for layer in bp.layers {
            for it in layer.items {
                if it.kind == "box", let mn = it.min, let mx = it.max, let mat = it.mat {
                    let a = SIMD3(mn[0], mn[1], mn[2]), b = SIMD3(mx[0], mx[1], mx[2])
                    let n = paintBox(a, b, mat: mat, pattern: it.pattern, embed: it.embed ?? false)
                    // pattern boxes (rebar meshes) live inside their concrete part: no part of their own
                    if it.pattern == nil {
                        let kind = layerKind(layer.name, mat: mat, prefab: nil)
                        var part = TowerPart(minC: origin &+ a, maxC: origin &+ b, mat: ArtCatalog.voxelID(forTowerMaterial: mat),
                                             layer: kind, storey: it.floor ?? 1)
                        part.voxels = n
                        model.parts.append(part)
                        if kind == .curtainGlass { model.glassBoxes.append((part.minC, part.maxC)) }
                    }
                } else if it.kind == "prefab", let name = it.prefab, let pf = bp.prefabs[name], let o = it.origin {
                    let rot = it.rotY ?? 0
                    let size = SIMD3(pf.size[0], pf.size[1], pf.size[2])
                    let off = SIMD3(o[0], o[1], o[2])
                    var n = 0
                    for box in pf.boxes {
                        n += paintBox(SIMD3(box.min[0], box.min[1], box.min[2]), SIMD3(box.max[0], box.max[1], box.max[2]),
                                      mat: box.mat, pattern: box.pattern, embed: (it.embed ?? false) || (box.embed ?? false),
                                      rot: rot, prefabSize: size, offset: off)
                    }
                    let kind = layerKind(layer.name, mat: nil, prefab: name)
                    if kind == .partition {
                        // one part per wall leaf (keeps the door opening)
                        for box in pf.boxes {
                            let (a, b) = rotatedBounds(SIMD3(box.min[0], box.min[1], box.min[2]), SIMD3(box.max[0], box.max[1], box.max[2]), rot: rot, size: size)
                            var part = TowerPart(minC: origin &+ off &+ a, maxC: origin &+ off &+ b,
                                                 mat: ArtCatalog.voxelID(forTowerMaterial: box.mat), layer: kind, storey: it.floor ?? 1)
                            let v = part.sizeCells
                            part.voxels = v.x * v.y * v.z
                            model.parts.append(part)
                        }
                    } else {
                        let (a, b) = rotatedBounds(.zero, size &- 1, rot: rot, size: size)
                        var part = TowerPart(minC: origin &+ off &+ a, maxC: origin &+ off &+ b,
                                             mat: ArtCatalog.voxelID(forTowerMaterial: pf.boxes[0].mat), layer: kind, storey: it.floor ?? 1)
                        part.voxels = n
                        model.parts.append(part)
                    }
                }
            }
        }
        // chain-reaction props (embed per instance)
        let groups: [(String, [TowerPropInstance])] = [
            ("oil_drum", bp.chainReactionProps.oil_drum.instances),
            ("water_pipe", bp.chainReactionProps.water_pipe.instances),
            ("electrical", bp.chainReactionProps.electrical_box_and_wire.instances),
        ]
        for (kind, list) in groups {
            for inst in list {
                let pi = model.props.count
                model.props.append(inst)
                model.propKinds.append(kind)
                var lo = SIMD3<Int>(Int.max, Int.max, Int.max), hi = SIMD3<Int>(Int.min, Int.min, Int.min)
                var n = 0
                var dominant = 0
                for b in inst.boxes {
                    let a = SIMD3(b.min[0], b.min[1], b.min[2]), c = SIMD3(b.max[0], b.max[1], b.max[2])
                    n += paintBox(a, c, mat: b.mat, pattern: b.pattern, embed: inst.embed ?? false)
                    lo = pointwiseMin(lo, a); hi = pointwiseMax(hi, c)
                    if dominant == 0 { dominant = b.mat }
                }
                var part = TowerPart(minC: origin &+ lo, maxC: origin &+ hi, mat: ArtCatalog.voxelID(forTowerMaterial: dominant),
                                     layer: .prop, storey: inst.floor ?? 1)
                part.voxels = n
                part.prop = pi
                model.parts.append(part)
            }
        }
        model.drumParams = bp.chainReactionProps.oil_drum.params
        model.pipeParams = bp.chainReactionProps.water_pipe.params
        model.eboxParams = bp.chainReactionProps.electrical_box_and_wire.params
        model.paintedVoxels = stats.painted
        model.splitSlabsIntoPanels()
        return model
    }
}

extension TowerModel {
    /// Slab + finish boxes cover the whole plate; split them into the 3 x 3 bay panels (member graph nodes).
    mutating func splitSlabsIntoPanels() {
        var out: [TowerPart] = []
        out.reserveCapacity(parts.count + 16 * 9)
        for p in parts {
            if p.layer == .slab || p.layer == .finish {
                for j in 0..<3 {
                    for i in 0..<3 {
                        var q = p
                        q.minC.x = max(p.minC.x, originCell.x + bayBounds[i].0)
                        q.maxC.x = min(p.maxC.x, originCell.x + bayBounds[i].1)
                        q.minC.z = max(p.minC.z, originCell.z + bayBounds[j].0)
                        q.maxC.z = min(p.maxC.z, originCell.z + bayBounds[j].1)
                        if q.minC.x > q.maxC.x || q.minC.z > q.maxC.z { continue }
                        q.voxels = q.volumeCells
                        out.append(q)
                    }
                }
            } else {
                out.append(p)
            }
        }
        parts = out
    }
}
