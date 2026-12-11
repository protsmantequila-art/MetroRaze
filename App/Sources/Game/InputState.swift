import UIKit
import simd


/// Unified keyboard + touch input. Held states are level-triggered, *Pressed flags are
/// edge-triggered and cleared by endFrame() — which GameSession calls every frame, paused or not.
final class InputState {
    var move = SIMD2<Float>.zero          // x = right, y = forward
    var lookDelta = SIMD2<Float>.zero     // accumulated pixels since last frame (x right, y down)
    var fireHeld = false
    var firePressed = false
    var altHeld = false                   // tank MG (hold) / jet missile
    var altPressed = false
    var bombPressed = false
    var detonatePressed = false
    var jumpPressed = false
    var enterExitPressed = false
    var qualityToggle = false
    var pauseToggle = false
    var weaponIndex = 0
    // v3.0 toolbar hotkeys (keyboard): T slow-mo, Y free cam, H replay, Backspace reset
    var slowMoPressed = false
    var freeCamPressed = false
    var replayPressed = false
    var resetPressed = false

    private var keys = Set<String>()
    private var keyboardFire = false
    private var touchFire = false
    private var keyboardAlt = false
    private var touchAlt = false
    private var touchSprint = false
    private var touchStick = SIMD2<Float>.zero
    private var touchStickActive = false
    private var touchAscend = false
    private var touchDescend = false

    /// SPRINT (foot) / BOOST (tank, jet throttle): keyboard Shift OR the HUD hold button (G1 fix).
    var sprintHeld: Bool { keys.contains("leftShift") || keys.contains("rightShift") || touchSprint }
    var descendHeld: Bool { keys.contains("c") || keys.contains("leftControl") || touchDescend }
    /// Free-cam UP (Space held or the HUD hold button).
    var ascendHeld: Bool { keys.contains("space") || touchAscend }

    func beginFrame() {
        var m = SIMD2<Float>.zero
        if keys.contains("w") || keys.contains("upArrow") { m.y += 1 }
        if keys.contains("s") || keys.contains("downArrow") { m.y -= 1 }
        if keys.contains("a") || keys.contains("leftArrow") { m.x -= 1 }
        if keys.contains("d") || keys.contains("rightArrow") { m.x += 1 }
        if simd_length(m) > 1e-4 {
            move = simd_normalize(m)
        } else if touchStickActive {
            move = touchStick
        } else {
            move = .zero
        }
        fireHeld = keyboardFire || touchFire
        altHeld = keyboardAlt || touchAlt
    }

    func endFrame() {
        lookDelta = .zero
        firePressed = false
        altPressed = false
        bombPressed = false
        detonatePressed = false
        jumpPressed = false
        enterExitPressed = false
        qualityToggle = false
        pauseToggle = false
        slowMoPressed = false
        freeCamPressed = false
        replayPressed = false
        resetPressed = false
    }

    // MARK: touch

    func setTouchMove(_ v: SIMD2<Float>) {
        touchStickActive = simd_length(v) > 0.01
        touchStick = touchStickActive ? v : .zero
    }

    func setTouchFire(_ held: Bool) {
        if held && !touchFire { firePressed = true }
        touchFire = held
    }

    func setTouchAlt(_ held: Bool) {
        if held && !touchAlt { altPressed = true }
        touchAlt = held
    }

    func setTouchSprint(_ held: Bool) { touchSprint = held }
    func setTouchAscend(_ held: Bool) { touchAscend = held }
    func setTouchDescend(_ held: Bool) { touchDescend = held }

    func releaseAllTouches() {
        touchFire = false
        touchAlt = false
        touchSprint = false
        touchAscend = false
        touchDescend = false
        touchStick = .zero
        touchStickActive = false
    }

    // MARK: keyboard

    func keyDown(_ key: UIKey) {
        let chars = key.charactersIgnoringModifiers.lowercased()
        switch key.keyCode {
        case .keyboardW: keys.insert("w")
        case .keyboardA: keys.insert("a")
        case .keyboardS: keys.insert("s")
        case .keyboardD: keys.insert("d")
        case .keyboardUpArrow: keys.insert("upArrow")
        case .keyboardDownArrow: keys.insert("downArrow")
        case .keyboardLeftArrow: keys.insert("leftArrow")
        case .keyboardRightArrow: keys.insert("rightArrow")
        case .keyboardC: keys.insert("c")
        case .keyboardLeftControl: keys.insert("leftControl")
        case .keyboardSpacebar: jumpPressed = true; keys.insert("space")
        case .keyboardLeftShift: keys.insert("leftShift")
        case .keyboardRightShift: keys.insert("rightShift")
        case .keyboardEscape, .keyboardP: pauseToggle = true
        case .keyboardV: enterExitPressed = true
        case .keyboardQ: qualityToggle = true
        case .keyboard1: weaponIndex = 0
        case .keyboard2: weaponIndex = 1
        case .keyboard3: weaponIndex = 2
        case .keyboard4: weaponIndex = 3
        case .keyboard5: weaponIndex = 4
        case .keyboardE, .keyboardF, .keyboardReturnOrEnter:
            if !keyboardFire { firePressed = true }
            keyboardFire = true
        case .keyboardR:
            if !keyboardAlt { altPressed = true }
            keyboardAlt = true
        case .keyboardB: bombPressed = true
        case .keyboardG: detonatePressed = true
        case .keyboardT: slowMoPressed = true
        case .keyboardY: freeCamPressed = true
        case .keyboardH: replayPressed = true
        case .keyboardDeleteOrBackspace: resetPressed = true
        default:
            if chars == " " { jumpPressed = true }
        }
    }

    func keyUp(_ key: UIKey) {
        switch key.keyCode {
        case .keyboardW: keys.remove("w")
        case .keyboardA: keys.remove("a")
        case .keyboardS: keys.remove("s")
        case .keyboardD: keys.remove("d")
        case .keyboardUpArrow: keys.remove("upArrow")
        case .keyboardDownArrow: keys.remove("downArrow")
        case .keyboardLeftArrow: keys.remove("leftArrow")
        case .keyboardRightArrow: keys.remove("rightArrow")
        case .keyboardC: keys.remove("c")
        case .keyboardLeftControl: keys.remove("leftControl")
        case .keyboardSpacebar: keys.remove("space")
        case .keyboardLeftShift: keys.remove("leftShift")
        case .keyboardRightShift: keys.remove("rightShift")
        case .keyboardE, .keyboardF, .keyboardReturnOrEnter: keyboardFire = false
        case .keyboardR: keyboardAlt = false
        default: break
        }
    }
}
