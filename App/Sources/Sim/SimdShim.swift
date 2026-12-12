// SimdShim.swift — Linux fallbacks for the small slice of the `simd` module that the
// headless VoxelSim package uses. Compiled only when the platform simd module is absent
// (Linux `swift test`); on iOS/macOS the real simd module is used.
#if !canImport(simd)
import Foundation

@usableFromInline @inline(__always) func simd_dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { (a * b).sum() }
@usableFromInline @inline(__always) func simd_dot(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float { (a * b).sum() }
@usableFromInline @inline(__always) func simd_length(_ a: SIMD3<Float>) -> Float { sqrt(simd_dot(a, a)) }
@usableFromInline @inline(__always) func simd_length(_ a: SIMD2<Float>) -> Float { sqrt((a * a).sum()) }
@usableFromInline @inline(__always) func simd_length_squared(_ a: SIMD3<Float>) -> Float { simd_dot(a, a) }
@usableFromInline @inline(__always) func simd_normalize(_ a: SIMD3<Float>) -> SIMD3<Float> { a / simd_length(a) }
@usableFromInline @inline(__always) func simd_distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { simd_length(a - b) }
@usableFromInline @inline(__always) func simd_cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

public struct simd_float4x4 {
    public var columns: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    public init(columns c: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)) { columns = c }
}

public extension simd_float4x4 {
    init(diagonal d: SIMD4<Float>) { self.init(columns: (SIMD4(d.x, 0, 0, 0), SIMD4(0, d.y, 0, 0), SIMD4(0, 0, d.z, 0), SIMD4(0, 0, 0, d.w))) }
    subscript(_ i: Int) -> SIMD4<Float> { [columns.0, columns.1, columns.2, columns.3][i] }
}
@usableFromInline @inline(__always) func * (a: simd_float4x4, v: SIMD4<Float>) -> SIMD4<Float> {
    a.columns.0 * v.x + a.columns.1 * v.y + a.columns.2 * v.z + a.columns.3 * v.w
}
@usableFromInline @inline(__always) func * (a: simd_float4x4, b: simd_float4x4) -> simd_float4x4 {
    simd_float4x4(columns: (a * b.columns.0, a * b.columns.1, a * b.columns.2, a * b.columns.3))
}
let matrix_identity_float4x4 = simd_float4x4(diagonal: SIMD4(1, 1, 1, 1))
#endif
