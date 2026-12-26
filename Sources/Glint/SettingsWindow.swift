import AppKit
import CoreImage
import UniformTypeIdentifiers

/// Where each kind of file is saved. Defaults to the Desktop; GIFs default to wherever recordings go.
enum SaveFolder: String, CaseIterable {
    case screenshots, recordings, gifs

    private var key: String { "folder.\(rawValue)" }
    static let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]

    var title: String {
        switch self {
        case .screenshots: "Screenshots"
        case .recordings: "Recordings"
        case .gifs: "GIFs"
        }
    }

    /// Nil when the default applies.
    var custom: URL? {
        get { UserDefaults.standard.string(forKey: key).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        nonmutating set { UserDefaults.standard.set(newValue?.path, forKey: key) }
    }

    var fallback: URL { self == .gifs ? SaveFolder.recordings.url : Self.desktop }
    var url: URL { custom ?? fallback }

    /// The folder to write to now. A chosen folder that's gone (say, an unplugged drive) isn't
    /// recreated; the file goes to the default instead of being lost.
    var available: URL {
        guard let custom else { return self == .gifs ? SaveFolder.recordings.available : Self.desktop }
        if FileManager.default.isWritableFile(atPath: custom.path) { return custom }
        return self == .gifs ? SaveFolder.recordings.available : Self.desktop
    }
}

/// Shape, border and background, with a preview that doesn't need the camera.
@MainActor
private final class CameraLookView: NSStackView {
    private let shape = NSPopUpButton(), border = NSPopUpButton(), background = NSPopUpButton()
    private let preview = NSImageView()
    private let renderer = CameraRenderer()
    private let context = CIContext()
    private let zoom = NSSlider(value: 1, minValue: Double(CameraStyle.zooms.lowerBound), maxValue: Double(CameraStyle.zooms.upperBound), target: nil, action: nil)
    private var shownZoom: CGFloat?
    private var observers: [NSObjectProtocol] = []

    init() {
        super.init(frame: .zero)
        shape.addItems(withTitles: CameraStyle.Shape.allCases.map { $0.rawValue.capitalized })
        border.addItems(withTitles: CameraStyle.Border.allCases.map(\.title))
        background.addItems(withTitles: CameraStyle.Background.allCases.map(\.title))
        for p in [shape, border, background] {
            p.target = self
            p.action = #selector(changed)
            p.widthAnchor.constraint(equalToConstant: 170).isActive = true
        }
        func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }
        let grid = NSGridView(views: [
            [label("Shape:"), shape], [label("Border:"), border], [label("Background:"), background],
            [NSGridCell.emptyContentView, NSButton(title: "Choose Image…", target: self, action: #selector(chooseImage))], [label("Zoom:"), zoom],
            [NSGridCell.emptyContentView, NSView()],         // takes up the height left beside the preview
        ])
        grid.rowSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        // In a stack of its own, so the taller preview doesn't stretch the rows.
        let choices = NSStackView(views: [grid])
        choices.orientation = .vertical
        alignment = .centerY
        zoom.target = self
        zoom.action = #selector(zoomed)
        zoom.toolTip = "Zoom in on yourself (or Option-scroll over the camera)"
        zoom.widthAnchor.constraint(equalToConstant: 170).isActive = true
        renderer.fit(pixels: 480)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setAccessibilityLabel("Camera look preview")
        preview.widthAnchor.constraint(equalToConstant: 200).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 200).isActive = true
        spacing = 40
        setViews([choices, preview], in: .leading)
        observers = [
            NotificationCenter.default.addObserver(forName: CameraStyle.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshIfVisible() }
            },
            NotificationCenter.default.addObserver(forName: CameraStyle.framingChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self, self.shownZoom != CameraStyle.zoom { self.refreshIfVisible() }     // size doesn't show here
                }
            },
        ]
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refreshIfVisible() { if window?.isVisible == true { refresh() } }

    func refresh() {
        let s = CameraStyle.current
        shownZoom = CameraStyle.zoom
        zoom.doubleValue = Double(CameraStyle.zoom)
        shape.selectItem(at: CameraStyle.Shape.allCases.firstIndex(of: s.shape)!)
        border.selectItem(at: CameraStyle.Border.allCases.firstIndex(of: s.border)!)
        background.selectItem(at: CameraStyle.Background.allCases.firstIndex(of: s.background)!)
        let (scene, person) = Self.standIn
        guard let picture = renderer.render(scene, person: s.background == .real ? nil : person, style: s, zoom: CameraStyle.zoom, time: 0) else { return }
        let ci = CIImage(cvPixelBuffer: picture)
        if let cg = context.createCGImage(ci, from: ci.extent) { preview.image = NSImage(cgImage: cg, size: NSSize(width: 200, height: 200)) }
    }

    @objc private func changed() {
        var s = CameraStyle.current
        s.shape = CameraStyle.Shape.allCases[shape.indexOfSelectedItem]
        s.border = CameraStyle.Border.allCases[border.indexOfSelectedItem]
        s.background = CameraStyle.Background.allCases[background.indexOfSelectedItem]
        if s.background == .image, s.imagePath == nil {
            refresh()
            chooseImage()
        } else {
            CameraStyle.current = s
        }
    }

    @objc private func zoomed() { CameraStyle.zoom = CGFloat(zoom.doubleValue) }

    @objc private func chooseImage() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a picture to show behind you."
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                var s = CameraStyle.current
                s.imagePath = url.path
                s.background = .image
                CameraStyle.current = s
            }
        }
    }

    /// A plain figure in a room, and the figure's outline.
    private static let standIn: (scene: CIImage, person: CIImage) = {
        func draw(_ room: Bool, _ color: NSColor) -> CIImage {
            let c = CGContext(data: nil, width: 640, height: 640, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
            func fill(_ c1: NSColor, _ r: CGRect) { c.setFillColor(c1.cgColor); c.fill(r) }
            fill(room ? NSColor(srgbRed: 0.82, green: 0.78, blue: 0.72, alpha: 1) : .black, CGRect(x: 0, y: 0, width: 640, height: 640))
            if room {
                fill(NSColor(srgbRed: 0.62, green: 0.8, blue: 0.92, alpha: 1), CGRect(x: 60, y: 330, width: 150, height: 210))
                fill(NSColor(srgbRed: 0.5, green: 0.36, blue: 0.25, alpha: 1), CGRect(x: 430, y: 400, width: 170, height: 16))
            }
            c.setFillColor(color.cgColor)
            c.fillEllipse(in: CGRect(x: 230, y: 270, width: 180, height: 210))
            c.addPath(CGPath(roundedRect: CGRect(x: 130, y: -120, width: 380, height: 360), cornerWidth: 150, cornerHeight: 150, transform: nil))
            c.fillPath()
            return CIImage(cgImage: c.makeImage()!)
        }
        return (draw(true, NSColor(srgbRed: 0.33, green: 0.38, blue: 0.5, alpha: 1)), draw(false, .white))
    }()
}

