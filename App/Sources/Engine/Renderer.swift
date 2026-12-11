import Foundation
import Metal
import MetalKit
import MetalFX
import simd
import UIKit

/// MetroRaze v3.0 renderer.
/// Frame graph:
///   1. uploads: full re-upload on world swap / restore (staged blit), otherwise GL-5 FIFO dirty 4^3 bricks
///      (budget 4096 per frame) + coarse / macro sub-region uploads for exactly those bricks
///   2. particle simulation (compute; dt scaled by slow-mo)
///   3. scene pass: voxel march (3-level DDA, runtime grid dims) + rasterised world entities,
///      then the first-person viewmodel (camera space, viewport depth [0, 0.02] -> never clips)
///   4. particle pass, 5. luminance reduction, 6. MetalFX spatial upscale, 7. bloom, 8. ACES composite
/// The world is swappable at runtime: 10 cm demolition field (256x320x256 or 384x320x384) <-> 1 m
/// metropolis (512x128x512); all GPU world resources are re-created from the VoxelWorld's dims.
final class Renderer: NSObject, MTKViewDelegate, FXSink {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    weak var view: MTKView?
    private(set) var world: VoxelWorld
    let art: ArtCatalog

    private let framesInFlight = Int(MR_FRAMES_IN_FLIGHT)
    private let inFlight: DispatchSemaphore
    private var slot = 0

    // world textures (GPU private, updated by blits)
    private var voxelTexture: MTLTexture!
    private var coarseTexture: MTLTexture!
    private var macroTexture: MTLTexture!
    private var waterTexture: MTLTexture!
    private var worldNeedsFullUpload = true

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
    private var macroStaging: [MTLBuffer] = []
    private var waterStaging: [MTLBuffer] = []
    private var materialBuffer: MTLBuffer!
    private var cubeVertexBuffer: MTLBuffer!
    /// GL-5: bricks uploaded per frame (FIFO, priority lane first).
    let maxBricksPerFrame = 4096
    private(set) var lastBricksUploaded = 0
    private(set) var pendingBricks = 0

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

    // Scene state filled by GameSession before each draw (camera basis already includes the
    // rotation-only shake, GL-4, so weapon rays and the picture agree).
    var cameraPos: SIMD3<Float> = SIMD3(12, 3, 2)
    var cameraForward: SIMD3<Float> = SIMD3(0, 0, 1)
    var cameraUp: SIMD3<Float> = SIMD3(0, 1, 0)
    var cameraFov: Float = 70
    var entities: [EntityInstanceGPU] = []
    var viewmodel: [EntityInstanceGPU] = []
    var lights: [PointLightGPU] = []
    private(set) var flash: Float = 0
    var damageVignette: Float = 0
    var paused: Bool = false
    /// Slow-mo factor (0.25 / 0.5 / 1) applied to particle simulation.
    var timeScale: Float = 1
    /// Spatial scale of the classic v2 effects (explosion / dust / muzzle sizes): 1 in the city, ~0.35 on
    /// the 10 cm field. Debug dust slider multiplies dust counts.
    private(set) var fxScale: Float = 1
    var dustScale: Float = 1

    /// Always invoked once per drawn frame (even while paused) so input can un-pause (v1-audit P0 pause deadlock).
    var onFrame: ((Float) -> Void)?

