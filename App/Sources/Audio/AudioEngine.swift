import AVFoundation
import Foundation

enum SFX: String {
    case explosion, hammer, rpg, cannon, mg, missile, bomb, beep, radio, switchMode, laser
}

final class AudioEngine {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var laserGate: Float = 0
    private var started = false

    init() {
        engine.attach(player)
        let format = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            player.play()
            started = true
        } catch {
            started = false
        }
    }

    func play(_ sfx: SFX) {
        guard started else { return }
        let buf = synthesize(sfx)
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    func playLaser() {
        laserGate -= 1
        if laserGate <= 0 {
            laserGate = 4
            play(.laser)
        }
    }

    private func synthesize(_ sfx: SFX) -> AVAudioPCMBuffer {
        let sr = 22050.0
        let duration: Double
        switch sfx {
        case .explosion, .bomb: duration = 0.55
        case .cannon: duration = 0.35
        case .rpg, .missile: duration = 0.4
        case .mg, .laser: duration = 0.08
        case .hammer: duration = 0.18
        case .beep, .radio, .switchMode: duration = 0.12
        }
        let n = Int(sr * duration)
        let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        let ptr = buf.floatChannelData![0]
        for i in 0..<n {
            let t = Double(i) / sr
            let env: Float
            var sample: Float = 0
            switch sfx {
            case .explosion, .bomb:
                env = Float(exp(-t * 4.0))
                sample = Float(sin(2 * Double.pi * (60 + 40 * t) * t)) * env
                sample += Float.random(in: -1...1) * env * 0.6
            case .cannon:
                env = Float(exp(-t * 8))
                sample = Float(sin(2 * Double.pi * 90 * t)) * env + Float.random(in: -1...1) * env * 0.3
            case .rpg, .missile:
                env = Float(exp(-t * 3))
                sample = Float(sin(2 * Double.pi * (220 - 80 * t) * t)) * env
            case .mg:
                env = Float(exp(-t * 40))
                sample = Float.random(in: -1...1) * env
            case .laser:
                env = Float(exp(-t * 20))
                sample = Float(sin(2 * Double.pi * 1400 * t)) * env * 0.4
            case .hammer:
                env = Float(exp(-t * 18))
                sample = Float.random(in: -1...1) * env + Float(sin(2 * Double.pi * 120 * t)) * env * 0.5
            case .beep:
                env = t < 0.06 ? 1 : Float(exp(-(t - 0.06) * 30))
                sample = Float(sin(2 * Double.pi * 880 * t)) * env * 0.4
            case .radio:
                env = Float(exp(-t * 10))
                sample = Float(sin(2 * Double.pi * 440 * t)) * env * 0.3
            case .switchMode:
                env = Float(exp(-t * 12))
                sample = Float(sin(2 * Double.pi * (520 + 200 * t) * t)) * env * 0.35
            }
            ptr[i] = max(-1, min(1, sample * 0.7))
        }
        return buf
    }
}
