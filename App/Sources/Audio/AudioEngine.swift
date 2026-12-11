import AVFoundation
import Foundation

enum SFX: String, CaseIterable {
    case explosion, bigExplosion, hammer, rpg, cannon, mg, missile, bomb, beep, radio, switchMode, laser, impact, splash, debris, jet
}

/// v2.0: all SFX are synthesised once at start-up; playback goes through a pool of
/// AVAudioPlayerNodes (round robin, `.interrupts`) with per-effect rate limits, so rapid fire
/// no longer queues seconds of audio on a single node (v1-audit P1 audio pool).
final class AudioEngine {
    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var buffers: [SFX: AVAudioPCMBuffer] = [:]
    private var lastPlayed: [SFX: CFTimeInterval] = [:]
    private var nextPlayer = 0
    private var started = false
    private let poolSize = 10
    private let sampleRate = 22050.0

    init() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
        for _ in 0..<poolSize {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: engine.mainMixerNode, format: format)
            players.append(p)
        }
        for s in SFX.allCases { buffers[s] = synthesize(s, format: format) }
        do {
            try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            players.forEach { $0.play() }
            started = true
        } catch {
            started = false
        }
    }

    private func minInterval(_ s: SFX) -> CFTimeInterval {
        switch s {
        case .mg: return 0.06
        case .laser: return 0.12
        case .impact: return 0.05
        case .explosion, .bigExplosion, .bomb: return 0.08
        case .debris: return 0.15
        case .splash: return 0.1
        default: return 0.03
        }
    }

    func play(_ sfx: SFX, volume: Float = 1) {
        guard started, let buf = buffers[sfx] else { return }
        let now = CACurrentMediaTime()
        if let last = lastPlayed[sfx], now - last < minInterval(sfx) { return }
        lastPlayed[sfx] = now
        let p = players[nextPlayer]
        nextPlayer = (nextPlayer + 1) % players.count
        p.volume = max(0, min(1, volume))
        p.scheduleBuffer(buf, at: nil, options: .interrupts, completionHandler: nil)
        if !p.isPlaying { p.play() }
    }

    func playLaser() { play(.laser, volume: 0.6) }

    private func synthesize(_ sfx: SFX, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = sampleRate
        let duration: Double
        switch sfx {
        case .bigExplosion: duration = 1.1
        case .explosion, .bomb: duration = 0.6
        case .cannon: duration = 0.4
        case .rpg, .missile: duration = 0.45
        case .mg: duration = 0.07
        case .laser: duration = 0.14
        case .hammer: duration = 0.18
        case .impact: duration = 0.06
        case .splash: duration = 0.35
        case .debris: duration = 0.3
        case .jet: duration = 0.5
        case .beep, .radio, .switchMode: duration = 0.12
        }
        let n = Int(sr * duration)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        guard let ptr = buf.floatChannelData?[0] else { return nil }
        var lp: Float = 0
        for i in 0..<n {
            let t = Double(i) / sr
            var sample: Float = 0
            let noise = Float.random(in: -1...1)
            switch sfx {
            case .bigExplosion:
                let env = Float(exp(-t * 2.5))
                lp += (noise - lp) * 0.08
                sample = lp * env * 2.2 + Float(sin(2 * Double.pi * (45 + 20 * t) * t)) * env * 0.8
            case .explosion, .bomb:
                let env = Float(exp(-t * 4.5))
                lp += (noise - lp) * 0.15
                sample = lp * env * 1.6 + Float(sin(2 * Double.pi * (60 + 30 * t) * t)) * env * 0.6
            case .cannon:
                let env = Float(exp(-t * 9))
                sample = Float(sin(2 * Double.pi * 85 * t)) * env + noise * env * 0.45
            case .rpg, .missile:
                let env = Float(exp(-t * 3))
                sample = Float(sin(2 * Double.pi * (240 - 90 * t) * t)) * env * 0.5 + noise * env * 0.35
            case .mg:
                let env = Float(exp(-t * 55))
                sample = noise * env + Float(sin(2 * Double.pi * 160 * t)) * env * 0.5
            case .laser:
                let env = Float(exp(-t * 14))
                sample = Float(sin(2 * Double.pi * (1500 - 2000 * t) * t)) * env * 0.35
            case .hammer:
                let env = Float(exp(-t * 18))
                sample = noise * env + Float(sin(2 * Double.pi * 120 * t)) * env * 0.5
            case .impact:
                let env = Float(exp(-t * 70))
                sample = noise * env * 0.6
            case .splash:
                let env = Float(exp(-t * 7))
                lp += (noise - lp) * 0.5
                sample = (noise - lp) * env * 0.6
            case .debris:
                let env = Float(exp(-t * 9))
                lp += (noise - lp) * 0.1
                sample = lp * env * 1.4
            case .jet:
                let env: Float = t < 0.05 ? Float(t / 0.05) : Float(exp(-(t - 0.05) * 3))
                lp += (noise - lp) * 0.3
                sample = lp * env * 0.6
            case .beep:
                let env: Float = t < 0.06 ? 1 : Float(exp(-(t - 0.06) * 30))
                sample = Float(sin(2 * Double.pi * 880 * t)) * env * 0.4
            case .radio:
                let env = Float(exp(-t * 10))
                sample = Float(sin(2 * Double.pi * 440 * t)) * env * 0.3
            case .switchMode:
                let env = Float(exp(-t * 12))
                sample = Float(sin(2 * Double.pi * (520 + 200 * t) * t)) * env * 0.35
            }
            ptr[i] = max(-1, min(1, sample * 0.7))
        }
        return buf
    }
}
