import Foundation
import simd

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

struct CityZone: Codable {
    let id: String
    let name: String
    let bounds: CityBounds
    let elevationY: Int?
    let materialIds: [Int]?
    let towers: [CityTower]?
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
        let tm = palette.lighting.tonemapping
        self.exposure = tm?.quality?.high ?? tm?.exposure ?? tm?.high ?? 1.15
        self.bloomThreshold = palette.lighting.bloom?.threshold ?? 1.0
        self.bloomIntensity = palette.lighting.bloom?.strength ?? 0.45
        self.fogDensity = palette.lighting.fog?.density ?? 0.00055
        self.fogMax = palette.lighting.fog?.far ?? 1400
        self.seaLevel = city.coordinateSystem?.waterSurfaceY ?? 3.0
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
        let urls: [URL?] = [
            Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Art"),
            Bundle.main.url(forResource: name, withExtension: "json"),
            URL(fileURLWithPath: "/workspace/metro-raze-ios/App/Resources/Art/\(name).json"),
            URL(fileURLWithPath: "/workspace/metro-raze-art/\(name).json")
        ]
        var lastError: Error?
        for url in urls {
            guard let url else { continue }
            do {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                lastError = error
            }
        }
        fatalError("Missing/invalid art JSON \(name).json: \(String(describing: lastError))")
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

    func hardness(for material: UInt8) -> Float {
        let idx = Int(material)
        guard idx >= 0, idx < materialsGPU.count else { return 100 }
        return max(materialsGPU[idx].emissive.w, 1)
    }

    func isExplosive(_ material: UInt8) -> Bool {
        palette.materials.first(where: { $0.id == Int(material) })?.explosive == true
    }
}
