import AVFoundation
import Foundation
import QuartzCore
import UIKit
import simd

/// v3.0 layered destruction audio.
///  * Every SFX is synthesised once at start-up (no asset files).
///  * Seven layer buses (each its own AVAudioMixerNode with a fixed-size voice pool):
///      sub (low-frequency rumble / thumps, low-pass), crack (concrete / brick / wood), steel (groans),
///      glass (breaks / glass rain), blast (explosions / weapons), water (pipe jets, splashes),
///      electric (sparks, laser) + ui. Layers never steal each other's voices, so a glass-rain storm can't
///      silence the collapse rumble.
///  * Positional sounds are delayed by distance / 340 m/s (speed of sound) and attenuated ~1/d with a
///    per-scene reference distance; panned by the listener's right vector.
///  * Heavy events add a sub-bass thump on the sub layer and a continuous rumble bed (setRumble) —
///    compensates for iPads that have no Taptic Engine; iPhones additionally get a heavy haptic.
final class AudioEngine: SoundSink {
    enum Layer: Int, CaseIterable {
        case sub, crack, steel, glass, blast, water, electric, ui
        var voices: Int {
            switch self {
            case .sub: return 4
            case .crack: return 8
            case .steel: return 4
            case .glass: return 6
            case .blast: return 8
            case .water: return 3
            case .electric: return 4
            case .ui: return 4
            }
        }
        var gain: Float {
            switch self {
            case .sub: return 1.0
            case .crack: return 0.85
            case .steel: return 0.8
            case .glass: return 0.75
            case .blast: return 0.95
            case .water: return 0.6
            case .electric: return 0.6
            case .ui: return 0.7
            }
        }
    }

    private let engine = AVAudioEngine()
    private var buses: [Layer: AVAudioMixerNode] = [:]
    private var pools: [Layer: [AVAudioPlayerNode]] = [:]
    private var nextVoice: [Layer: Int] = [:]
    private var buffers: [SFX: AVAudioPCMBuffer] = [:]
    private var subThump: AVAudioPCMBuffer?
    private var lastPlayed: [SFX: CFTimeInterval] = [:]
    private var started = false
    private let sampleRate = 22050.0
    private var format: AVAudioFormat?

    // rumble bed (looping low noise, volume = rumble level)
    private let rumbleNode = AVAudioPlayerNode()
    private var rumbleTarget: Float = 0
    private var rumbleLevel: Float = 0

    // listener (set by GameSession every frame)
    private(set) var listenerPos = SIMD3<Float>(0, 0, 0)
    private(set) var listenerRight = SIMD3<Float>(1, 0, 0)
    /// Reference distance for 1/d attenuation: 1 m city ~ 20 m, 10 cm field ~ 6 m.
    var referenceDistance: Float = 20
    /// Slow-mo: delays stretch with the time scale (sound travels in sim time).
    var timeScale: Float = 1
    private let haptic: UIImpactFeedbackGenerator? = UIDevice.current.userInterfaceIdiom == .phone ? UIImpactFeedbackGenerator(style: .heavy) : nil
    private var lastHaptic: CFTimeInterval = 0

    /// Debug / runtime stats (HUD).
    private(set) var delayedScheduled = 0
    private(set) var lastDelay: Float = 0

