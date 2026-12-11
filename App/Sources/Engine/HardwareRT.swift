import Foundation
import Metal

/// v2.0: capability probe only. MetroRaze reflections are DDA voxel marches; the previous
/// "RT reflection probe" kernel never contributed to the image and has been removed so the HUD
/// can be honest (v1-audit P1 honest RT badge). A future BVH path can hang off this type.
final class HardwareRT {
    let supported: Bool
    let deviceName: String

    init(device: MTLDevice) {
        supported = device.supportsRaytracing
        deviceName = device.name
    }

    /// Never true in v2.0.
    var active: Bool { false }

    var statusLabel: String { supported ? "RT-capable (unused)" : "no HW RT" }
}
