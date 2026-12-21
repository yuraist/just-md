import AppKit

/// Colors and accessibility settings shared by every sidebar view.
@MainActor
final class SidebarStyle {
    var palette: SidebarPalette
    var increaseContrast = false
    var reduceMotion = false

    init(palette: SidebarPalette) {
        self.palette = palette
    }

    static let rowHeightNote: CGFloat = 50
    static let rowHeightFolder: CGFloat = 30
    static let rowHeightSection: CGFloat = 34
    static let rowGap: CGFloat = 2
    static let indentPerLevel: CGFloat = 14
    static let horizontalInset: CGFloat = 8
    static let titleBarHeight: CGFloat = 52

    static func height(for kind: SidebarModel.Kind) -> CGFloat {
        switch kind {
        case .note: return rowHeightNote
        case .section: return rowHeightSection
        case .folder, .file: return rowHeightFolder
        }
    }
}

enum SidebarRowState {
    case normal, hover, selected, selectedInactive, dropTarget
}

// MARK: - Outline view

/// The list. Places cells by design B's own indentation (none for the first
/// two levels, 14 pt per level after that) and the disclosure chevron at the
/// leading edge of folder rows only.
@MainActor
final class SidebarOutlineView: NSOutlineView {
    var kindForRow: ((Int) -> SidebarModel.Kind?)?
    var onRename: (() -> Void)?
    var onTrash: (() -> Void)?

    private func indent(forRow row: Int) -> CGFloat {
        CGFloat(max(0, level(forRow: row) - 1)) * SidebarStyle.indentPerLevel
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var frame = super.frameOfCell(atColumn: column, row: row)
        let full = rect(ofRow: row)
        let indent = indent(forRow: row)
        frame.origin.x = full.minX + indent
        frame.size.width = max(0, full.width - indent)
        return frame
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        guard kindForRow?(row) == .folder else { return .zero }
        let cell = frameOfCell(atColumn: 0, row: row)
        return NSRect(x: cell.minX + 3, y: cell.minY, width: 14, height: cell.height)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if (event.keyCode == 36 || event.keyCode == 76), flags.isEmpty, selectedRow >= 0 {
            onRename?()
            return
        }
        if event.keyCode == 51, flags == .command, selectedRow >= 0 {
            onTrash?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Row view

/// Draws hover, selection and drop feedback as design B's rounded fills.
@MainActor
final class SidebarRowView: NSTableRowView {
    let style: SidebarStyle
    var kind: SidebarModel.Kind = .note { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
            pushState()
        }
    }

    init(style: SidebarStyle) {
        self.style = style
        super.init(frame: .zero)
        selectionHighlightStyle = .regular
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isSelected: Bool { didSet { pushState() } }
    override var isEmphasized: Bool { didSet { pushState(); needsDisplay = true } }
    override var isTargetForDropOperation: Bool { didSet { pushState(); needsDisplay = true } }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    var state: SidebarRowState {
        if isTargetForDropOperation { return .dropTarget }
        if isSelected { return showsActiveSelection ? .selected : .selectedInactive }
        return isHovered && kind != .section ? .hover : .normal
    }

    func pushState() {
        let state = self.state
        for case let cell as SidebarCellView in subviews {
            cell.rowState = state
            cell.isRowHovered = isHovered
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        pushState()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        alphaValue = 1
    }

    /// The fill area: the row without the 2 pt gap between rows.
    private var fillRect: NSRect {
        bounds.insetBy(dx: 0, dy: SidebarStyle.rowGap / 2)
    }

    private func roundedFill(_ color: SidebarColor) {
        color.nsColor.setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: 8, yRadius: 8).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if state == .hover { roundedFill(style.palette.hoverFill) }
        if style.increaseContrast, kind != .section {
            style.palette.separator.nsColor.setFill()
            NSRect(x: 8, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width - 16, height: 1).fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        roundedFill(showsActiveSelection ? style.palette.selectionFill : style.palette.selectionFillInactive)
    }

    /// Design B fills the selection with the accent while the window is key,
    /// even when the editor (not the list) has focus, as it does after a
    /// note opens. The table's own emphasis covers the list having focus.
    var showsActiveSelection: Bool {
        isEmphasized || window?.isKeyWindow == true
    }

    private var keyObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isSelected else { return }
                    self.pushState()
                    self.needsDisplay = true
                }
            })
        }
    }

    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        roundedFill(style.palette.dropTargetFill)
        let ring = NSBezierPath(roundedRect: fillRect.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
        ring.lineWidth = 2
        style.palette.accent.nsColor.setStroke()
        ring.stroke()
    }
}