    init() {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
        format = fmt
        for layer in Layer.allCases {
            let bus = AVAudioMixerNode()
            engine.attach(bus)
            var nodes: [AVAudioPlayerNode] = []
            for _ in 0..<layer.voices {
                let p = AVAudioPlayerNode()
                engine.attach(p)
                engine.connect(p, to: bus, format: fmt)
                nodes.append(p)
            }
            if layer == .sub {
                // low-pass the sub layer so it stays a felt rumble, not a hiss
                let eq = AVAudioUnitEQ(numberOfBands: 1)
                eq.bands[0].filterType = .lowPass
                eq.bands[0].frequency = 140
                eq.bands[0].bypass = false
                engine.attach(eq)
                engine.connect(bus, to: eq, format: nil)
                engine.connect(eq, to: engine.mainMixerNode, format: nil)
                engine.attach(rumbleNode)
                engine.connect(rumbleNode, to: bus, format: fmt)
            } else {
                engine.connect(bus, to: engine.mainMixerNode, format: nil)
            }
            bus.outputVolume = layer.gain
            buses[layer] = bus
            pools[layer] = nodes
            nextVoice[layer] = 0
        }
        for s in SFX.allCases { buffers[s] = synthesize(s, format: fmt) }
        subThump = synthesizeSub(format: fmt)
        do {
            try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            pools.values.forEach { $0.forEach { $0.play() } }
            if let bed = synthesizeRumbleBed(format: fmt) {
                rumbleNode.volume = 0
                rumbleNode.scheduleBuffer(bed, at: nil, options: .loops, completionHandler: nil)
                rumbleNode.play()
            }
            started = true
        } catch {
            started = false
        }
    }

    // MARK: - Routing

    static func layer(for s: SFX) -> Layer {
        switch s {
        case .rumble, .collapse, .quake: return .sub
        case .concreteCrack, .brickFall, .woodSnap, .debris, .hammer, .impact: return .crack
        case .steelGroan: return .steel
        case .glassBreak, .glassRain: return .glass
        case .explosion, .bigExplosion, .bomb, .drumBlast, .meteor, .cannon, .rpg, .missile, .mg, .jet, .tornado: return .blast
        case .waterJet, .splash: return .water
        case .spark, .laser: return .electric
        case .beep, .radio, .switchMode, .nukeBeep, .meteorWarn: return .ui
        }
    }

    /// Heavy events get an extra sub-bass thump (iPad has no vibration motor).
    static func subWeight(_ s: SFX) -> Float {
        switch s {
        case .bigExplosion, .meteor, .collapse: return 1.0
        case .explosion, .bomb, .drumBlast, .cannon: return 0.6
        case .brickFall, .concreteCrack: return 0.25
        case .quake: return 0.8
        default: return 0
        }
    }

    private func minInterval(_ s: SFX) -> CFTimeInterval {
        switch s {
        case .mg: return 0.06
        case .laser: return 0.12
        case .impact, .spark: return 0.05
        case .explosion, .bigExplosion, .bomb, .drumBlast: return 0.06
        case .debris, .brickFall, .woodSnap, .concreteCrack: return 0.08
        case .glassBreak: return 0.07
        case .glassRain, .waterJet: return 0.25
        case .steelGroan: return 0.35
        case .collapse, .rumble, .quake, .tornado: return 0.4
        case .splash: return 0.1
        default: return 0.03
        }
    }

    // MARK: - SoundSink

    func setListener(position: SIMD3<Float>, right: SIMD3<Float>) {
        listenerPos = position
        listenerRight = simd_length(right) > 1e-4 ? simd_normalize(right) : SIMD3(1, 0, 0)
    }

    func play(_ sfx: SFX, volume: Float = 1) {
        schedule(sfx, volume: volume, pan: 0, delay: 0)
    }

    /// Positional: delay = distance / 340 m/s, gain = ref / (ref + d), pan from the listener's right.
    func playAt(_ sfx: SFX, position: SIMD3<Float>, volume: Float) {
        let (delay, gain, pan) = AudioEngine.spatialize(source: position, listener: listenerPos, right: listenerRight,
                                                         reference: referenceDistance)
        if gain * volume < 0.01 { return }
        schedule(sfx, volume: volume * gain, pan: pan, delay: delay / max(timeScale, 0.05))
    }

