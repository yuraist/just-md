import AppKit
import QuickLookThumbnailing

/// Loads images and file thumbnails for the editor's inline embeds. Local
/// images load synchronously (they are small enough and already on disk);
/// remote images and Quick Look thumbnails load in the background and post
/// `didLoadNotification` so the editors showing them re-layout.
@MainActor
final class MediaCache {
    static let shared = MediaCache()
    static let didLoadNotification = Notification.Name("com.justmd.media.didLoad")

    enum Failure: Equatable { case missing, noAccess, unsupported }

    enum State {
        case image(NSImage)
        /// Not an image: a Quick Look thumbnail when one exists.
        case file(thumbnail: NSImage?)
        case loading
        case failed(Failure)
    }

    private var images: [URL: NSImage] = [:]
    private var thumbnails: [URL: NSImage] = [:]
    private var pending: Set<URL> = []
    private var failures: [URL: Failure] = [:]
    private var noThumbnail: Set<URL> = []

    func state(for url: URL) -> State {
        if let image = images[url] { return .image(image) }
        if let failure = failures[url] { return .failed(failure) }
        if pending.contains(url) { return .loading }

        if url.isFileURL {
            let kind = MediaKind.of(pathExtension: url.pathExtension)
            FolderAccess.shared.activateGrant(for: url.deletingLastPathComponent())
            let exists = FileManager.default.fileExists(atPath: url.path)
            guard exists else {
                // In the sandbox a file we may not read also looks missing;
                // tell the two apart by whether the folder is listable.
                let folder = url.deletingLastPathComponent().path
                let readable = (try? FileManager.default.contentsOfDirectory(atPath: folder)) != nil
                return .failed(readable ? .missing : .noAccess)
            }
            if kind == .image, let image = NSImage(contentsOf: url), image.isValid {
                images[url] = image
                return .image(image)
            }
            if kind == .image, !FileManager.default.isReadableFile(atPath: url.path) {
                return .failed(.noAccess)
            }
            if let thumb = thumbnails[url] { return .file(thumbnail: thumb) }
            if noThumbnail.contains(url) { return .file(thumbnail: nil) }
            requestThumbnail(for: url)
            return .file(thumbnail: nil)
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .failed(.unsupported)
        }
        pending.insert(url)
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 30)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let image = data.flatMap { NSImage(data: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let cache = MediaCache.shared
                    cache.pending.remove(url)
                    if let image { cache.images[url] = image } else { cache.failures[url] = .missing }
                    NotificationCenter.default.post(name: Self.didLoadNotification, object: url)
                }
            }
        }.resume()
        return .loading
    }

    /// Forgets failures (after a folder grant, or when files change).
    func resetFailures() {
        failures.removeAll()
    }

    func invalidate(_ url: URL) {
        images[url] = nil
        thumbnails[url] = nil
        failures[url] = nil
        noThumbnail.remove(url)
    }

    private func requestThumbnail(for url: URL) {
        guard !pending.contains(url) else { return }
        pending.insert(url)
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 720, height: 480),
            scale: NSScreen.main?.backingScaleFactor ?? 2,
            representationTypes: .thumbnail
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            let image = representation?.nsImage
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let cache = MediaCache.shared
                    cache.pending.remove(url)
                    if let image { cache.thumbnails[url] = image } else { cache.noThumbnail.insert(url) }
                    NotificationCenter.default.post(name: Self.didLoadNotification, object: url)
                }
            }
        }
    }
}

/// Measures and draws the blocks the editor shows rendered in place of their
/// source (see `RenderedBlock`): pictures and file cards for embeds, and a
/// real grid for tables (drawn with the Read-mode renderer, so both modes
/// look the same).
@MainActor
final class InlineBlockRenderer {

    var context: HighlightContext? {
        didSet { tables.removeAll() }
    }
    /// The note's file; relative links resolve against its folder.
    var documentURLProvider: (() -> URL?)?
    var baseURL: URL? { documentURLProvider?()?.deletingLastPathComponent() }

    static let verticalPadding: CGFloat = 8
    static let maxImageHeight: CGFloat = 560
    static let cardHeight: CGFloat = 56

    private let reader = MarkdownReadRenderer()

    private final class TableLayout {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container: NSTextContainer
        let size: CGSize

