import AppKit
import UniformTypeIdentifiers

/// PNG encoding happens off the main thread; the overlay is already gone by then.
enum Exporter {
    static func png(_ image: CGImage, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        let dpi = 72 * scale
        let props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func copyToClipboard(_ image: CGImage, scale: CGFloat) {
        DispatchQueue.global(qos: .userInteractive).async {
            guard let data = png(image, scale: scale) else { return }
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(data, forType: .png)
                MainActor.assumeIsolated { Toast.show("Copied to clipboard") }
            }
        }
    }

    static func save(_ image: CGImage, scale: CGFloat) {
        let url = newURL("Screenshot", "png", in: .screenshots)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = png(image, scale: scale) else { return }
            do {
                try data.write(to: url, options: .atomic)
                let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
                DispatchQueue.main.async { MainActor.assumeIsolated { Toast.show("Saved to \(folder)", reveal: url) } }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }

    /// If the move fails the recording stays where it was, and the error says where.
    static func saveRecording(_ recording: URL) throws -> URL {
        let url = newURL("Recording", recording.pathExtension, in: .recordings)
        do {
            try FileManager.default.moveItem(at: recording, to: url)
        } catch {
            throw NSError(domain: "Glint", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "\(error.localizedDescription)\n\nThe recording is still at \(recording.path)"])
        }
        return url
    }

    /// Gives a GIF the same name as its video.
    static func saveGIF(_ gif: URL, of video: URL) throws -> URL {
        let name = video.deletingPathExtension().lastPathComponent + ".gif"
        let url = uniqueURL(SaveFolder.gifs.available.appendingPathComponent(name))
        try FileManager.default.moveItem(at: gif, to: url)
        return url
    }

    private static let timestamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    private static func newURL(_ kind: String, _ ext: String, in folder: SaveFolder) -> URL {
        return uniqueURL(folder.available.appendingPathComponent("\(kind) \(timestamp.string(from: Date())).\(ext)"))
    }

    private static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(base) (\(n)).\(url.pathExtension)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}