    /// Pure helper (unit-testable): speed-of-sound delay, inverse-distance gain, stereo pan.
    static func spatialize(source: SIMD3<Float>, listener: SIMD3<Float>, right: SIMD3<Float>, reference: Float) -> (Float, Float, Float) {
        let d = simd_distance(source, listener)
        let delay = d / 340.0
        let ref = max(reference, 0.5)
        let gain = min(1, ref / (ref + max(0, d - ref * 0.25)))
        var pan: Float = 0
        if d > 0.01 { pan = max(-1, min(1, simd_dot((source - listener) / d, right))) * 0.8 }
        return (delay, gain, pan)
    }

    func playLaser() { play(.laser, volume: 0.6) }

    func setRumble(_ level: Float) {
        rumbleTarget = max(rumbleTarget, max(0, min(1, level)))
    }

    /// Called once per frame: rumble bed envelope.
    func update(dt: Float) {
        rumbleLevel += (rumbleTarget - rumbleLevel) * min(1, dt * 6)
        rumbleTarget = max(0, rumbleTarget - dt * 0.6)
        if started { rumbleNode.volume = min(1, rumbleLevel * 1.2) }
    }

    func stopAll() {
        guard started else { return }
        for nodes in pools.values { for p in nodes { p.stop(); p.play() } }
        rumbleTarget = 0
    }