        init(text: NSAttributedString, width: CGFloat) {
            container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
            storage.setAttributedString(text)
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            size = CGSize(width: width, height: ceil(used.height))
        }
    }

    private var tables: [String: TableLayout] = [:]

    // MARK: Resolving

    func url(for block: RenderedBlock) -> URL? {
        Self.resolve(block.source, baseURL: baseURL)
    }

    nonisolated static func resolve(_ destination: String, baseURL: URL?) -> URL? {
        let trimmed = destination.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
            return scheme == "file" ? url.standardizedFileURL : url
        }
        if trimmed.hasPrefix("/") { return URL(fileURLWithPath: trimmed) }
        if trimmed.hasPrefix("~/") {
            return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        }
        let escaped = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(["%"])) ?? trimmed
        guard let baseURL, let url = URL(string: escaped, relativeTo: baseURL) else { return nil }
        return url.absoluteURL.standardizedFileURL
    }

    func state(for block: RenderedBlock) -> MediaCache.State? {
        guard block.kind == .image, let url = url(for: block) else { return nil }
        return MediaCache.shared.state(for: url)
    }

    // MARK: Measuring

    /// Height of the drawn block for a column `width` wide.
    func height(for block: RenderedBlock, width: CGFloat) -> CGFloat {
        let width = max(80, width)
        switch block.kind {
        case .table:
            return tableLayout(for: block, width: width).size.height + Self.verticalPadding * 2
        case .image:
            return imageFrameSize(for: block, width: width).height + Self.verticalPadding * 2
        }
    }

    private func imageFrameSize(for block: RenderedBlock, width: CGFloat) -> CGSize {
        switch state(for: block) {
        case .image(let image):
            return fit(image.size, width: width)
        case .file(let thumbnail):
            if let thumbnail, MediaKind.of(pathExtension: url(for: block)?.pathExtension ?? "") == .video
                || MediaKind.of(pathExtension: url(for: block)?.pathExtension ?? "") == .pdf {
                return fit(thumbnail.size, width: min(width, 420))
            }
            return CGSize(width: min(width, 420), height: Self.cardHeight)
        default:
            return CGSize(width: min(width, 420), height: Self.cardHeight)
        }
    }

    private func fit(_ size: CGSize, width: CGFloat) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: width, height: Self.cardHeight) }
        var w = min(size.width, width)
        var h = w * size.height / size.width
        if h > Self.maxImageHeight {
            h = Self.maxImageHeight
            w = h * size.width / size.height
        }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    private func tableLayout(for block: RenderedBlock, width: CGFloat) -> TableLayout {
        let key = "\(Int(width))|\(block.source)"
        if let cached = tables[key] { return cached }
        let context = self.context ?? HighlightContext(
            baseFont: .systemFont(ofSize: 16), textColor: .labelColor, secondaryColor: .secondaryLabelColor,
            accentColor: .controlAccentColor, codeFont: .monospacedSystemFont(ofSize: 14, weight: .regular),
            codeBackground: NSColor(white: 0.95, alpha: 1))
        var tableContext = context
        tableContext.lineHeightMultiple = min(context.lineHeightMultiple, 1.3)
        let text = NSMutableAttributedString(attributedString: reader.render(block.source, context: tableContext, baseURL: baseURL))
        // Drop the spacer lines the reader puts around blocks.
        while text.length > 0, text.string.hasSuffix("\n\n") {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
        let layout = TableLayout(text: text, width: width)
        if tables.count > 64 { tables.removeAll() }
        tables[key] = layout
        return layout
    }

    // MARK: Drawing

    /// Draws `block` into `rect`, the line fragment reserved for it (view
    /// coordinates, flipped).
    func draw(_ block: RenderedBlock, in rect: CGRect, padding: CGFloat) {
        let column = CGRect(x: rect.minX + padding, y: rect.minY + Self.verticalPadding,
                            width: rect.width - padding * 2, height: rect.height - Self.verticalPadding * 2)
        switch block.kind {
        case .table:
            let layout = tableLayout(for: block, width: max(80, column.width))
            let glyphs = layout.layoutManager.glyphRange(for: layout.container)
            layout.layoutManager.drawBackground(forGlyphRange: glyphs, at: column.origin)
            layout.layoutManager.drawGlyphs(forGlyphRange: glyphs, at: column.origin)
        case .image:
            drawEmbed(block, in: column)
        }
    }

    private func drawEmbed(_ block: RenderedBlock, in column: CGRect) {
        let size = imageFrameSize(for: block, width: column.width)
        let frame = CGRect(x: column.minX, y: column.minY, width: size.width, height: size.height)
        let url = url(for: block)
        let name = block.alt.isEmpty ? (url?.lastPathComponent.removingPercentEncoding ?? block.source) : block.alt
        let kind = MediaKind.of(pathExtension: url?.pathExtension ?? "")

        switch state(for: block) {
        case .image(let image):
            drawRounded(image, in: frame)
        case .file(let thumbnail):
            if let thumbnail, kind == .video || kind == .pdf {
                drawRounded(thumbnail, in: frame)
                if kind == .video {
                    drawSymbol("play.circle.fill", in: frame.insetBy(dx: frame.width / 2 - 26, dy: frame.height / 2 - 26),
                               color: NSColor.white.withAlphaComponent(0.92))
                }
            } else {
                let symbol: String
                switch kind {
                case .audio: symbol = "waveform"
                case .video: symbol = "film"
                case .pdf: symbol = "doc.richtext"
                default: symbol = "doc"
                }
                drawCard(in: frame, symbol: symbol, title: name, subtitle: "Double-click to open", thumbnail: thumbnail)
            }
        case .loading:
            drawCard(in: frame, symbol: "photo", title: name, subtitle: "Loading…", thumbnail: nil)
        case .failed(.noAccess):
            drawCard(in: frame, symbol: "lock", title: name, subtitle: "Click to allow access to this folder", thumbnail: nil)
        case .failed:
            drawCard(in: frame, symbol: "photo.badge.exclamationmark", title: name, subtitle: "File not found", thumbnail: nil)
        case nil:
            break
        }
    }

    private func drawRounded(_ image: NSImage, in frame: CGRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).addClip()
        image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawSymbol(_ name: String, in frame: CGRect, color: NSColor) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let config = NSImage.SymbolConfiguration(pointSize: frame.height, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = base.withSymbolConfiguration(config) ?? base
        let size = image.size
        let scale = min(frame.width / max(size.width, 1), frame.height / max(size.height, 1))
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        let target = CGRect(x: frame.midX - drawn.width / 2, y: frame.midY - drawn.height / 2,
                            width: drawn.width, height: drawn.height)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawCard(in frame: CGRect, symbol: String, title: String, subtitle: String, thumbnail: NSImage?) {
        let context = self.context
        let background = context?.codeBackground ?? NSColor(white: 0.95, alpha: 1)
        background.setFill()
        NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8).fill()
        let iconFrame = CGRect(x: frame.minX + 12, y: frame.minY + 10, width: frame.height - 20, height: frame.height - 20)
        if let thumbnail {
            drawRounded(thumbnail, in: iconFrame)
        } else {
            drawSymbol(symbol, in: iconFrame.insetBy(dx: 4, dy: 4), color: context?.accentColor ?? .controlAccentColor)
        }
        let textX = iconFrame.maxX + 12
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: context?.textColor ?? .labelColor,
        ]
        let subtitleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: context?.secondaryColor ?? .secondaryLabelColor,
        ]
        let width = frame.maxX - textX - 10
        (title as NSString).draw(with: CGRect(x: textX, y: frame.minY + 10, width: width, height: 18),
                                 options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                 attributes: titleAttributes)
        (subtitle as NSString).draw(with: CGRect(x: textX, y: frame.minY + 29, width: width, height: 16),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: subtitleAttributes)
    }

    /// The drawn frame of an embed inside its line fragment (for hit tests).
    func embedFrame(for block: RenderedBlock, lineRect: CGRect, padding: CGFloat) -> CGRect {
        let column = CGRect(x: lineRect.minX + padding, y: lineRect.minY + Self.verticalPadding,
                            width: lineRect.width - padding * 2, height: lineRect.height - Self.verticalPadding * 2)
        switch block.kind {
        case .table:
            return column
        case .image:
            let size = imageFrameSize(for: block, width: column.width)
            return CGRect(origin: column.origin, size: size)
        }
    }
}
