// swift-tools-version:5.9
// MetroRaze headless simulation package.
//
// The VoxelSim target compiles the SAME sources the iOS app compiles
// (App/Sources/Sim + the pure World/ files + Engine/MathUtil) — no Metal, no UIKit,
// so `swift test` runs headless on Linux CI and on macOS. The app target (xcodegen)
// compiles these files directly into the app module; Package.swift is a parallel
// compilation for the automated structural/collapse tests.
import PackageDescription

let package = Package(
    name: "VoxelSim",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "VoxelSim",
            path: "App/Sources",
            exclude: [
                "App",
                "Game",
                "UI",
                "Audio",
                "Engine/HardwareRT.swift",
                "Engine/ParticleSystem.swift",
                "Engine/QualitySettings.swift",
                "Engine/Renderer.swift",
            ]
        ),
        .testTarget(
            name: "VoxelSimTests",
            dependencies: ["VoxelSim"],
            path: "Tests/VoxelSimTests"
        ),
    ]
)
