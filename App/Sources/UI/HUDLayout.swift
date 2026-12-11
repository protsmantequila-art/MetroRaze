import CoreGraphics

/// v3.0 HUD layout (art v3-vfx-hud.md §3, "hud-layout-v3"). Reference canvas 852 x 393 pt (iPhone 15
/// landscape), content rect [75, 8, 777, 372]. Anchoring: element centre x < 426 pins to the left content
/// edge, > 426 to the right edge, == 426 to the centre; centre y < 196.5 pins to the top, else bottom.
/// Phones scale by contentWidth / 702 (never up, min 0.88: iPhone SE = 0.905); iPad uses a 24 pt margin and
/// no scaling. All reference gaps between controls visible together are >= 14 pt, so the scaled SE
/// layout keeps >= 12 pt (verified by scripts/verify_project.py for SE, 15, 15 Pro Max, iPad Air, iPad Pro).
/// Deviations from the art JSON (all to reach the 12 pt rule): fps/quality/pause/scenes stacked in the
/// left column, tc_banner 198 wide, objective_line y 142, toolbar columns 549 / 607, drawer 165,102 138x186,
/// FIRE y 268, JUMP 590,196, DETONATE 576, weapon bar 292..560 (fixes the v2 JUMP / FIRE overlap).
enum HUDLayout {
    static let refWidth: CGFloat = 852
    static let refHeight: CGFloat = 393
    static let refContent = CGRect(x: 75, y: 8, width: 702, height: 364)

