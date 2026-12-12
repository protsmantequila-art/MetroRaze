import Foundation
#if canImport(simd)
import simd
#endif

struct ArtMaterial: Codable {
    let id: Int
    let name: String
    let nameEn: String
    let hex: String
    let roughness: Float
    let metalness: Float
    let reflectivity: Float
    let emissive: String?
    let emissiveIntensity: Float?
    let hp: Float
    let explosive: Bool?
    let flammable: Bool?
    let colorJitter: Float?
}

struct ArtPaletteFile: Codable {
    let lighting: Lighting
    let materials: [ArtMaterial]
    struct Lighting: Codable {
        let sun: Sun
        let sky: Sky
        let ambient: Ambient?
        let fog: Fog?
        let bloom: Bloom?
        let tonemapping: Tonemap?
        struct Sun: Codable {
            let direction: [Float]
            let hex: String
            let intensity: Float
        }
        struct Sky: Codable {
            let zenith: Hex
            let horizon: Hex
            struct Hex: Codable { let hex: String }
        }
        struct Ambient: Codable {
            let hemisphereSkyHex: String?
            let hemisphereIntensity: Float?
            let hemisphereGroundHex: String?
            let ambientIntensity: Float?
            let aoStrength: QualityF?
        }
        struct Fog: Codable {
            let density: Float?
            let heightFalloff: Float?
            let far: Float?
            let near: Float?
        }
        struct Bloom: Codable {
            let threshold: Float?
            let strength: Float?
            let softKnee: Float?
            let radius: Float?
        }
        struct Tonemap: Codable {
            let exposure: Float?
            let high: Float?
            let medium: Float?
            // tolerate either nested quality or flat
            let quality: QualityExposure?
            struct QualityExposure: Codable {
                let high: Float?
                let medium: Float?
            }
        }
        struct QualityF: Codable { let high: Float?; let medium: Float? }
    }
}

struct CityBounds: Codable {
    let min: [Int]
    let max: [Int]
}

struct CityTower: Codable {
    let id: String?
    let bounds: CityBounds?
    let heightMeters: Float?
    let materialIds: [Int]?
}

struct CityStructure: Codable {
    let id: String
    let kind: String?
    let bounds: CityBounds
    let heightMeters: Float?
}

struct CityZone: Codable {
    let id: String
    let name: String
    let bounds: CityBounds
    let elevationY: Int?
    let materialIds: [Int]?
    let towers: [CityTower]?
    let structures: [CityStructure]?
    let podiums: [CityStructure]?
}

struct CityRoad: Codable {
    let id: String
    let bounds: CityBounds
    let widthM: Float?
}

struct CitySpawnPoint: Codable {
    let position: [Float]
    let yawDeg: Float
}

struct CitySpawns: Codable {
    let onFoot: CitySpawnPoint
    let tank: CitySpawnPoint
    let fighter: CitySpawnPoint
}

struct CityAirWall: Codable {
    let halfExtentFromCenterM: Float
    let hardClampM: Float?
    let hudWarnDistanceM: Float?
    let hudCriticalDistanceM: Float?
}

struct CityOuterBay: Codable {
    let airWall: CityAirWall
}

struct CityCoord: Codable {
    let gridSize: [Int]?
    let waterSurfaceY: Float?
    let roadBaseY: Int?
    let cityCenter: [Float]?
}

struct CitySpecFile: Codable {
    let coordinateSystem: CityCoord?
    let outerBay: CityOuterBay
    let zones: [CityZone]
    let roads: [CityRoad]?
    let spawns: CitySpawns
}

