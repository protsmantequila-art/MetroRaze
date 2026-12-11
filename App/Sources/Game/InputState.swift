import UIKit
import simd

enum PlayerMode: Int, CaseIterable {
    case onFoot = 0
    case tank = 1
    case fighter = 2
    var title: String {
        switch self {
        case .onFoot: return "FOOT"
        case .tank: return "TANK"
        case .fighter: return "JET"
        }
    }
}

enum WeaponKind: Int, CaseIterable {
    case hammer = 0
    case c4 = 1
    case rpg = 2
    case laser = 3
    case airstrike = 4
    var title: String {
        switch self {
        case .hammer: return "HAMMER"
        case .c4: return "C4"
        case .rpg: return "RPG"
        case .laser: return "LASER"
        case .airstrike: return "STRIKE"
        }
    }
}

final class InputState {
    var move = SIMD2<Float>.zero          // stick
    var lookDelta = SIMD2<Float>.zero     // per-frame mouse/touch look
    var fireHeld = false
    var firePressed = false
    var altPressed = false                // secondary / detonate / bombs
    var jumpPressed = false
    var sprintHeld = false
    var weaponIndex = 0
    var modeSwitchRequest: PlayerMode?
    var qualityToggle = false
    var pauseToggle = false

    private var keys = Set<String>()

    func beginFrame() {
        // Refresh held keyboard move; one-shot flags are cleared in endFrame() after GameSession consumes them.
        var m = SIMD2<Float>.zero
        if keys.contains("w") || keys.contains("upArrow") { m.y += 1 }
        if keys.contains("s") || keys.contains("downArrow") { m.y -= 1 }
        if keys.contains("a") || keys.contains("leftArrow") { m.x -= 1 }
        if keys.contains("d") || keys.contains("rightArrow") { m.x += 1 }
        if simd_length(m) > 1e-4 { move = simd_normalize(m) }
        else if !touchStickActive { move = .zero }
        sprintHeld = keys.contains("leftShift")
    }

    func endFrame() {
        lookDelta = .zero
        firePressed = false
        altPressed = false
        jumpPressed = false
        modeSwitchRequest = nil
        cycleModeRequest = false
        qualityToggle = false
        pauseToggle = false
    }

    private var touchStickActive = false
    func setTouchMove(_ v: SIMD2<Float>) {
        touchStickActive = simd_length(v) > 0.01
        move = v
    }

    func keyDown(_ key: UIKey) {
        let chars = key.charactersIgnoringModifiers.lowercased()
        if !chars.isEmpty { keys.insert(chars) }
        switch key.keyCode {
        case .keyboardW: keys.insert("w")
        case .keyboardA: keys.insert("a")
        case .keyboardS: keys.insert("s")
        case .keyboardD: keys.insert("d")
        case .keyboardSpacebar: jumpPressed = true; keys.insert("space")
        case .keyboardLeftShift: keys.insert("leftShift")
        case .keyboardEscape: pauseToggle = true
        case .keyboardV: cycleMode()
        case .keyboardQ: qualityToggle = true
        case .keyboard1: weaponIndex = 0
        case .keyboard2: weaponIndex = 1
        case .keyboard3: weaponIndex = 2
        case .keyboard4: weaponIndex = 3
        case .keyboard5: weaponIndex = 4
        case .keyboardE, .keyboardF: firePressed = true; fireHeld = true
        case .keyboardR: altPressed = true
        default: break
        }
        if chars == " " { jumpPressed = true }
    }

    func keyUp(_ key: UIKey) {
        let chars = key.charactersIgnoringModifiers.lowercased()
        keys.remove(chars)
        switch key.keyCode {
        case .keyboardW: keys.remove("w")
        case .keyboardA: keys.remove("a")
        case .keyboardS: keys.remove("s")
        case .keyboardD: keys.remove("d")
        case .keyboardLeftShift: keys.remove("leftShift")
        case .keyboardE, .keyboardF: fireHeld = false
        default: break
        }
    }

    var cycleModeRequest = false
    private func cycleMode() { cycleModeRequest = true }

    func requestMode(_ m: PlayerMode) { modeSwitchRequest = m }
}