// MARK: - Cells

@MainActor
class SidebarCellView: NSTableCellView {
    let style: SidebarStyle
    var rowState: SidebarRowState = .normal { didSet { if rowState != oldValue { applyColors() } } }
    var isRowHovered = false { didSet { if isRowHovered != oldValue { hoverChanged() } } }

    init(style: SidebarStyle, identifier: NSUserInterfaceItemIdentifier) {
        self.style = style
        super.init(frame: .zero)
        self.identifier = identifier
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyColors() {}
    func hoverChanged() {}

    static func label(size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: size, weight: weight)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.truncatesLastVisibleLine = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.focusRingType = .none
        return field
    }

    var primaryColor: NSColor {
        (rowState == .selected ? style.palette.selectedTitle : style.palette.titleText).nsColor
    }

    var secondaryColor: NSColor {
        let p = style.palette
        switch rowState {
        case .selected: return p.selectedSecondary.nsColor
        case .selectedInactive: return p.inactiveSecondary.nsColor
        case .hover: return p.hoverSecondary.nsColor
        case .dropTarget: return p.dropSecondary.nsColor
        case .normal: return p.secondaryText.nsColor
        }
    }
}

/// Two lines: the title, then the date and a preview.
@MainActor
final class NoteCellView: SidebarCellView {
    static let id = NSUserInterfaceItemIdentifier("NoteCell")

    let titleField = SidebarCellView.label(size: 13, weight: .semibold)
    let detailField = SidebarCellView.label(size: 12, weight: .regular)
    private let badge = SidebarCellView.label(size: 11, weight: .regular)
    private var dateText = ""
    private var previewText = ""
    private(set) var title = ""

    var isRenaming = false {
        didSet {
            badge.isHidden = !isRenaming || badge.stringValue.isEmpty
            needsDisplay = true
            applyColors()
        }
    }

    init(style: SidebarStyle) {
        super.init(style: style, identifier: Self.id)
        textField = titleField
        badge.isHidden = true
        badge.alignment = .right
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(titleField)
        addSubview(detailField)
        addSubview(badge)
        NSLayoutConstraint.activate([
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleField.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -4),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            badge.firstBaselineAnchor.constraint(equalTo: titleField.firstBaselineAnchor),
            detailField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            detailField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            detailField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, date: String, preview: String, extensionBadge: String) {
        self.title = title
        titleField.stringValue = title
        dateText = date
        previewText = preview
        badge.stringValue = extensionBadge.isEmpty ? "" : "." + extensionBadge
        applyColors()
        let parts = [title, date, preview].filter { !$0.isEmpty }
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    override func applyColors() {
        titleField.textColor = isRenaming ? style.palette.titleText.nsColor : primaryColor
        badge.textColor = style.palette.secondaryText.nsColor
        let secondary = secondaryColor
        let line = NSMutableAttributedString()
        if !dateText.isEmpty {
            line.append(NSAttributedString(string: dateText, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: secondary,
            ]))
        }
        if !previewText.isEmpty {
            line.append(NSAttributedString(string: (dateText.isEmpty ? "" : "\u{00A0}\u{00A0}") + previewText, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular), .foregroundColor: secondary,
            ]))
        }
        if line.length == 0 { line.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 12)])) }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
        detailField.attributedStringValue = line
    }

    /// The rename field: white fill and a 2 pt accent ring around the title line.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isRenaming else { return }
        var frame = titleField.frame
        frame.size.width = (badge.isHidden ? frame.maxX : badge.frame.maxX) - frame.minX
        let box = frame.insetBy(dx: -5, dy: -2)
        let path = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        (style.palette.isDark ? NSColor(white: 0.12, alpha: 1) : NSColor.white).setFill()
        path.fill()
        path.lineWidth = 2
        style.palette.accent.nsColor.setStroke()
        path.stroke()
    }
}

