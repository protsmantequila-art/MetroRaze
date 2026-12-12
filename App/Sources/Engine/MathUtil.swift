#if canImport(simd)
import simd
#endif
#if canImport(Glibc)
import Glibc
#endif

/// Right-handed world: X east, Y up, Z south. Yaw 0 faces +Z; forward = (sin yaw, 0, cos yaw);
/// increasing yaw turns LEFT (counter-clockwise seen from above). right = (-cos yaw, 0, sin yaw).
enum MathUtil {
    /// Metal-convention projection: right-handed view space (camera looks down -Z),
    /// NDC depth in [0, 1] (near -> 0, far -> 1). v1-audit P0-R3.
    static func perspective(fovYRadians: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let y = 1.0 / tan(fovYRadians * 0.5)
        let x = y / aspect
        let a = far / (near - far)
        let b = near * far / (near - far)
        return simd_float4x4(columns: (
            SIMD4<Float>(x, 0, 0, 0),
            SIMD4<Float>(0, y, 0, 0),
            SIMD4<Float>(0, 0, a, -1),
            SIMD4<Float>(0, 0, b, 0)
        ))
    }

    static func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        var fwd = target - eye
        if simd_length_squared(fwd) < 1e-8 { fwd = SIMD3<Float>(0, 0, -1) }
        let z = simd_normalize(-fwd)
        var upv = up
        if abs(simd_dot(simd_normalize(upv), z)) > 0.999 { upv = SIMD3<Float>(0, 0, 1) }
        let x = simd_normalize(simd_cross(upv, z))
        let y = simd_cross(z, x)
        let t = SIMD3<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye))
        return simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(t.x, t.y, t.z, 1)
        ))
    }

    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
        return m
    }

    static func scale(_ s: SIMD3<Float>) -> simd_float4x4 {
        return simd_float4x4(diagonal: SIMD4<Float>(s.x, s.y, s.z, 1))
    }

    /// Rotation about +Y by `radians` (counter-clockwise seen from above): maps +Z to (sin, 0, cos).
    static func rotationY(_ radians: Float) -> simd_float4x4 {
        let c = cos(radians), s = sin(radians)
        return simd_float4x4(columns: (
            SIMD4<Float>(c, 0, -s, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(s, 0, c, 0),
            SIMD4<Float>(0, 0, 0, 1)
        ))
    }

    /// Rotation about +X. Positive angle tilts +Z toward -Y (nose DOWN), so a pitch-up of p uses rotationX(-p).
    static func rotationX(_ radians: Float) -> simd_float4x4 {
        let c = cos(radians), s = sin(radians)
        return simd_float4x4(columns: (
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, c, s, 0),
            SIMD4<Float>(0, -s, c, 0),
            SIMD4<Float>(0, 0, 0, 1)
        ))
    }

    static func rotationZ(_ radians: Float) -> simd_float4x4 {
        let c = cos(radians), s = sin(radians)
        return simd_float4x4(columns: (
            SIMD4<Float>(c, s, 0, 0),
            SIMD4<Float>(-s, c, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 0, 0, 1)
        ))
    }

    static func forward(yaw: Float, pitch: Float = 0) -> SIMD3<Float> {
        SIMD3<Float>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
    }

    static func right(yaw: Float) -> SIMD3<Float> {
        SIMD3<Float>(-cos(yaw), 0, sin(yaw))
    }

    static func wrapAngle(_ a: Float) -> Float {
        var x = a.truncatingRemainder(dividingBy: 2 * .pi)
        if x > .pi { x -= 2 * .pi }
        if x < -.pi { x += 2 * .pi }
        return x
    }

    static func approach(_ v: Float, _ target: Float, _ maxDelta: Float) -> Float {
        if v < target { return min(v + maxDelta, target) }
        return max(v - maxDelta, target)
    }

    static func clamp<T: Comparable>(_ v: T, _ lo: T, _ hi: T) -> T { min(max(v, lo), hi) }

    static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
}
