import Foundation

enum GraphicsQuality: Int, CaseIterable {
    case high = 0
    case medium = 1

    var title: String { self == .high ? "HIGH" : "MED" }
    var internalScale: Float { self == .high ? 0.75 : 0.55 }
    var maxSteps: UInt32 { self == .high ? 384 : 224 }
    var reflectionSteps: UInt32 { self == .high ? 96 : 0 }
    var shadowSamples: UInt32 { self == .high ? 12 : 6 }
    var enableReflections: Bool { self == .high }
    var enableAO: Bool { true }
    var enableSoftShadow: Bool { true }
}

struct CapabilityReport {
    var supportsRaytracing: Bool = false
    var supportsMetalFX: Bool = false
    var usingHardwareRT: Bool = false
    var usingMetalFX: Bool = false
}
