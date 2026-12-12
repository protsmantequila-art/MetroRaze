// MRConstants.swift — Swift mirror of the SharedTypes.h constants.
// Compiled ONLY into the headless VoxelSim package builds (Linux/macOS `swift test`).
// The iOS app target defines the compilation condition MR_USE_C_CONSTANTS and keeps
// importing the very same values from the C bridging header, so there is exactly one
// source of truth per build. scripts/verify_project.py cross-checks the C header values.
#if !MR_USE_C_CONSTANTS

let MR_CITY_X: Int32 = 256
let MR_CITY_Y: Int32 = 320
let MR_CITY_Z: Int32 = 512
let MR_CITY_VOXEL_M: Float = 1.0

let MR_DEMO_X: Int32 = 256
let MR_DEMO_Y: Int32 = 320
let MR_DEMO_Z: Int32 = 256
let MR_DEMO_X_HI: Int32 = 384
let MR_DEMO_Z_HI: Int32 = 384
let MR_DEMO_VOXEL_M: Float = 0.10
let MR_DEMO_GROUND_TOP_M: Float = 1.0

let MR_GRID_MAX_X: Int32 = 512
let MR_GRID_MAX_Y: Int32 = 320
let MR_GRID_MAX_Z: Int32 = 512

let MR_BRICK: Int32 = 4
let MR_MACRO: Int32 = 16
let MR_MACRO_IN_BRICKS: Int32 = 4
let MR_GROUND_Y: Int32 = 4
let MR_WATER_Y: Float = 4.0

let MR_MAT_MASK: UInt32 = 63
let MR_CRACK_SHIFT: Int32 = 6
let MR_MAX_MATERIALS: Int32 = 64
let MR_MAT_COUNT: Int32 = 49

let MR_MAT_AIR: Int32 = 0
let MR_MAT_ASPHALT: Int32 = 1
let MR_MAT_SIDEWALK: Int32 = 2
let MR_MAT_CONCRETE: Int32 = 3
let MR_MAT_GLASS: Int32 = 4
let MR_MAT_STEEL: Int32 = 5
let MR_MAT_BRICK: Int32 = 6
let MR_MAT_OFFICE: Int32 = 7
let MR_MAT_NEON: Int32 = 8
let MR_MAT_WOOD: Int32 = 9
let MR_MAT_HVAC: Int32 = 10
let MR_MAT_GRASS: Int32 = 11
let MR_MAT_VIADUCT: Int32 = 12
let MR_MAT_OILDRUM: Int32 = 13
let MR_MAT_GASTANK: Int32 = 14
let MR_MAT_STREETLIGHT: Int32 = 15
let MR_MAT_SCORCH: Int32 = 16
let MR_MAT_WATER: Int32 = 17
let MR_MAT_BEDROCK: Int32 = 18
let MR_MAT_PAINT_RED: Int32 = 19
let MR_MAT_PAINT_BLUE: Int32 = 20
let MR_MAT_PAINT_YELLOW: Int32 = 21
let MR_MAT_PAINT_WHITE: Int32 = 22
let MR_MAT_PAINT_GREEN: Int32 = 23
let MR_MAT_FOLIAGE: Int32 = 24
let MR_MAT_NEON_CYAN: Int32 = 25
let MR_MAT_LAMP_WARM: Int32 = 26
let MR_MAT_NEON_RED: Int32 = 27
let MR_MAT_EARTH: Int32 = 28
let MR_MAT_GLASS_PLAIN: Int32 = 29
let MR_MAT_REBAR: Int32 = 30
let MR_MAT_GLASS_SHARD: Int32 = 31
let MR_MAT_CONC_CORE: Int32 = 32
let MR_MAT_CONC_SKIN: Int32 = 33
let MR_MAT_GLASS_CURTAIN: Int32 = 34
let MR_MAT_WIN_FRAME: Int32 = 35
let MR_MAT_BRICK_PART: Int32 = 36
let MR_MAT_WOOD_FLOOR: Int32 = 37
let MR_MAT_WOOD_FURN: Int32 = 38
let MR_MAT_TRIM: Int32 = 39
let MR_MAT_DRUM: Int32 = 40
let MR_MAT_PIPE: Int32 = 41
let MR_MAT_EBOX: Int32 = 42
let MR_MAT_WIRE: Int32 = 43
let MR_MAT_ROOF_HVAC: Int32 = 44
let MR_MAT_RUBBLE: Int32 = 45
let MR_MAT_BRICK_LOOSE: Int32 = 46
let MR_MAT_WOOD_PLANK: Int32 = 47
let MR_MAT_PAVING: Int32 = 48

let MR_PAT_PLAIN: Int32 = 0
let MR_PAT_ERA: Int32 = 1
let MR_PAT_TRACK: Int32 = 2
let MR_PAT_STRIPES: Int32 = 3
let MR_PAT_CANOPY: Int32 = 4
let MR_PAT_FLAME: Int32 = 5
let MR_PAT_CAMO: Int32 = 6
let MR_PAT_LENS: Int32 = 7
let MR_PAT_BEAM: Int32 = 8
let MR_PAT_DEBRIS: Int32 = 9
let MR_PAT_WHEEL: Int32 = 10
let MR_PAT_NAVLIGHT: Int32 = 11
let MR_PAT_SLEEVE: Int32 = 12
let MR_PAT_REBAR: Int32 = 13
let MR_PAT_GLASSY: Int32 = 14
let MR_PAT_METEOR: Int32 = 15
let MR_PAT_RING: Int32 = 16
let MR_PAT_CONCRETE: Int32 = 17
let MR_PAT_WOODGRAIN: Int32 = 18
let MR_PAT_BRICKWORK: Int32 = 19
let MR_PAT_FUNNEL: Int32 = 20

/// Swift mirror of the C `MaterialGPU` struct (SharedTypes.h) for headless builds.
/// Field order/names match the app's C definition; the renderer on iOS uses the C type.
public struct MaterialGPU {
    public var albedo: SIMD4<Float>
    public var props: SIMD4<Float>
    public var emissive: SIMD4<Float>

    public init(albedo: SIMD4<Float>, props: SIMD4<Float>, emissive: SIMD4<Float>) {
        self.albedo = albedo
        self.props = props
        self.emissive = emissive
    }
}

#endif
