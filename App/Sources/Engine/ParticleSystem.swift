import Foundation
import Metal
import simd

final class ParticleSystem {
    let capacity = Int(MR_PARTICLE_COUNT)
    private let device: MTLDevice
    let particleBuffer: MTLBuffer
    private var emitters: [EmitterGPU] = []
    private var cursor: Int = 0
    private let queue: MTLCommandQueue
    private var simPipeline: MTLComputePipelineState?
    private var simUniforms = ParticleSimUniforms(
        gravityDt: SIMD4<Float>(0, -12, 0, 1.0 / 60.0),
        wind: SIMD4<Float>(1.2, 0, 0.4, 0),
        emitterCount: 0,
        capacity: UInt32(MR_PARTICLE_COUNT),
        frameIndex: 0,
        padding0: 0
    )
    private var emitterBuffer: MTLBuffer
    private var simBuffer: MTLBuffer

    init(device: MTLDevice, library: MTLLibrary, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
        let pSize = MemoryLayout<ParticleGPU>.stride * capacity
        guard let pb = device.makeBuffer(length: pSize, options: .storageModeShared) else {
            fatalError("particle buffer")
        }
        particleBuffer = pb
        let ptr = particleBuffer.contents().bindMemory(to: ParticleGPU.self, capacity: capacity)
        let dead = ParticleGPU(
            positionLife: .zero, velocityMax: .zero, color: .zero, params: .zero
        )
        for i in 0..<capacity { ptr[i] = dead }
        emitterBuffer = device.makeBuffer(length: MemoryLayout<EmitterGPU>.stride * Int(MR_MAX_EMITTERS), options: .storageModeShared)!
        simBuffer = device.makeBuffer(length: MemoryLayout<ParticleSimUniforms>.stride, options: .storageModeShared)!
        if let fn = library.makeFunction(name: "particle_simulate") {
            simPipeline = try? device.makeComputePipelineState(function: fn)
        }
    }

    func emit(origin: SIMD3<Float>, radius: Float, baseVel: SIMD3<Float>, spread: Float,
              color: SIMD4<Float>, size: ClosedRange<Float>, life: ClosedRange<Float>,
              count: Int, kind: UInt32) {
        let n = max(0, min(count, 2048))
        guard n > 0 else { return }
        let start = cursor
        cursor = (cursor + n) % capacity
        let em = EmitterGPU(
            originRadius: SIMD4<Float>(origin.x, origin.y, origin.z, radius),
            velocitySpread: SIMD4<Float>(baseVel.x, baseVel.y, baseVel.z, spread),
            color: color,
            sizeLife: SIMD4<Float>(size.lowerBound, size.upperBound, life.lowerBound, life.upperBound),
            start: UInt32(start),
            count: UInt32(n),
            kind: kind,
            seed: UInt32.random(in: 1...UInt32.max)
        )
        emitters.append(em)
        if emitters.count > Int(MR_MAX_EMITTERS) {
            emitters.removeFirst(emitters.count - Int(MR_MAX_EMITTERS))
        }
    }

    func encodeSimulate(commandBuffer: MTLCommandBuffer, voxelTexture: MTLTexture, dt: Float, time: Float) {
        guard let pipe = simPipeline, let enc = commandBuffer.makeComputeCommandEncoder() else {
            emitters.removeAll(keepingCapacity: true)
            return
        }
        simUniforms.gravityDt = SIMD4<Float>(0, -12, 0, dt)
        simUniforms.wind.w = time
        simUniforms.emitterCount = UInt32(emitters.count)
        simUniforms.frameIndex &+= 1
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
        let tg = MTLSize(width: w, height: 1, depth: 1)
        let grid = MTLSize(width: capacity, height: 1, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        emitters.removeAll(keepingCapacity: true)
    }
}
