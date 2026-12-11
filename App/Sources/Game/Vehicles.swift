import Foundation
import simd

struct OnFootState {
    var position: SIMD3<Float>
    var yaw: Float
    var pitch: Float
    var velocity: SIMD3<Float> = .zero
    var eyeHeight: Float = 1.7
}

struct TankState {
    var position: SIMD3<Float>
    var yaw: Float
    var turretYaw: Float
    var speed: Float = 0
}

struct FighterState {
    var position: SIMD3<Float>
    var yaw: Float
    var pitch: Float
    var roll: Float
    var speed: Float
    var airborne: Bool
}

enum VehicleFactory {
    static func makeEntity(mode: PlayerMode, foot: OnFootState, tank: TankState, jet: FighterState) -> EntityInstanceGPU? {
        switch mode {
        case .onFoot:
            return nil
        case .tank:
            let model = MathUtil.translation(tank.position)
                * MathUtil.rotationY(tank.yaw)
                * MathUtil.scale(SIMD3(3.2, 1.4, 5.5))
            return EntityInstanceGPU(
                model: model,
                color: SIMD4(0.25, 0.32, 0.22, 0.1),
                material: SIMD4(0.7, 0.45, 0.2, 0)
            )
        case .fighter:
            let model = MathUtil.translation(jet.position)
                * MathUtil.rotationY(jet.yaw)
                * MathUtil.rotationX(jet.pitch)
                * MathUtil.rotationZ(jet.roll)
                * MathUtil.scale(SIMD3(10.5, 4.0, 16.0))
            return EntityInstanceGPU(
                model: model,
                color: SIMD4(0.36, 0.40, 0.44, 0.4),
                material: SIMD4(0.75, 0.35, 0.5, 0)
            )
        }
    }
}
