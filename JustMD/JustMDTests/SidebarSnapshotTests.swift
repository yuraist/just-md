import AppKit
import Testing
@testable import JustMD

/// Renders the sidebar offscreen at 310 × 700 pt @2x against the artboard B
/// fixture and checks colors and layout. PNGs land in
/// NSTemporaryDirectory()/sidebar-snapshots/.
@Suite("Sidebar snapshots", .serialized)
@MainActor
struct SidebarSnapshotTests {

    static var outputFolder: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sidebar-snapshots", isDirectory: true)
    }

    struct Snapshot {
        let rep: NSBitmapImageRep
        /// Pixel color at a point in view coordinates, measured from the top left.
        func color(atX x: CGFloat, y: CGFloat) -> SidebarColor {
            // Raw sRGB bytes, as written to the PNG.
            var pixel = [Int](repeating: 0, count: 4)
            rep.getPixel(&pixel, atX: min(Int(x * 2), rep.pixelsWide - 1), y: min(Int(y * 2), rep.pixelsHigh - 1))
            return SidebarColor(r: Double(pixel[0]) / 255, g: Double(pixel[1]) / 255, b: Double(pixel[2]) / 255)
        }
    }

    /// Draws the view hierarchy into an sRGB bitmap at 2x.
    static func render(_ view: NSView) -> NSBitmapImageRep {
        let size = view.bounds.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            .retagging(with: .sRGB)!
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    static func write(_ rep: NSBitmapImageRep, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let url = outputFolder.appendingPathComponent(name)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
        return url
    }

    private func close(_ a: SidebarColor, _ b: SidebarColor, tolerance: Double = 2.5 / 255) -> Bool {
        abs(a.r - b.r) <= tolerance && abs(a.g - b.g) <= tolerance && abs(a.b - b.b) <= tolerance
    }

    /// One variant: renders, writes the PNG and runs the pixel checks.
    private func check(dark: Bool, key: Bool) throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let theme = BuiltinThemes.all.first { $0.id == (dark ? "builtin.followSystem" : "builtin.white") }
        let sidebar = fixture.makeSidebar(theme: theme, accent: dark ? SidebarColor(hex: "#0A84FF") : nil)
        let window = fixture.host(sidebar, dark: dark)
        defer { window.close() }
        let outline = sidebar.outlineView
        outline.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = key }
        let palette = sidebar.style.palette
        let rep = Self.render(sidebar.view)
        let name = "sidebar-\(dark ? "dark" : "light")-\(key ? "key" : "inactive").png"
        let url = try Self.write(rep, name: name)
        print("Sidebar snapshot: \(url.path)")
        let shot = Snapshot(rep: rep)
        let container = sidebar.view

        // Background, away from any row.
        #expect(close(shot.color(atX: 20, y: 650), palette.background), "background in \(name)")
        if !dark { #expect(palette.background.hex == "#F6F5F2") } else { #expect(palette.background.hex == "#242322") }
        // The right edge separator.
        #expect(close(shot.color(atX: 309.5, y: 400), palette.separator), "separator in \(name)")

        // The selected row (today's entry).
        let row = outline.selectedRow
        #expect(row == 1)
        let rowRect = outline.convert(outline.rect(ofRow: row), to: container)
        let top = container.bounds.height - rowRect.maxY
        let fillPoint = (x: rowRect.minX + 4, y: top + rowRect.height / 2)
        let expectedFill = key ? palette.selectionFill : palette.selectionFillInactive
        #expect(close(shot.color(atX: fillPoint.x, y: fillPoint.y), expectedFill), "selection fill in \(name)")
        if key, !dark { #expect(palette.selectionFill.hex == "#0066CC") }
        if !key, !dark { #expect(palette.selectionFillInactive.hex == "#E4E1DA") }

        // Title text pixels in the selected row: white on the key selection.
        let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NoteCellView)
        let titleFrame = cell.titleField.convert(cell.titleField.bounds, to: container)
        let titleTop = container.bounds.height - titleFrame.maxY
        var textPixels = 0
        var strongest = expectedFill
        for x in stride(from: titleFrame.minX, to: min(titleFrame.minX + 120, titleFrame.maxX), by: 0.5) {
            for y in stride(from: titleTop + 2, to: titleTop + titleFrame.height - 2, by: 0.5) {
                let color = shot.color(atX: x, y: y)
                if !close(color, expectedFill, tolerance: 30 / 255) { textPixels += 1 }
                if color.contrast(on: expectedFill) > strongest.contrast(on: expectedFill) { strongest = color }
            }
        }
        #expect(textPixels > 40, "title text drawn in \(name)")
        // The solid core of the glyphs has the title color: white on the key
        // selection, the normal title color on the inactive one.
        let expectedText = key ? palette.selectedTitle : palette.titleText
        #expect(close(strongest, expectedText, tolerance: 8 / 255), "title text color in \(name): \(strongest.hex)")
        if key { #expect(expectedText.hex == "#FFFFFF") }

        // The + button fill.
        let plus = sidebar.plusButton.convert(sidebar.plusButton.bounds, to: container)
        let plusTop = container.bounds.height - plus.maxY
        #expect(close(shot.color(atX: plus.minX + 3, y: plusTop + 14), palette.plusButtonFill), "plus fill in \(name)")
    }

    @Test("light, window key") func lightKey() throws { try check(dark: false, key: true) }
    @Test("light, window not key") func lightInactive() throws { try check(dark: false, key: false) }
    @Test("dark, window key") func darkKey() throws { try check(dark: true, key: true) }
    @Test("dark, window not key") func darkInactive() throws { try check(dark: true, key: false) }

    @Test("layout: row heights, fonts and width")
    func layout() throws {
        let fixture = try SidebarFixture()
        defer { fixture.cleanUp() }
        let sidebar = fixture.makeSidebar()
        let window = fixture.host(sidebar)
        defer { window.close() }
        let outline = sidebar.outlineView
        #expect(sidebar.view.frame.width == 310)
        var heights: [SidebarModel.Kind: Set<CGFloat>] = [:]
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? FileNode else { continue }
            let height = outline.rect(ofRow: row).height - outline.intercellSpacing.height
            heights[sidebar.kind(of: node), default: []].insert(height)
        }
        #expect(heights[.note] == [50])
        #expect(heights[.folder] == [30])
        #expect(heights[.section] == [34])
        #expect(outline.intercellSpacing.height == 2)

        let note = try #require(outline.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NoteCellView)
        #expect(note.titleField.font == NSFont.systemFont(ofSize: 13, weight: .semibold))
        #expect(LibraryPickerControl.font == NSFont.systemFont(ofSize: 15, weight: .bold))
        #expect(sidebar.picker.title == "Writing")
        // Header row: 52 pt title bar area, then the picker row.
        let plus = sidebar.plusButton.frame
        #expect(plus.size == NSSize(width: 28, height: 28))
        #expect(sidebar.view.bounds.height - plus.maxY == 52)
        // The list is inset 8 pt from the sidebar's left edge.
        let listOrigin = outline.convert(outline.rect(ofRow: 1), to: sidebar.view).minX
        #expect(listOrigin == 8)
        // Rows of the first two levels are not indented; deeper ones are, 14 pt per level.
        #expect(outline.frameOfCell(atColumn: 0, row: 1).minX == 0)
        #expect(outline.frameOfOutlineCell(atRow: 1) == .zero)
        #expect(sidebar.view.appearance?.name == .aqua)
    }

    @Test("contrast: every text color reaches 4.5:1 in all built-in themes, light and dark")
    func contrast() {
        for theme in BuiltinThemes.all {
            for dark in [false, true] {
                for increase in [false, true] {
                    let accent = dark ? SidebarColor(hex: "#0A84FF") : SidebarColor(hex: "#007AFF")
                    let palette = SidebarPalette.make(theme: theme, isDarkAppearance: dark, systemAccent: accent,
                                                      increaseContrast: increase)
                    for pair in palette.textPairs {
                        let ratio = pair.text.contrast(on: pair.fill)
                        #expect(ratio >= 4.5, "\(theme.name) \(dark ? "dark" : "light") \(pair.name): \(ratio)")
                    }
                }
            }
        }
    }

    @Test("palette: themes other than White and Black derive from the theme colors")
    func derivedPalette() throws {
        let sepia = try #require(BuiltinThemes.all.first { $0.id == "builtin.sepia" })
        let palette = SidebarPalette.make(theme: sepia, isDarkAppearance: false, systemAccent: SidebarColor(hex: "#007AFF"))
        let background = SidebarColor(hex: sepia.light.background).blended(0.05, toward: SidebarColor(hex: sepia.light.text))
        #expect(palette.background == background)
        #expect(palette.folderTint == SidebarColor(hex: sepia.light.accent))
        let black = try #require(BuiltinThemes.all.first { $0.id == "builtin.black" })
        #expect(SidebarPalette.make(theme: black, isDarkAppearance: false, systemAccent: SidebarColor(hex: "#007AFF")).background.hex == "#242322")
    }
}
