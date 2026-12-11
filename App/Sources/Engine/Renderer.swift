import Foundation
import Metal
import MetalKit
import MetalFX
import simd
import UIKit

/// MetroRaze v2.0 renderer.
/// Frame graph:
///   1. uploads (dirty 4^3 bricks / coarse / water mask) via blits from a per-frame staging ring
///   2. particle simulation (compute)
///   3. scene pass: voxel march (writes HDR, linear depth, hardware depth) + rasterised entities
///      (depth-tested, back-face culled)
///   4. particle pass: loads HDR + depth (test only) and samples the linear depth texture
///   5. luminance reduction (auto exposure)
///   6. MetalFX spatial upscale (or bilinear fallback)
///   7. bloom: half-res threshold, ping-pong downsample, additive upsample
///   8. ACES composite into the drawable
/// Triple buffering: a DispatchSemaphore(3) guards every per-frame CPU-written buffer.
final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    weak var view: MTKView?
    let world: VoxelWorld
    let art: ArtCatalog

    private let framesInFlight = Int(MR_FRAMES_IN_FLIGHT)
    private let inFlight: DispatchSemaphore
    private var slot = 0

    // world textures (GPU private, updated by blits)
    private var voxelTexture: MTLTexture!
    private var coarseTexture: MTLTexture!
    private var waterTexture: MTLTexture!

    // render targets
    private var hdrColor: MTLTexture!
    private var linearDepth: MTLTexture!
    private var depthBuffer: MTLTexture!
    private var upscaledColor: MTLTexture!
    private var bloomTextures: [MTLTexture] = []
    private var drawableSize: CGSize = .zero
    private var needsResize = false

    // per-frame rings
    private var frameBuffers: [MTLBuffer] = []
    private var entityBuffers: [MTLBuffer] = []
    private var lightBuffers: [MTLBuffer] = []
    private var lumaBuffers: [MTLBuffer] = []
    private var brickStaging: [MTLBuffer] = []
    private var coarseStaging: [MTLBuffer] = []
    private var waterStaging: [MTLBuffer] = []
    private var materialBuffer: MTLBuffer!
    private var cubeVertexBuffer: MTLBuffer!
    private let maxBricksPerFrame = 1536

    // pipelines
    private var voxelPSO: MTLRenderPipelineState!
    private var entityPSO: MTLRenderPipelineState!
    private var particlePSO: MTLRenderPipelineState!
    private var bloomThreshPSO: MTLRenderPipelineState!
    private var bloomDownPSO: MTLRenderPipelineState!
    private var bloomUpPSO: MTLRenderPipelineState!
    private var compositePSO: MTLRenderPipelineState!
    private var upsampleFallbackPSO: MTLRenderPipelineState!
    private var lumaPSO: MTLComputePipelineState?
    private var depthWriteAlways: MTLDepthStencilState!
    private var depthLessEqualWrite: MTLDepthStencilState!
    private var depthTestOnly: MTLDepthStencilState!

    private var particleSystem: ParticleSystem!
    private var hardwareRT: HardwareRT!
    private var spatialScaler: MTLFXSpatialScaler?

    private(set) var quality: GraphicsQuality = .high
    private(set) var capabilities = CapabilityReport()
    private(set) var fps: Double = 0
    private var fpsAccum: CFTimeInterval = 0
    private var fpsFrames: Int = 0
    private var lastTime: CFTimeInterval = CACurrentMediaTime()
    private(set) var time: Float = 0
    private var frameIndex: UInt32 = 0

    // auto exposure
    private let lumaLock = NSLock()
    private var measuredLuma: Float = 0.3
    private var exposure: Float = 0.95

    // Scene state filled by GameSession before each draw.
    var cameraPos: SIMD3<Float> = SIMD3(256, 40, 300)
    var cameraTarget: SIMD3<Float> = SIMD3(256, 30, 200)
    var cameraFov: Float = 70
    var entities: [EntityInstanceGPU] = []
    var lights: [PointLightGPU] = []
    private(set) var shakeAmount: Float = 0
    private(set) var flash: Float = 0
    var damageVignette: Float = 0
    var paused: Bool = false

    /// Always invoked once per drawn frame (even while paused) so input can un-pause (v1-audit P0 pause deadlock).
    var onFrame: ((Float) -> Void)?

    var entityCountDrawn: Int { min(entities.count, Int(MR_MAX_ENTITIES)) }
    var reflectionLabel: String { quality.reflectionLabel }

    init(device: MTLDevice, view: MTKView, world: VoxelWorld, art: ArtCatalog) {
        self.device = device
        self.view = view
        self.world = world
        self.art = art
        self.inFlight = DispatchSemaphore(value: Int(MR_FRAMES_IN_FLIGHT))
        guard let queue = device.makeCommandQueue() else { fatalError("queue") }
        self.queue = queue
        guard let library = device.makeDefaultLibrary() else {
            fatalError("Missing default Metal library — check App/Shaders/*.metal are in the target")
        }
        self.library = library
        super.init()
        exposure = art.exposure
        capabilities.supportsRaytracing = device.supportsRaytracing
        capabilities.supportsMetalFX = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        capabilities.usingHardwareRT = false
        hardwareRT = HardwareRT(device: device)
        particleSystem = ParticleSystem(device: device, library: library)
        buildBuffers()
        buildPipelines(view: view)
        createWorldTextures()
        uploadWorldFull()
        resize(size: view.drawableSize)
    }

    // MARK: - Setup

    private func buildBuffers() {
        let opts: MTLResourceOptions = .storageModeShared
        for _ in 0..<framesInFlight {
            frameBuffers.append(device.makeBuffer(length: MemoryLayout<FrameUniforms>.stride, options: opts)!)
            entityBuffers.append(device.makeBuffer(length: MemoryLayout<EntityInstanceGPU>.stride * Int(MR_MAX_ENTITIES), options: opts)!)
            lightBuffers.append(device.makeBuffer(length: MemoryLayout<PointLightGPU>.stride * Int(MR_MAX_LIGHTS), options: opts)!)
            lumaBuffers.append(device.makeBuffer(length: 16, options: opts)!)
            brickStaging.append(device.makeBuffer(length: maxBricksPerFrame * 64, options: opts)!)
            coarseStaging.append(device.makeBuffer(length: Int(MR_COARSE_X * MR_COARSE_Y * MR_COARSE_Z), options: opts)!)
            waterStaging.append(device.makeBuffer(length: Int(MR_WORLD_X * MR_WORLD_Z), options: opts)!)
        }
        materialBuffer = device.makeBuffer(length: MemoryLayout<MaterialGPU>.stride * Int(MR_MAX_MATERIALS), options: opts)
        art.materialsGPU.withUnsafeBufferPointer { buf in
            materialBuffer.contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<MaterialGPU>.stride * min(buf.count, Int(MR_MAX_MATERIALS)))
        }
        let verts = Renderer.makeCubeVertices()
        cubeVertexBuffer = device.makeBuffer(bytes: verts, length: MemoryLayout<EntityVertex>.stride * verts.count, options: opts)
    }

    /// Unit cube (-0.5..0.5), 36 vertices, counter-clockwise when seen from outside (u x v = n).
    static func makeCubeVertices() -> [EntityVertex] {
        var out: [EntityVertex] = []
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, -1)),
            (SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)),
            (SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 0, 0)),
            (SIMD3(0, -1, 0), SIMD3(0, 0, -1), SIMD3(1, 0, 0)),
            (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)),
            (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
        ]
        for (n, a, b) in faces {
            // choose (u, v) so that u x v = n
            var u = a, v = b
            if simd_dot(simd_cross(u, v), n) < 0 { swap(&u, &v) }
            let c = n * 0.5
            let p0 = c - u * 0.5 - v * 0.5
            let p1 = c + u * 0.5 - v * 0.5
            let p2 = c + u * 0.5 + v * 0.5
            let p3 = c - u * 0.5 + v * 0.5
            for p in [p0, p1, p2, p0, p2, p3] {
                out.append(EntityVertex(position: SIMD4(p.x, p.y, p.z, 1), normal: SIMD4(n.x, n.y, n.z, 0)))
            }
        }
        return out
    }

    private func makePSO(vertex: String, fragment: String, color0: MTLPixelFormat,
                         color1: MTLPixelFormat? = nil, depth: MTLPixelFormat? = nil,
                         blend: BlendMode = .none, vertexDescriptor: MTLVertexDescriptor? = nil,
                         label: String) -> MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.label = label
        guard let vf = library.makeFunction(name: vertex), let ff = library.makeFunction(name: fragment) else {
            fatalError("missing shader function \(vertex)/\(fragment)")
        }
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = color0
        switch blend {
        case .none:
            break
        case .premultiplied:
            let c = desc.colorAttachments[0]!
            c.isBlendingEnabled = true
            c.rgbBlendOperation = .add
            c.alphaBlendOperation = .add
            c.sourceRGBBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.sourceAlphaBlendFactor = .one
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .additive:
            let c = desc.colorAttachments[0]!
            c.isBlendingEnabled = true
            c.rgbBlendOperation = .add
            c.alphaBlendOperation = .add
            c.sourceRGBBlendFactor = .one
            c.destinationRGBBlendFactor = .one
            c.sourceAlphaBlendFactor = .one
            c.destinationAlphaBlendFactor = .one
        }
        if let color1 { desc.colorAttachments[1].pixelFormat = color1 }
        if let depth { desc.depthAttachmentPixelFormat = depth }
        if let vertexDescriptor { desc.vertexDescriptor = vertexDescriptor }
        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatalError("PSO \(label): \(error)")
        }
    }

    private enum BlendMode { case none, premultiplied, additive }

    private func buildPipelines(view: MTKView) {
        voxelPSO = makePSO(vertex: "voxel_vs", fragment: "voxel_fs", color0: .rgba16Float, color1: .r32Float,
                           depth: .depth32Float, label: "voxel")
        let vd = MTLVertexDescriptor()
        let vb = Int(MR_BUF_VERTICES)
        vd.attributes[0].format = .float4
        vd.attributes[0].offset = 0
        vd.attributes[0].bufferIndex = vb
        vd.attributes[1].format = .float4
        vd.attributes[1].offset = MemoryLayout<SIMD4<Float>>.stride
        vd.attributes[1].bufferIndex = vb
        vd.layouts[vb].stride = MemoryLayout<EntityVertex>.stride
        vd.layouts[vb].stepFunction = .perVertex
        entityPSO = makePSO(vertex: "entity_vs", fragment: "entity_fs", color0: .rgba16Float, color1: .r32Float,
                            depth: .depth32Float, vertexDescriptor: vd, label: "entity")
        particlePSO = makePSO(vertex: "particle_vs", fragment: "particle_fs", color0: .rgba16Float,
                              depth: .depth32Float, blend: .premultiplied, label: "particles")
        bloomThreshPSO = makePSO(vertex: "post_vs", fragment: "bloom_threshold_fs", color0: .rgba16Float, label: "bloom threshold")
        bloomDownPSO = makePSO(vertex: "post_vs", fragment: "bloom_downsample_fs", color0: .rgba16Float, label: "bloom down")
        bloomUpPSO = makePSO(vertex: "post_vs", fragment: "bloom_upsample_fs", color0: .rgba16Float, blend: .additive, label: "bloom up")
        compositePSO = makePSO(vertex: "post_vs", fragment: "composite_fs", color0: view.colorPixelFormat, label: "composite")
        upsampleFallbackPSO = makePSO(vertex: "post_vs", fragment: "upsample_fallback_fs", color0: .rgba16Float, label: "upsample")
        if let fn = library.makeFunction(name: "luminance_reduce") {
            lumaPSO = try? device.makeComputePipelineState(function: fn)
        }

        let always = MTLDepthStencilDescriptor()
        always.depthCompareFunction = .always
        always.isDepthWriteEnabled = true
        depthWriteAlways = device.makeDepthStencilState(descriptor: always)
        let le = MTLDepthStencilDescriptor()
        le.depthCompareFunction = .lessEqual
        le.isDepthWriteEnabled = true
        depthLessEqualWrite = device.makeDepthStencilState(descriptor: le)
        let test = MTLDepthStencilDescriptor()
        test.depthCompareFunction = .lessEqual
        test.isDepthWriteEnabled = false
        depthTestOnly = device.makeDepthStencilState(descriptor: test)
    }

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat,
                             usage: MTLTextureUsage = [.shaderRead, .renderTarget], label: String) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1), height: max(height, 1), mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { fatalError(label) }
        t.label = label
        return t
    }

    private func createWorldTextures() {
        func tex3D(_ w: Int, _ h: Int, _ d: Int, _ label: String) -> MTLTexture {
            let desc = MTLTextureDescriptor()
            desc.textureType = .type3D
            desc.pixelFormat = .r8Uint
            desc.width = w
            desc.height = h
            desc.depth = d
            desc.mipmapLevelCount = 1
            desc.usage = [.shaderRead]
            desc.storageMode = .private
            guard let t = device.makeTexture(descriptor: desc) else { fatalError(label) }
            t.label = label
            return t
        }
        voxelTexture = tex3D(Int(MR_WORLD_X), Int(MR_WORLD_Y), Int(MR_WORLD_Z), "voxels")
        coarseTexture = tex3D(Int(MR_COARSE_X), Int(MR_COARSE_Y), Int(MR_COARSE_Z), "coarse")
        let wd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: Int(MR_WORLD_X), height: Int(MR_WORLD_Z), mipmapped: false)
        wd.usage = [.shaderRead]
        wd.storageMode = .private
        waterTexture = device.makeTexture(descriptor: wd)
        waterTexture.label = "water mask"
    }

    /// One-time full upload: the CPU layout already matches Metal's (x fastest, then y, then z).
    func uploadWorldFull() {
        let X = Int(MR_WORLD_X), Y = Int(MR_WORLD_Y), Z = Int(MR_WORLD_Z)
        guard let tmp = device.makeBuffer(bytes: world.voxels, length: world.voxelCount, options: .storageModeShared),
              let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
        blit.copy(from: tmp, sourceOffset: 0, sourceBytesPerRow: X, sourceBytesPerImage: X * Y,
                  sourceSize: MTLSize(width: X, height: Y, depth: Z),
                  to: voxelTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        let cX = Int(MR_COARSE_X), cY = Int(MR_COARSE_Y), cZ = Int(MR_COARSE_Z)
        let ctmp = world.coarse.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)!
        }
        blit.copy(from: ctmp, sourceOffset: 0, sourceBytesPerRow: cX, sourceBytesPerImage: cX * cY,
                  sourceSize: MTLSize(width: cX, height: cY, depth: cZ),
                  to: coarseTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        let wtmp = world.waterMask.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)!
        }
        blit.copy(from: wtmp, sourceOffset: 0, sourceBytesPerRow: X, sourceBytesPerImage: X * Z,
                  sourceSize: MTLSize(width: X, height: Z, depth: 1),
                  to: waterTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        world.takeDirtyBricks().forEach { _ in }
        world.clearCoarseDirty()
        world.clearWaterDirty()
        world.clearFullUpload()
    }

    /// Per-frame incremental upload through the staging ring (no CPU writes into in-flight textures).
    private func encodeUploads(_ cb: MTLCommandBuffer) {
        var keys = world.takeDirtyBricks()
        let coarseDirty = world.coarseDirty
        let waterDirty = world.waterMaskDirty
        if keys.isEmpty && !coarseDirty && !waterDirty { return }
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        blit.label = "world uploads"
        if keys.count > maxBricksPerFrame {
            world.requeueBricks(keys[maxBricksPerFrame...])
            keys = Array(keys[0..<maxBricksPerFrame])
        }
        if !keys.isEmpty {
            let staging = brickStaging[slot]
            let dst = staging.contents().bindMemory(to: UInt8.self, capacity: maxBricksPerFrame * 64)
            let B = Int(MR_BRICK)
            let cx = Int(MR_COARSE_X), cy = Int(MR_COARSE_Y)
            for (k, key) in keys.enumerated() {
                let bx = key % cx
                let t = key / cx
                let by = t % cy
                let bz = t / cy
                let x0 = bx * B, y0 = by * B, z0 = bz * B
                let base = k * 64
                for zz in 0..<B {
                    for yy in 0..<B {
                        let src = world.index(x0, y0 + yy, z0 + zz)
                        let o = base + (zz * B + yy) * B
                        for xx in 0..<B { dst[o + xx] = world.voxels[src + xx] }
                    }
                }
                blit.copy(from: staging, sourceOffset: base, sourceBytesPerRow: B, sourceBytesPerImage: B * B,
                          sourceSize: MTLSize(width: B, height: B, depth: B),
                          to: voxelTexture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: x0, y: y0, z: z0))
            }
        }
        if world.coarseDirty {
            let staging = coarseStaging[slot]
            world.coarse.withUnsafeBytes { raw in
                staging.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
            let cX = Int(MR_COARSE_X), cY = Int(MR_COARSE_Y), cZ = Int(MR_COARSE_Z)
            blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: cX, sourceBytesPerImage: cX * cY,
                      sourceSize: MTLSize(width: cX, height: cY, depth: cZ),
                      to: coarseTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            world.clearCoarseDirty()
        }
        if waterDirty {
            let staging = waterStaging[slot]
            world.waterMask.withUnsafeBytes { raw in
                staging.contents().copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
            let X = Int(MR_WORLD_X), Z = Int(MR_WORLD_Z)
            blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: X, sourceBytesPerImage: X * Z,
                      sourceSize: MTLSize(width: X, height: Z, depth: 1),
                      to: waterTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            world.clearWaterDirty()
        }
        blit.endEncoding()
    }

    // MARK: - Resize / MetalFX

    func resize(size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        drawableSize = size
        let outW = Int(size.width), outH = Int(size.height)
        let scale = quality.internalScale
        let inW = max(Int(CGFloat(outW) * CGFloat(scale)), 1)
        let inH = max(Int(CGFloat(outH) * CGFloat(scale)), 1)
        rebuildMetalFX(inputWidth: inW, inputHeight: inH, outputWidth: outW, outputHeight: outH)
        var hdrUsage: MTLTextureUsage = [.shaderRead, .renderTarget]
        var outUsage: MTLTextureUsage = [.shaderRead, .renderTarget]
        if let s = spatialScaler {
            hdrUsage.formUnion(s.colorTextureUsage)
            outUsage.formUnion(s.outputTextureUsage)
        }
        hdrColor = makeTexture(width: inW, height: inH, format: .rgba16Float, usage: hdrUsage, label: "hdr")
        linearDepth = makeTexture(width: inW, height: inH, format: .r32Float, label: "linear depth")
        depthBuffer = makeTexture(width: inW, height: inH, format: .depth32Float, usage: [.renderTarget], label: "depth")
        upscaledColor = makeTexture(width: outW, height: outH, format: .rgba16Float, usage: outUsage, label: "upscaled")
        bloomTextures.removeAll()
        var bw = max(inW / 2, 1), bh = max(inH / 2, 1)
        for i in 0..<quality.bloomLevels {
            bloomTextures.append(makeTexture(width: bw, height: bh, format: .rgba16Float, label: "bloom\(i)"))
            bw = max(bw / 2, 1); bh = max(bh / 2, 1)
        }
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

    func setQuality(_ q: GraphicsQuality) {
        guard q != quality else { return }
        quality = q
        // In-flight command buffers retain the old targets, so they can simply be replaced.
        needsResize = true
    }

    // MARK: - FX API (called by the game)

    /// Big blasts only flash the screen when close (P1-L11); bullets never call this.
    func emitExplosion(at p: SIMD3<Float>, power: Float) {
        let pw = max(0.3, power)
        particleSystem.emit(origin: p, radius: 1.2 * pw, baseVel: SIMD3(0, 5, 0), spread: 14 * pw,
                            color: SIMD4(1.0, 0.55, 0.15, 1), size: 0.15...0.45, life: 0.4...1.1,
                            count: Int(160 * pw), kind: 1)
        particleSystem.emit(origin: p, radius: 2.0 * pw, baseVel: SIMD3(0, 3, 0), spread: 6 * pw,
                            color: SIMD4(0.16, 0.15, 0.14, 0.9), size: 1.2...3.5, life: 1.5...4.0,
                            count: Int(90 * pw), kind: 2)
        particleSystem.emit(origin: p, radius: 1.5 * pw, baseVel: SIMD3(0, 6, 0), spread: 5 * pw,
                            color: SIMD4(1.0, 0.75, 0.3, 1), size: 0.8...2.2, life: 0.3...0.9,
                            count: Int(80 * pw), kind: 3)
        particleSystem.emit(origin: p, radius: 1.0 * pw, baseVel: SIMD3(0, 8, 0), spread: 12 * pw,
                            color: SIMD4(0.35, 0.32, 0.3, 1), size: 0.2...0.6, life: 0.8...2.0,
                            count: Int(70 * pw), kind: 0)
        addLight(at: p + SIMD3(0, 1.5, 0), color: SIMD3(1.0, 0.55, 0.2), intensity: 40 * pw, radius: 22 * pw)
        let dist = simd_distance(p, cameraPos)
        if power >= 1 {
            flash = min(flash + 0.25 * power * max(0, min(1, 1 - dist / 60)), 0.8)
        }
        shakeAmount = min(1.5, shakeAmount + 0.6 * pw * max(0, 1 - dist / 120))
    }

    func emitImpactSpark(at p: SIMD3<Float>, normal: SIMD3<Float>) {
        particleSystem.emit(origin: p + normal * 0.1, radius: 0.1, baseVel: normal * 4, spread: 4,
                            color: SIMD4(1.0, 0.7, 0.3, 1), size: 0.06...0.14, life: 0.15...0.35,
                            count: 10, kind: 1)
        particleSystem.emit(origin: p + normal * 0.2, radius: 0.2, baseVel: normal * 1.5, spread: 1,
                            color: SIMD4(0.4, 0.38, 0.35, 0.6), size: 0.3...0.6, life: 0.4...0.9,
                            count: 4, kind: 2)
    }

    func emitDust(at p: SIMD3<Float>, size: Float) {
        particleSystem.emit(origin: p, radius: size, baseVel: SIMD3(0, 1.5, 0), spread: 2.5 * size,
                            color: SIMD4(0.45, 0.42, 0.38, 0.8), size: 0.8...2.4, life: 1.2...3.0,
                            count: Int(18 * size), kind: 2)
        particleSystem.emit(origin: p, radius: size * 0.5, baseVel: SIMD3(0, 4, 0), spread: 5,
                            color: SIMD4(0.4, 0.38, 0.35, 1), size: 0.15...0.4, life: 0.5...1.4,
                            count: Int(12 * size), kind: 0)
    }

    func emitSplash(at p: SIMD3<Float>, size: Float) {
        particleSystem.emit(origin: p, radius: size * 0.6, baseVel: SIMD3(0, 6, 0), spread: 3 * size,
                            color: SIMD4(0.75, 0.85, 0.9, 0.8), size: 0.3...0.9, life: 0.5...1.2,
                            count: Int(30 * size), kind: 0)
    }

    func emitMuzzle(at p: SIMD3<Float>, direction: SIMD3<Float>, big: Bool) {
        particleSystem.emit(origin: p, radius: 0.1, baseVel: direction * (big ? 14 : 6), spread: big ? 4 : 2,
                            color: SIMD4(1.0, 0.8, 0.4, 1), size: big ? 0.4...1.0 : 0.1...0.25, life: 0.05...0.15,
                            count: big ? 30 : 4, kind: 3)
        if big {
            particleSystem.emit(origin: p, radius: 0.4, baseVel: direction * 4, spread: 2,
                                color: SIMD4(0.3, 0.3, 0.3, 0.7), size: 1.0...2.0, life: 0.6...1.4,
                                count: 16, kind: 2)
            addLight(at: p, color: SIMD3(1.0, 0.7, 0.35), intensity: 18, radius: 14)
        }
    }

    func emitTrail(at p: SIMD3<Float>, fire: Bool) {
        particleSystem.emit(origin: p, radius: 0.15, baseVel: SIMD3(0, 0.5, 0), spread: 0.6,
                            color: fire ? SIMD4(1.0, 0.6, 0.2, 1) : SIMD4(0.55, 0.55, 0.55, 0.5),
                            size: fire ? 0.3...0.6 : 0.5...1.0, life: fire ? 0.1...0.25 : 0.6...1.2,
                            count: 2, kind: fire ? 3 : 2)
    }

    func emitFire(at p: SIMD3<Float>, size: Float) {
        particleSystem.emit(origin: p, radius: size, baseVel: SIMD3(0, 3, 0), spread: 1.5,
                            color: SIMD4(1.0, 0.5, 0.1, 1), size: 0.5...1.4, life: 0.3...0.9,
                            count: Int(10 * size), kind: 3)
    }

    func addLight(at p: SIMD3<Float>, color: SIMD3<Float>, intensity: Float, radius: Float) {
        lights.append(PointLightGPU(positionRadius: SIMD4(p.x, p.y, p.z, radius),
                                    colorIntensity: SIMD4(color.x, color.y, color.z, intensity)))
        if lights.count > Int(MR_MAX_LIGHTS) { lights.removeFirst(lights.count - Int(MR_MAX_LIGHTS)) }
    }

    func addShake(_ amount: Float) { shakeAmount = min(1.5, shakeAmount + amount) }

    // MARK: - Frame

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // render targets are rebuilt at the top of the next draw (after the semaphore)
    }

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        var dt = Float(now - lastTime)
        lastTime = now
        if dt > 0.1 { dt = 0.1 }
        if dt < 0 { dt = 0 }

        inFlight.wait()
        slot = Int(frameIndex % UInt32(framesInFlight))

        // Game logic ALWAYS runs (it handles pause internally and must see the un-pause input).
        onFrame?(dt)
        let simDt: Float = paused ? 0 : dt
        time += simDt

        fpsAccum += CFTimeInterval(dt)
        fpsFrames += 1
        if fpsAccum >= 0.5 {
            fps = Double(fpsFrames) / fpsAccum
            fpsAccum = 0
            fpsFrames = 0
        }
        frameIndex &+= 1
        flash = max(0, flash - dt * 3.0)
        shakeAmount = max(0, shakeAmount - dt * 2.2)
        damageVignette = max(0, damageVignette - dt * 0.6)

        if view.drawableSize != drawableSize || hdrColor == nil || needsResize {
            needsResize = false
            resize(size: view.drawableSize)
        }
        guard hdrColor != nil, let commandBuffer = queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }
        commandBuffer.label = "MetroRaze frame"
        let sem = inFlight
        let lumaSlot = lumaBuffers[slot]
        commandBuffer.addCompletedHandler { [weak self] _ in
            let v = lumaSlot.contents().load(as: Float.self)
            if let self, v.isFinite, v > 0 {
                self.lumaLock.lock()
                self.measuredLuma = v
                self.lumaLock.unlock()
            }
            sem.signal()
        }

        encodeUploads(commandBuffer)
        particleSystem.encodeSimulate(commandBuffer: commandBuffer, voxelTexture: voxelTexture, dt: simDt, time: time, slot: slot)
        updateExposure(dt: dt)
        writeFrameUniforms(inputSize: CGSize(width: hdrColor.width, height: hdrColor.height))
        let entityCount = writeEntitiesAndLights(decay: simDt > 0)

        let frameBuffer = frameBuffers[slot]
        // Pass 1: voxel raymarch + entities (shared depth buffer)
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = hdrColor
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[1].texture = linearDepth
        rp.colorAttachments[1].loadAction = .dontCare
        rp.colorAttachments[1].storeAction = .store
        rp.depthAttachment.texture = depthBuffer
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 1.0
        rp.depthAttachment.storeAction = .store
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) {
            enc.label = "scene"
            enc.setRenderPipelineState(voxelPSO)
            enc.setDepthStencilState(depthWriteAlways)
            enc.setCullMode(.none)
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentBuffer(materialBuffer, offset: 0, index: Int(MR_BUF_MATERIALS))
            enc.setFragmentBuffer(lightBuffers[slot], offset: 0, index: Int(MR_BUF_LIGHTS))
            enc.setFragmentTexture(voxelTexture, index: Int(MR_TEX_VOXELS))
            enc.setFragmentTexture(coarseTexture, index: Int(MR_TEX_COARSE))
            enc.setFragmentTexture(waterTexture, index: Int(MR_TEX_WATER))
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            if entityCount > 0 {
                enc.setRenderPipelineState(entityPSO)
                enc.setDepthStencilState(depthLessEqualWrite)
                enc.setFrontFacing(.counterClockwise)
                enc.setCullMode(.back)
                enc.setVertexBuffer(cubeVertexBuffer, offset: 0, index: Int(MR_BUF_VERTICES))
                enc.setVertexBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
                enc.setVertexBuffer(entityBuffers[slot], offset: 0, index: Int(MR_BUF_ENTITIES))
                enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
                enc.setFragmentTexture(voxelTexture, index: Int(MR_TEX_VOXELS))
                enc.setFragmentTexture(coarseTexture, index: Int(MR_TEX_COARSE))
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: entityCount)
            }
            enc.endEncoding()
        }

        // Pass 2: particles (depth test against the scene, soft fade against linear depth)
        let pp = MTLRenderPassDescriptor()
        pp.colorAttachments[0].texture = hdrColor
        pp.colorAttachments[0].loadAction = .load
        pp.colorAttachments[0].storeAction = .store
        pp.depthAttachment.texture = depthBuffer
        pp.depthAttachment.loadAction = .load
        pp.depthAttachment.storeAction = .dontCare
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pp) {
            enc.label = "particles"
            enc.setRenderPipelineState(particlePSO)
            enc.setDepthStencilState(depthTestOnly)
            enc.setVertexBuffer(particleSystem.particleBuffer, offset: 0, index: Int(MR_BUF_PARTICLES))
            enc.setVertexBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: Int(MR_BUF_FRAME))
            enc.setFragmentTexture(linearDepth, index: Int(MR_TEX_DEPTH))
            enc.drawPrimitives(type: .point, vertexStart: 0, vertexCount: particleSystem.capacity)
            enc.endEncoding()
        }

        // Auto exposure measurement (read back when this frame completes)
        if let lumaPSO, let enc = commandBuffer.makeComputeCommandEncoder() {
            enc.label = "luminance"
            enc.setComputePipelineState(lumaPSO)
            enc.setTexture(hdrColor, index: 0)
            enc.setBuffer(lumaSlot, offset: 0, index: Int(MR_BUF_LUMA))
            enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            enc.endEncoding()
        }

        // Upscale
        if let scaler = spatialScaler {
            scaler.colorTexture = hdrColor
            scaler.outputTexture = upscaledColor
            scaler.inputContentWidth = hdrColor.width
            scaler.inputContentHeight = hdrColor.height
            scaler.encode(commandBuffer: commandBuffer)
        } else {
            fullscreen(commandBuffer, target: upscaledColor, pso: upsampleFallbackPSO, label: "upsample") { enc in
                enc.setFragmentTexture(self.hdrColor, index: 0)
            }
        }

        encodeBloom(commandBuffer)

        // Composite into the drawable (acquired as late as possible)
        if let drawable = view.currentDrawable {
            var cu = CompositeUniforms(
                params: SIMD4(exposure, 0.15, art.bloomIntensity * (quality == .high ? 1.0 : 0.8), time),
                grade: SIMD4(art.saturation, 1.06, flash, damageVignette),
                tint: SIMD4(1.0, 0.99, 0.97, 0.012)
            )
            fullscreen(commandBuffer, target: drawable.texture, pso: compositePSO, label: "composite") { enc in
                enc.setFragmentTexture(self.upscaledColor, index: 0)
                enc.setFragmentTexture(self.bloomTextures.first ?? self.upscaledColor, index: 1)
                enc.setFragmentBytes(&cu, length: MemoryLayout<CompositeUniforms>.stride, index: Int(MR_BUF_PARAMS))
            }
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    private func fullscreen(_ cb: MTLCommandBuffer, target: MTLTexture, pso: MTLRenderPipelineState, label: String,
                            load: MTLLoadAction = .dontCare, body: (MTLRenderCommandEncoder) -> Void) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = load
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.label = label
        enc.setRenderPipelineState(pso)
        body(enc)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeBloom(_ cb: MTLCommandBuffer) {
        guard let first = bloomTextures.first else { return }
        // threshold: full-res scene -> half-res level 0
        var tb = BloomUniforms(params: SIMD4(art.bloomThreshold, art.bloomKnee, 1, 1),
                               texel: SIMD4(1 / Float(hdrColor.width), 1 / Float(hdrColor.height),
                                            1 / Float(first.width), 1 / Float(first.height)))
        fullscreen(cb, target: first, pso: bloomThreshPSO, label: "bloom threshold") { enc in
            enc.setFragmentTexture(self.hdrColor, index: 0)
            enc.setFragmentBytes(&tb, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
        }
        // ping-pong downsample chain (each pass reads level i, writes level i+1)
        if bloomTextures.count > 1 {
            for i in 1..<bloomTextures.count {
                let src = bloomTextures[i - 1], dst = bloomTextures[i]
                var b = BloomUniforms(params: SIMD4(0, 0, 1, 1),
                                      texel: SIMD4(1 / Float(src.width), 1 / Float(src.height), 1 / Float(dst.width), 1 / Float(dst.height)))
                fullscreen(cb, target: dst, pso: bloomDownPSO, label: "bloom down \(i)") { enc in
                    enc.setFragmentTexture(src, index: 0)
                    enc.setFragmentBytes(&b, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
                }
            }
            // additive upsample: level i is blended (one, one) into level i-1; the destination is never sampled
            let radius: Float = quality == .high ? 1.0 : 0.8
            for i in stride(from: bloomTextures.count - 1, through: 1, by: -1) {
                let src = bloomTextures[i], dst = bloomTextures[i - 1]
                var b = BloomUniforms(params: SIMD4(0, 0, 0.8, radius),
                                      texel: SIMD4(1 / Float(src.width), 1 / Float(src.height), 1 / Float(dst.width), 1 / Float(dst.height)))
                fullscreen(cb, target: dst, pso: bloomUpPSO, label: "bloom up \(i)", load: .load) { enc in
                    enc.setFragmentTexture(src, index: 0)
                    enc.setFragmentBytes(&b, length: MemoryLayout<BloomUniforms>.stride, index: Int(MR_BUF_PARAMS))
                }
            }
        }
    }

    private func updateExposure(dt: Float) {
        lumaLock.lock()
        let l = measuredLuma
        lumaLock.unlock()
        // log-average luminance -> gentle adaptation around the art exposure (lookdev §5)
        let design: Float = 0.32
        let target = MathUtil.clamp(art.exposure * pow(design / max(l, 1e-3), 0.35), 0.75, 1.15)
        let k = 1 - exp(-1.5 * dt)
        exposure += (target - exposure) * k
    }

    private func writeFrameUniforms(inputSize: CGSize) {
        let w = Float(inputSize.width), h = Float(max(inputSize.height, 1))
        let aspect = w / h
        let fovY = cameraFov * .pi / 180
        // camera shake on the CPU (no screen-space UV wobble)
        var eye = cameraPos
        var target = cameraTarget
        if shakeAmount > 0.001 {
            let s = shakeAmount * shakeAmount * 0.35
            let j = SIMD3<Float>(Float.random(in: -1...1), Float.random(in: -1...1), Float.random(in: -1...1)) * s
            eye += j * 0.5
            target += j
        }
        let proj = MathUtil.perspective(fovYRadians: fovY, aspect: aspect, near: 0.15, far: art.fogMax + 200)
        let viewM = MathUtil.lookAt(eye: eye, target: target, up: SIMD3(0, 1, 0))
        let viewProj = proj * viewM
        var fwd = target - eye
        if simd_length_squared(fwd) < 1e-8 { fwd = SIMD3(0, 0, -1) }
        fwd = simd_normalize(fwd)
        let projScale = 0.5 * h / tan(fovY * 0.5)
        var flags: UInt32 = 0
        if quality.enableReflections { flags |= MR_FLAG_REFLECTIONS }
        if quality.enableAO { flags |= MR_FLAG_AO }
        if quality.enableSoftShadow { flags |= MR_FLAG_SOFT_SHADOW }
        let lc = min(lights.count, Int(MR_MAX_LIGHTS))
        let ec = min(entities.count, Int(MR_MAX_ENTITIES))
        var u = FrameUniforms(
            viewProj: viewProj,
            invViewProj: viewProj.inverse,
            cameraPos: SIMD4(eye.x, eye.y, eye.z, time),
            camForward: SIMD4(fwd.x, fwd.y, fwd.z, projScale),
            sunDir: SIMD4(art.sunDir.x, art.sunDir.y, art.sunDir.z, art.sunIntensity),
            sunColor: SIMD4(art.sunColor.x, art.sunColor.y, art.sunColor.z, art.penumbraRad),
            skyZenith: SIMD4(art.skyZenith.x, art.skyZenith.y, art.skyZenith.z, exposure),
            skyHorizon: SIMD4(art.skyHorizon.x, art.skyHorizon.y, art.skyHorizon.z, 0.18),
            groundColor: SIMD4(art.groundColor.x, art.groundColor.y, art.groundColor.z, Float(MR_WATER_Y)),
            ambientSky: SIMD4(art.hemiSky.x, art.hemiSky.y, art.hemiSky.z, art.hemiIntensity),
            fogParams: SIMD4(art.fogDensity, art.fogHeightFalloff, art.fogMax, art.sunScatterBoost),
            resolution: SIMD4(w, h, 1.0 / w, 1.0 / h),
            shake: SIMD4(0, 0, flash, 0.65),
            lookParams: SIMD4(fovY / h, quality.aoStrength, quality.detailFadeDist, quality == .high ? 1 : 0),
            shadowParams: SIMD4(quality.shadowMaxDist, 0.02, quality.contactSamples, quality.bevelMaxDist),
            frameIndex: frameIndex,
            flags: flags,
            lightCount: UInt32(lc),
            entityCount: UInt32(ec),
            shadowSamples: quality.shadowSamples,
            maxSteps: quality.maxSteps,
            reflectionSteps: quality.reflectionSteps,
            waterReflectSteps: quality.waterReflectSteps
        )
        memcpy(frameBuffers[slot].contents(), &u, MemoryLayout<FrameUniforms>.stride)
    }

    /// Copies entities (clamped to MR_MAX_ENTITIES) and lights into this frame's ring slot.
    private func writeEntitiesAndLights(decay: Bool) -> Int {
        let ec = min(entities.count, Int(MR_MAX_ENTITIES))
        if ec > 0 {
            entities.withUnsafeBufferPointer { buf in
                entityBuffers[slot].contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<EntityInstanceGPU>.stride * ec)
            }
        }
        let lc = min(lights.count, Int(MR_MAX_LIGHTS))
        if lc > 0 {
            lights.withUnsafeBufferPointer { buf in
                lightBuffers[slot].contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<PointLightGPU>.stride * lc)
            }
        }
        if decay {
            lights = lights.compactMap { l in
                var n = l
                n.colorIntensity.w *= 0.9
                return n.colorIntensity.w > 0.5 ? n : nil
            }
        }
        return ec
    }
}