/// A nested folder (or, with Show All Files, a non-markdown file).
@MainActor
final class FolderCellView: SidebarCellView {
    static let id = NSUserInterfaceItemIdentifier("FolderCell")

    let icon = NSImageView()
    let nameField = SidebarCellView.label(size: 13, weight: .regular)
    let countField = SidebarCellView.label(size: 11, weight: .regular)
    private(set) var isFile = false

    init(style: SidebarStyle) {
        super.init(style: style, identifier: Self.id)
        textField = nameField
        imageView = icon
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        icon.imageScaling = .scaleProportionallyDown
        countField.alignment = .right
        countField.setContentCompressionResistancePriority(.required, for: .horizontal)
        countField.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(icon)
        addSubview(nameField)
        addSubview(countField)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: countField.leadingAnchor, constant: -6),
            countField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            countField.firstBaselineAnchor.constraint(equalTo: nameField.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, count: Int?, symbol: String, isFile: Bool) {
        self.isFile = isFile
        nameField.stringValue = name
        countField.stringValue = count.map { $0 > 0 ? "\($0)" : "" } ?? ""
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        applyColors()
        if isFile {
            setAccessibilityLabel(name)
        } else {
            let n = count ?? 0
            setAccessibilityLabel("\(name) folder, \(n) \(n == 1 ? "note" : "notes")")
        }
    }

    override func applyColors() {
        nameField.textColor = isFile ? secondaryColor : primaryColor
        countField.textColor = secondaryColor
        icon.contentTintColor = rowState == .selected
            ? style.palette.selectedTitle.nsColor
            : (isFile ? secondaryColor : style.palette.folderTint.nsColor)
    }
}

/// A folder directly inside the library: an uppercase header with a count,
/// which turns into a chevron on hover.
@MainActor
final class SectionHeaderCellView: SidebarCellView {
    static let id = NSUserInterfaceItemIdentifier("SectionCell")

    let labelField = SidebarCellView.label(size: 11, weight: .semibold)
    let countField = SidebarCellView.label(size: 11, weight: .medium)
    private let chevron = NSImageView()
    private var text = ""
    var isExpanded = true { didSet { updateChevron() } }

    init(style: SidebarStyle) {
        super.init(style: style, identifier: Self.id)
        textField = labelField
        countField.alignment = .right
        countField.setContentCompressionResistancePriority(.required, for: .horizontal)
        countField.setContentHuggingPriority(.required, for: .horizontal)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevron.isHidden = true
        addSubview(labelField)
        addSubview(countField)
        addSubview(chevron)
        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            labelField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            labelField.trailingAnchor.constraint(lessThanOrEqualTo: countField.leadingAnchor, constant: -6),
            countField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            countField.firstBaselineAnchor.constraint(equalTo: labelField.firstBaselineAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: labelField.centerYAnchor),
        ])
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(label: String, count: Int, expanded: Bool) {
        text = label
        countField.stringValue = count > 0 ? "\(count)" : ""
        isExpanded = expanded
        applyColors()
        setAccessibilityLabel(label)
    }

    /// Group rows get a background style from the table that dims their
    /// text; the header keeps its own colors instead.
    override var backgroundStyle: NSView.BackgroundStyle {
        get { .normal }
        set { super.backgroundStyle = .normal }
    }

    override func applyColors() {
        let color = style.palette.secondaryText.nsColor
        labelField.textColor = color
        labelField.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .kern: 0.55,
            .foregroundColor: color,
        ])
        countField.textColor = color
        chevron.contentTintColor = color
    }

    override func hoverChanged() { updateChevron() }

    private func updateChevron() {
        chevron.image = NSImage(systemSymbolName: isExpanded ? "chevron.down" : "chevron.right",
                                accessibilityDescription: isExpanded ? "Collapse" : "Expand")
        chevron.isHidden = !isRowHovered
        countField.isHidden = isRowHovered
    }
}

