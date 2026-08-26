import AIElementsUI
import AppKit
import Foundation
import SwiftUI

/// The composer spools dropped images to a temp directory and appends their
/// file paths to the prompt text, because every provider bridge takes a plain
/// `String` and `onSubmit` carries no attachment channel. Those paths are
/// transport, not something the user typed, so the transcript lifts them back
/// out and renders a thumbnail instead of a raw `/var/folders/…` line.
///
/// The path still travels to the provider — a CLI-backed agent can only see an
/// image by reading it off disk — this only changes what the bubble shows.
enum AssistantAttachmentText {
    /// Must match the directory the composer's `persistDroppedImages` writes
    /// to. Matching on the directory is what makes this safe: only the spooler
    /// writes here, so a path the user typed by hand is never swallowed.
    static let directoryName = "infinitty-attachments"

    static var directory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Splits prompt text into the part worth showing and the spooled
    /// attachments it carried. Lines that are not attachment paths are
    /// preserved verbatim so a user's own formatting survives intact.
    static func split(_ text: String) -> (visibleText: String, attachments: [URL]) {
        // Cheap reject first: most messages carry no attachment at all and
        // shouldn't pay for a line split on every transcript rebuild.
        guard text.contains(directoryName) else { return (text, []) }

        let base = directory.resolvingSymlinksInPath().path
        var kept: [String] = []
        var found: [URL] = []

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty,
               trimmed.hasPrefix("/"),
               URL(fileURLWithPath: trimmed)
                   .resolvingSymlinksInPath()
                   .deletingLastPathComponent().path == base
            {
                found.append(URL(fileURLWithPath: trimmed))
                continue
            }
            kept.append(line)
        }

        guard !found.isEmpty else { return (text, []) }

        let visible = kept.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (visible, found)
    }

    /// The spooler writes PNG today, but the drop handler accepts TIFF and
    /// JPEG too, so derive rather than assume. `UIFilePart.isImage` keys off
    /// this prefix to decide whether a thumbnail is even attempted.
    static func mediaType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "heic", "heif": return "image/heic"
        case "tiff", "tif": return "image/tiff"
        default: return "image/png"
        }
    }
}

/// Decoding a full-resolution screenshot on every SwiftUI body pass would jank
/// transcript scrolling, so each thumbnail is decoded once per path and cached.
/// `NSCache` evicts on its own under memory pressure.
enum AssistantAttachmentThumbnails {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for file: UIFilePart) -> Image? {
        guard file.isImage, let url = file.url else { return nil }
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return Image(nsImage: cached)
        }
        guard let loaded = NSImage(contentsOf: url) else { return nil }
        cache.setObject(loaded, forKey: key)
        return Image(nsImage: loaded)
    }
}