struct ArtCatalog {
    let palette: ArtPaletteFile
    let city: CitySpecFile
    let materialsGPU: [MaterialGPU]
    let sunDir: SIMD3<Float>
    let sunColor: SIMD3<Float>
    let skyZenith: SIMD3<Float>
    let skyHorizon: SIMD3<Float>
    let groundColor: SIMD3<Float>
    let hemiSky: SIMD3<Float>
    /// Hemisphere intensity. Lookdev (shader-lookdev.md §3) raises palette 0.55 -> 0.85 so shadowed
    /// facades read as warm-gray instead of black.
    let hemiIntensity: Float
    let sunIntensity: Float
    let penumbraRad: Float
    let fogHeightFalloff: Float
    let sunScatterBoost: Float
    let saturation: Float
    let bloomKnee: Float
    let exposure: Float
    let bloomThreshold: Float
    let bloomIntensity: Float
    let fogDensity: Float
    let fogMax: Float
    let seaLevel: Float
    let airWallHalf: Float
    let airWallHard: Float

    static func loadBundled() -> ArtCatalog {
        let palette = loadJSON(ArtPaletteFile.self, name: "palette")
        let city = loadJSON(CitySpecFile.self, name: "city-spec")
        return ArtCatalog(palette: palette, city: city)
    }

    init(palette: ArtPaletteFile, city: CitySpecFile) {
        self.palette = palette
        self.city = city
        self.sunDir = Self.normalize3(palette.lighting.sun.direction)
        self.sunColor = Self.hexToLinear(palette.lighting.sun.hex)
        self.skyZenith = Self.hexToLinear(palette.lighting.sky.zenith.hex)
        self.skyHorizon = Self.hexToLinear(palette.lighting.sky.horizon.hex)
        self.groundColor = Self.hexToLinear(palette.lighting.ambient?.hemisphereGroundHex ?? "#6B5646")
        self.hemiSky = Self.hexToLinear(palette.lighting.ambient?.hemisphereSkyHex ?? "#8FA9D6")
        self.hemiIntensity = max(palette.lighting.ambient?.hemisphereIntensity ?? 0.55, 1.05)
        self.sunIntensity = palette.lighting.sun.intensity
        self.penumbraRad = 1.2 * Float.pi / 180
        let tm = palette.lighting.tonemapping
        self.exposure = tm?.exposure ?? tm?.quality?.high ?? tm?.high ?? 0.95
        self.saturation = 1.05
        // lookdev §5: HDR threshold 2.4 / knee 0.6 so sunlit glass never blooms, neon/fire does.
        self.bloomThreshold = max(palette.lighting.bloom?.threshold ?? 1.0, 2.4)
        self.bloomKnee = 0.6
        self.bloomIntensity = palette.lighting.bloom?.strength ?? 0.45
        self.fogDensity = palette.lighting.fog?.density ?? 0.00055
        self.fogHeightFalloff = palette.lighting.fog?.heightFalloff ?? 0.012
        self.sunScatterBoost = 0.35
        self.fogMax = palette.lighting.fog?.far ?? 1400
        // Water is an analytic plane at the TOP of the sea-level voxel layer (y = 4.0), v1-audit P0-G2.
        self.seaLevel = Float(MR_WATER_Y)
        self.airWallHalf = city.outerBay.airWall.halfExtentFromCenterM
        self.airWallHard = city.outerBay.airWall.hardClampM ?? (self.airWallHalf + 170)

        var table = [MaterialGPU](repeating: MaterialGPU(
            albedo: SIMD4<Float>(0.7, 0.7, 0.7, 0.8),
            props: SIMD4<Float>(0, 0.04, 0, 0),
            emissive: SIMD4<Float>(0, 0, 0, 100)
        ), count: Int(MR_MAX_MATERIALS))
        table[Int(MR_MAT_AIR)] = MaterialGPU(
            albedo: SIMD4<Float>(0, 0, 0, 1),
            props: SIMD4<Float>(0, 0, 0, 0),
            emissive: SIMD4<Float>(0, 0, 0, 0)
        )
        table[Int(MR_MAT_WATER)] = MaterialGPU(
            albedo: SIMD4<Float>(0.05, 0.18, 0.24, 0.05),
            props: SIMD4<Float>(0.0, 0.85, 0, 0.02),
            emissive: SIMD4<Float>(0, 0, 0, 10)
        )
        table[Int(MR_MAT_BEDROCK)] = MaterialGPU(
            albedo: SIMD4<Float>(0.15, 0.14, 0.13, 0.95),
            props: SIMD4<Float>(0, 0.02, 0, 0),
            emissive: SIMD4<Float>(0, 0, 0, 9999)
        )
        // Engine-internal paint / prop materials 19..28 (architecture-upgrade.json palette amendments).
        for extra in Self.extraMaterials {
            let a = Self.hexToLinear(extra.hex)
            let e = extra.emissive > 0 ? a : SIMD3<Float>(repeating: 0)
            table[extra.id] = MaterialGPU(
                albedo: SIMD4<Float>(extra.emissive > 0 ? a.x * 0.2 : a.x, extra.emissive > 0 ? a.y * 0.2 : a.y,
                                     extra.emissive > 0 ? a.z * 0.2 : a.z, extra.roughness),
                props: SIMD4<Float>(extra.metal, extra.reflect, extra.emissive, extra.jitter),
                emissive: SIMD4<Float>(e.x, e.y, e.z, extra.hp)
            )
        }
        table[Int(MR_MAT_SCORCH)] = MaterialGPU(
            albedo: SIMD4<Float>(0.0103, 0.0091, 0.0080, 0.95),
            props: SIMD4<Float>(0, 0.02, 0.35, 0.12),
            emissive: SIMD4<Float>(1.0, 0.0648, 0.0060, 30)
        )
        for mat in palette.materials {
            guard mat.id > 0, mat.id < Int(MR_MAX_MATERIALS) else { continue }
            let albedo = Self.hexToLinear(mat.hex)
            let emissiveHex = mat.emissive ?? "#000000"
            let emissive = Self.hexToLinear(emissiveHex)
            let eStrength = mat.emissiveIntensity ?? ((mat.emissive != nil && mat.emissive != "#000000") ? 2.0 : 0.0)
            table[mat.id] = MaterialGPU(
                albedo: SIMD4<Float>(albedo.x, albedo.y, albedo.z, mat.roughness),
                props: SIMD4<Float>(mat.metalness, mat.reflectivity, eStrength, mat.colorJitter ?? 0),
                emissive: SIMD4<Float>(emissive.x, emissive.y, emissive.z, mat.hp)
            )
        }
        self.materialsGPU = table
    }

