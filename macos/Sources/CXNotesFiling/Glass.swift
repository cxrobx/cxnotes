import Foundation
import CXNotesKit

/// Window glass — port of `services/glass.js` (invariant #18).
///
/// One transparency dial → three alphas, holding `chrome <= pane <= card` at
/// every position. The native shell applies these to the tint layered over
/// each window's `NSVisualEffectView` material: blur with no tint is an
/// unreadable smear, tint with no blur a flat panel — they only work as a pair.
public struct GlassAlphas: Equatable, Sendable {
    public let pane: Double
    public let chrome: Double
    public let card: Double
}

public enum Glass {
    /// A fresh install's dial position.
    public static let transparencyDefault = 0.38
    /// PANE backs running text, so it decides readability over a wallpaper.
    public static let paneFloor = 0.3
    /// CHROME carries short high-contrast labels and may go far thinner.
    public static let chromeFloor = 0.12
    /// Boosts the TRANSPARENCY (not the alpha), so t = 0 stays fully solid.
    public static let chromeBoost = 1.9

    static func clamp01(_ n: Double) -> Double { min(1, max(0, n)) }

    /// Coerce a store/slider value into a dial position. A corrupt value must
    /// land on the default, never NaN — a NaN alpha paints every pane invisible.
    public static func normaliseTransparency(_ value: JSONValue?) -> Double {
        guard let value else { return transparencyDefault }
        let n: Double
        switch value {
        case .string(let s): n = jsParseFloat(s)
        case .number(let d): n = d
        default: n = .nan
        }
        return n.isFinite ? clamp01(n) : transparencyDefault
    }

    public static func normaliseTransparency(_ value: Double) -> Double {
        normaliseTransparency(.number(value))
    }

    public static func transparencyToAlphas(_ transparency: JSONValue?) -> GlassAlphas {
        let t = normaliseTransparency(transparency)
        let pane = 1 - t * (1 - paneFloor)
        let chromeT = min(1, t * chromeBoost)
        // Card: half-way from the pane back to opaque — always denser than the
        // surface it rests on, and still moving with the dial.
        return GlassAlphas(pane: pane, chrome: 1 - chromeT * (1 - chromeFloor), card: pane + (1 - pane) * 0.5)
    }

    public static func transparencyToAlphas(_ transparency: Double) -> GlassAlphas {
        transparencyToAlphas(.number(transparency))
    }

    /// The CSS custom-property block (kept for any web view that still wants it).
    public static func glassStyleText(_ transparency: JSONValue?) -> String {
        let a = transparencyToAlphas(transparency)
        return [
            "--alpha-pane:\(String(format: "%.3f", a.pane))",
            "--alpha-chrome:\(String(format: "%.3f", a.chrome))",
            "--alpha-card:\(String(format: "%.3f", a.card))",
        ].joined(separator: ";")
    }
}
