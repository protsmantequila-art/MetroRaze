import Foundation
import Metal
import simd

/// Builds / updates triangle acceleration structures for dynamic entities when
/// `device.supportsRaytracing` is true. Safe no-op on unsupported GPUs.
final class HardwareRT {
    let supported: Bool
    private let device: MTLDevice
    private var primitiveAccel: MTLAccelerationStructure?
    private var instanceAccel: MTLAccelerationStructure?
    private var instanceBuffer: MTLBuffer?
    private var scratch: MTLBuffer?
    private var cubeVertexBuffer: MTLBuffer?
    private var cubeIndexBuffer: MTLBuffer?
    private(set) var ready: Bool = false

    init(device: MTLDevice) {
        self.device = device
        self.supported = device.supportsRaytracing
        guard supported else { return }
        buildCubeGeometry()
    }

    private func buildCubeGeometry() {
        // Unit cube triangles for instance BLAS.
        let corners: [SIMD4<Float>] = [
            [-0.5,-0.5,-0.5,1],[ 0.5,-0.5,-0.5,1],[ 0.5, 0.5,-0.5,1],[-0.5, 0.5,-0.5,1],
            [-0.5,-0.5, 0.5,1],[ 0.5,-0.5, 0.5,1],[ 0.5, 0.5, 0.5,1],[-0.5, 0.5, 0.5,1]
        ]
        let normals: [SIMD4<Float>] = [
            [0,0,-1,0],[0,0,-1,0],[0,0,-1,0],[0,0,-1,0],
            [0,0, 1,0],[0,0, 1,0],[0,0, 1,0],[0,0, 1,0]
        ]
        var verts: [EntityVertex] = []
        for i in 0..<8 {
            verts.append(EntityVertex(position: corners[i], normal: normals[i]))
        }
        let indices: [UInt16] = [
            0,1,2, 0,2,3, 4,6,5, 4,7,6,
            0,4,5, 0,5,1, 2,6,7, 2,7,3,
            0,3,7, 0,7,4, 1,5,6, 1,6,2
        ]
        cubeVertexBuffer = device.makeBuffer(bytes: verts, length: MemoryLayout<EntityVertex>.stride * verts.count, options: .storageModeShared)
        cubeIndexBuffer = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt16>.stride * indices.count, options: .storageModeShared)
    }

    /// Rebuild instance TLAS from entity transforms. Call when entity count/transform changes.
    func update(commandBuffer: MTLCommandBuffer, entities: [EntityInstanceGPU]) {
        guard supported,
              let vbuf = cubeVertexBuffer,
              let ibuf = cubeIndexBuffer else { return }

        if primitiveAccel == nil {
            let geom = MTLAccelerationStructureTriangleGeometryDescriptor()
            geom.vertexBuffer = vbuf
            geom.vertexStride = MemoryLayout<EntityVertex>.stride
            geom.vertexFormat = .float4
            // EntityVertex.position is float4; offset 0 still reads xyz.
            geom.vertexBufferOffset = 0
            geom.indexBuffer = ibuf
            geom.indexType = .uint16
            geom.indexBufferOffset = 0
            geom.triangleCount = 12

            let primDesc = MTLPrimitiveAccelerationStructureDescriptor()
            primDesc.geometryDescriptors = [geom]
            let sizes = device.accelerationStructureSizes(descriptor: primDesc)
            primitiveAccel = device.makeAccelerationStructure(size: sizes.accelerationStructureSize)
            scratch = device.makeBuffer(length: max(sizes.buildScratchBufferSize, 4096), options: .storageModePrivate)
            if let enc = commandBuffer.makeAccelerationStructureCommandEncoder(),
               let prim = primitiveAccel, let scratch {
                enc.build(accelerationStructure: prim, descriptor: primDesc, scratchBuffer: scratch, scratchBufferOffset: 0)
                enc.endEncoding()
            }
        }

        guard let prim = primitiveAccel else { return }
        let count = max(entities.count, 1)
        let stride = MemoryLayout<MTLAccelerationStructureInstanceDescriptor>.stride
        if instanceBuffer == nil || instanceBuffer!.length < stride * count {
            instanceBuffer = device.makeBuffer(length: stride * count, options: .storageModeShared)
        }
        let ptr = instanceBuffer!.contents().bindMemory(to: MTLAccelerationStructureInstanceDescriptor.self, capacity: count)
        for i in 0..<entities.count {
            var desc = MTLAccelerationStructureInstanceDescriptor()
            desc.accelerationStructureIndex = 0
            desc.options = []
            desc.mask = 0xFF
            desc.intersectionFunctionTableOffset = 0
            desc.transformationMatrix = packTransform(entities[i].model)
            ptr[i] = desc
        }

        let instDesc = MTLInstanceAccelerationStructureDescriptor()
        instDesc.instanceDescriptorBuffer = instanceBuffer
        instDesc.instanceCount = entities.count
        instDesc.instanceDescriptorType = .default
        instDesc.instancedAccelerationStructures = [prim]

        let sizes = device.accelerationStructureSizes(descriptor: instDesc)
        if instanceAccel == nil || (instanceAccel?.size ?? 0) < sizes.accelerationStructureSize {
            instanceAccel = device.makeAccelerationStructure(size: sizes.accelerationStructureSize)
        }
        if scratch == nil || scratch!.length < sizes.buildScratchBufferSize {
            scratch = device.makeBuffer(length: max(sizes.buildScratchBufferSize, 4096), options: .storageModePrivate)
        }
        if let enc = commandBuffer.makeAccelerationStructureCommandEncoder(),
           let accel = instanceAccel, let scratch {
            enc.build(accelerationStructure: accel, descriptor: instDesc, scratchBuffer: scratch, scratchBufferOffset: 0)
            enc.endEncoding()
            ready = entities.count > 0
        }
    }

    var accelerationStructure: MTLAccelerationStructure? { instanceAccel }

    private func packTransform(_ m: simd_float4x4) -> MTLPackedFloat4x3 {
        var t = MTLPackedFloat4x3()
        t.columns.0 = MTLPackedFloat3Make(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        t.columns.1 = MTLPackedFloat3Make(m.columns.1.x, m.columns.1.y, m.columns.1.z)
        t.columns.2 = MTLPackedFloat3Make(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        t.columns.3 = MTLPackedFloat3Make(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        return t
    }
}
