import UIKit
import MetalKit

final class GameViewController: UIViewController {
    private var renderer: Renderer!
    private var game: GameSession!
    private var hud: HUDController!
    private let metalView = MTKView(frame: .zero)
    private let hudView = HUDRootView(frame: .zero)

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal is required for MetroRaze")
        }

        metalView.device = device
        metalView.colorPixelFormat = .bgra8Unorm_srgb
        metalView.depthStencilPixelFormat = .invalid
        metalView.framebufferOnly = false
        metalView.isMultipleTouchEnabled = true
        metalView.preferredFramesPerSecond = 60   // v2: stable 60 (ProMotion 120 starved the GPU)
        metalView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metalView)

        hudView.translatesAutoresizingMaskIntoConstraints = false
        hudView.isMultipleTouchEnabled = true
        view.addSubview(hudView)

        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: view.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hudView.topAnchor.constraint(equalTo: view.topAnchor),
            hudView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hudView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hudView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let art = ArtCatalog.loadBundled()
        // v3.0: default launch = 8F test tower on the 10 cm demolition field. A tier (384 x 320 x 384) on
        // >= 8 GB devices / M-series iPads, B tier (256 x 320 x 256) otherwise.
        let highTier = VoxelGridSpec.useHighTier(physicalMemory: ProcessInfo.processInfo.physicalMemory,
                                                 isMSeries: device.name.contains("Apple M"))
        let sim = SimCore(art: art, highTier: highTier, scene: .demolition, content: .sandbox)
        let audio = AudioEngine()
        game = GameSession(sim: sim, art: art, audio: audio)
        renderer = Renderer(device: device, view: metalView, world: sim.world, art: art)
        game.attach(renderer: renderer)
        hud = HUDController(view: hudView, session: game)
        metalView.delegate = renderer
        renderer.onFrame = { [weak self] dt in
            self?.game.update(dt: dt)
            self?.hud.sync()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    @objc private func appWillResignActive() {
        // auto-pause when backgrounded; the pause path never blocks the frame loop
        if game != nil && !game.isPaused { game.input.pauseToggle = true }
        game?.input.releaseAllTouches()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        metalView.isPaused = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        metalView.isPaused = true
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                game.input.keyDown(key)
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                game.input.keyUp(key)
            }
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                game.input.keyUp(key)
            }
        }
        super.pressesCancelled(presses, with: event)
    }
}