// MARK: - Header controls

/// The library picker: the active folder's name in 15 pt bold and a chevron.
@MainActor
final class LibraryPickerControl: NSControl {
    let style: SidebarStyle
    var title = "" { didSet { needsDisplay = true; invalidateIntrinsicContentSize(); setAccessibilityLabel("Library: \(title)") } }
    var onClick: ((LibraryPickerControl) -> Void)?

    static let font = NSFont.systemFont(ofSize: 15, weight: .bold)

    init(style: SidebarStyle) {
        self.style = style
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var titleAttributes: [NSAttributedString.Key: Any] {
        [.font: Self.font, .foregroundColor: style.palette.titleText.nsColor]
    }

    private var chevronImage: NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [style.palette.secondaryText.nsColor]))
        return NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: titleAttributes)
        return NSSize(width: ceil(size.width) + 6 + 10, height: 20)
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let size = (title as NSString).size(withAttributes: titleAttributes)
        let y = (bounds.height - size.height) / 2
        (title as NSString).draw(at: NSPoint(x: 0, y: y), withAttributes: titleAttributes)
        if let chevron = chevronImage {
            let c = chevron.size
            chevron.draw(in: NSRect(x: ceil(size.width) + 6 + (10 - c.width) / 2, y: (bounds.height - c.height) / 2,
                                    width: c.width, height: c.height))
        }
    }

    override func mouseDown(with event: NSEvent) { onClick?(self) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { onClick?(self) } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool { onClick?(self); return true }
}

/// The 28 × 28 `+` button.
@MainActor
final class PlusButton: NSControl {
    let style: SidebarStyle
    var onClick: ((PlusButton) -> Void)?

    init(style: SidebarStyle) {
        self.style = style
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = "New note, journal entry or folder"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("New")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 28) }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        style.palette.plusButtonFill.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [style.palette.plusGlyph.nsColor]))
        if let plus = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let s = plus.size
            plus.draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
        }
    }

    override func mouseDown(with event: NSEvent) { onClick?(self) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { onClick?(self) } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool { onClick?(self); return true }
}

// MARK: - Background, empty state, warnings

/// The sidebar's opaque warm background and its 1 px right edge.
@MainActor
final class SidebarBackgroundView: NSView {
    let style: SidebarStyle
    var onAppearanceChange: (() -> Void)?
    /// A folder dropped here (outside the list) becomes a library folder.
    var onDropFolders: (([URL]) -> Bool)?

    init(style: SidebarStyle) {
        self.style = style
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        style.palette.background.nsColor.setFill()
        bounds.fill()
        style.palette.separator.nsColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    private func folders(in info: NSDraggingInfo) -> [URL] {
        let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        folders(in: sender).isEmpty ? [] : .link
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = folders(in: sender)
        return !urls.isEmpty && (onDropFolders?(urls) ?? false)
    }
}

/// The folder illustration of the empty state: a folder on a faint accent circle.
@MainActor
final class EmptyIllustrationView: NSView {
    let style: SidebarStyle

    init(style: SidebarStyle) {
        self.style = style
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 64, height: 64) }

    override func draw(_ dirtyRect: NSRect) {
        style.palette.accent.withAlpha(0.04).nsColor.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let config = NSImage.SymbolConfiguration(pointSize: 34, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [style.palette.accent.nsColor]))
        if let folder = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let s = folder.size
            folder.draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
        }
    }
}

/// "A note named … already exists in …", under the row being renamed.
@MainActor
final class RenameWarningView: NSView {
    let style: SidebarStyle
    let label = NSTextField(wrappingLabelWithString: "")

    init(style: SidebarStyle, message: String) {
        self.style = style
        super.init(frame: .zero)
        label.stringValue = message
        label.font = .systemFont(ofSize: 12)
        label.textColor = style.palette.warningText.nsColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(message)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        style.palette.warningFill.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}
