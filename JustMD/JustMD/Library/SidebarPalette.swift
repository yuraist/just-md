import AppKit

/// An sRGB color with the math the sidebar palette needs: blending and
/// WCAG contrast.
nonisolated struct SidebarColor: Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double = 1

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    init(hex: String) {
        let c = hex.hexColorComponents ?? (0, 0, 0, 1)
        self.init(r: Double(c.r), g: Double(c.g), b: Double(c.b), a: Double(c.a))
    }

    init?(_ color: NSColor) {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        self.init(r: Double(srgb.redComponent), g: Double(srgb.greenComponent),
                  b: Double(srgb.blueComponent), a: Double(srgb.alphaComponent))
    }

    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

    var hex: String {
        String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    /// `self` moved `amount` (0…1) of the way toward `other`.
    func blended(_ amount: Double, toward other: SidebarColor) -> SidebarColor {
        SidebarColor(r: r + (other.r - r) * amount, g: g + (other.g - g) * amount, b: b + (other.b - b) * amount, a: a)
    }

    func withAlpha(_ alpha: Double) -> SidebarColor { SidebarColor(r: r, g: g, b: b, a: alpha) }

    /// This (possibly translucent) color drawn over an opaque `background`.
    func composited(over background: SidebarColor) -> SidebarColor {
        SidebarColor(r: r * a + background.r * (1 - a), g: g * a + background.g * (1 - a),
                 b: b * a + background.b * (1 - a), a: 1)
    }

    var luminance: Double {
        func channel(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
    }

    /// WCAG contrast ratio of this color (composited over `background`) on `background`.
    func contrast(on background: SidebarColor) -> Double {
        let fg = composited(over: background).luminance
        let bg = background.luminance
        return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
    }

    /// Darkens (on light backgrounds) or lightens (on dark ones) until the
    /// color reaches `ratio` on `background`.
    func ensuringContrast(_ ratio: Double, on background: SidebarColor) -> SidebarColor {
        var color = self
        let target = background.luminance > 0.18 ? SidebarColor(r: 0, g: 0, b: 0, a: a) : SidebarColor(r: 1, g: 1, b: 1, a: a)
        var step = 0
        while color.contrast(on: background) < ratio, step < 100 {
            color = color.blended(0.04, toward: target)
            step += 1
        }
        return color
    }
}

/// The sidebar's colors, derived from the active JustMD theme (spec B §6).
nonisolated struct SidebarPalette: Equatable, Sendable {
    var isDark: Bool
    var background: SidebarColor
    var separator: SidebarColor
    var titleText: SidebarColor
    var secondaryText: SidebarColor
    var selectionFill: SidebarColor
    var selectedTitle: SidebarColor
    var selectedSecondary: SidebarColor
    var selectionFillInactive: SidebarColor
    var inactiveSecondary: SidebarColor
    var hoverFill: SidebarColor
    var hoverSecondary: SidebarColor
    var plusButtonFill: SidebarColor
    var plusGlyph: SidebarColor
    var folderTint: SidebarColor
    var accent: SidebarColor
    var dropTargetFill: SidebarColor
    var dropSecondary: SidebarColor
    var warningFill: SidebarColor
    var warningText: SidebarColor
    var emptyBodyText: SidebarColor

    static let minimumContrast = 4.5

    /// - Parameters:
    ///   - systemAccent: the system accent color, used by Follow System.
    ///   - increaseContrast: line 2 of a selected row at full opacity.
    static func make(theme: Theme, isDarkAppearance: Bool, systemAccent: SidebarColor,
                     increaseContrast: Bool = false) -> SidebarPalette {
        let followSystem = theme.id == "builtin.followSystem"
        let palette = followSystem && isDarkAppearance ? (theme.dark ?? theme.light) : theme.light
        let themeBackground = SidebarColor(hex: palette.background)
        let themeText = SidebarColor(hex: palette.text)
        let isDark = themeBackground.luminance < 0.18
        let fixedLight = theme.id == "builtin.white" || (followSystem && !isDark)
        let fixedDark = theme.id == "builtin.black" || (followSystem && isDark)

        let background, separator, title, secondary, inactive, hover, plus, folder: SidebarColor
        if fixedLight {
            background = SidebarColor(hex: "#F6F5F2")
            separator = SidebarColor(hex: "#E6E3DC")
            title = SidebarColor(hex: "#1A1A1A")
            secondary = SidebarColor(hex: "#6E6E73")
            inactive = SidebarColor(hex: "#E4E1DA")
            hover = SidebarColor(r: 0, g: 0, b: 0, a: 0.04)
            plus = SidebarColor(hex: "#EBE8E1")
            folder = SidebarColor(hex: "#B0742E")
        } else if fixedDark {
            background = SidebarColor(hex: "#242322")
            separator = SidebarColor(hex: "#3A3835")
            title = SidebarColor(hex: "#ECECEC")
            secondary = SidebarColor(hex: "#A3A3A8")
            inactive = SidebarColor(hex: "#3A3835")
            hover = SidebarColor(r: 1, g: 1, b: 1, a: 0.06)
            plus = SidebarColor(hex: "#34322F")
            folder = SidebarColor(hex: "#D29A55")
        } else {
            background = themeBackground.blended(0.05, toward: themeText)
            separator = themeBackground.blended(0.12, toward: themeText)
            title = themeText
            secondary = SidebarColor(hex: palette.secondary)
            inactive = themeBackground.blended(0.14, toward: themeText)
            hover = themeText.withAlpha(0.05)
            plus = themeBackground.blended(0.09, toward: themeText)
            folder = SidebarColor(hex: palette.accent)
        }

        let accent = followSystem ? systemAccent : SidebarColor(hex: palette.accent)
        // The selection fill is the accent. Only if white text would not
        // reach 4.5:1 on it is it darkened; line 2 is white at 85% (100% with
        // Increase Contrast), raised as needed to reach 4.5:1 too.
        let white = SidebarColor(r: 1, g: 1, b: 1)
        var selection = accent.withAlpha(1)
        var guardSteps = 0
        while white.contrast(on: selection) < minimumContrast, guardSteps < 100 {
            selection = selection.blended(0.04, toward: SidebarColor(r: 0, g: 0, b: 0))
            guardSteps += 1
        }
        var secondaryLevel = increaseContrast ? 1.0 : 0.85
        while white.withAlpha(secondaryLevel).contrast(on: selection) < minimumContrast, secondaryLevel < 1 {
            secondaryLevel = min(1, secondaryLevel + 0.01)
        }

        let readableSecondary = secondary.ensuringContrast(minimumContrast, on: background)
        let readableTitle = title.ensuringContrast(minimumContrast, on: inactive).ensuringContrast(minimumContrast, on: background)
        let hoverBackground = hover.composited(over: background)
        let dropFill = isDark ? accent.withAlpha(0.28).composited(over: background) : SidebarColor(hex: "#D6E8FB")
        return SidebarPalette(
            isDark: isDark,
            background: background,
            separator: separator,
            titleText: readableTitle,
            secondaryText: readableSecondary,
            selectionFill: selection,
            selectedTitle: SidebarColor(r: 1, g: 1, b: 1),
            selectedSecondary: SidebarColor(r: 1, g: 1, b: 1, a: secondaryLevel),
            selectionFillInactive: inactive,
            inactiveSecondary: readableSecondary.ensuringContrast(minimumContrast, on: inactive),
            hoverFill: hover,
            hoverSecondary: readableSecondary.ensuringContrast(minimumContrast, on: hoverBackground),
            plusButtonFill: plus,
            plusGlyph: isDark ? SidebarColor(hex: "#D0D0D0") : SidebarColor(hex: "#4A4A4A"),
            folderTint: folder,
            accent: accent,
            dropTargetFill: dropFill,
            dropSecondary: readableSecondary.ensuringContrast(minimumContrast, on: dropFill),
            warningFill: isDark ? SidebarColor(hex: "#3D2E14") : SidebarColor(hex: "#FFF4E5"),
            warningText: isDark ? SidebarColor(hex: "#F3C97A") : SidebarColor(hex: "#7A4A00"),
            emptyBodyText: (isDark ? SidebarColor(hex: "#A3A3A8") : SidebarColor(hex: "#5A5A5F")).ensuringContrast(minimumContrast, on: background)
        )
    }

    /// Every text color with the fill it sits on, for the contrast test.
    var textPairs: [(name: String, text: SidebarColor, fill: SidebarColor)] {
        let hoverBackground = hoverFill.composited(over: background)
        return [
            ("title", titleText, background),
            ("secondary", secondaryText, background),
            ("title on hover", titleText, hoverBackground),
            ("secondary on hover", hoverSecondary, hoverBackground),
            ("selected title", selectedTitle, selectionFill),
            ("selected line 2", selectedSecondary, selectionFill),
            ("title on inactive selection", titleText, selectionFillInactive),
            ("line 2 on inactive selection", inactiveSecondary, selectionFillInactive),
            ("plus glyph", plusGlyph, plusButtonFill),
            ("drop target title", titleText, dropTargetFill),
            ("drop target line 2", dropSecondary, dropTargetFill),
            ("warning", warningText, warningFill),
            ("empty state body", emptyBodyText, background),
        ]
    }
}