    private func schedule(_ sfx: SFX, volume: Float, pan: Float, delay: Float) {
        guard started, let buf = buffers[sfx] else { return }
        let now = CACurrentMediaTime()
        let due = now + CFTimeInterval(delay)
        if let last = lastPlayed[sfx], abs(due - last) < minInterval(sfx) { return }
        lastPlayed[sfx] = due
        let layer = AudioEngine.layer(for: sfx)
        voice(layer, buffer: buf, volume: volume, pan: pan, delay: delay)
        let w = AudioEngine.subWeight(sfx)
        if w > 0, let thump = subThump, layer != .sub {
            voice(.sub, buffer: thump, volume: min(1, volume * w * 1.3), pan: 0, delay: delay)
        }
        if w >= 0.6 && volume > 0.35 {
            setRumble(volume * w * 0.7)
            if let h = haptic, now - lastHaptic > 0.12 {
                lastHaptic = now
                let fire = { h.impactOccurred(intensity: CGFloat(min(1, volume * w))) }
                if delay > 0.01 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay), execute: fire) } else { fire() }
            }
        }
        if delay > 0.01 { delayedScheduled += 1; lastDelay = delay }
    }

    private func voice(_ layer: Layer, buffer: AVAudioPCMBuffer, volume: Float, pan: Float, delay: Float) {
        guard let nodes = pools[layer], !nodes.isEmpty else { return }
        let i = nextVoice[layer] ?? 0
        nextVoice[layer] = (i + 1) % nodes.count
        let p = nodes[i]
        p.volume = max(0, min(1, volume))
        p.pan = pan
        var when: AVAudioTime? = nil
        if delay > 0.01 {
            when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Double(delay)))
        }
        p.scheduleBuffer(buffer, at: when, options: when == nil ? .interrupts : [], completionHandler: nil)
        if !p.isPlaying { p.play() }
    }

    // MARK: - Synthesis

    private func duration(_ sfx: SFX) -> Double {
        switch sfx {
        case .bigExplosion: return 1.4
        case .explosion, .bomb, .drumBlast: return 0.7
        case .cannon: return 0.45
        case .rpg, .missile: return 0.45
        case .mg: return 0.07
        case .laser: return 0.14
        case .hammer: return 0.18
        case .impact: return 0.06
        case .splash: return 0.35
        case .debris: return 0.3
        case .jet: return 0.5
        case .beep, .radio, .switchMode, .nukeBeep: return 0.12
        case .rumble: return 1.6
        case .collapse: return 2.2
        case .quake: return 2.0
        case .concreteCrack: return 0.35
        case .steelGroan: return 1.3
        case .glassBreak: return 0.45
        case .glassRain: return 1.6
        case .waterJet: return 1.0
        case .spark: return 0.18
        case .meteor: return 1.5
        case .meteorWarn: return 0.9
        case .woodSnap: return 0.25
        case .brickFall: return 0.5
        case .tornado: return 2.0
        }
    }

    private func synthesize(_ sfx: SFX, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = sampleRate
        let n = Int(sr * duration(sfx))
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        guard let ptr = buf.floatChannelData?[0] else { return nil }
        var lp: Float = 0, lp2: Float = 0, hp: Float = 0
        var rng = SystemRandomNumberGenerator()
        for i in 0..<n {
            let t = Double(i) / sr
            var sample: Float = 0
            let noise = Float.random(in: -1...1, using: &rng)
            func sine(_ f: Double) -> Float { Float(sin(2 * Double.pi * f * t)) }
            switch sfx {
            case .bigExplosion:
                let env = Float(exp(-t * 2.2))
                lp += (noise - lp) * 0.07
                sample = lp * env * 2.4 + sine(42 + 18 * t) * env * 0.9
            case .explosion, .bomb, .drumBlast:
                let env = Float(exp(-t * 4.5))
                lp += (noise - lp) * 0.15
                sample = lp * env * 1.6 + sine(60 + 30 * t) * env * 0.6
                if sfx == .drumBlast { sample += noise * Float(exp(-t * 20)) * 0.4 }
            case .cannon:
                let env = Float(exp(-t * 9))
                sample = sine(85) * env + noise * env * 0.45
            case .rpg, .missile:
                let env = Float(exp(-t * 3))
                sample = sine(240 - 90 * t) * env * 0.5 + noise * env * 0.35
            case .mg:
                let env = Float(exp(-t * 55))
                sample = noise * env + sine(160) * env * 0.5
            case .laser:
                let env = Float(exp(-t * 14))
                sample = sine(1500 - 2000 * t) * env * 0.35
            case .hammer:
                let env = Float(exp(-t * 18))
                sample = noise * env + sine(120) * env * 0.5
            case .impact:
                sample = noise * Float(exp(-t * 70)) * 0.6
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
                sample = sine(880) * env * 0.4
            case .nukeBeep:
                let env: Float = t < 0.07 ? 1 : Float(exp(-(t - 0.07) * 30))
                sample = sine(1320) * env * 0.4 + sine(660) * env * 0.15
            case .radio:
                sample = sine(440) * Float(exp(-t * 10)) * 0.3
            case .switchMode:
                sample = sine(520 + 200 * t) * Float(exp(-t * 12)) * 0.35
            case .rumble, .quake:
                // brown-ish low noise with slow amplitude wobble
                lp += (noise - lp) * 0.02
                lp2 += (lp - lp2) * 0.05
                let env: Float = t < 0.3 ? Float(t / 0.3) : Float(exp(-(t - 0.3) * (sfx == .quake ? 0.9 : 1.6)))
                sample = lp2 * 9 * env * (0.75 + 0.25 * sine(3.1)) + sine(32) * env * 0.35
            case .collapse:
                lp += (noise - lp) * 0.03
                lp2 += (noise - lp2) * 0.25
                let env: Float = t < 0.15 ? Float(t / 0.15) : Float(exp(-(t - 0.15) * 1.2))
                let crackle = abs(noise) > 0.985 ? noise * 0.8 : 0
                sample = lp * 6 * env + lp2 * 0.25 * env + crackle * env + sine(38 + 6 * t) * env * 0.5
            case .concreteCrack:
                // sharp broadband crack + gritty tail
                hp = noise - lp; lp += (noise - lp) * 0.4
                let env = Float(exp(-t * 22))
                let grit = abs(noise) > 0.93 ? noise : 0
                sample = hp * env * 1.1 + grit * Float(exp(-t * 6)) * 0.4
            case .steelGroan:
                // slowly bending metal: detuned low partials with vibrato + creak noise
                let vib = 1 + 0.03 * sin(2 * Double.pi * 5.5 * t)
                let env: Float = t < 0.25 ? Float(t / 0.25) : Float(exp(-(t - 0.25) * 1.8))
                let f0 = (95 - 25 * t) * vib
                lp += (noise - lp) * 0.08
                sample = (sine(f0) * 0.5 + sine(f0 * 2.01) * 0.3 + sine(f0 * 3.03) * 0.15 + lp * 0.6) * env
            case .glassBreak:
                let env = Float(exp(-t * 9))
                let tinkle = sine(3200 + 900 * sin(t * 37)) * (abs(noise) > 0.7 ? 1 : 0.2)
                hp = noise - lp; lp += (noise - lp) * 0.6
                sample = (hp * 0.8 + tinkle * 0.35) * env
            case .glassRain:
                // many small tinkles over ~1.5 s
                let dens: Float = 0.06 * Float(exp(-t * 1.2))
                let ping = Float.random(in: 0...1, using: &rng) < dens ? 1 : 0
                lp2 = lp2 * 0.993 + Float(ping) * 0.6
                sample = lp2 * sine(2600 + 1800 * Double(i % 7) / 7) * 0.5
            case .waterJet:
                hp = noise - lp; lp += (noise - lp) * 0.7
                let env: Float = t < 0.05 ? Float(t / 0.05) : 1 - Float(t) * 0.6
                sample = hp * env * 0.5
            case .spark:
                let env = Float(exp(-t * 25))
                let crack = abs(noise) > 0.8 ? noise : 0
                sample = (crack + sine(60) * 0.3 + sine(4000) * 0.1) * env
            case .meteor:
                let env = Float(exp(-t * 1.8))
                lp += (noise - lp) * 0.05
                sample = lp * 3 * env + sine(30 + 10 * t) * env
            case .meteorWarn:
                // descending whistle
                let env: Float = t < 0.7 ? Float(t / 0.7) : Float(exp(-(t - 0.7) * 10))
                sample = sine(1800 - 1400 * t) * env * 0.25 + noise * env * 0.1
            case .woodSnap:
                let env = Float(exp(-t * 30))
                sample = (noise * 0.8 + sine(380) * 0.4) * env + (abs(noise) > 0.96 ? noise * Float(exp(-t * 8)) * 0.4 : 0)
            case .brickFall:
                // clatter: a few discrete knocks
                let k = (Int(t * 22) % 3 == 0) ? Float(exp(-(t.truncatingRemainder(dividingBy: 1.0 / 22)) * 120)) : 0
                lp += (noise - lp) * 0.2
                sample = (lp * 1.2 + sine(220) * 0.3) * k * Float(exp(-t * 3))
            case .tornado:
                lp += (noise - lp) * 0.04
                let env: Float = t < 0.4 ? Float(t / 0.4) : 1 - Float(t - 0.4) * 0.35
                sample = lp * 4 * env * (0.7 + 0.3 * sine(0.9))
            }
            ptr[i] = max(-1, min(1, sample * 0.7))
        }
        return buf
    }

    private func synthesizeSub(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let n = Int(sampleRate * 0.9)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)), let ptr = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let env: Float = t < 0.02 ? Float(t / 0.02) : Float(exp(-(t - 0.02) * 4.5))
            ptr[i] = Float(sin(2 * Double.pi * (55 - 22 * t) * t)) * env * 0.9
        }
        return buf
    }

    private func synthesizeRumbleBed(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let n = Int(sampleRate * 2.0)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)), let ptr = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        var lp: Float = 0, lp2: Float = 0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let noise = Float.random(in: -1...1)
            lp += (noise - lp) * 0.02
            lp2 += (lp - lp2) * 0.05
            // loop-safe: sine at whole cycles over 2 s
            ptr[i] = max(-1, min(1, lp2 * 8 + Float(sin(2 * Double.pi * 34 * t)) * 0.3))
        }
        // cross-fade the loop seam
        let fade = 2000
        for k in 0..<fade {
            let a = Float(k) / Float(fade)
            ptr[n - fade + k] = ptr[n - fade + k] * (1 - a) + ptr[k] * a
        }
        return buf
    }
}
