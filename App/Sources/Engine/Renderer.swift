import Foundation
import Metal
import MetalKit
import MetalFX
import simd
import UIKit

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    weak var view: MTKView?
    let world: VoxelWorld
    let art: ArtCatalog

    private var voxelTexture: MTLTexture!
    private var coarseTexture: MTLTexture!
    private var hdrColor: MTLTexture!
    private var depthTexture: MTLTexture!
    private var upscaledColor: MTLTexture!
    private var bloomTextures: [MTLTexture] = []
    private var drawableSize: CGSize = .zero

    private var frameBuffer: MTLBuffer!
    private var materialBuffer: MTLBuffer!
    private var lightBuffer: MTLBuffer!
    private var entityBuffer: MTLBuffer!

    private var voxelPSO: MTLRenderPipelineState!
    private var entityPSO: MTLRenderPipelineState!
    private var particlePSO: MTLRenderPipelineState!
    private var bloomThreshPSO: MTLRenderPipelineState!
    private var bloomDownPSO: MTLRenderPipelineState!
    private var bloomUpPSO: MTLRenderPipelineState!
    private var compositePSO: MTLRenderPipelineState!
    private var upsampleFallbackPSO: MTLRenderPipelineState!

    private var particleSystem: ParticleSystem!
    private var hardwareRT: HardwareRT!
    private var spatialScaler: MTLFXSpatialScaler?
    private var depthStencilState: MTLDepthStencilState?

    var quality: GraphicsQuality = .high
    private(set) var capabilities = CapabilityReport()
    private(set) var fps: Double = 0
    private var fpsAccum: CFTimeInterval = 0
    private var fpsFrames: Int = 0
    private var lastTime: CFTimeInterval = CACurrentMediaTime()
    private var time: Float = 0
    private var frameIndex: UInt32 = 0

    // Scene state filled by GameSession before each draw.
    var cameraPos: SIMD3<Float> = SIMD3(256, 40, 300)
    var cameraTarget: SIMD3<Float> = SIMD3(256, 30, 200)
    var cameraFov: Float = 70
    var entities: [EntityInstanceGPU] = []
    var lights: [PointLightGPU] = []
    var shake: SIMD2<Float> = .zero
    var flash: Float = 0
    var paused: Bool = false

    var onFrame: ((Float) -> Void)?

    init(device: MTLDevice, view: MTKView, world: VoxelWorld, art: ArtCatalog) {
        self.device = device
        self.view = view
        self.world = world
        self.art = art
        guard let queue = device.makeCommandQueue() else { fatalError("queue") }
        self.queue = queue
        guard let library = device.makeDefaultLibrary() else {
            fatalError("Missing default Metal library — check App/Shaders/*.metal are in the target")
        }
        self.library = library
        super.init()
        capabilities.supportsRaytracing = device.supportsRaytracing
        capabilities.supportsMetalFX = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        hardwareRT = HardwareRT(device: device)
        particleSystem = ParticleSystem(device: device, library: library, queue: queue)
        buildBuffers()
        buildPipelines(view: view)
        uploadWorldFull()
        resize(size: view.drawableSize)
    }

    private func buildBuffers() {
        frameBuffer = device.makeBuffer(length: MemoryLayout<FrameUniforms>.stride, options: .storageModeShared)
        materialBuffer = device.makeBuffer(length: MemoryLayout<MaterialGPU>.stride * Int(MR_MAX_MATERIALS), options: .storageModeShared)
        lightBuffer = device.makeBuffer(length: MemoryLayout<PointLightGPU>.stride * Int(MR_MAX_LIGHTS), options: .storageModeShared)
        entityBuffer = device.makeBuffer(length: MemoryLayout<EntityInstanceGPU>.stride * Int(MR_MAX_ENTITIES), options: .storageModeShared)
        art.materialsGPU.withUnsafeBufferPointer { buf in
            materialBuffer.contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<MaterialGPU>.stride * buf.count)
        }
    }

    private func makePSO(vertex: String, fragment: String, pixelFormat: MTLPixelFormat, depthFormat: MTLPixelFormat? = nil, blend: Bool = false, color2: MTLPixelFormat? = nil) -> MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: vertex)
        desc.fragmentFunction = library.makeFunction(name: fragment)
        desc.colorAttachments[0].pixelFormat = pixelFormat
        if blend {
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        if let depthFormat {
            // We write linear depth to color1, not Metal depth buffer.
            _ = depthFormat
        }
        if let color2 {
            desc.colorAttachments[1].pixelFormat = color2
        }
        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatalError("PSO \(vertex)/\(fragment): \(error)")
        }
    }

    private func buildPipelines(view: MTKView) {
        voxelPSO = makePSO(vertex: "voxel_vs", fragment: "voxel_fs", pixelFormat: .rgba16Float, color2: .r32Float)
        entityPSO = makeEntityPSO()
        particlePSO = makePSO(vertex: "particle_vs", fragment: "particle_fs", pixelFormat: .rgba16Float, blend: true)
        bloomThreshPSO = makePSO(vertex: "post_vs", fragment: "bloom_threshold_fs", pixelFormat: .rgba16Float)
        bloomDownPSO = makePSO(vertex: "post_vs", fragment: "bloom_downsample_fs", pixelFormat: .rgba16Float)
        bloomUpPSO = makePSO(vertex: "post_vs", fragment: "bloom_upsample_fs", pixelFormat: .rgba16Float)
        compositePSO = makePSO(vertex: "post_vs", fragment: "composite_fs", pixelFormat: view.colorPixelFormat)
        upsampleFallbackPSO = makePSO(vertex: "post_vs", fragment: "upsample_fallback_fs", pixelFormat: .rgba16Float)
    }

    private func makeEntityPSO() -> MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "entity_vs")
        desc.fragmentFunction = library.makeFunction(name: "entity_fs")
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        desc.colorAttachments[1].pixelFormat = .r32Float
        let vd = MTLVertexDescriptor()
        vd.attributes[0].format = .float4
        vd.attributes[0].offset = 0
        vd.attributes[0].bufferIndex = 0
        vd.attributes[1].format = .float4
        vd.attributes[1].offset = MemoryLayout<SIMD4<Float>>.stride
        vd.attributes[1].bufferIndex = 0
        vd.layouts[0].stride = MemoryLayout<EntityVertex>.stride
        vd.layouts[0].stepFunction = .perVertex
        desc.vertexDescriptor = vd
        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatalError("entity PSO: \(error)")
        }
    }

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage = [.shaderRead, .renderTarget], label: String) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1), height: max(height, 1), mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { fatalError(label) }
        t.label = label
        return t
    }

    private func makeTexture3D(width: Int, height: Int, depth: Int, format: MTLPixelFormat, label: String) -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = format
        d.width = width
        d.height = height
        d.depth = depth
        d.mipmapLevelCount = 1
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { fatalError(label) }
        t.label = label
        return t
    }

    func uploadWorldFull() {
        if voxelTexture == nil {
            voxelTexture = makeTexture3D(width: Int(MR_WORLD_X), height: Int(MR_WORLD_Y), depth: Int(MR_WORLD_Z), format: .r8Uint, label: "voxels")
            coarseTexture = makeTexture3D(width: Int(MR_COARSE_X), height: Int(MR_COARSE_Y), depth: Int(MR_COARSE_Z), format: .r8Uint, label: "coarse")
        }
        let upload = world.prepareFullUpload()
        upload.voxels.withUnsafeBytes { raw in
            voxelTexture.replace(
                region: MTLRegionMake3D(0, 0, 0, Int(MR_WORLD_X), Int(MR_WORLD_Y), Int(MR_WORLD_Z)),
                mipmapLevel: 0,
                slice: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: Int(MR_WORLD_X),
                bytesPerImage: Int(MR_WORLD_X * MR_WORLD_Y)
            )
        }
        // NOTE: Metal 3D texture replace: height is Y, depth is Z. Our CPU layout is (y*Z+z)*X+x
        // bytesPerImage should be bytes for one Z-slice = X * Y? Actually for type3D,
        // bytesPerRow = width * bpp, bytesPerImage = bytesPerRow * height (one slice).
        // Our memory layout iterates x fastest, then z, then y — WRONG for Metal's x,y,slice(z).
        // Fix layout on upload by using per-slice copy in uploadWorldFullCorrect.
        uploadWorldFullCorrect()
    }

    private func uploadWorldFullCorrect() {
        // CPU layout: index = (y * Z + z) * X + x  -> for fixed z-slice, y rows of X.
        // Metal 3D: region z = slice, row = y, col = x. bytesPerRow=X, bytesPerImage=X*Y.
        // So we need to gather each z-slice as [y][x].
        let X = Int(MR_WORLD_X), Y = Int(MR_WORLD_Y), Z = Int(MR_WORLD_Z)
        var slice = [UInt8](repeating: 0, count: X * Y)
        for z in 0..<Z {
            for y in 0..<Y {
                let src = (y * Z + z) * X
                slice.replaceSubrange((y * X)..<(y * X + X), with: world.voxels[src..<(src + X)])
            }
            slice.withUnsafeBytes { raw in
                voxelTexture.replace(
                    region: MTLRegionMake3D(0, 0, z, X, Y, 1),
                    mipmapLevel: 0, slice: 0,
                    withBytes: raw.baseAddress!,
                    bytesPerRow: X,
                    bytesPerImage: X * Y
                )
            }
        }
        let cX = Int(MR_COARSE_X), cY = Int(MR_COARSE_Y), cZ = Int(MR_COARSE_Z)
        var cslice = [UInt8](repeating: 0, count: cX * cY)
        // coarse layout same formula with coarse dims
        for z in 0..<cZ {
            for y in 0..<cY {
                let src = (y * cZ + z) * cX
                cslice.replaceSubrange((y * cX)..<(y * cX + cX), with: world.coarse[src..<(src + cX)])
            }
            cslice.withUnsafeBytes { raw in
                coarseTexture.replace(
                    region: MTLRegionMake3D(0, 0, z, cX, cY, 1),
                    mipmapLevel: 0, slice: 0,
                    withBytes: raw.baseAddress!,
                    bytesPerRow: cX,
                    bytesPerImage: cX * cY
                )
            }
        }
    }

    func uploadDirtyRegions() {
        let keys = world.takeDirtyBricksAndRebuild()
        guard !keys.isEmpty else { return }
        let X = Int(MR_WORLD_X), Z = Int(MR_WORLD_Z), B = Int(MR_BRICK)
        var brickSlice = [UInt8](repeating: 0, count: B * B)
        for key in keys {
            let bx = key % Int(MR_COARSE_X)
            let tmp = key / Int(MR_COARSE_X)
            let bz = tmp % Int(MR_COARSE_Z)
            let by = tmp / Int(MR_COARSE_Z)
            let x0 = bx * B, y0 = by * B, z0 = bz * B
            for zz in 0..<B {
                let z = z0 + zz
                for yy in 0..<B {
                    let y = y0 + yy
                    let src = (y * Z + z) * X + x0
                    for xx in 0..<B {
                        brickSlice[yy * B + xx] = world.voxels[src + xx]
                    }
                }
                brickSlice.withUnsafeBytes { raw in
                    voxelTexture.replace(
                        region: MTLRegionMake3D(x0, y0, z, B, B, 1),
                        mipmapLevel: 0, slice: 0,
                        withBytes: raw.baseAddress!,
                        bytesPerRow: B,
                        bytesPerImage: B * B
                    )
                }
            }
            // Update single coarse voxel
            var occ: UInt8 = world.coarse[key]
            withUnsafeBytes(of: &occ) { raw in
                coarseTexture.replace(
                    region: MTLRegionMake3D(bx, by, bz, 1, 1, 1),
                    mipmapLevel: 0, slice: 0,
                    withBytes: raw.baseAddress!,
                    bytesPerRow: 1,
                    bytesPerImage: 1
                )
            }
        }
    }

    func resize(size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        drawableSize = size
        let outW = Int(size.width), outH = Int(size.height)
        let scale = quality.internalScale
        let inW = max(Int(CGFloat(outW) * CGFloat(scale)), 1)
        let inH = max(Int(CGFloat(outH) * CGFloat(scale)), 1)
        hdrColor = makeTexture(width: inW, height: inH, format: .rgba16Float, label: "hdr")
        depthTexture = makeTexture(width: inW, height: inH, format: .r32Float, usage: [.shaderRead, .renderTarget], label: "depth")
        upscaledColor = makeTexture(width: outW, height: outH, format: .rgba16Float, label: "upscaled")
        bloomTextures.removeAll()
        var bw = inW, bh = inH
        for i in 0..<Int(MR_BLOOM_LEVELS) {
            bloomTextures.append(makeTexture(width: bw, height: bh, format: .rgba16Float, label: "bloom\(i)"))
            bw = max(bw / 2, 1); bh = max(bh / 2, 1)
        }
        rebuildMetalFX(inputWidth: inW, inputHeight: inH, outputWidth: outW, outputHeight: outH)
    }

    private func rebuildMetalFX(inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int) {
        spatialScaler = nil
        capabilities.usingMetalFX = false
        guard capabilities.supportsMetalFX else { return }
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inputWidth
        desc.inputHeight = inputHeight
        desc.outputWidth = outputWidth
        desc.outputHeight = outputHeight
        desc.colorTextureFormat = .rgba16Float
        desc.outputTextureFormat = .rgba16Float
        desc.colorProcessingMode = .hdr
        if let scaler = desc.makeSpatialScaler(device: device) {
            spatialScaler = scaler
            capabilities.usingMetalFX = true
        }
    }

    func emitExplosion(at p: SIMD3<Float>, power: Float) {
        particleSystem.emit(origin: p, radius: 1.5, baseVel: SIMD3(0, 6, 0), spread: 18 * power,
                            color: SIMD4(1.0, 0.55, 0.15, 1), size: 0.2...0.8, life: 0.4...1.2,
                            count: Int(80 * power), kind: 1)
        particleSystem.emit(origin: p, radius: 2.0, baseVel: SIMD3(0, 4, 0), spread: 10 * power,
                            color: SIMD4(0.2, 0.2, 0.2, 0.8), size: 0.6...2.0, life: 1.0...2.5,
                            count: Int(60 * power), kind: 2)
        particleSystem.emit(origin: p, radius: 1.0, baseVel: SIMD3(0, 8, 0), spread: 6,
                            color: SIMD4(1.0, 0.9, 0.4, 1), size: 0.3...1.2, life: 0.3...0.8,
                            count: Int(40 * power), kind: 3)
        lights.append(PointLightGPU(
            positionRadius: SIMD4(p.x, p.y, p.z, 25 * power),
            colorIntensity: SIMD4(1.0, 0.55, 0.2, 40 * power)
        ))
        if lights.count > Int(MR_MAX_LIGHTS) {
            lights.removeFirst(lights.count - Int(MR_MAX_LIGHTS))
        }
        flash = min(flash + 0.6 * power, 1.5)
        shake = SIMD2(Float.random(in: -1...1), Float.random(in: -1...1)) * 0.01 * power
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        resize(size: size)
    }

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        var dt = Float(now - lastTime)
        lastTime = now
        if dt > 0.1 { dt = 0.1 }
        if !paused {
            time += dt
            onFrame?(dt)
        }
        fpsAccum += CFTimeInterval(dt)
        fpsFrames += 1
        if fpsAccum >= 0.5 {
            fps = Double(fpsFrames) / fpsAccum
            fpsAccum = 0
            fpsFrames = 0
        }
        frameIndex &+= 1
        flash = max(0, flash - dt * 2.5)
        shake *= max(0, 1 - dt * 6)

        if view.drawableSize != drawableSize {
            resize(size: view.drawableSize)
        }
        uploadDirtyRegions()

        guard let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        particleSystem.encodeSimulate(commandBuffer: commandBuffer, voxelTexture: voxelTexture, dt: paused ? 0 : dt, time: time)
        if quality == .high && capabilities.supportsRaytracing {
            hardwareRT.update(commandBuffer: commandBuffer, entities: entities)
            capabilities.usingHardwareRT = hardwareRT.ready
        } else {
            capabilities.usingHardwareRT = false
        }

        writeFrameUniforms(inputSize: CGSize(width: hdrColor.width, height: hdrColor.height))
        writeEntitiesAndLights()

        // Pass 1: voxel raymarch + depth MRT
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = hdrColor
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 1)
        rp.colorAttachments[1].texture = depthTexture
        rp.colorAttachments[1].loadAction = .clear
        rp.colorAttachments[1].storeAction = .store
        rp.colorAttachments[1].clearColor = MTLClearColor(red: 1000, green: 0, blue: 0, alpha: 1)
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) {
            enc.setRenderPipelineState(voxelPSO)
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentBuffer(materialBuffer, offset: 0, index: Int(MR_BUF_MATERIALS))
            enc.setFragmentBuffer(lightBuffer, offset: 0, index: Int(MR_BUF_LIGHTS))
            enc.setFragmentTexture(voxelTexture, index: Int(MR_TEX_VOXELS))
            enc.setFragmentTexture(coarseTexture, index: Int(MR_TEX_COARSE))
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            // Entities (tank/jet/debris) depth-tested via manual depth compare in FS would be ideal;
            // we overwrite depth attachment for nearest surfaces.
            if !entities.isEmpty {
                enc.setRenderPipelineState(entityPSO)
                enc.setVertexBuffer(cubeVertexBuffer, offset: 0, index: 0)
                enc.setVertexBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
                enc.setVertexBuffer(entityBuffer, offset: 0, index: Int(MR_BUF_ENTITIES))
                enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: entities.count)
            }

            // Particles
            enc.setRenderPipelineState(particlePSO)
            enc.setVertexBuffer(particleSystem.particleBuffer, offset: 0, index: Int(MR_BUF_PARTICLES))
            enc.setVertexBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentTexture(depthTexture, index: Int(MR_TEX_DEPTH))
            enc.drawPrimitives(type: .point, vertexStart: 0, vertexCount: 1, instanceCount: Int(MR_PARTICLE_COUNT))
            enc.endEncoding()
        }

        encodeBloom(commandBuffer: commandBuffer)

        // Upscale HDR to full res
        let sceneFull: MTLTexture
        if let scaler = spatialScaler {
            scaler.colorTexture = hdrColor
            scaler.outputTexture = upscaledColor
            scaler.inputContentWidth = hdrColor.width
            scaler.inputContentHeight = hdrColor.height
            scaler.encode(commandBuffer: commandBuffer)
            sceneFull = upscaledColor
        } else {
            let urp = MTLRenderPassDescriptor()
            urp.colorAttachments[0].texture = upscaledColor
            urp.colorAttachments[0].loadAction = .dontCare
            urp.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: urp) {
                enc.setRenderPipelineState(upsampleFallbackPSO)
                enc.setFragmentTexture(hdrColor, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
            sceneFull = upscaledColor
        }

        // Composite to drawable
        let crp = MTLRenderPassDescriptor()
        crp.colorAttachments[0].texture = drawable.texture
        crp.colorAttachments[0].loadAction = .dontCare
        crp.colorAttachments[0].storeAction = .store
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: crp) {
            enc.setRenderPipelineState(compositePSO)
            enc.setFragmentTexture(sceneFull, index: 0)
            enc.setFragmentTexture(bloomTextures[0], index: 1)
            var cu = CompositeUniforms(
                params: SIMD4<Float>(art.exposure * (quality == .high ? 1.0 : 0.92), 0.35, art.bloomIntensity, time),
                grade: SIMD4<Float>(1.05, 1.05, flash, 0),
                tint: SIMD4<Float>(1.0, 0.98, 0.95, 0.02)
            )
            enc.setFragmentBytes(&cu, length: MemoryLayout<CompositeUniforms>.stride, index: Int(MR_BUF_PARAMS))
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private lazy var cubeVertexBuffer: MTLBuffer = {
        // 36 vertices for a unit cube with normals (triangles).
        var verts: [EntityVertex] = []
        let faces: [(SIMD3<Float>, [SIMD3<Float>])] = [
            (SIMD3(0,0,-1), [SIMD3(-0.5,-0.5,-0.5), SIMD3(0.5,-0.5,-0.5), SIMD3(0.5,0.5,-0.5), SIMD3(-0.5,-0.5,-0.5), SIMD3(0.5,0.5,-0.5), SIMD3(-0.5,0.5,-0.5)]),
            (SIMD3(0,0, 1), [SIMD3(-0.5,-0.5,0.5), SIMD3(0.5,0.5,0.5), SIMD3(0.5,-0.5,0.5), SIMD3(-0.5,-0.5,0.5), SIMD3(-0.5,0.5,0.5), SIMD3(0.5,0.5,0.5)]),
            (SIMD3(0,-1,0), [SIMD3(-0.5,-0.5,-0.5), SIMD3(0.5,-0.5,0.5), SIMD3(0.5,-0.5,-0.5), SIMD3(-0.5,-0.5,-0.5), SIMD3(-0.5,-0.5,0.5), SIMD3(0.5,-0.5,0.5)]),
            (SIMD3(0, 1,0), [SIMD3(-0.5,0.5,-0.5), SIMD3(0.5,0.5,-0.5), SIMD3(0.5,0.5,0.5), SIMD3(-0.5,0.5,-0.5), SIMD3(0.5,0.5,0.5), SIMD3(-0.5,0.5,0.5)]),
            (SIMD3(-1,0,0), [SIMD3(-0.5,-0.5,-0.5), SIMD3(-0.5,0.5,-0.5), SIMD3(-0.5,0.5,0.5), SIMD3(-0.5,-0.5,-0.5), SIMD3(-0.5,0.5,0.5), SIMD3(-0.5,-0.5,0.5)]),
            (SIMD3( 1,0,0), [SIMD3(0.5,-0.5,-0.5), SIMD3(0.5,-0.5,0.5), SIMD3(0.5,0.5,0.5), SIMD3(0.5,-0.5,-0.5), SIMD3(0.5,0.5,0.5), SIMD3(0.5,0.5,-0.5)])
        ]
        for (n, pts) in faces {
            let nn = SIMD4<Float>(n.x, n.y, n.z, 0)
            for p in pts {
                verts.append(EntityVertex(position: SIMD4(p.x, p.y, p.z, 1), normal: nn))
            }
        }
        return device.makeBuffer(bytes: verts, length: MemoryLayout<EntityVertex>.stride * verts.count, options: .storageModeShared)!
    }()

    private func encodeBloom(commandBuffer: MTLCommandBuffer) {
        guard !bloomTextures.isEmpty else { return }
        // Threshold into bloom[0]
        let rp0 = MTLRenderPassDescriptor()
        rp0.colorAttachments[0].texture = bloomTextures[0]
        rp0.colorAttachments[0].loadAction = .dontCare
        rp0.colorAttachments[0].storeAction = .store
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp0) {
            enc.setRenderPipelineState(bloomThreshPSO)
            enc.setFragmentTexture(hdrColor, index: 0)
            var b = BloomUniforms(
                params: SIMD4<Float>(art.bloomThreshold, 0.5, 1.0, 1.0),
                texel: SIMD4<Float>(1.0 / Float(hdrColor.width), 1.0 / Float(hdrColor.height), 0, 0)
            )
            enc.setFragmentBytes(&b, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
        // Downsample chain
        for i in 0..<(bloomTextures.count - 1) {
            let src = bloomTextures[i]
            let dst = bloomTextures[i + 1]
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = dst
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) {
                enc.setRenderPipelineState(bloomDownPSO)
                enc.setFragmentTexture(src, index: 0)
                var b = BloomUniforms(
                    params: SIMD4<Float>(0, 0, 1, 1),
                    texel: SIMD4<Float>(1.0 / Float(src.width), 1.0 / Float(src.height),
                                        1.0 / Float(dst.width), 1.0 / Float(dst.height))
                )
                enc.setFragmentBytes(&b, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
        // Upsample back
        for i in stride(from: bloomTextures.count - 1, through: 1, by: -1) {
            let src = bloomTextures[i]
            let dst = bloomTextures[i - 1]
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = dst
            rp.colorAttachments[0].loadAction = .load
            rp.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) {
                enc.setRenderPipelineState(bloomUpPSO)
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentTexture(dst, index: 1)
                var b = BloomUniforms(
                    params: SIMD4<Float>(0, 0, 0.85, 1.0),
                    texel: SIMD4<Float>(1.0 / Float(src.width), 1.0 / Float(src.height),
                                        1.0 / Float(dst.width), 1.0 / Float(dst.height))
                )
                enc.setFragmentBytes(&b, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }
    }

    private func writeFrameUniforms(inputSize: CGSize) {
        let aspect = Float(inputSize.width / max(inputSize.height, 1))
        let proj = MathUtil.perspective(fovYRadians: cameraFov * .pi / 180, aspect: aspect, near: 0.2, far: art.fogMax)
        let viewM = MathUtil.lookAt(eye: cameraPos, target: cameraTarget, up: SIMD3(0, 1, 0))
        let viewProj = proj * viewM
        var flags: UInt32 = 0
        if quality.enableReflections { flags |= MR_FLAG_REFLECTIONS }
        if capabilities.usingHardwareRT { flags |= MR_FLAG_HARDWARE_RT }
        if quality.enableAO { flags |= MR_FLAG_AO }
        if quality.enableSoftShadow { flags |= MR_FLAG_SOFT_SHADOW }
        var u = FrameUniforms(
            viewProj: viewProj,
            invViewProj: viewProj.inverse,
            cameraPos: SIMD4(cameraPos.x, cameraPos.y, cameraPos.z, time),
            sunDir: SIMD4(art.sunDir.x, art.sunDir.y, art.sunDir.z, art.palette.lighting.sun.intensity),
            sunColor: SIMD4(art.sunColor.x, art.sunColor.y, art.sunColor.z, 0.02),
            skyZenith: SIMD4(art.skyZenith.x, art.skyZenith.y, art.skyZenith.z, art.exposure),
            skyHorizon: SIMD4(art.skyHorizon.x, art.skyHorizon.y, art.skyHorizon.z, art.palette.lighting.ambient?.ambientIntensity ?? 0.18),
            groundColor: SIMD4(art.groundColor.x, art.groundColor.y, art.groundColor.z, art.seaLevel),
            fogParams: SIMD4(art.fogDensity, 0.02, art.fogMax, 0.35),
            resolution: SIMD4(Float(inputSize.width), Float(inputSize.height), 1.0 / Float(inputSize.width), 1.0 / Float(inputSize.height)),
            shake: SIMD4(shake.x, shake.y, flash, 0),
            frameIndex: frameIndex,
            flags: flags,
            lightCount: UInt32(min(lights.count, Int(MR_MAX_LIGHTS))),
            entityCount: UInt32(min(entities.count, Int(MR_MAX_ENTITIES))),
            shadowSamples: quality.shadowSamples,
            maxSteps: quality.maxSteps,
            reflectionSteps: quality.reflectionSteps,
            padding0: 0
        )
        memcpy(frameBuffer.contents(), &u, MemoryLayout<FrameUniforms>.stride)
    }

    private func writeEntitiesAndLights() {
        let ec = min(entities.count, Int(MR_MAX_ENTITIES))
        if ec > 0 {
            entities.withUnsafeBufferPointer { buf in
                entityBuffer.contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<EntityInstanceGPU>.stride * ec)
            }
        }
        let lc = min(lights.count, Int(MR_MAX_LIGHTS))
        if lc > 0 {
            lights.withUnsafeBufferPointer { buf in
                lightBuffer.contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<PointLightGPU>.stride * lc)
            }
        }
        // Decay transient lights
        lights = lights.compactMap { l in
            var n = l
            n.colorIntensity.w *= 0.92
            return n.colorIntensity.w > 0.5 ? n : nil
        }
    }

    func setQuality(_ q: GraphicsQuality) {
        quality = q
        resize(size: drawableSize)
    }
}