    // key, x, y, w, h (reference points)
    static let table: [(String, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        ("fps_chip", 75, 14, 112, 20),
        ("quality_switch", 75, 48, 52, 36),
        ("pause_btn", 141, 48, 46, 36),
        ("scenes_btn", 75, 98, 44, 44),
        ("hull_indicator", 75, 156, 60, 60),
        ("entry_veh", 201, 16, 48, 48),
        ("entry_dis", 263, 16, 48, 48),
        ("tc_banner", 327, 8, 198, 36),
        ("radar", 665, 16, 112, 112),
        ("objective_line", 665, 142, 112, 20),
        ("tb_slowmo", 549, 22, 44, 44),
        ("tb_freecam", 607, 22, 44, 44),
        ("tb_replay", 549, 80, 44, 44),
        ("tb_reset", 607, 80, 44, 44),
        ("tb_debug", 549, 138, 44, 44),
        ("tb_stop", 607, 138, 44, 44),
        ("drawer", 165, 102, 138, 186),
        ("stick", 75, 232, 140, 140),
        ("sprint_btn", 229, 244, 56, 56),
        ("weapon_bar", 292, 316, 268, 56),
        ("fire_btn", 664, 268, 72, 72),
        ("detonate_btn", 576, 296, 72, 72),
        ("jump_btn", 590, 196, 56, 56),
        ("enter_btn", 694, 186, 56, 56),
        ("main_gun", 670, 260, 72, 72),
        ("mg_btn", 594, 290, 56, 56),
        ("ammo_toggle", 696, 186, 56, 56),
    ]

    /// Controls visible together per HUD state (placement / replay / free cam reuse the fire / enter /
    /// jump / weapon-bar slots, so they share these keys).
    static let base = ["fps_chip", "quality_switch", "pause_btn", "scenes_btn", "tc_banner", "radar", "objective_line",
                       "tb_slowmo", "tb_freecam", "tb_replay", "tb_reset", "tb_debug", "tb_stop"]
    static let states: [(String, [String])] = [
        ("foot", base + ["entry_veh", "entry_dis", "stick", "sprint_btn", "weapon_bar", "fire_btn", "detonate_btn", "jump_btn", "enter_btn"]),
        ("foot+drawer", base + ["entry_veh", "entry_dis", "drawer", "weapon_bar", "fire_btn", "detonate_btn", "jump_btn", "enter_btn"]),
        ("tank", base + ["hull_indicator", "entry_veh", "entry_dis", "stick", "sprint_btn", "main_gun", "mg_btn", "ammo_toggle"]),
        ("tank+drawer", base + ["hull_indicator", "entry_veh", "entry_dis", "drawer", "main_gun", "mg_btn", "ammo_toggle"]),
        ("fighter", base + ["entry_veh", "stick", "sprint_btn", "fire_btn", "detonate_btn", "jump_btn", "enter_btn"]),
        ("placement", base + ["stick", "fire_btn", "enter_btn"]),
        ("replay", base + ["weapon_bar", "fire_btn", "enter_btn"]),
        ("freecam", base + ["stick", "sprint_btn", "fire_btn", "jump_btn", "enter_btn"]),
    ]

    static func ref(_ key: String) -> CGRect {
        guard let e = table.first(where: { $0.0 == key }) else { return .zero }
        return CGRect(x: e.1, y: e.2, width: e.3, height: e.4)
    }

    /// Content rect + scale for a device.
    static func content(bounds: CGRect, safe: CGRect, pad: Bool) -> (CGRect, CGFloat) {
        if pad {
            return (safe.insetBy(dx: 24, dy: 24), 1)
        }
        let c = CGRect(x: safe.minX + 16, y: safe.minY + 8, width: max(0, safe.width - 32), height: max(0, safe.height - 8))
        let s = max(0.88, min(1, c.width / refContent.width))
        return (c, s)
    }

    static func frame(_ key: String, content c: CGRect, scale s: CGFloat) -> CGRect {
        let r = ref(key)
        let cx = r.midX, cy = r.midY
        let w = r.width * s, h = r.height * s
        let x: CGFloat
        if abs(cx - 426) < 1 {
            x = c.midX + (r.minX - 426) * s
        } else if cx < 426 {
            x = c.minX + (r.minX - refContent.minX) * s
        } else {
            x = c.maxX - (refContent.maxX - r.minX) * s
        }
        let y: CGFloat = cy < 196.5 ? c.minY + (r.minY - refContent.minY) * s
                                    : c.maxY - (refContent.maxY - r.minY) * s
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Pairs of visible controls that overlap or sit closer than `minGap` (both axes considered).
    static func violations(frames: [String: CGRect], keys: [String], minGap: CGFloat = 12) -> [String] {
        var out: [String] = []
        for i in 0..<keys.count {
            for j in (i + 1)..<keys.count {
                guard let a = frames[keys[i]], let b = frames[keys[j]] else { continue }
                let dx = max(b.minX - a.maxX, a.minX - b.maxX)
                let dy = max(b.minY - a.maxY, a.minY - b.maxY)
                if max(dx, dy) < minGap - 0.01 { out.append("\(keys[i]) <-> \(keys[j]) gap \(Int(max(dx, dy)))") }
            }
        }
        return out
    }

    /// Device presets used by the layout self-check (landscape points + safe-area insets).
    static let devices: [(String, CGSize, (CGFloat, CGFloat, CGFloat, CGFloat), Bool)] = [
        ("iPhone SE", CGSize(width: 667, height: 375), (0, 0, 0, 0), false),
        ("iPhone 15", CGSize(width: 852, height: 393), (59, 0, 59, 21), false),
        ("iPhone 15 Pro Max", CGSize(width: 932, height: 430), (59, 0, 59, 21), false),
        ("iPad Air", CGSize(width: 1180, height: 820), (0, 24, 0, 20), true),
        ("iPad Pro 12.9", CGSize(width: 1366, height: 1024), (0, 24, 0, 20), true),
    ]

    /// Full self-check over every device and HUD state.
    static func selfCheck() -> [String] {
        var out: [String] = []
        for (name, size, ins, pad) in devices {
            let bounds = CGRect(origin: .zero, size: size)
            let safe = CGRect(x: ins.0, y: ins.1, width: size.width - ins.0 - ins.2, height: size.height - ins.1 - ins.3)
            let (c, s) = content(bounds: bounds, safe: safe, pad: pad)
            var frames: [String: CGRect] = [:]
            for e in table { frames[e.0] = frame(e.0, content: c, scale: s) }
            for (state, keys) in states {
                for v in violations(frames: frames, keys: keys) { out.append("\(name) [\(state)] \(v)") }
                for k in keys where !(frames[k].map { safe.contains($0) } ?? false) { out.append("\(name) [\(state)] \(k) outside safe area") }
            }
        }
        return out
    }
}
