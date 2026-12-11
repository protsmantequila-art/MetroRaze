import Foundation
import Metal
import simd

/// GPU particles. Emitter + sim-uniform buffers are ringed per frame in flight (triple buffering);
/// the particle state buffer is only written by the GPU (serialised on one queue).
final class ParticleSystem {
    let capacity = Int(MR_PARTICLE_COUNT)
    private let device: MTLDevice
    let particleBuffer: MTLBuffer
    private var emitters: [EmitterGPU] = []
    private var cursor: Int = 0
    private var simPipeline: MTLComputePipelineState?
    private var simUniforms = ParticleSimUniforms(
        gravityDt: SIMD4<Float>(0, -9.8, 0, 1.0 / 60.0),
        wind: SIMD4<Float>(1.2, 0, 0.4, 0),
        emitterCount: 0,
        capacity: UInt32(MR_PARTICLE_COUNT),
        frameIndex: 0,
        padding0: 0
    )
    private var emitterBuffers: [MTLBuffer] = []
    private var simBuffers: [MTLBuffer] = []

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        let pSize = MemoryLayout<ParticleGPU>.stride * capacity
        guard let pb = device.makeBuffer(length: pSize, options: .storageModeShared) else {
            fatalError("particle buffer")
        }
        particleBuffer = pb
        memset(particleBuffer.contents(), 0, pSize)
        for _ in 0..<Int(MR_FRAMES_IN_FLIGHT) {
            emitterBuffers.append(device.makeBuffer(length: MemoryLayout<EmitterGPU>.stride * Int(MR_MAX_EMITTERS), options: .storageModeShared)!)
            simBuffers.append(device.makeBuffer(length: MemoryLayout<ParticleSimUniforms>.stride, options: .storageModeShared)!)
        }
        if let fn = library.makeFunction(name: "particle_simulate") {
            simPipeline = try? device.makeComputePipelineState(function: fn)
        }
    }

    /// kind: 0 debris, 1 spark, 2 smoke, 3 fire
    func emit(origin: SIMD3<Float>, radius: Float, baseVel: SIMD3<Float>, spread: Float,
              color: SIMD4<Float>, size: ClosedRange<Float>, life: ClosedRange<Float>,
              count: Int, kind: UInt32) {
        let n = max(0, min(count, 4096))
        guard n > 0 else { return }
        if emitters.count >= Int(MR_MAX_EMITTERS) { return }
        let start = cursor
        cursor = (cursor + n) % capacity
        emitters.append(EmitterGPU(
            originRadius: SIMD4<Float>(origin.x, origin.y, origin.z, radius),
            velocitySpread: SIMD4<Float>(baseVel.x, baseVel.y, baseVel.z, spread),
            color: color,
            sizeLife: SIMD4<Float>(size.lowerBound, size.upperBound, life.lowerBound, life.upperBound),
            start: UInt32(start),
            count: UInt32(n),
            kind: kind,
            seed: UInt32.random(in: 1...UInt32.max)
        ))
    }

    func encodeSimulate(commandBuffer: MTLCommandBuffer, voxelTexture: MTLTexture, dt: Float, time: Float, slot: Int) {
        guard let pipe = simPipeline, let enc = commandBuffer.makeComputeCommandEncoder() else {
            emitters.removeAll(keepingCapacity: true)
            return
        }
        enc.label = "particle_simulate"
        simUniforms.gravityDt = SIMD4<Float>(0, -9.8, 0, min(dt, 1.0 / 20.0))
        simUniforms.wind.w = time
        simUniforms.emitterCount = UInt32(emitters.count)
        simUniforms.frameIndex &+= 1
        let simBuffer = simBuffers[slot]
        let emitterBuffer = emitterBuffers[slot]
        memcpy(simBuffer.contents(), &simUniforms, MemoryLayout<ParticleSimUniforms>.stride)
        if !emitters.isEmpty {
            emitters.withUnsafeBytes { raw in
                emitterBuffer.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
        enc.setComputePipelineState(pipe)
        enc.setBuffer(particleBuffer, offset: 0, index: Int(MR_BUF_PARTICLES))
        enc.setBuffer(emitterBuffer, offset: 0, index: Int(MR_BUF_EMITTERS))
        enc.setBuffer(simBuffer, offset: 0, index: Int(MR_BUF_SIM))
        enc.setTexture(voxelTexture, index: Int(MR_TEX_VOXELS))
        let w = pipe.threadExecutionWidth
        let groups = (capacity + w - 1) / w
        enc.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
        enc.endEncoding()
        emitters.removeAll(keepingCapacity: true)
    }
}
