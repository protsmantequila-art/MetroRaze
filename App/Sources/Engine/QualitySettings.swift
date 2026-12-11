import Foundation

enum GraphicsQuality: Int, CaseIterable {
    case high = 0
    case medium = 1

    var title: String { self == .high ? "HIGH" : "MED" }
    var internalScale: Float { self == .high ? 0.75 : 0.55 }
    /// Primary-ray DDA budget. v3: the 16^3 macro level keeps the 10 cm field at 60-120 steps typical.
    var maxSteps: UInt32 { self == .high ? 512 : 320 }
    var reflectionSteps: UInt32 { self == .high ? 96 : 0 }
    var waterReflectSteps: UInt32 { self == .high ? 64 : 24 }
    /// GL-1: real transmission ray through pane glass (HIGH only); MED shows tinted Fresnel glass.
    var transmissionSteps: UInt32 { self == .high ? 128 : 0 }
    var enableTransmission: Bool { self == .high }
    var shadowSamples: UInt32 { self == .high ? 96 : 48 }
    var shadowMaxDist: Float { self == .high ? 320 : 200 }
    var aoStrength: Float { self == .high ? 0.65 : 0.45 }
    var detailFadeDist: Float { self == .high ? 220 : 140 }
    var bevelMaxDist: Float { self == .high ? 90 : 45 }
    var contactSamples: Float { self == .high ? 4 : 2 }
    var bloomLevels: Int { self == .high ? 5 : 3 }
    var enableReflections: Bool { self == .high }
    var enableAO: Bool { true }
    var enableSoftShadow: Bool { true }
    var preferredFPS: Int { 60 }
    /// Label for the HUD: honest about what the reflection path really is (P1: honest RT badge).
    var reflectionLabel: String { self == .high ? "DDA REFL" : "REFL OFF" }
}

struct CapabilityReport {
    var supportsRaytracing: Bool = false
    var supportsMetalFX: Bool = false
    /// Always false: reflections / transmission are DDA voxel marches, not hardware ray tracing.
    var usingHardwareRT: Bool = false
    var usingMetalFX: Bool = false
}