    private static func loadJSON<T: Decodable>(_ type: T.Type, name: String) -> T {
        do {
            return try loadResource(type, name: name)
        } catch {
            fatalError("Missing/invalid art JSON \(name).json: \(error)")
        }
    }

    /// Bundle lookup (Art/ subfolder or flat), then the repo / art-drop paths (Linux tests, previews).
    static func loadResource<T: Decodable>(_ type: T.Type, name: String) throws -> T {
        let urls: [URL?] = [
            Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Art"),
            Bundle.main.url(forResource: name, withExtension: "json"),
            URL(fileURLWithPath: "App/Resources/Art/\(name).json"),   // headless `swift test` run from the repo root
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/App/Resources/Art/\(name).json"),
            URL(fileURLWithPath: "/workspace/metro-raze-ios/App/Resources/Art/\(name).json"),
            URL(fileURLWithPath: "/workspace/metro-raze-art/v3-spec/\(name).json"),
            URL(fileURLWithPath: "/workspace/metro-raze-art/\(name).json")
        ]
        var lastError: Error = NSError(domain: "MetroRaze", code: 404, userInfo: [NSLocalizedDescriptionKey: "\(name).json not found"])
        for url in urls {
            guard let url else { continue }
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    static func hexToLinear(_ hex: String) -> SIMD3<Float> {
        var h = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count >= 6, let v = UInt32(h.prefix(6), radix: 16) else {
            return SIMD3<Float>(1, 0, 1)
        }
        let r = Float((v >> 16) & 0xff) / 255.0
        let g = Float((v >> 8) & 0xff) / 255.0
        let b = Float(v & 0xff) / 255.0
        return SIMD3(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b))
    }

    private static func srgbToLinear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func normalize3(_ a: [Float]) -> SIMD3<Float> {
        let v = SIMD3<Float>(a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 1, a.count > 2 ? a[2] : 0)
        let n = simd_length(v)
        return n > 1e-5 ? v / n : SIMD3<Float>(0, 1, 0)
    }

    struct ExtraMaterial {
        let id: Int; let hex: String; let roughness: Float; let metal: Float; let reflect: Float
        let emissive: Float; let jitter: Float; let hp: Float
    }

    static let extraMaterials: [ExtraMaterial] = [
        ExtraMaterial(id: Int(MR_MAT_PAINT_RED), hex: "#9B2D20", roughness: 0.55, metal: 0.2, reflect: 0.08, emissive: 0, jitter: 0.05, hp: 120),
        ExtraMaterial(id: Int(MR_MAT_PAINT_BLUE), hex: "#2E4A6B", roughness: 0.55, metal: 0.2, reflect: 0.08, emissive: 0, jitter: 0.05, hp: 120),
        ExtraMaterial(id: Int(MR_MAT_PAINT_YELLOW), hex: "#E8A200", roughness: 0.5, metal: 0.3, reflect: 0.08, emissive: 0, jitter: 0.05, hp: 300),
        ExtraMaterial(id: Int(MR_MAT_PAINT_WHITE), hex: "#D8D8D2", roughness: 0.45, metal: 0.2, reflect: 0.1, emissive: 0, jitter: 0.04, hp: 150),
        ExtraMaterial(id: Int(MR_MAT_PAINT_GREEN), hex: "#2F5D4A", roughness: 0.7, metal: 0.0, reflect: 0.04, emissive: 0, jitter: 0.06, hp: 60),
        ExtraMaterial(id: Int(MR_MAT_FOLIAGE), hex: "#3F6B32", roughness: 0.9, metal: 0.0, reflect: 0.02, emissive: 0, jitter: 0.18, hp: 15),
        ExtraMaterial(id: Int(MR_MAT_NEON_CYAN), hex: "#00E5FF", roughness: 0.3, metal: 0.0, reflect: 0.05, emissive: 3.0, jitter: 0.0, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_LAMP_WARM), hex: "#FFB060", roughness: 0.3, metal: 0.0, reflect: 0.05, emissive: 2.6, jitter: 0.0, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_NEON_RED), hex: "#FF2A2A", roughness: 0.3, metal: 0.0, reflect: 0.05, emissive: 3.2, jitter: 0.0, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_EARTH), hex: "#5A4A3A", roughness: 0.95, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.12, hp: 120),
        // v3.0 — GL-8 plain glass, shards, and the 10 cm test-tower table (hex / roughness / metalness / hp
        // copied from test-tower-8f.json ids 101..114; verify_project.py cross-checks them).
        ExtraMaterial(id: Int(MR_MAT_GLASS_PLAIN), hex: "#1E2A33", roughness: 0.05, metal: 0.0, reflect: 0.5, emissive: 0, jitter: 0.0, hp: 6),
        ExtraMaterial(id: Int(MR_MAT_REBAR), hex: "#3A424D", roughness: 0.55, metal: 0.9, reflect: 0.3, emissive: 0, jitter: 0.04, hp: 60),
        ExtraMaterial(id: Int(MR_MAT_GLASS_SHARD), hex: "#9CC3D6", roughness: 0.1, metal: 0.0, reflect: 0.3, emissive: 0, jitter: 0.1, hp: 4),
        ExtraMaterial(id: Int(MR_MAT_CONC_CORE), hex: "#7E848C", roughness: 0.9, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.06, hp: 80),
        ExtraMaterial(id: Int(MR_MAT_CONC_SKIN), hex: "#8E959E", roughness: 0.88, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.05, hp: 40),
        ExtraMaterial(id: Int(MR_MAT_GLASS_CURTAIN), hex: "#CFE8F7", roughness: 0.04, metal: 0.0, reflect: 0.6, emissive: 0, jitter: 0.0, hp: 6),
        ExtraMaterial(id: Int(MR_MAT_WIN_FRAME), hex: "#23272D", roughness: 0.35, metal: 0.85, reflect: 0.2, emissive: 0, jitter: 0.03, hp: 45),
        ExtraMaterial(id: Int(MR_MAT_BRICK_PART), hex: "#9E4736", roughness: 0.85, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.08, hp: 25),
        ExtraMaterial(id: Int(MR_MAT_WOOD_FLOOR), hex: "#A9794B", roughness: 0.7, metal: 0.0, reflect: 0.02, emissive: 0, jitter: 0.08, hp: 10),
        ExtraMaterial(id: Int(MR_MAT_WOOD_FURN), hex: "#8B6239", roughness: 0.65, metal: 0.0, reflect: 0.02, emissive: 0, jitter: 0.08, hp: 8),
        ExtraMaterial(id: Int(MR_MAT_TRIM), hex: "#B4AA9B", roughness: 0.8, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.05, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_DRUM), hex: "#C8321F", roughness: 0.45, metal: 0.6, reflect: 0.1, emissive: 0, jitter: 0.04, hp: 12),
        ExtraMaterial(id: Int(MR_MAT_PIPE), hex: "#2F7FD6", roughness: 0.3, metal: 0.7, reflect: 0.15, emissive: 0, jitter: 0.03, hp: 10),
        ExtraMaterial(id: Int(MR_MAT_EBOX), hex: "#F2C200", roughness: 0.5, metal: 0.4, reflect: 0.08, emissive: 0, jitter: 0.03, hp: 14),
        ExtraMaterial(id: Int(MR_MAT_WIRE), hex: "#14161A", roughness: 0.6, metal: 0.2, reflect: 0.02, emissive: 0, jitter: 0.02, hp: 3),
        ExtraMaterial(id: Int(MR_MAT_ROOF_HVAC), hex: "#A7B0B5", roughness: 0.55, metal: 0.5, reflect: 0.1, emissive: 0, jitter: 0.04, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_RUBBLE), hex: "#6F737A", roughness: 0.95, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.16, hp: 30),
        ExtraMaterial(id: Int(MR_MAT_BRICK_LOOSE), hex: "#8E4233", roughness: 0.9, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.14, hp: 15),
        ExtraMaterial(id: Int(MR_MAT_WOOD_PLANK), hex: "#8A6440", roughness: 0.75, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.12, hp: 6),
        ExtraMaterial(id: Int(MR_MAT_PAVING), hex: "#8C8A84", roughness: 0.85, metal: 0.0, reflect: 0.0, emissive: 0, jitter: 0.06, hp: 220),
    ]

    /// Logical test-tower material id (101..114) -> 6-bit voxel id.
    static func voxelID(forTowerMaterial id: Int) -> UInt8 {
        switch id {
        case 101: return UInt8(MR_MAT_REBAR)
        case 102: return UInt8(MR_MAT_CONC_CORE)
        case 103: return UInt8(MR_MAT_CONC_SKIN)
        case 104: return UInt8(MR_MAT_GLASS_CURTAIN)
        case 105: return UInt8(MR_MAT_WIN_FRAME)
        case 106: return UInt8(MR_MAT_BRICK_PART)
        case 107: return UInt8(MR_MAT_WOOD_FLOOR)
        case 108: return UInt8(MR_MAT_WOOD_FURN)
        case 109: return UInt8(MR_MAT_TRIM)
        case 110: return UInt8(MR_MAT_DRUM)
        case 111: return UInt8(MR_MAT_PIPE)
        case 112: return UInt8(MR_MAT_EBOX)
        case 113: return UInt8(MR_MAT_WIRE)
        case 114: return UInt8(MR_MAT_ROOF_HVAC)
        default: return UInt8(MR_MAT_CONC_SKIN)
        }
    }

    /// Density (kg/m^3) per voxel material (tower JSON values; city defaults).
    static func density(_ m: UInt8) -> Float {
        switch Int32(m) {
        case MR_MAT_REBAR: return 7850
        case MR_MAT_CONC_CORE, MR_MAT_CONCRETE, MR_MAT_VIADUCT, MR_MAT_RUBBLE: return 2500
        case MR_MAT_CONC_SKIN: return 2400
        case MR_MAT_GLASS_CURTAIN, MR_MAT_GLASS, MR_MAT_GLASS_PLAIN, MR_MAT_GLASS_SHARD: return 2500
        case MR_MAT_WIN_FRAME: return 2700
        case MR_MAT_BRICK_PART, MR_MAT_BRICK, MR_MAT_BRICK_LOOSE: return 1800
        case MR_MAT_WOOD_FLOOR, MR_MAT_WOOD, MR_MAT_WOOD_PLANK: return 700
        case MR_MAT_WOOD_FURN: return 650
        case MR_MAT_TRIM: return 2200
        case MR_MAT_DRUM: return 800
        case MR_MAT_PIPE: return 1000
        case MR_MAT_EBOX: return 1200
        case MR_MAT_WIRE: return 900
        case MR_MAT_ROOF_HVAC: return 900
        case MR_MAT_STEEL: return 7850
        default: return 1600
        }
    }

    /// Rubble material a falling part bakes into when it settles (GL-7: glass never bakes as pane glass).
    static func rubbleMaterial(for m: UInt8) -> UInt8? {
        switch Int32(m) {
        case MR_MAT_GLASS, MR_MAT_GLASS_CURTAIN, MR_MAT_GLASS_PLAIN, MR_MAT_GLASS_SHARD: return nil
        case MR_MAT_BRICK, MR_MAT_BRICK_PART, MR_MAT_BRICK_LOOSE: return UInt8(MR_MAT_BRICK_LOOSE)
        case MR_MAT_WOOD, MR_MAT_WOOD_FLOOR, MR_MAT_WOOD_FURN, MR_MAT_WOOD_PLANK: return UInt8(MR_MAT_WOOD_PLANK)
        case MR_MAT_REBAR, MR_MAT_STEEL, MR_MAT_WIN_FRAME, MR_MAT_PIPE, MR_MAT_ROOF_HVAC, MR_MAT_HVAC: return m
        case MR_MAT_DRUM, MR_MAT_EBOX, MR_MAT_WIRE: return m
        case MR_MAT_CONCRETE, MR_MAT_CONC_CORE, MR_MAT_CONC_SKIN, MR_MAT_TRIM, MR_MAT_VIADUCT, MR_MAT_OFFICE, MR_MAT_RUBBLE:
            return UInt8(MR_MAT_RUBBLE)
        default: return m
        }
    }

    func hardness(for material: UInt8) -> Float {
        let idx = Int(material & UInt8(MR_MAT_MASK))
        guard idx >= 0, idx < materialsGPU.count else { return 100 }
        return max(materialsGPU[idx].emissive.w, 1)
    }

    func isExplosive(_ material: UInt8) -> Bool {
        if material == UInt8(MR_MAT_OILDRUM) || material == UInt8(MR_MAT_GASTANK) { return true }
        return palette.materials.first(where: { $0.id == Int(material) })?.explosive == true
    }

    func albedo(for material: UInt8) -> SIMD3<Float> {
        let idx = Int(material & UInt8(MR_MAT_MASK))
        guard idx >= 0, idx < materialsGPU.count else { return SIMD3<Float>(repeating: 0.5) }
        let a = materialsGPU[idx].albedo
        return SIMD3<Float>(a.x, a.y, a.z)
    }

    func structure(_ id: String) -> CityStructure? {
        for z in city.zones {
            if let s = z.structures?.first(where: { $0.id == id }) { return s }
            if let s = z.podiums?.first(where: { $0.id == id }) { return s }
        }
        return nil
    }
}
