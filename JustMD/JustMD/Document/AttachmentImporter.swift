import AppKit

/// Copies dropped or pasted media next to a note and builds the Markdown that
/// links to it. Files land in an `assets` folder beside the note (created on
/// demand) and are linked with a relative path, so the folder stays portable:
/// move it, sync it, or open it in another Markdown app and the pictures come
/// along. Files that already live in the note's folder tree are linked where
/// they are instead of copied.
nonisolated enum AttachmentImporter {
    static let folderName = "assets"

    enum ImportError: LocalizedError {
        case unsavedDocument
        case noAccess(URL)

        var errorDescription: String? {
            switch self {
            case .unsavedDocument:
                return "Save the note before adding files to it."
            case .noAccess(let folder):
                return "JustMD can't write to “\(folder.lastPathComponent)”."
            }
        }
    }

    // MARK: Pure helpers

    /// `file` relative to `folder`, with `/` separators and percent-encoded
    /// spaces and parentheses (valid as a CommonMark link destination).
    static func relativePath(from folder: URL, to file: URL) -> String {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let target = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var common = 0
        while common < base.count, common < target.count, base[common] == target[common] { common += 1 }
        let ups = Array(repeating: "..", count: base.count - common)
        let rest = Array(target[common...])
        return encode((ups + rest).joined(separator: "/"))
    }

    static func encode(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "()")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }

    /// True when `file` is `folder` or inside it.
    static func isInside(_ file: URL, folder: URL) -> Bool {
        let f = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let p = file.standardizedFileURL.resolvingSymlinksInPath().path
        return p == f || p.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }

    /// A URL in `folder` named `name` that doesn't exist yet: `photo.png`,
    /// then `photo 2.png`, `photo 3.png`…
    static func uniqueURL(in folder: URL, name: String, exists: (URL) -> Bool = {
        FileManager.default.fileExists(atPath: $0.path)
    }) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while exists(candidate) {
            let next = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = folder.appendingPathComponent(next)
            n += 1
        }
        return candidate
    }

    /// Embeds (`![…](…)`) for media the editor can show, plain links for the rest.
    static func markdown(forRelativePath path: String, fileName: String) -> String {
        let kind = MediaKind.of(pathExtension: (fileName as NSString).pathExtension)
        let label = (fileName as NSString).deletingPathExtension
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
        switch kind {
        case .image, .video, .audio, .pdf:
            return "![\(label)](\(path))"
        case .other:
            return "[\(fileName)](\(path))"
        }
    }

    /// File name for pasted image data.
    static func pastedImageName(date: Date = Date(), ext: String = "png") -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Pasted image \(formatter.string(from: date)).\(ext)"
    }

    // MARK: File operations

    /// Copies `files` for the note at `documentURL` (unless already in its
    /// folder tree) and returns one Markdown snippet per file.
    @MainActor
    static func importFiles(_ files: [URL], for documentURL: URL?) throws -> [String] {
        guard let documentURL else { throw ImportError.unsavedDocument }
        let folder = documentURL.deletingLastPathComponent()
        var snippets: [String] = []
        for file in files {
            let target: URL
            if isInside(file, folder: folder) {
                target = file
            } else {
                let assets = try assetsFolder(for: folder)
                target = uniqueURL(in: assets, name: file.lastPathComponent)
                do {
                    try FileManager.default.copyItem(at: file, to: target)
                } catch let error as NSError
                            where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
                    throw ImportError.noAccess(folder)
                }
            }
            snippets.append(markdown(forRelativePath: relativePath(from: folder, to: target),
                                     fileName: target.lastPathComponent))
        }
        return snippets
    }

    /// Writes pasted image data into the note's assets folder.
    @MainActor
    static func importImageData(_ data: Data, ext: String, for documentURL: URL?) throws -> String {
        guard let documentURL else { throw ImportError.unsavedDocument }
        let folder = documentURL.deletingLastPathComponent()
        let assets = try assetsFolder(for: folder)
        let target = uniqueURL(in: assets, name: pastedImageName(ext: ext))
        do {
            try data.write(to: target)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
            throw ImportError.noAccess(folder)
        }
        return markdown(forRelativePath: relativePath(from: folder, to: target), fileName: target.lastPathComponent)
    }

    @MainActor
    private static func assetsFolder(for folder: URL) throws -> URL {
        FolderAccess.shared.activateGrant(for: folder)
        let assets = folder.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
            throw ImportError.noAccess(folder)
        }
        return assets
    }

    /// PNG data for whatever image the pasteboard holds (screenshots arrive
    /// as PNG or TIFF), or nil.
    @MainActor
    static func imageData(from pasteboard: NSPasteboard) -> (Data, String)? {
        if let png = pasteboard.data(forType: .png) { return (png, "png") }
        if let jpeg = pasteboard.data(forType: NSPasteboard.PasteboardType("public.jpeg")) { return (jpeg, "jpg") }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        return nil
    }
}