    var entityCountDrawn: Int { min(entities.count, Int(MR_MAX_ENTITIES)) }
    var reflectionLabel: String { quality.reflectionLabel }
    var particleCapacity: Int { particleSystem.capacity }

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
        configureWorldResources()
        resize(size: view.drawableSize)
    }

    // MARK: - Setup

    private func buildBuffers() {
        let opts: MTLResourceOptions = .storageModeShared
        let entityCap = Int(MR_MAX_ENTITIES) + Int(MR_MAX_VIEWMODEL)
        for _ in 0..<framesInFlight {
            frameBuffers.append(device.makeBuffer(length: MemoryLayout<FrameUniforms>.stride, options: opts)!)
            entityBuffers.append(device.makeBuffer(length: MemoryLayout<EntityInstanceGPU>.stride * entityCap, options: opts)!)
            lightBuffers.append(device.makeBuffer(length: MemoryLayout<PointLightGPU>.stride * Int(MR_MAX_LIGHTS), options: opts)!)
            lumaBuffers.append(device.makeBuffer(length: 16, options: opts)!)
            brickStaging.append(device.makeBuffer(length: maxBricksPerFrame * 64, options: opts)!)
        }
        materialBuffer = device.makeBuffer(length: MemoryLayout<MaterialGPU>.stride * Int(MR_MAX_MATERIALS), options: opts)
        art.materialsGPU.withUnsafeBufferPointer { buf in
            materialBuffer.contents().copyMemory(from: buf.baseAddress!, byteCount: MemoryLayout<MaterialGPU>.stride * min(buf.count, Int(MR_MAX_MATERIALS)))
        }
        let verts = Renderer.makeCubeVertices()
        cubeVertexBuffer = device.makeBuffer(bytes: verts, length: MemoryLayout<EntityVertex>.stride * verts.count, options: opts)
    }

    // MARK: - World resources (runtime dims)

    /// Swap the voxel world (scene switch). Textures / staging are re-created from the new dims and the
    /// next frame performs a full staged upload. In-flight frames keep their own references.
    func setWorld(_ w: VoxelWorld) {
        guard w !== world else { return }
        world = w
        configureWorldResources()
    }

    private func configureWorldResources() {
        func tex3D(_ w: Int, _ h: Int, _ d: Int, _ label: String) -> MTLTexture {
            let desc = MTLTextureDescriptor()
            desc.textureType = .type3D
            desc.pixelFormat = .r8Uint
            desc.width = max(w, 1)
            desc.height = max(h, 1)
            desc.depth = max(d, 1)
            desc.mipmapLevelCount = 1
            desc.usage = [.shaderRead]
            desc.storageMode = .private
            guard let t = device.makeTexture(descriptor: desc) else { fatalError(label) }
            t.label = label
            return t
        }
        let w = world
        voxelTexture = tex3D(w.sizeX, w.sizeY, w.sizeZ, "voxels \(w.sizeX)x\(w.sizeY)x\(w.sizeZ)")
        coarseTexture = tex3D(w.cx, w.cy, w.cz, "coarse")
        macroTexture = tex3D(w.mx, w.my, w.mz, "macro")
        let (wx, wz) = waterDims
        let wd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: wx, height: wz, mipmapped: false)
        wd.usage = [.shaderRead]
        wd.storageMode = .private
        waterTexture = device.makeTexture(descriptor: wd)
        waterTexture.label = "water mask"
        let opts: MTLResourceOptions = .storageModeShared
        coarseStaging = (0..<framesInFlight).map { _ in device.makeBuffer(length: max(w.cx * w.cy * w.cz, 16), options: opts)! }
        macroStaging = (0..<framesInFlight).map { _ in device.makeBuffer(length: max(w.mx * w.my * w.mz, 16), options: opts)! }
        waterStaging = (0..<framesInFlight).map { _ in device.makeBuffer(length: max(wx * wz, 16), options: opts)! }
        particleSystem.configure(gridSizeM: w.spec.sizeM, voxelSize: w.s, groundTop: w.groundTopM, waterY: w.waterY)
        particleSystem.setVortex(base: .zero, strength: 0, coreRadius: 1, peak: 0, updraft: 0, height: 1)
        fxScale = w.spec.kind == .city ? 1 : 0.35
        lights.removeAll()
        worldNeedsFullUpload = true
    }

    private var waterDims: (Int, Int) {
        let n = world.waterMask.count
        if n == world.sizeX * world.sizeZ { return (world.sizeX, world.sizeZ) }
        return (max(1, n), 1)
    }

    /// Full upload through the frame's command buffer (the temporary buffers are retained by it).
    private func encodeFullUpload(_ blit: MTLBlitCommandEncoder) {
        let w = world
        let X = w.sizeX, Y = w.sizeY, Z = w.sizeZ
        if let tmp = device.makeBuffer(bytes: w.voxels, length: w.voxelCount, options: .storageModeShared) {
            blit.copy(from: tmp, sourceOffset: 0, sourceBytesPerRow: X, sourceBytesPerImage: X * Y,
                      sourceSize: MTLSize(width: X, height: Y, depth: Z),
                      to: voxelTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        // queued bricks are already covered by the full copy; recompute their coarse cells now
        while !w.takeDirtyBricks(limit: 1 << 20).isEmpty {}
        let cX = w.cx, cY = w.cy, cZ = w.cz
        if let ctmp = w.coarse.withUnsafeBytes({ raw in device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared) }) {
            blit.copy(from: ctmp, sourceOffset: 0, sourceBytesPerRow: cX, sourceBytesPerImage: cX * cY,
                      sourceSize: MTLSize(width: cX, height: cY, depth: cZ),
                      to: coarseTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        if let mtmp = w.macro.withUnsafeBytes({ raw in device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared) }) {
            blit.copy(from: mtmp, sourceOffset: 0, sourceBytesPerRow: w.mx, sourceBytesPerImage: w.mx * w.my,
                      sourceSize: MTLSize(width: w.mx, height: w.my, depth: w.mz),
                      to: macroTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        uploadWater(blit)
        w.clearCoarseDirty()
        w.clearFullUpload()
        worldNeedsFullUpload = false
        lastBricksUploaded = 0
    }

    private func uploadWater(_ blit: MTLBlitCommandEncoder) {
        let (wx, wz) = waterDims
        let staging = waterStaging[slot]
        world.waterMask.withUnsafeBytes { raw in
            staging.contents().copyMemory(from: raw.baseAddress!, byteCount: min(raw.count, staging.length))
        }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: wx, sourceBytesPerImage: wx * wz,
                  sourceSize: MTLSize(width: wx, height: wz, depth: 1),
                  to: waterTexture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        world.clearWaterDirty()
    }

    /// Copies the inclusive box [lo, hi] of a dense x-fastest grid into staging and blits it.
    private func uploadRegion(_ src: [UInt8], dims: SIMD3<Int>, lo: SIMD3<Int>, hi: SIMD3<Int>,
                              staging: MTLBuffer, to tex: MTLTexture, blit: MTLBlitCommandEncoder) {
        let a = pointwiseMax(lo, SIMD3<Int>(0, 0, 0))
        let b = pointwiseMin(hi, dims &- 1)
        guard b.x >= a.x, b.y >= a.y, b.z >= a.z else { return }
        let w = b.x - a.x + 1, h = b.y - a.y + 1, d = b.z - a.z + 1
        guard w * h * d <= staging.length else { return }
        let dst = staging.contents().bindMemory(to: UInt8.self, capacity: staging.length)
        src.withUnsafeBufferPointer { s in
            var o = 0
            for z in a.z...b.z {
                for y in a.y...b.y {
                    let base = (z * dims.y + y) * dims.x + a.x
                    (dst + o).update(from: s.baseAddress! + base, count: w)
                    o += w
                }
            }
        }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: w, sourceBytesPerImage: w * h,
                  sourceSize: MTLSize(width: w, height: h, depth: d),
                  to: tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: a.x, y: a.y, z: a.z))
    }

    /// Per-frame upload through the staging ring (no CPU writes into in-flight textures).
    private func encodeUploads(_ cb: MTLCommandBuffer) {
        let w = world
        if worldNeedsFullUpload || w.fullUploadPending {
            guard let blit = cb.makeBlitCommandEncoder() else { return }
            blit.label = "world full upload"
            encodeFullUpload(blit)
            blit.endEncoding()
            pendingBricks = 0
            return
        }
        let keys = w.takeDirtyBricks(limit: maxBricksPerFrame)
        pendingBricks = w.pendingDirtyCount
        lastBricksUploaded = keys.count
        let coarseDirty = w.coarseDirty && w.coarseDirtyMax.x >= 0
        let macroDirty = w.hasMacroDirty
        let waterDirty = w.waterMaskDirty
        if keys.isEmpty && !coarseDirty && !macroDirty && !waterDirty { return }
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        blit.label = "world uploads"
        if !keys.isEmpty {
            let staging = brickStaging[slot]
            let dst = staging.contents().bindMemory(to: UInt8.self, capacity: maxBricksPerFrame * 64)
            let B = Int(MR_BRICK)
            for (k, key) in keys.enumerated() {
                let bc = w.brickCoords(key)
                let x0 = bc.x * B, y0 = bc.y * B, z0 = bc.z * B
                let base = k * 64
                for zz in 0..<B {
                    for yy in 0..<B {
                        let src = w.index(x0, y0 + yy, z0 + zz)
                        (dst + base + (zz * B + yy) * B).update(from: w.voxels + src, count: B)
                    }
                }
                blit.copy(from: staging, sourceOffset: base, sourceBytesPerRow: B, sourceBytesPerImage: B * B,
                          sourceSize: MTLSize(width: B, height: B, depth: B),
                          to: voxelTexture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: x0, y: y0, z: z0))
            }
        }
        // GL-5: coarse / macro cells were recomputed only for the bricks uploaded above
        if coarseDirty {
            uploadRegion(w.coarse, dims: SIMD3(w.cx, w.cy, w.cz), lo: w.coarseDirtyMin, hi: w.coarseDirtyMax,
                         staging: coarseStaging[slot], to: coarseTexture, blit: blit)
        }
        if macroDirty {
            uploadRegion(w.macro, dims: SIMD3(w.mx, w.my, w.mz), lo: w.macroDirtyMin, hi: w.macroDirtyMax,
                         staging: macroStaging[slot], to: macroTexture, blit: blit)
        }
        w.clearCoarseDirty()
        if waterDirty { uploadWater(blit) }
        blit.endEncoding()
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

    // MARK: - FX API (FXSink, called by SimCore / weapons)

    private func emit(_ origin: SIMD3<Float>, radius: Float, vel: SIMD3<Float>, spread: Float, color: SIMD4<Float>,
                      size: ClosedRange<Float>, life: ClosedRange<Float>, count: Int, kind: Int32) {
        guard count > 0 else { return }
        particleSystem.emit(origin: origin, radius: radius, baseVel: vel, spread: spread, color: color,
                            size: size, life: life, count: count, kind: kind)
    }

    private func scaled(_ r: ClosedRange<Float>) -> ClosedRange<Float> { (r.lowerBound * fxScale)...(r.upperBound * fxScale) }

    /// Big blasts only flash the screen when close (P1-L11); bullets never call this.
    func emitExplosion(at p: SIMD3<Float>, power: Float) {
        let pw = max(0.3, power)
        let k = fxScale
        let vk = sqrt(k)
        emit(p, radius: 1.2 * pw * k, vel: SIMD3(0, 5 * vk, 0), spread: 14 * pw * vk, color: SIMD4(1.0, 0.55, 0.15, 1),
             size: scaled(0.15...0.45), life: 0.4...1.1, count: Int(160 * pw), kind: MR_PK_SPARK)
        emit(p, radius: 2.0 * pw * k, vel: SIMD3(0, 3 * vk, 0), spread: 6 * pw * vk, color: SIMD4(0.16, 0.15, 0.14, 0.9),
             size: scaled(1.2...3.5), life: 1.5...4.0, count: Int(90 * pw * dustScale), kind: MR_PK_SMOKE)
        emit(p, radius: 1.5 * pw * k, vel: SIMD3(0, 6 * vk, 0), spread: 5 * pw * vk, color: SIMD4(1.0, 0.75, 0.3, 1),
             size: scaled(0.8...2.2), life: 0.3...0.9, count: Int(80 * pw), kind: MR_PK_FIRE)
        emit(p, radius: 1.0 * pw * k, vel: SIMD3(0, 8 * vk, 0), spread: 12 * pw * vk, color: SIMD4(0.35, 0.32, 0.3, 1),
             size: scaled(0.2...0.6), life: 0.8...2.0, count: Int(70 * pw), kind: MR_PK_DEBRIS)
        addLight(at: p + SIMD3(0, 1.5 * k, 0), color: SIMD3(1.0, 0.55, 0.2), intensity: 40 * pw, radius: 22 * pw * k)
        let dist = simd_distance(p, cameraPos) / k
        if power >= 1 {
            flash = min(flash + 0.25 * power * max(0, min(1, 1 - dist / 60)), 0.8)
        }
    }

    func emitImpactSpark(at p: SIMD3<Float>, normal: SIMD3<Float>) {
        let k = fxScale
        emit(p + normal * 0.1 * k, radius: 0.1 * k, vel: normal * 4, spread: 4, color: SIMD4(1.0, 0.7, 0.3, 1),
             size: scaled(0.06...0.14), life: 0.15...0.35, count: 10, kind: MR_PK_SPARK)
        emit(p + normal * 0.2 * k, radius: 0.2 * k, vel: normal * 1.5 * k, spread: 1, color: SIMD4(0.4, 0.38, 0.35, 0.6),
             size: scaled(0.3...0.6), life: 0.4...0.9, count: 4, kind: MR_PK_SMOKE)
    }

    func emitDust(at p: SIMD3<Float>, size: Float) {
        let k = fxScale
        emit(p, radius: size * k, vel: SIMD3(0, 1.5 * k, 0), spread: 2.5 * size * k, color: SIMD4(0.45, 0.42, 0.38, 0.8),
             size: scaled(0.8...2.4), life: 1.2...3.0, count: Int(18 * size * dustScale), kind: MR_PK_SMOKE)
        emit(p, radius: size * 0.5 * k, vel: SIMD3(0, 4 * k, 0), spread: 5 * k, color: SIMD4(0.4, 0.38, 0.35, 1),
             size: scaled(0.15...0.4), life: 0.5...1.4, count: Int(12 * size), kind: MR_PK_DEBRIS)
    }

    func emitSplash(at p: SIMD3<Float>, size: Float) {
        emit(p, radius: size * 0.6, vel: SIMD3(0, 6, 0), spread: 3 * size, color: SIMD4(0.75, 0.85, 0.9, 0.8),
             size: 0.3...0.9, life: 0.5...1.2, count: Int(30 * size), kind: MR_PK_WATER)
    }

    func emitMuzzle(at p: SIMD3<Float>, direction: SIMD3<Float>, big: Bool) {
        let k = fxScale
        emit(p, radius: 0.1 * k, vel: direction * (big ? 14 : 6), spread: big ? 4 : 2, color: SIMD4(1.0, 0.8, 0.4, 1),
             size: big ? scaled(0.4...1.0) : scaled(0.1...0.25), life: 0.05...0.15, count: big ? 30 : 4, kind: MR_PK_FIRE)
        if big {
            emit(p, radius: 0.4 * k, vel: direction * 4, spread: 2, color: SIMD4(0.3, 0.3, 0.3, 0.7),
                 size: scaled(1.0...2.0), life: 0.6...1.4, count: 16, kind: MR_PK_SMOKE)
            addLight(at: p, color: SIMD3(1.0, 0.7, 0.35), intensity: 18, radius: 14 * k)
        }
    }

    func emitTrail(at p: SIMD3<Float>, fire: Bool) {
        emit(p, radius: 0.15 * fxScale, vel: SIMD3(0, 0.5, 0), spread: 0.6,
             color: fire ? SIMD4(1.0, 0.6, 0.2, 1) : SIMD4(0.55, 0.55, 0.55, 0.5),
             size: fire ? scaled(0.3...0.6) : scaled(0.5...1.0), life: fire ? 0.1...0.25 : 0.6...1.2,
             count: 2, kind: fire ? MR_PK_FIRE : MR_PK_SMOKE)
    }

    func emitFire(at p: SIMD3<Float>, size: Float) {
        emit(p, radius: size * fxScale, vel: SIMD3(0, 3 * fxScale, 0), spread: 1.5 * fxScale, color: SIMD4(1.0, 0.5, 0.1, 1),
             size: scaled(0.5...1.4), life: 0.3...0.9, count: Int(10 * size), kind: MR_PK_FIRE)
    }

    func addLight(at p: SIMD3<Float>, color: SIMD3<Float>, intensity: Float, radius: Float) {
        lights.append(PointLightGPU(positionRadius: SIMD4(p.x, p.y, p.z, radius),
                                    colorIntensity: SIMD4(color.x, color.y, color.z, intensity)))
        if lights.count > Int(MR_MAX_LIGHTS) { lights.removeFirst(lights.count - Int(MR_MAX_LIGHTS)) }
    }

    // v3.0 effect kinds (sizes are already in metres for the active scene)

    func emitGlassShards(at p: SIMD3<Float>, normal: SIMD3<Float>, count: Int, spread: Float) {
        emit(p, radius: spread, vel: normal * 2.5 + SIMD3(0, 1.0, 0), spread: 3.0, color: SIMD4(0.75, 0.88, 0.95, 0.9),
             size: (0.02 * max(fxScale, 0.35) * 2)...(0.06 * max(fxScale, 0.35) * 3), life: 1.2...2.6, count: count, kind: MR_PK_GLASS)
    }

    func emitDustSurge(at p: SIMD3<Float>, radius: Float, speed: Float, count: Int) {
        emit(p, radius: radius, vel: SIMD3(0, 0.3, 0), spread: speed, color: SIMD4(0.52, 0.49, 0.44, 0.85),
             size: (radius * 0.15)...(radius * 0.45), life: 2.5...6.0, count: Int(Float(count) * dustScale), kind: MR_PK_SURGE)
    }

    func emitSparks(at p: SIMD3<Float>, count: Int, speed: Float) {
        emit(p, radius: 0.05, vel: SIMD3(0, speed * 0.3, 0), spread: speed, color: SIMD4(1.0, 0.75, 0.35, 1),
             size: 0.015...0.04, life: 0.2...0.7, count: count, kind: MR_PK_SPARK)
        addLight(at: p, color: SIMD3(0.5, 0.7, 1.0), intensity: 4, radius: 4)
    }

    func emitWaterJet(at p: SIMD3<Float>, direction: SIMD3<Float>, speed: Float, cone: Float, count: Int) {
        emit(p, radius: 0.04, vel: direction * speed, spread: speed * cone, color: SIMD4(0.7, 0.82, 0.9, 0.75),
             size: 0.03...0.08, life: 0.6...1.4, count: count, kind: MR_PK_WATER)
    }

    func emitDebrisBits(at p: SIMD3<Float>, color: SIMD3<Float>, count: Int, speed: Float, size: Float) {
        emit(p, radius: size * 2, vel: SIMD3(0, speed * 0.4, 0), spread: speed, color: SIMD4(color.x, color.y, color.z, 1),
             size: (size * 0.5)...(size * 1.2), life: 1.0...2.4, count: count, kind: MR_PK_DEBRIS)
    }

    func emitFunnel(at base: SIMD3<Float>, radius: Float, count: Int) {
        emit(base + SIMD3(0, radius * 0.3, 0), radius: radius, vel: SIMD3(0, 2, 0), spread: 1, color: SIMD4(0.33, 0.30, 0.27, 0.8),
             size: (radius * 0.2)...(radius * 0.6), life: 2.0...5.0, count: Int(Float(count) * dustScale), kind: MR_PK_FUNNEL)
    }

    func emitSmoke(at p: SIMD3<Float>, size: Float, count: Int) {
        emit(p, radius: size, vel: SIMD3(0, size * 1.5, 0), spread: size, color: SIMD4(0.2, 0.19, 0.18, 0.8),
             size: (size * 0.6)...(size * 1.6), life: 1.5...4.0, count: Int(Float(count) * dustScale), kind: MR_PK_SMOKE)
    }

    func setVortex(base: SIMD3<Float>, strength: Float, coreRadius: Float, peak: Float, updraft: Float, height: Float) {
        particleSystem.setVortex(base: base, strength: strength, coreRadius: coreRadius, peak: peak, updraft: updraft, height: height)
    }

    func clearEffects() {
        particleSystem.clear()
        particleSystem.setVortex(base: .zero, strength: 0, coreRadius: 1, peak: 0, updraft: 0, height: 1)
        lights.removeAll()
        flash = 0
    }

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
        let simDt: Float = paused ? 0 : dt * timeScale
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
        let (worldCount, vmCount) = writeEntitiesAndLights(decay: simDt > 0)
        writeFrameUniforms(inputSize: CGSize(width: hdrColor.width, height: hdrColor.height), worldEntities: worldCount)

        let frameBuffer = frameBuffers[slot]
        // Pass 1: voxel raymarch + entities (shared depth buffer) + viewmodel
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
            enc.setFragmentTexture(macroTexture, index: Int(MR_TEX_MACRO))
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            if worldCount + vmCount > 0 {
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
                enc.setFragmentTexture(macroTexture, index: Int(MR_TEX_MACRO))
                if worldCount > 0 {
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: worldCount)
                }
                if vmCount > 0 {
                    // first-person weapon: own depth range [0, 0.02] so it always sits in front of the world
                    let full = MTLViewport(originX: 0, originY: 0, width: Double(hdrColor.width), height: Double(hdrColor.height), znear: 0, zfar: 1)
                    var vp = full
                    vp.zfar = 0.02
                    enc.setViewport(vp)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: vmCount, baseInstance: worldCount)
                    enc.setViewport(full)
                }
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

    /// Camera basis used this frame (shared with GameSession for weapon rays).
    static func cameraRight(forward f: SIMD3<Float>, up: SIMD3<Float>) -> SIMD3<Float> {
        let r = simd_cross(f, up)
        let l = simd_length(r)
        return l > 1e-5 ? r / l : SIMD3(1, 0, 0)
    }

    private func writeFrameUniforms(inputSize: CGSize, worldEntities: Int) {
        let w = Float(inputSize.width), h = Float(max(inputSize.height, 1))
        let aspect = w / h
        let fovY = cameraFov * .pi / 180
        let eye = cameraPos
        var fwd = cameraForward
        if simd_length_squared(fwd) < 1e-8 { fwd = SIMD3(0, 0, 1) }
        fwd = simd_normalize(fwd)
        var up = cameraUp
        if simd_length_squared(simd_cross(fwd, up)) < 1e-6 { up = abs(fwd.y) > 0.9 ? SIMD3(0, 0, 1) : SIMD3(0, 1, 0) }
        let isDemo = world.spec.kind == .demolition
        let near: Float = isDemo ? 0.05 : 0.15
        let far: Float = isDemo ? 400 : art.fogMax + 200
        let proj = MathUtil.perspective(fovYRadians: fovY, aspect: aspect, near: near, far: far)
        let viewM = MathUtil.lookAt(eye: eye, target: eye + fwd, up: up)
        let viewProj = proj * viewM
        let vmProj = MathUtil.perspective(fovYRadians: 55 * .pi / 180, aspect: aspect, near: 0.02, far: 10)
        let camToWorld = viewM.inverse
        let projScale = 0.5 * h / tan(fovY * 0.5)
        var flags: UInt32 = 0
        if quality.enableReflections { flags |= MR_FLAG_REFLECTIONS }
        if quality.enableAO { flags |= MR_FLAG_AO }
        if quality.enableSoftShadow { flags |= MR_FLAG_SOFT_SHADOW }
        if quality.enableTransmission { flags |= MR_FLAG_TRANSMISSION }
        let lc = min(lights.count, Int(MR_MAX_LIGHTS))
        let wv = world
        // the 10 cm field is ~10x denser: shorten shadow / detail distances accordingly
        let distK: Float = isDemo ? 0.25 : 1
        var u = FrameUniforms(
            viewProj: viewProj,
            invViewProj: viewProj.inverse,
            viewmodelProj: vmProj,
            camToWorld: camToWorld,
            cameraPos: SIMD4(eye.x, eye.y, eye.z, time),
            camForward: SIMD4(fwd.x, fwd.y, fwd.z, projScale),
            sunDir: SIMD4(art.sunDir.x, art.sunDir.y, art.sunDir.z, art.sunIntensity),
            sunColor: SIMD4(art.sunColor.x, art.sunColor.y, art.sunColor.z, art.penumbraRad),
            skyZenith: SIMD4(art.skyZenith.x, art.skyZenith.y, art.skyZenith.z, exposure),
            skyHorizon: SIMD4(art.skyHorizon.x, art.skyHorizon.y, art.skyHorizon.z, 0.18),
            groundColor: SIMD4(art.groundColor.x, art.groundColor.y, art.groundColor.z, wv.waterY),
            ambientSky: SIMD4(art.hemiSky.x, art.hemiSky.y, art.hemiSky.z, art.hemiIntensity),
            fogParams: SIMD4(art.fogDensity * (isDemo ? 0.5 : 1), art.fogHeightFalloff, art.fogMax, art.sunScatterBoost),
            resolution: SIMD4(w, h, 1.0 / w, 1.0 / h),
            shake: SIMD4(0, 0, flash, 0.65),
            lookParams: SIMD4(fovY / h, quality.aoStrength, quality.detailFadeDist * distK, quality == .high ? 1 : 0),
            shadowParams: SIMD4(quality.shadowMaxDist * (isDemo ? 0.2 : 1), 0.02, quality.contactSamples, quality.bevelMaxDist * distK),
            gridDims: SIMD4(Float(wv.sizeX), Float(wv.sizeY), Float(wv.sizeZ), wv.s),
            gridInfo: SIMD4(wv.groundTopM, wv.waterY, isDemo ? 1 : 0, isDemo ? 0 : 1),
            frameIndex: frameIndex,
            flags: flags,
            lightCount: UInt32(lc),
            entityCount: UInt32(worldEntities),
            shadowSamples: quality.shadowSamples,
            maxSteps: quality.maxSteps,
            reflectionSteps: quality.reflectionSteps,
            waterReflectSteps: quality.waterReflectSteps,
            viewmodelStart: UInt32(worldEntities),
            transmissionSteps: quality.transmissionSteps,
            padding0: 0,
            padding1: 0
        )
        memcpy(frameBuffers[slot].contents(), &u, MemoryLayout<FrameUniforms>.stride)
    }

    /// Copies world entities (clamped to MR_MAX_ENTITIES) followed by the camera-space viewmodel
    /// (clamped to MR_MAX_VIEWMODEL) and the lights into this frame's ring slot.
    private func writeEntitiesAndLights(decay: Bool) -> (Int, Int) {
        let ec = min(entities.count, Int(MR_MAX_ENTITIES))
        let vc = min(viewmodel.count, Int(MR_MAX_VIEWMODEL))
        let stride = MemoryLayout<EntityInstanceGPU>.stride
        if ec > 0 {
            entities.withUnsafeBufferPointer { buf in
                entityBuffers[slot].contents().copyMemory(from: buf.baseAddress!, byteCount: stride * ec)
            }
        }
        if vc > 0 {
            viewmodel.withUnsafeBufferPointer { buf in
                (entityBuffers[slot].contents() + stride * ec).copyMemory(from: buf.baseAddress!, byteCount: stride * vc)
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
        return (ec, vc)
    }
}