@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let look = CameraLookView()
    private let shortcuts = Shortcut.Action.allCases.map(ShortcutButton.init)
    private let shortcutNote = NSTextField(labelWithString: "")
    private let countdown = NSButton(checkboxWithTitle: "Count down 3 seconds before recording", target: nil, action: nil)
    private var paths: [SaveFolder: NSPathControl] = [:]
    private var resets: [SaveFolder: NSButton] = [:]

    init() {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Glint Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        var rows: [[NSView]] = []
        for (i, folder) in SaveFolder.allCases.enumerated() {
            let path = NSPathControl()
            path.pathStyle = .standard
            path.isEditable = false
            path.widthAnchor.constraint(equalToConstant: 320).isActive = true
            path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let choose = NSButton(title: "Choose…", target: self, action: #selector(choose(_:)))
            let reset = NSButton(title: "Use Default", target: self, action: #selector(reset(_:)))
            for b in [choose, reset] { b.tag = i }
            choose.setAccessibilityLabel("Choose folder for \(folder.title)")
            reset.setAccessibilityLabel("Use default folder for \(folder.title)")
            paths[folder] = path
            resets[folder] = reset
            rows.append([NSTextField(labelWithString: "\(folder.title):"), path, choose, reset])
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.rowAlignment = .none
        grid.column(at: 0).xPlacement = .trailing
        for r in 0..<grid.numberOfRows { grid.row(at: r).yPlacement = .center }

        let heading = NSTextField(labelWithString: "Save to")
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let lookHeading = NSTextField(labelWithString: "Camera look")
        lookHeading.font = heading.font
        let note = NSTextField(labelWithString: "GIFs go with recordings unless you choose a folder. If a folder isn't available, its default is used.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        let keysHeading = NSTextField(labelWithString: "Shortcuts and recording")
        keysHeading.font = heading.font
        var keys: [NSView] = []
        for (action, button) in zip(Shortcut.Action.allCases, shortcuts) {
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 104).isActive = true
            button.onChange = { [weak self] in self?.refreshShortcuts() }
            keys += [NSTextField(labelWithString: "\(action.title):"), button]
        }
        let keyRow = NSStackView(views: keys)
        keyRow.spacing = 10
        for i in [1, 3] { keyRow.setCustomSpacing(20, after: keys[i]) }
        shortcutNote.font = note.font
        shortcutNote.textColor = .systemOrange
        countdown.target = self
        countdown.action = #selector(countdownChanged)

        let stack = NSStackView(views: [heading, grid, note, keysHeading, keyRow, shortcutNote, countdown, lookHeading, look])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
        ])
        window.contentView = content
        window.delegate = self
        refresh()
        window.setContentSize(content.fittingSize)
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        look.refresh()
        refreshShortcuts()
        countdown.state = RecordSettings.countdown ? .on : .off
        for folder in SaveFolder.allCases {
            paths[folder]?.url = folder.url
            paths[folder]?.toolTip = folder.url.path
            resets[folder]?.isEnabled = folder.custom != nil
        }
    }

    private func refreshShortcuts() {
        shortcuts.forEach { $0.refresh() }
        let refused = Shortcut.Action.allCases.filter(Shortcut.refused.contains).map(\.title)
        shortcutNote.stringValue = refused.isEmpty ? "" : "Already used by another app: \(refused.joined(separator: ", ")). Choose a different shortcut."
        shortcutNote.isHidden = refused.isEmpty
    }

    func windowWillClose(_ notification: Notification) { shortcuts.forEach { $0.stop() } }
    func windowDidResignKey(_ notification: Notification) { shortcuts.forEach { $0.stop() } }

    @objc private func countdownChanged() { RecordSettings.countdown = countdown.state == .on }

    @objc private func choose(_ sender: NSButton) {
        guard let window else { return }
        let folder = SaveFolder.allCases[sender.tag]
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder.url
        panel.prompt = "Choose"
        panel.message = "Choose where to save \(folder == .gifs ? "GIFs" : folder.title.lowercased())."
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                folder.custom = url
                self?.refresh()
            }
        }
    }

    @objc private func reset(_ sender: NSButton) {
        SaveFolder.allCases[sender.tag].custom = nil
        refresh()
    }
}
