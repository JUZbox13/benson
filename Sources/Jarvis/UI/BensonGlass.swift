import SwiftUI

/// Central Liquid Glass adoption layer for Benson's floating chrome (status pill, undo chip,
/// guide pill, confirmation card, notch command bar).
///
/// Per the HIG ("Materials", "Adopting Liquid Glass"), Liquid Glass is the functional-layer
/// material for controls and navigation that float above content, and it adapts automatically
/// to Light/Dark, Reduce Transparency, Increase Contrast, and (macOS 27) the system glass
/// transparency slider. A painted approximation of glass does none of that — so on macOS 26+
/// Benson uses the real material, tinted toward its signature near-black so the floating-HUD
/// identity and the white foreground colors layered on top survive.
///
/// On macOS 14–25 (the deployment floor) every glass call site falls back to the legacy
/// frosted-dark stack, visually unchanged.
enum BensonGlass {
    /// Benson's signature near-black chrome color (glass tint on 26+, legacy scrim below).
    static let darkTint = Color(red: 0.07, green: 0.08, blue: 0.11)

    /// Near-black scrim opacity layered over `.ultraThinMaterial` on macOS < 26.
    static let legacyScrimOpacity: Double = 0.84

    /// Benson's glass recipe: the regular variant (legibility-first; used for surfaces that
    /// carry text), tinted toward near-black. The clear variant is reserved for components
    /// floating over media-rich content, which Benson's chrome never is.
    @available(macOS 26.0, *)
    static var tintedRegular: Glass {
        .regular.tint(darkTint)
    }
}
