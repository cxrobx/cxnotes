import AppKit
import SwiftUI

/// The glass recipe (invariant #18), natively.
///
/// Electron needed three halves to agree: a window material, a document that
/// paints nothing, and a tint per pane derived from one dial. Natively the
/// material IS the `NSVisualEffectView`, and SwiftUI panes paint a tint at an
/// alpha from `Glass.alphas(transparency:)` — so "no pane paints on another
/// pane" still holds: the hosting view is clear and only leaf panes fill.
public struct GlassAlphas: Equatable, Sendable {
    public var chrome: Double
    public var pane: Double
    public var card: Double

    /// Port of `transparencyToAlphas()` in `services/glass.js` (same floors
    /// and boost), which guarantees `chrome <= pane <= card` at every dial.
    public static let transparencyDefault = 0.38
    static let paneFloor = 0.3, chromeFloor = 0.12, chromeBoost = 1.9

    public static func from(transparency raw: Double?) -> GlassAlphas {
        let t = (raw?.isFinite == true) ? min(1, max(0, raw!)) : transparencyDefault
        let pane = 1 - t * (1 - paneFloor)
        let chromeT = min(1, t * chromeBoost)
        return GlassAlphas(chrome: 1 - chromeT * (1 - chromeFloor), pane: pane, card: pane + (1 - pane) * 0.5)
    }
}

/// Warm charcoal surfaces, matching the Electron renderer's tokens.
public enum Palette {
    // The renderer's space-separated triplets (gotcha #13): pane 30 28 25,
    // chrome 46 43 38, card 26 24 21.
    public static let surfacePane = Color(red: 30 / 255, green: 28 / 255, blue: 25 / 255)
    public static let surfaceChrome = Color(red: 46 / 255, green: 43 / 255, blue: 38 / 255)
    public static let surfaceCard = Color(red: 26 / 255, green: 24 / 255, blue: 21 / 255)
    public static let accent = Color(red: 10 / 255, green: 132 / 255, blue: 255 / 255)
    public static let record = Color(red: 1, green: 69 / 255, blue: 58 / 255)
    public static let warning = Color(red: 1, green: 159 / 255, blue: 10 / 255)
    public static let ok = Color(red: 48 / 255, green: 209 / 255, blue: 88 / 255)
    public static let textPrimary = Color(white: 0.95)
    public static let textSecondary = Color(white: 0.68)
}

/// A borderless, non-activating floating panel over a vibrancy material,
/// hosting a SwiftUI root. Used for the menu-bar popover and the four prompts
/// (meeting banner, pre-record, silence, filing).
public final class FloatingPanel: NSPanel {
    public var onResignKey: (() -> Void)?

    public init<Content: View>(size: NSSize, material: NSVisualEffectView.Material = .popover,
                               activating: Bool = false, @ViewBuilder content: () -> Content) {
        var style: NSWindow.StyleMask = [.borderless, .fullSizeContentView]
        if !activating { style.insert(.nonactivatingPanel) }
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let effect = NSVisualEffectView()
        effect.material = material
        effect.blendingMode = .behindWindow
        effect.state = .active // visualEffectState: 'active' — stays glass when unfocused
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        let host = NSHostingView(rootView: content())
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        contentView = effect
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    /// Fit height to content, clamped (the Electron panel's 200–760 px rule).
    public func fitHeight(_ height: CGFloat, min minH: CGFloat = 200, max maxH: CGFloat = 760, keepTop: Bool = true) {
        let h = Swift.min(maxH, Swift.max(minH, height))
        var f = frame
        if keepTop { f.origin.y += f.height - h }
        f.size.height = h
        setFrame(f, display: true, animate: false)
    }
}

/// Where to put the menu-bar panel (gotcha #10).
///
/// The status item's frame is only meaningful while the menu bar is laid out:
/// with an auto-hidden menu bar macOS can report a point on no screen at all
/// (observed x = -9294 on a single 1728 pt display). So the anchor is
/// validated against the real screens, falls back to the top-right of the
/// cursor's screen work area, and both axes are clamped.
public enum PanelPlacement {
    public static func origin(anchor: NSRect?, panelSize: NSSize, screens: [NSRect], visibleFrames: [NSRect],
                              cursor: NSPoint, margin: CGFloat = 8) -> NSPoint {
        func index(containing p: NSPoint) -> Int? { screens.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        let anchorPoint = anchor.map { NSPoint(x: $0.midX, y: $0.minY) }
        let screenIndex = anchorPoint.flatMap(index(containing:)) ?? index(containing: cursor) ?? 0
        guard screenIndex < visibleFrames.count else { return .zero }
        let work = visibleFrames[screenIndex]

        var x: CGFloat
        var yTop: CGFloat
        if let a = anchor, let p = anchorPoint, index(containing: p) != nil {
            x = a.midX - panelSize.width / 2
            yTop = a.minY - 4
        } else {
            x = work.maxX - panelSize.width - margin
            yTop = work.maxY - 4
        }
        x = min(max(x, work.minX + margin), work.maxX - panelSize.width - margin)
        var y = yTop - panelSize.height
        y = min(max(y, work.minY + margin), work.maxY - panelSize.height)
        return NSPoint(x: x, y: y)
    }

    /// Centre-top placement for banners and prompts.
    public static func topCentre(panelSize: NSSize, on screen: NSScreen? = NSScreen.main) -> NSPoint {
        let work = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: work.maxX - panelSize.width - 16, y: work.maxY - panelSize.height - 12)
    }
}

/// A pane that paints its own tint over the material at one of the three alphas.
public struct GlassPane<Content: View>: View {
    public enum Density { case chrome, pane, card }
    let density: Density
    let alphas: GlassAlphas
    let content: Content

    public init(_ density: Density, alphas: GlassAlphas, @ViewBuilder content: () -> Content) {
        self.density = density
        self.alphas = alphas
        self.content = content()
    }

    public var body: some View {
        let (colour, alpha): (Color, Double) = {
            switch density {
            case .chrome: return (Palette.surfaceChrome, alphas.chrome)
            case .pane: return (Palette.surfacePane, alphas.pane)
            case .card: return (Palette.surfaceCard, alphas.card)
            }
        }()
        content.background(colour.opacity(alpha))
    }
}
