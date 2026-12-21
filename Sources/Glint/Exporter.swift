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
            }
        }
    }

    static func saveToDesktop(_ image: CGImage, scale: CGFloat) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "Screenshot \(formatter.string(from: Date())).png"
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let url = uniqueURL(desktop.appendingPathComponent(name))
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = png(image, scale: scale) else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }

    private static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(base) (\(n)).png")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}
