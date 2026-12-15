import AppKit
import Quartz
import Carbon
import UniformTypeIdentifiers
import DirectoryCore
import Speech
import AVFoundation

private enum Theme {
    static let chrome = NSColor(hex: 0xF1F3F6)
    static let sidebar = NSColor(hex: 0xF7F8FA)
    static let text = NSColor(hex: 0x202A39)
    static let secondary = NSColor(hex: 0x627084)
    static let selection = NSColor(hex: 0xF4ECE1)
    static let accent = NSColor(hex: 0x275ECB)
}

private extension NSColor {
    convenience init(hex: Int) {
        self.init(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                  green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

private func label(_ text: String, size: CGFloat = 13, bold: Bool = false, secondary: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    field.textColor = secondary ? Theme.secondary : Theme.text
    field.lineBreakMode = .byTruncatingMiddle
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
}

private final class Surface: NSView {
    init(_ color: NSColor) { super.init(frame: .zero); wantsLayer = true; layer?.backgroundColor = color.cgColor }
    required init?(coder: NSCoder) { fatalError() }
}

private final class GazeMarker: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class EyeCalibrationView: NSView {
    var target = CGPoint(x: 0.5, y: 0.5) { didSet { needsDisplay = true } }
    var step = 1 { didSet { needsDisplay = true } }
    var message = "Press Escape to cancel" { didSet { needsDisplay = true } }
    let total = 9

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.96).setFill()
        NSBezierPath(rect: bounds).fill()
        let center = CGPoint(x: bounds.width * target.x, y: bounds.height * target.y)
        NSColor.systemTeal.setStroke()
        let ring = NSBezierPath(ovalIn: CGRect(x: center.x - 18, y: center.y - 18, width: 36, height: 36))
        ring.lineWidth = 3
        ring.stroke()
        let text = "Look at the circle and press Space  ·  \(step)/\(total)" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 17, weight: .medium),
            .foregroundColor: Theme.text
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: bounds.height - 60), withAttributes: attributes)
        let detail = message as NSString
        let detailSize = detail.size(withAttributes: attributes)
        detail.draw(at: CGPoint(x: (bounds.width - detailSize.width) / 2, y: bounds.height - 90), withAttributes: attributes)
    }
}

private final class SelectionRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selection.setFill()
        NSBezierPath(rect: bounds.insetBy(dx: 0, dy: 1)).fill()
    }
}

private final class FileTable: NSTableView {
    var openSelection: (() -> Void)?
    var goUp: (() -> Void)?
    var renameSelection: (() -> Void)?
    var previewSelection: (() -> Void)?
    var contextMenu: (() -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        if index < 0 { deselectAll(nil) }
        else if !selectedRowIndexes.contains(index) { selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        window?.makeFirstResponder(self)
        return contextMenu?()
    }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.keyCode == 125 { openSelection?(); return }
        if event.modifierFlags.contains(.command), event.keyCode == 126 { goUp?(); return }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 36 { renameSelection?(); return }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 49 { if !event.isARepeat { previewSelection?() }; return }
        super.keyDown(with: event)
    }
}

private final class FolderOutline: NSOutlineView {
    var contextMenu: ((Int) -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        return contextMenu?(index)
    }
}

private final class FolderNode {
    let title: String
    let url: URL?
    var children: [FolderNode]?
    var loading = false
    init(_ title: String, url: URL? = nil, children: [FolderNode]? = nil) {
        self.title = title; self.url = url; self.children = children
    }
}

private final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        var r = super.titleRect(forBounds: rect)
        let textHeight = cellSize(forBounds: rect).height
        r.origin.y = rect.origin.y + ((rect.height - textHeight) / 2).rounded()
        r.origin.x = rect.origin.x + 8
        r.size.width = max(0, rect.width - 16)
        r.size.height = textHeight
        return r
    }
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        titleRect(forBounds: rect)
    }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: titleRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate, event: event)
    }
    override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
        super.select(withFrame: titleRect(forBounds: rect), in: controlView, editor: editor, delegate: delegate, start: start, length: length)
    }
}

extension Notification.Name {
    static let voiceListeningStateChanged = Notification.Name("VoiceCommandListeningStateChanged")
    static let voiceFeedback = Notification.Name("VoiceCommandFeedback")
    static let voiceLiveTranscript = Notification.Name("VoiceCommandLiveTranscript")
}

enum VoiceCommandResult {
    case handledAndCycle
    case handledKeepListening
    case notHandled
}

@MainActor
final class VoiceCommandManager: NSObject {
    static let shared = VoiceCommandManager()

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var isTapInstalled = false
    private var isStarting = false
    private var restartWorkItem: DispatchWorkItem?
    private var silenceTimer: Timer?
    private var pendingVoiceCommandTask: Task<Void, Never>?
    private var currentTaskId: UUID?

    private(set) var isListening = false
    var onListeningStateChanged: (@MainActor (Bool) -> Void)?
    var onCommandRecognized: (@MainActor (String) -> Void)?

    func toggle(window: NSWindow? = nil) {
        if isListening {
            stop()
        } else {
            requestPermissionAndStart(window: window)
        }
    }

    func requestPermissionAndStart(window: NSWindow? = nil) {
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        if speechStatus == .denied || speechStatus == .restricted {
            showPermissionAlert(
                title: "Speech Recognition Permission Needed",
                message: "Please allow Speech Recognition for BetterFinder in System Settings → Privacy & Security → Speech Recognition to enable voice navigation.",
                window: window
            )
            return
        }

        if micStatus == .denied || micStatus == .restricted {
            showPermissionAlert(
                title: "Microphone Permission Needed",
                message: "Please allow Microphone access for BetterFinder in System Settings → Privacy & Security → Microphone to enable voice navigation.",
                window: window
            )
            return
        }

        if speechStatus == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                Task { @MainActor in
                    if status == .authorized {
                        self?.requestMicAndStart(window: window)
                    } else {
                        self?.notifyFeedback("Speech recognition permission was not granted.")
                    }
                }
            }
            return
        }

        requestMicAndStart(window: window)
    }

    private func requestMicAndStart(window: NSWindow?) {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    if granted {
                        self?.start()
                    } else {
                        self?.notifyFeedback("Microphone permission was not granted.")
                    }
                }
            }
            return
        }
        start()
    }

    private func showPermissionAlert(title: String, message: String, window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn {
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!
                NSWorkspace.shared.open(url)
            }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            let res = alert.runModal()
            handler(res)
        }
    }

    func start() {
        guard !isListening, !isStarting else { return }
        isStarting = true

        do {
            try startAudioEngineIfNeeded()
            isListening = true
            isStarting = false
            cycleRecognitionTask()
            onListeningStateChanged?(true)
            NotificationCenter.default.post(name: .voiceListeningStateChanged, object: true)
            notifyFeedback("Listening… Speak into your microphone (e.g. \"open my projects\")")
        } catch {
            isStarting = false
            stop()
            notifyFeedback("Microphone error: \(error.localizedDescription)")
        }
    }

    func stop() {
        pendingVoiceCommandTask?.cancel()
        pendingVoiceCommandTask = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        guard isListening || isStarting else { return }
        isListening = false
        isStarting = false
        stopAudioEngine()
        onListeningStateChanged?(false)
        NotificationCenter.default.post(name: .voiceListeningStateChanged, object: false)
        notifyFeedback("Voice navigation paused")
    }

    private func startAudioEngineIfNeeded() throws {
        if !isTapInstalled {
            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0 else {
                throw NSError(domain: "VoiceCommandManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Microphone hardware unavailable"])
            }
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                self?.recognitionRequest?.append(buffer)
            }
            isTapInstalled = true
        }
        if !audioEngine.isRunning {
            audioEngine.prepare()
            try audioEngine.start()
        }
    }

    private func stopAudioEngine() {
        currentTaskId = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    func cycleRecognitionTask() {
        let oldRequest = recognitionRequest
        let oldTask = recognitionTask
        recognitionRequest = nil
        recognitionTask = nil
        oldRequest?.endAudio()
        oldTask?.cancel()

        guard isListening || isStarting else {
            currentTaskId = nil
            return
        }

        let newTaskId = UUID()
        self.currentTaskId = newTaskId

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.contextualStrings = [
            "Downloads", "Documents", "Desktop", "Pictures", "Home",
            "MyProjects", "Projects", "BetterFinder", "Better Finder",
            "open downloads", "open documents", "open desktop", "open pictures",
            "open home", "open my projects", "open projects", "open better finder", "open finder",
            "go back", "go forward", "go up", "refresh", "reload",
            "filter", "search", "find", "clear filter", "show all",
            "select all", "select all files", "select all items", "select everything", "deselect", "deselect all", "preview", "quick look", "close preview",
            "select this", "select this file", "select this item",
            "new folder", "create folder", "make folder",
            "name it", "call it", "set name", "rename", "rename to",
            "confirm", "create", "cancel", "save",
            "move to trash", "trash", "delete", "duplicate",
            "compress", "zip", "compress folder", "zip folder", "compress file", "zip file",
            "hidden files", "sort by name", "sort by date", "sort by size",
            "new tab", "next tab", "previous tab", "close tab",
            "help", "show commands", "voice commands", "command list", "what can i say"
        ]
        self.recognitionRequest = request

        self.recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self = self, self.currentTaskId == newTaskId else { return }
                if let result = result {
                    self.handleTranscript(result.bestTranscription.formattedString)
                }
                if error != nil && self.isListening {
                    let nsError = error as NSError?
                    // Ignore deliberate cancellation (code 216)
                    if nsError?.code != 216 {
                        self.cycleRecognitionTask()
                    }
                }
            }
        }
    }

    private var standardFolders: [(triggers: [String], url: URL, displayName: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            (["downloads", "download"], home.appendingPathComponent("Downloads"), "Downloads"),
            (["documents", "document", "docs"], home.appendingPathComponent("Documents"), "Documents"),
            (["desktop"], home.appendingPathComponent("Desktop"), "Desktop"),
            (["pictures", "picture", "photos", "photo"], home.appendingPathComponent("Pictures"), "Pictures"),
            (["home"], home, "Home"),
            (["my projects", "projects", "project", "my project"], home.appendingPathComponent("MyProjects"), "MyProjects"),
            (["better finder", "betterfinder", "better find", "finder"], home.appendingPathComponent("MyProjects/BetterFinder"), "BetterFinder")
        ]
    }

    private func normalizeSpeechHomophones(_ text: String) -> String {
        var result = text
        let ordinalHomophones = [
            (#"\b(first|top|last|bottom)\s+(?:to|too)\b"#, "$1 two"),
            (#"\b(first|top|last|bottom)\s+(?:for|fore)\b"#, "$1 four"),
            (#"\b(first|top|last|bottom)\s+ate\b"#, "$1 eight"),
            (#"\b(select|choose|delete|copy|remove)\s+(?:to|too)\s+(files?|items?|folders?)\b"#, "$1 two $2"),
            (#"\b(select|choose|delete|copy|remove)\s+(?:for|fore)\s+(files?|items?|folders?)\b"#, "$1 four $2"),
            (#"\b(select|choose|delete|copy|remove)\s+ate\s+(files?|items?|folders?)\b"#, "$1 eight $2")
        ]
        for (pattern, template) in ordinalHomophones {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
            }
        }
        return result
    }

    private func handleTranscript(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let trimmed = normalizeSpeechHomophones(raw)

        NotificationCenter.default.post(name: .voiceLiveTranscript, object: trimmed)

        // Reset silence timer: clear unmatched speech after 3.0s of silence
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isListening else { return }
                self.notifyFeedback("Listening… Speak into your microphone (e.g. \"open my projects\")")
                self.cycleRecognitionTask()
            }
        }

        guard let appDelegate = NSApp.delegate as? AppDelegate,
              let activeWindow = appDelegate.activeWindow,
              let explorer = activeWindow.contentViewController as? ExplorerController else {
            return
        }

        // Debounce speech input by 350ms so the full phrase is captured before command handling.
        pendingVoiceCommandTask?.cancel()
        pendingVoiceCommandTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self = self else { return }

            let result = explorer.handleVoiceCommand(trimmed, originalText: trimmed)
            switch result {
            case .handledAndCycle:
                self.silenceTimer?.invalidate()
                self.onCommandRecognized?(trimmed)
                self.cycleRecognitionTask()
            case .handledKeepListening:
                self.onCommandRecognized?(trimmed)
            case .notHandled:
                explorer.showVoiceFeedback("Unrecognized: \"\(trimmed)\"")
            }
        }
    }

    private func notifyFeedback(_ message: String) {
        NotificationCenter.default.post(name: .voiceFeedback, object: message)
    }
}

@MainActor
private final class ExplorerController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSMenuItemValidation, NSMenuDelegate,
    @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private let table = FileTable()
    private let tree = FolderOutline()
    private let pathField: NSTextField = {
        let field = NSTextField()
        let cell = VerticallyCenteredTextFieldCell(textCell: "")
        cell.isEditable = true
        cell.isSelectable = true
        cell.isScrollable = true
        field.cell = cell
        return field
    }()
    private let filterField = NSSearchField()
    private let titleField = label("", size: 22, bold: true)
    private let subtitle = label("", size: 12, secondary: true)
    private let status = label("", size: 11, secondary: true)
    private let storageName = label("Storage", size: 12, bold: true)
    private let storageDetails = label("Loading storage…", size: 11, secondary: true)
    private let storageBar = NSProgressIndicator()
    private let message = label("", size: 14, secondary: true)
    private let inspector = Surface(Theme.sidebar)
    private let previewIcon = NSImageView()
    private let inspectorName = label("Select a file", size: 16, bold: true)
    private let inspectorType = label("", size: 12, secondary: true)
    private let inspectorDetails = label("", size: 12, secondary: true)
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let openWithButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let shareButton = NSButton(title: "Share…", target: nil, action: nil)
    private var sharingPicker: NSSharingServicePicker?
    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var micButton: NSButton!
    private var eyeButton: NSButton!
    private let eyeTracker = EyeTrackingManager()
    private var eyeTrackingActive = false
    private var eyeCalibration: EyeCalibrationModel?
    private var eyeCalibrationView: EyeCalibrationView?
    private var eyeCalibrationIndex = 0
    private var eyeCalibrationSamples: [(features: [Double], target: CGPoint)] = []
    private let eyeCalibrationTargets: [CGPoint] = [
        CGPoint(x: 0.5, y: 0.5),
        CGPoint(x: 0.15, y: 0.8), CGPoint(x: 0.5, y: 0.8), CGPoint(x: 0.85, y: 0.8),
        CGPoint(x: 0.15, y: 0.5), CGPoint(x: 0.85, y: 0.5),
        CGPoint(x: 0.15, y: 0.2), CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.85, y: 0.2)
    ]
    private var eyeKeyMonitor: Any?
    private var eyeStartID = UUID()
    private var recentEyeFeatures: [(time: TimeInterval, values: [Double])] = []
    private var gazePoint: CGPoint?
    private let gazeMarker: GazeMarker = {
        let marker = GazeMarker(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        marker.wantsLayer = true
        marker.layer?.cornerRadius = 10
        marker.layer?.borderWidth = 3
        marker.layer?.borderColor = NSColor.systemTeal.cgColor
        marker.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.6).cgColor
        marker.isHidden = true
        return marker
    }()
    private var inspectorWidth: NSLayoutConstraint!
    private var secondaryWidth: NSLayoutConstraint!
    private var equalPaneWidths: NSLayoutConstraint!
    private var secondaryHost: NSView!
    private var secondaryPane: ExplorerController?
    private let isSecondaryPane: Bool
    private var entries: [FileEntry] = []
    private var visibleEntries: [FileEntry] = []
    private var currentURL: URL?
    private var history: [URL] = []
    private var historyIndex = -1
    private var loadTask: Task<Void, Never>?
    private var folderSizeTask: Task<Void, Never>?
    private var folderSizes: [URL: FolderSize] = [:]
    private var unavailableFolderSizes: Set<URL> = []
    private var generation = UUID()
    private var showHidden = false
    private var sort: FileSort = .modified
    private var ascending = false
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var roots: [FolderNode] = []
    private var operationInProgress = false
    private var fileUndoHistory: [(title: String, records: [FileUndo.Record])] = []
    private var previewURLs: [URL] = []
    private weak var controlledPreviewPanel: QLPreviewPanel?
    private let initialURL: URL
    var onLocationChange: (() -> Void)?
    var onMovedFiles: (([URL]) -> Void)?
    var sessionURL: URL { currentURL ?? initialURL }
    var hasPendingFileOperation: Bool { operationInProgress || secondaryPane?.operationInProgress == true }
    private lazy var trashSound = NSSound(contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/finder/move to trash.aif", byReference: true)
    private var activeNameAlert: (alert: NSAlert, input: NSTextField, completion: (String) -> Void)?
    private var activeConfirmAlert: (alert: NSAlert, onConfirm: () -> Void, onCancel: () -> Void)?
    private var pendingNewFolderWorkItem: DispatchWorkItem?
    private var pendingDeselectWorkItem: DispatchWorkItem?
    var visibleFileNames: [String] { visibleEntries.map(\.name) }
    var isModalActive: Bool { activeNameAlert != nil || activeConfirmAlert != nil }

    init(initialURL: URL, isSecondaryPane: Bool = false) {
        self.initialURL = initialURL
        self.isSecondaryPane = isSecondaryPane
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        eyeTracker.stop()
        if let eyeKeyMonitor { NSEvent.removeMonitor(eyeKeyMonitor) }
        folderSizeTask?.cancel()
        pendingNewFolderWorkItem?.cancel()
        pendingDeselectWorkItem?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override func loadView() {
        view = Surface(.white)
        let favorites = ["Downloads", "Documents", "Desktop", "Pictures", "MyProjects"].map {
            FolderNode($0 == "MyProjects" ? "Projects" : $0, url: home.appendingPathComponent($0))
        }
        let volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [])
            .map { FolderNode($0.path == "/" ? "Macintosh HD" : $0.lastPathComponent, url: $0) }
        roots = [FolderNode("FAVORITES", children: [FolderNode("Home", url: home)] + favorites),
                 FolderNode("FOLDERS", children: [FolderNode(home.lastPathComponent, url: home)]),
                 FolderNode("LOCATIONS", children: volumes)]
        buildLayout()
        NotificationCenter.default.addObserver(self, selector: #selector(voiceListeningStateChanged(_:)), name: .voiceListeningStateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(voiceFeedbackReceived(_:)), name: .voiceFeedback, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(voiceLiveTranscriptReceived(_:)), name: .voiceLiveTranscript, object: nil)
        updateMicButton()
        navigate(initialURL)
    }

    private func button(_ symbol: String, help: String, action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: help)!, target: self, action: action)
        b.bezelStyle = .regularSquare; b.isBordered = false; b.contentTintColor = Theme.secondary
        b.toolTip = help; b.setAccessibilityLabel(help)
        b.widthAnchor.constraint(equalToConstant: 30).isActive = true
        b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return b
    }

    private func buildLayout() {
        let toolbar = Surface(Theme.chrome), sidebar = Surface(Theme.sidebar), content = Surface(.white), footer = Surface(Theme.chrome)
        let secondaryHost = Surface(.white)
        self.secondaryHost = secondaryHost
        [toolbar, sidebar, content, secondaryHost, inspector, footer].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; view.addSubview($0) }
        inspectorWidth = inspector.widthAnchor.constraint(equalToConstant: isSecondaryPane ? 0 : 280)
        secondaryWidth = secondaryHost.widthAnchor.constraint(equalToConstant: 0)
        equalPaneWidths = content.widthAnchor.constraint(equalTo: secondaryHost.widthAnchor)
        secondaryWidth.isActive = true
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: view.topAnchor), toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor), toolbar.heightAnchor.constraint(equalToConstant: 64),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor), footer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor), footer.heightAnchor.constraint(equalToConstant: 32),
            sidebar.topAnchor.constraint(equalTo: toolbar.bottomAnchor), sidebar.bottomAnchor.constraint(equalTo: footer.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: view.leadingAnchor), sidebar.widthAnchor.constraint(equalToConstant: isSecondaryPane ? 0 : 224),
            inspector.topAnchor.constraint(equalTo: toolbar.bottomAnchor), inspector.bottomAnchor.constraint(equalTo: footer.topAnchor),
            inspector.trailingAnchor.constraint(equalTo: view.trailingAnchor), inspectorWidth,
            content.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), content.trailingAnchor.constraint(equalTo: secondaryHost.leadingAnchor),
            secondaryHost.trailingAnchor.constraint(equalTo: inspector.leadingAnchor),
            secondaryHost.topAnchor.constraint(equalTo: toolbar.bottomAnchor), secondaryHost.bottomAnchor.constraint(equalTo: footer.topAnchor),
            content.topAnchor.constraint(equalTo: toolbar.bottomAnchor), content.bottomAnchor.constraint(equalTo: footer.topAnchor)
        ])
        backButton = button("chevron.left", help: "Back (⌘[)", action: #selector(goBack))
        forwardButton = button("chevron.right", help: "Forward (⌘])", action: #selector(goForward))
        micButton = button("mic.fill", help: "Voice Commands (Say 'open my projects')", action: #selector(toggleVoiceCommands))
        eyeButton = button("eye", help: "Eye tracking", action: #selector(toggleEyeTracking))
        pathField.font = .systemFont(ofSize: 13); pathField.isBezeled = false; pathField.drawsBackground = true
        pathField.backgroundColor = NSColor(hex: 0xE9EDF2); pathField.focusRingType = .exterior
        pathField.target = self; pathField.action = #selector(submitPath); pathField.setAccessibilityLabel("Folder path")
        filterField.placeholderString = "Filter this folder"; filterField.delegate = self
        filterField.setAccessibilityLabel("Filter filenames in the current folder")
        let navItems: [NSView] = isSecondaryPane
            ? [backButton, forwardButton, button("arrow.up", help: "Parent folder (⌘↑)", action: #selector(goUp)),
               pathField, button("folder", help: "Choose folder", action: #selector(chooseFolder))]
            : [backButton, forwardButton, button("arrow.up", help: "Parent folder (⌘↑)", action: #selector(goUp)),
               pathField, filterField, button("arrow.clockwise", help: "Refresh (⌘R)", action: #selector(refresh)),
               button("folder", help: "Choose folder", action: #selector(chooseFolder)),
               button("rectangle.split.2x1", help: "Show or hide second pane", action: #selector(toggleSplitView)),
               micButton, eyeButton,
               button("questionmark.circle", help: "Voice Commands Reference (⌘/)", action: #selector(showVoiceCommandsReference))]
        let nav = NSStackView(views: navItems)
        nav.spacing = isSecondaryPane ? 6 : 14; nav.translatesAutoresizingMaskIntoConstraints = false; toolbar.addSubview(nav)
        NSLayoutConstraint.activate([nav.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 18),
            nav.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -18), nav.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            pathField.heightAnchor.constraint(equalToConstant: 32), pathField.widthAnchor.constraint(greaterThanOrEqualToConstant: isSecondaryPane ? 120 : 240)])
        if !isSecondaryPane { filterField.widthAnchor.constraint(equalToConstant: 220).isActive = true }
        sidebar.isHidden = isSecondaryPane
        inspector.isHidden = isSecondaryPane

        let treeColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree"))
        tree.addTableColumn(treeColumn); tree.outlineTableColumn = treeColumn; tree.headerView = nil
        tree.rowHeight = 32; tree.indentationPerLevel = 12; tree.backgroundColor = Theme.sidebar
        tree.style = .plain; tree.selectionHighlightStyle = .regular; tree.focusRingType = .none
        tree.dataSource = self; tree.delegate = self; tree.target = self; tree.action = #selector(selectFolder)
        tree.registerForDraggedTypes([.fileURL])
        tree.setAccessibilityLabel("Folders and favorites")
        tree.contextMenu = { [weak self] row in self?.sidebarMenu(row: row) ?? NSMenu() }
        let treeScroll = NSScrollView(); treeScroll.documentView = tree; treeScroll.hasVerticalScroller = true
        treeScroll.drawsBackground = false
        treeScroll.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(treeScroll)
        storageBar.style = .bar; storageBar.isIndeterminate = false
        storageBar.minValue = 0; storageBar.maxValue = 100; storageBar.controlSize = .small
        storageBar.setAccessibilityLabel("Storage used")
        let storage = NSStackView(views: [storageName, storageBar, storageDetails])
        storage.orientation = .vertical; storage.alignment = .leading; storage.spacing = 8
        storage.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(storage)
        NSLayoutConstraint.activate([
            treeScroll.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 10),
            treeScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            treeScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            treeScroll.bottomAnchor.constraint(equalTo: storage.topAnchor, constant: -20),
            storage.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            storage.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -18),
            storage.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -18),
            storageBar.widthAnchor.constraint(equalTo: storage.widthAnchor),
            storageBar.heightAnchor.constraint(equalToConstant: 6),
            storageName.widthAnchor.constraint(equalTo: storage.widthAnchor),
            storageDetails.widthAnchor.constraint(equalTo: storage.widthAnchor)
        ])
        roots.forEach { tree.expandItem($0) }

        let heading = NSStackView(views: [titleField, subtitle]); heading.orientation = .vertical
        heading.alignment = .leading; heading.spacing = 8; heading.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(heading)
        NSLayoutConstraint.activate([heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24)])
        for (key, title, width) in [("name", "Name", 380.0), ("modified", "Modified", 180.0), ("size", "Size", 100.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title; column.width = width; column.minWidth = key == "name" ? 160 : 80
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 40; table.intercellSpacing = NSSize(width: 12, height: 0)
        table.usesAlternatingRowBackgroundColors = false; table.backgroundColor = .white
        table.style = .plain; table.gridStyleMask = []; table.allowsMultipleSelection = true
        table.dataSource = self; table.delegate = self; table.target = self; table.doubleAction = #selector(openSelected)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: false)]
        if isSecondaryPane { setCompactColumns(true) }
        table.openSelection = { [weak self] in self?.openSelected() }
        table.goUp = { [weak self] in self?.goUp() }
        table.renameSelection = { [weak self] in self?.renameSelected() }
        table.previewSelection = { [weak self] in self?.toggleQuickLook() }
        table.contextMenu = { [weak self] in self?.fileMenu() ?? NSMenu() }
        content.menu = folderMenu()
        table.setAccessibilityLabel("Files")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        scroll.menu = folderMenu()
        scroll.autohidesScrollers = true; scroll.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(scroll)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 24),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)])
        view.addSubview(gazeMarker)
        message.translatesAutoresizingMaskIntoConstraints = false; message.maximumNumberOfLines = 4
        message.alignment = .center; content.addSubview(message)
        NSLayoutConstraint.activate([message.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -64)])
        previewIcon.imageScaling = .scaleProportionallyUpOrDown
        previewIcon.heightAnchor.constraint(equalToConstant: 180).isActive = true
        previewIcon.widthAnchor.constraint(equalToConstant: 220).isActive = true
        inspectorName.maximumNumberOfLines = 2
        inspectorDetails.maximumNumberOfLines = 0; inspectorDetails.lineBreakMode = .byWordWrapping
        openButton.target = self; openButton.action = #selector(openSelected); openButton.bezelStyle = .rounded
        openButton.isEnabled = false
        openWithButton.menu = makeOpenWithMenu(popup: true)
        openWithButton.toolTip = "Choose an application to open the selected items"
        openWithButton.isEnabled = false
        let openActions = NSStackView(views: [openButton, openWithButton])
        openActions.orientation = .vertical; openActions.alignment = .leading; openActions.spacing = 8
        shareButton.target = self; shareButton.action = #selector(shareSelected(_:)); shareButton.bezelStyle = .rounded
        shareButton.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share selected files")
        shareButton.imagePosition = .imageLeading; shareButton.isEnabled = false
        let openApp = NSPopUpButton(frame: .zero, pullsDown: true)
        openApp.menu = makeSavedChatsMenu(popup: true)
        openApp.toolTip = "Open a saved conversation, then drag your files into it"
        let sharingActions = NSStackView(views: [shareButton, openApp])
        sharingActions.orientation = .horizontal; sharingActions.spacing = 8
        let details = NSStackView(views: [previewIcon, inspectorName, inspectorType,
            label("FILE DETAILS", size: 10, bold: true, secondary: true), inspectorDetails, openActions, sharingActions])
        details.orientation = .vertical; details.alignment = .leading; details.spacing = 22
        details.translatesAutoresizingMaskIntoConstraints = false; inspector.addSubview(details)
        let detailsTrailing = details.trailingAnchor.constraint(equalTo: inspector.trailingAnchor, constant: -24)
        detailsTrailing.priority = .defaultHigh
        NSLayoutConstraint.activate([details.topAnchor.constraint(equalTo: inspector.topAnchor, constant: 28),
            details.leadingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: 24),
            detailsTrailing])
        status.translatesAutoresizingMaskIntoConstraints = false; footer.addSubview(status)
        NSLayoutConstraint.activate([status.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            status.centerYAnchor.constraint(equalTo: footer.centerYAnchor), status.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20)])
    }

    private func pin(_ child: NSView, to parent: NSView, inset: CGFloat) {
        child.translatesAutoresizingMaskIntoConstraints = false; parent.addSubview(child)
        NSLayoutConstraint.activate([child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width: CGFloat = isSecondaryPane || secondaryPane != nil || view.bounds.width < 1150 ? 0 : 280
        if inspectorWidth.constant != width { inspectorWidth.constant = width; inspector.isHidden = width == 0 }
    }

    @objc func toggleSplitView() {
        guard !isSecondaryPane else { return }
        if let pane = secondaryPane {
            guard !pane.hasPendingFileOperation else { NSSound.beep(); return }
            secondaryWidth.isActive = false
            equalPaneWidths.isActive = false
            pane.view.removeFromSuperview()
            pane.removeFromParent()
            secondaryPane = nil
            secondaryWidth.isActive = true
            setCompactColumns(false)
            view.needsLayout = true
            return
        }
        let pane = ExplorerController(initialURL: home, isSecondaryPane: true)
        pane.onMovedFiles = { [weak self] folders in
            self?.refreshAfterMove(in: folders)
            self?.onMovedFiles?(folders)
        }
        secondaryPane = pane
        addChild(pane)
        pane.view.translatesAutoresizingMaskIntoConstraints = false
        secondaryHost.addSubview(pane.view)
        NSLayoutConstraint.activate([
            pane.view.leadingAnchor.constraint(equalTo: secondaryHost.leadingAnchor, constant: 1),
            pane.view.trailingAnchor.constraint(equalTo: secondaryHost.trailingAnchor),
            pane.view.topAnchor.constraint(equalTo: secondaryHost.topAnchor),
            pane.view.bottomAnchor.constraint(equalTo: secondaryHost.bottomAnchor)
        ])
        secondaryHost.wantsLayer = true
        secondaryHost.layer?.backgroundColor = NSColor.separatorColor.cgColor
        secondaryWidth.isActive = false
        equalPaneWidths.isActive = true
        setCompactColumns(true)
        view.needsLayout = true
    }

    private func setCompactColumns(_ compact: Bool) {
        for column in table.tableColumns where column.identifier.rawValue != "name" { column.isHidden = compact }
    }

    private func navigate(_ url: URL, historyTarget: Int? = nil, addHistory: Bool = true, selecting selectionURL: URL? = nil, preserveViewState: Bool = false, selectingURLs: [URL] = []) {
        loadTask?.cancel(); folderSizeTask?.cancel(); let token = UUID(); generation = token
        let savedSelection = preserveViewState ? Set(selectedURLs.map { $0.path }) : []
        let savedFilter = preserveViewState ? filterField.stringValue : ""
        let savedScroll = table.enclosingScrollView?.contentView.bounds.origin
        message.stringValue = "Loading folder…"; message.isHidden = false
        let hidden = showHidden
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try DirectoryReader.read(url, showHidden: hidden) } }.value
            guard let self, !Task.isCancelled, self.generation == token else { return }
            switch result {
            case .success(let newEntries):
                if let target = historyTarget { self.historyIndex = target }
                else if addHistory && self.currentURL != url {
                    self.history = Array(self.history.prefix(self.historyIndex + 1))
                    self.history.append(url); self.historyIndex = self.history.count - 1
                }
                self.currentURL = url; self.entries = newEntries
                self.folderSizes = [:]; self.unavailableFolderSizes = []
                self.updateStorage(for: url)
                self.pathField.stringValue = url.path
                self.titleField.stringValue = url.path == "/" ? "Macintosh HD" : url.lastPathComponent
                self.subtitle.stringValue = url.deletingLastPathComponent().path
                if !self.isSecondaryPane {
                    self.view.window?.representedURL = url
                    self.view.window?.title = url.path == "/" ? "Macintosh HD" : url.lastPathComponent
                }
                self.onLocationChange?()
                self.filterField.stringValue = savedFilter; self.table.deselectAll(nil); self.applyFilter()
                if preserveViewState {
                    self.table.selectRowIndexes(IndexSet(self.visibleEntries.indices.filter { savedSelection.contains(self.visibleEntries[$0].url.path) }), byExtendingSelection: false)
                    if let savedScroll, let scroll = self.table.enclosingScrollView {
                        scroll.contentView.scroll(to: savedScroll); scroll.reflectScrolledClipView(scroll.contentView)
                    }
                }
                let selectionPaths = Set((selectingURLs + (selectionURL.map { [$0] } ?? [])).map { $0.standardizedFileURL.path })
                let selectionRows = IndexSet(self.visibleEntries.indices.filter { selectionPaths.contains(self.visibleEntries[$0].url.standardizedFileURL.path) })
                if let row = selectionRows.first {
                    self.table.selectRowIndexes(selectionRows, byExtendingSelection: false)
                    self.table.scrollRowToVisible(row)
                    self.view.window?.makeFirstResponder(self.table)
                }
                self.calculateFolderSizes(token: token)
            case .failure(let error):
                self.pathField.stringValue = self.currentURL?.path ?? url.path
                if self.currentURL == nil {
                    self.message.stringValue = "This folder is unavailable.\nUse Choose Folder to open another location."
                    self.status.stringValue = error.localizedDescription
                } else {
                    self.message.isHidden = true
                    let alert = NSAlert(); alert.messageText = "Can’t open \(url.lastPathComponent)"
                    alert.informativeText = error.localizedDescription
                    if let window = self.view.window { alert.beginSheetModal(for: window, completionHandler: nil) }
                    self.calculateFolderSizes(token: token)
                }
            }
            self.backButton.isEnabled = self.historyIndex > 0
            self.forwardButton.isEnabled = self.historyIndex < self.history.count - 1
        }
    }

    private func applyFilter() {
        let selected = Set(table.selectedRowIndexes.compactMap { visibleEntries.indices.contains($0) ? visibleEntries[$0].url : nil })
        let query = filterField.stringValue
        visibleEntries = DirectoryReader.sorted(entries.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }, by: sort, ascending: ascending,
            folderSizes: folderSizes.filter { $0.value.isComplete }.mapValues(\.bytes))
        table.reloadData()
        table.selectRowIndexes(IndexSet(visibleEntries.indices.filter { selected.contains(visibleEntries[$0].url) }), byExtendingSelection: false)
        message.stringValue = query.isEmpty ? "This folder is empty" : "No matching files"
        message.isHidden = !visibleEntries.isEmpty
        updateInspector()
    }

    private func calculateFolderSizes(token: UUID) {
        let folders = entries.filter { $0.isDirectory && !$0.isSymbolicLink && folderSizes[$0.url] == nil && !unavailableFolderSizes.contains($0.url) }.map(\.url)
        folderSizeTask = Task.detached(priority: .utility) { [weak self] in
            await withTaskGroup(of: (URL, FolderSize?).self) { group in
                var pending = folders.makeIterator()
                for _ in 0..<3 {
                    guard !Task.isCancelled, let folder = pending.next() else { break }
                    group.addTask { (folder, try? FolderSize.measure(folder)) }
                }
                for await (folder, result) in group {
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    await self?.receiveFolderSize(result, for: folder, token: token)
                    if let next = pending.next() {
                        group.addTask { (next, try? FolderSize.measure(next)) }
                    }
                }
            }
        }
    }

    private func receiveFolderSize(_ result: FolderSize?, for url: URL, token: UUID) {
        guard generation == token else { return }
        if let result { folderSizes[url] = result }
        else { unavailableFolderSizes.insert(url) }
        if sort == .size {
            applyFilter()
        } else {
            if let row = visibleEntries.firstIndex(where: { $0.url == url }),
               let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "size" }) {
                table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: column))
            }
            if selectedURLs.contains(url) { updateInspector() }
        }
    }

    private func sizeText(for entry: FileEntry) -> String {
        guard entry.isDirectory && !entry.isSymbolicLink else {
            return ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
        }
        if let size = folderSizes[entry.url] {
            return (size.isComplete ? "" : "≥ ") + ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .file)
        }
        return unavailableFolderSizes.contains(entry.url) ? "Unavailable" : "Calculating…"
    }

    func revealExternally(_ urls: [URL], in folder: URL) {
        _ = view
        if urls.contains(where: { $0.lastPathComponent.hasPrefix(".") }) { showHidden = true }
        navigate(folder, selectingURLs: urls)
    }

    private func updateStorage(for url: URL) {
        let token = generation
        storageName.stringValue = "Storage"; storageDetails.stringValue = "Loading storage…"
        storageBar.isHidden = true
        Task { [weak self] in
            let capacity = await Task.detached(priority: .utility) { () -> (String, Int64, Int64)? in
                guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys:
                    [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
                    let total = values.volumeTotalCapacity, total > 0,
                    let free = values.volumeAvailableCapacity else { return nil }
                return (values.volumeName ?? "Storage", Int64(total), Int64(max(0, min(free, total))))
            }.value
            guard let self, self.generation == token, self.currentURL == url else { return }
            guard let (name, total, free) = capacity else {
                self.storageDetails.stringValue = "Storage unavailable"
                return
            }
            let used = total - free
            let format = ByteCountFormatter(); format.countStyle = .decimal
            self.storageName.stringValue = name
            self.storageDetails.stringValue = "\(format.string(fromByteCount: used)) of \(format.string(fromByteCount: total)) used"
            self.storageDetails.toolTip = self.storageDetails.stringValue + " · \(format.string(fromByteCount: free)) free"
            self.storageBar.doubleValue = Double(used) / Double(total) * 100
            self.storageBar.setAccessibilityValue(self.storageDetails.stringValue)
            self.storageBar.isHidden = false
        }
    }

    func controlTextDidChange(_ obj: Notification) { if obj.object as? NSSearchField === filterField { applyFilter() } }
    @objc func goBack() { if historyIndex > 0 { navigate(history[historyIndex - 1], historyTarget: historyIndex - 1) } }
    @objc func goForward() { if historyIndex + 1 < history.count { navigate(history[historyIndex + 1], historyTarget: historyIndex + 1) } }
    @objc func goUp() { if let url = currentURL, url.path != "/" { navigate(url.deletingLastPathComponent()) } }
    @objc func refresh() { if let url = currentURL { navigate(url, addHistory: false) } }
    @objc func toggleHidden() { showHidden.toggle(); refresh() }
    @objc func focusPath() { view.window?.makeFirstResponder(pathField); pathField.selectText(nil) }
    @objc func focusFilter() { view.window?.makeFirstResponder(filterField) }
    @objc func submitPath() { navigate(DirectoryReader.resolve(pathField.stringValue)) }
    @objc func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.prompt = "Open Folder"
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let url = panel.url { self?.navigate(url) }
        }
    }

    @objc func toggleVoiceCommands() {
        VoiceCommandManager.shared.toggle(window: view.window)
        updateMicButton()
    }

    @objc private func toggleEyeTracking() {
        if eyeTrackingActive {
            stopEyeTracking()
            showVoiceFeedback("Eye tracking paused")
            return
        }
        let startID = UUID()
        eyeStartID = startID
        eyeTracker.onSample = { [weak self] features in self?.handleEyeSample(features) }
        eyeTracker.start { [weak self] error in
            guard let self else { return }
            guard self.eyeStartID == startID else { self.eyeTracker.stop(); return }
            if let error {
                self.showVoiceFeedback(error)
                return
            }
            self.eyeTrackingActive = true
            self.updateEyeButton()
            if self.eyeCalibration == nil { self.beginEyeCalibration() }
        }
    }

    private func stopEyeTracking() {
        eyeStartID = UUID()
        eyeTrackingActive = false
        eyeCalibration = nil
        eyeTracker.onSample = nil
        eyeTracker.stop()
        endEyeCalibration()
        recentEyeFeatures.removeAll()
        gazePoint = nil
        gazeMarker.isHidden = true
        updateEyeButton()
    }

    private func updateEyeButton() {
        eyeButton?.image = NSImage(systemSymbolName: eyeTrackingActive ? "eye.fill" : "eye", accessibilityDescription: "Eye tracking")
        eyeButton?.contentTintColor = eyeTrackingActive ? .systemTeal : Theme.secondary
        eyeButton?.toolTip = eyeTrackingActive ? "Eye tracking on. Click to pause." : "Start eye tracking and calibrate the camera"
    }

    private func beginEyeCalibration() {
        eyeCalibrationIndex = 0
        eyeCalibrationSamples.removeAll()
        let overlay = EyeCalibrationView(frame: view.bounds)
        overlay.target = eyeCalibrationTargets[0]
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        eyeCalibrationView = overlay
        eyeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.eyeCalibrationView != nil, event.window === self.view.window else { return event }
            if event.keyCode == 49 {
                self.captureEyeCalibrationPoint()
                return nil
            }
            if event.keyCode == 53 {
                self.stopEyeTracking()
                return nil
            }
            return event
        }
    }

    private func endEyeCalibration() {
        if let eyeKeyMonitor { NSEvent.removeMonitor(eyeKeyMonitor) }
        eyeKeyMonitor = nil
        eyeCalibrationView?.removeFromSuperview()
        eyeCalibrationView = nil
    }

    private func captureEyeCalibrationPoint() {
        let now = ProcessInfo.processInfo.systemUptime
        let recent = recentEyeFeatures.filter { now - $0.time < 0.35 }
        guard !recent.isEmpty else {
            eyeCalibrationView?.message = "Face not detected. Keep both eyes visible."
            return
        }
        let average = (0..<5).map { index in
            recent.reduce(0.0) { $0 + $1.values[index] } / Double(recent.count)
        }
        eyeCalibrationSamples.append((average, eyeCalibrationTargets[eyeCalibrationIndex]))
        eyeCalibrationIndex += 1
        if eyeCalibrationIndex == eyeCalibrationTargets.count {
            guard let model = EyeCalibrationModel(samples: eyeCalibrationSamples) else {
                stopEyeTracking()
                showVoiceFeedback("Eye calibration failed. Try again.")
                return
            }
            eyeCalibration = model
            endEyeCalibration()
            showVoiceFeedback("Eye tracking ready")
        } else {
            eyeCalibrationView?.step = eyeCalibrationIndex + 1
            eyeCalibrationView?.target = eyeCalibrationTargets[eyeCalibrationIndex]
            eyeCalibrationView?.message = "Press Escape to cancel"
        }
    }

    private func handleEyeSample(_ features: [Double]?) {
        guard eyeTrackingActive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let features {
            recentEyeFeatures.append((now, features))
            recentEyeFeatures.removeAll { now - $0.time > 0.4 }
        } else {
            recentEyeFeatures.removeAll()
        }
        guard eyeCalibrationView == nil, let features, let point = eyeCalibration?.point(for: features) else {
            gazePoint = nil
            gazeMarker.isHidden = true
            return
        }
        let measured = CGPoint(x: point.x * view.bounds.width, y: point.y * view.bounds.height)
        if let prior = gazePoint {
            gazePoint = CGPoint(x: prior.x * 0.7 + measured.x * 0.3,
                                y: prior.y * 0.7 + measured.y * 0.3)
        } else {
            gazePoint = measured
        }
        if let gazePoint {
            gazeMarker.frame.origin = CGPoint(x: gazePoint.x - 10, y: gazePoint.y - 10)
            gazeMarker.isHidden = false
        }
    }

    @objc func showVoiceCommandsReference() {
        VoiceCommandsWindowController.shared.show()
    }

    private func updateMicButton() {
        let isListening = VoiceCommandManager.shared.isListening
        micButton?.image = NSImage(systemSymbolName: isListening ? "mic.fill" : "mic.slash.fill", accessibilityDescription: "Voice Commands")
        micButton?.contentTintColor = isListening ? NSColor.systemGreen : Theme.secondary
        micButton?.toolTip = isListening ? "Listening for voice commands. Speak into your microphone (e.g. 'open my projects'). Click to pause." : "Voice commands paused. Click to listen."
    }

    @objc private func voiceListeningStateChanged(_ notification: Notification) {
        updateMicButton()
    }

    @objc private func voiceFeedbackReceived(_ notification: Notification) {
        if let message = notification.object as? String {
            showVoiceFeedback(message)
        }
    }

    @objc private func voiceLiveTranscriptReceived(_ notification: Notification) {
        if let transcript = notification.object as? String {
            status.stringValue = "🎙️ Hearing: \"\(transcript)\"…"
            micButton?.contentTintColor = NSColor.systemBlue
        }
    }

    func openFolder(_ url: URL) {
        navigate(url)
    }

    func showVoiceFeedback(_ text: String) {
        status.stringValue = "🎙️ \(text)"
        micButton?.contentTintColor = NSColor.systemBlue
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            self.updateMicButton()
            if VoiceCommandManager.shared.isListening {
                self.status.stringValue = "🎙️ Listening… Speak into your microphone (e.g. \"open my projects\")"
            }
        }
    }

    private func findFileIndex(matching rawTarget: String, onlyFolders: Bool = false) -> Int? {
        let target = rawTarget.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        let candidates = visibleEntries.enumerated().filter { !onlyFolders || $0.element.canBrowse }

        // Tier 1: Exact case-insensitive match (full name or without extension)
        if let exact = candidates.first(where: {
            $0.element.name.localizedCaseInsensitiveCompare(target) == .orderedSame ||
            $0.element.url.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveCompare(target) == .orderedSame
        }) {
            return exact.offset
        }
        // Substring match
        if let match = candidates.first(where: { $0.element.name.localizedCaseInsensitiveContains(target) }) {
            return match.offset
        }

        // Tier 2: Alphanumeric-normalized match (handles "blue jay" -> "bluejay", "test cases" -> "Test_Cases", etc.)
        let targetNorm = target.lowercased().filter { $0.isLetter || $0.isNumber }
        if !targetNorm.isEmpty {
            let tier2Matches = candidates.filter { entry in
                let fileNorm = entry.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                return fileNorm.contains(targetNorm)
            }
            if let best = tier2Matches.min(by: { a, b in
                let aNorm = a.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                let bNorm = b.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                let aExact = aNorm == targetNorm || a.element.url.deletingPathExtension().lastPathComponent.lowercased().filter { $0.isLetter || $0.isNumber } == targetNorm
                let bExact = bNorm == targetNorm || b.element.url.deletingPathExtension().lastPathComponent.lowercased().filter { $0.isLetter || $0.isNumber } == targetNorm
                if aExact != bExact { return aExact }
                let aStarts = aNorm.starts(with: targetNorm)
                let bStarts = bNorm.starts(with: targetNorm)
                if aStarts != bStarts { return aStarts }
                return aNorm.count < bNorm.count
            }) {
                return best.offset
            }
        }

        // Tier 3: All words match (handles words spoken with different separators or word orders)
        let words = target.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if words.count > 1 {
            let wordMatches = candidates.filter { entry in
                let fileNorm = entry.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                return words.allSatisfy { fileNorm.contains($0) }
            }
            if let best = wordMatches.min(by: { a, b in
                let aNorm = a.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                let bNorm = b.element.name.lowercased().filter { $0.isLetter || $0.isNumber }
                return aNorm.count < bNorm.count
            }) {
                return best.offset
            }
        }

        return nil
    }

    private func resolveOrdinalIndices(from text: String, position: String? = nil, onlyFolders: Bool = false) -> [Int]? {
        guard !visibleEntries.isEmpty else { return nil }

        let lower = text.lowercased()

        // 1. Identify candidate entry indices
        let wantsFolder = onlyFolders || lower.contains("folder") || lower.contains("directory")
        let wantsFile = !wantsFolder && (lower.contains("file") || lower.contains("document"))

        let candidateIndices: [Int]
        if wantsFolder {
            let folderIndices = visibleEntries.indices.filter { visibleEntries[$0].canBrowse }
            candidateIndices = folderIndices.isEmpty ? Array(visibleEntries.indices) : folderIndices
        } else if wantsFile {
            let fileIndices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse }
            candidateIndices = fileIndices.isEmpty ? Array(visibleEntries.indices) : fileIndices
        } else {
            candidateIndices = Array(visibleEntries.indices)
        }

        guard !candidateIndices.isEmpty else { return nil }

        let wordNumbers: [String: Int] = [
            "one": 1, "won": 1, "two": 2, "to": 2, "too": 2, "three": 3,
            "four": 4, "for": 4, "fore": 4, "five": 5, "six": 6,
            "seven": 7, "eight": 8, "ate": 8, "nine": 9, "ten": 10,
            "eleven": 11, "twelve": 12, "fifteen": 15, "twenty": 20
        ]

        func parseCount(_ str: String) -> Int? {
            if let n = Int(str), n > 0 { return n }
            return wordNumbers[str]
        }

        // 2. Check for "first N" or "top N" (e.g. "first 3", "first three", "first to", "top 5 files")
        let firstNPattern = #"\b(?:first|top)\s+(\d+|one|won|two|to|too|three|four|for|fore|five|six|seven|eight|ate|nine|ten|eleven|twelve)\b"#
        if let firstNRegex = try? NSRegularExpression(pattern: firstNPattern),
           let match = firstNRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let numRange = Range(match.range(at: 1), in: lower),
           let count = parseCount(String(lower[numRange])) {
            let clamped = min(count, candidateIndices.count)
            return Array(candidateIndices.prefix(clamped))
        }

        // 3. Check for "last N" or "bottom N" (e.g. "last 2", "last to", "last three files")
        let lastNPattern = #"\b(?:last|bottom)\s+(\d+|one|won|two|to|too|three|four|for|fore|five|six|seven|eight|ate|nine|ten|eleven|twelve)\b"#
        if let lastNRegex = try? NSRegularExpression(pattern: lastNPattern),
           let match = lastNRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let numRange = Range(match.range(at: 1), in: lower),
           let count = parseCount(String(lower[numRange])) {
            let clamped = min(count, candidateIndices.count)
            return Array(candidateIndices.suffix(clamped))
        }

        // 4. Check for "select N files" / "choose N files"
        let countFilesPattern = #"\b(?:select|choose|delete|copy|remove)\s+(\d+|two|to|too|three|four|for|fore|five|six|seven|eight|ate|nine|ten)\s+(?:files?|items?|folders?)\b"#
        if let countFilesRegex = try? NSRegularExpression(pattern: countFilesPattern),
           let match = countFilesRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let numRange = Range(match.range(at: 1), in: lower),
           let count = parseCount(String(lower[numRange])) {
            let clamped = min(count, candidateIndices.count)
            return Array(candidateIndices.prefix(clamped))
        }

        // 5. Single ordinal fallback
        var targetOrdinal: Int? = nil
        var isLast = false

        if let pos = position {
            switch pos {
            case "first": targetOrdinal = 0
            case "second": targetOrdinal = 1
            case "third": targetOrdinal = 2
            case "fourth": targetOrdinal = 3
            case "fifth": targetOrdinal = 4
            case "last": isLast = true
            default: break
            }
        }

        if targetOrdinal == nil && !isLast {
            if lower.contains("first") || lower.contains("1st") || lower.contains("top") || lower.contains("topmost") {
                targetOrdinal = 0
            } else if lower.contains("second") || lower.contains("2nd") {
                targetOrdinal = 1
            } else if lower.contains("third") || lower.contains("3rd") {
                targetOrdinal = 2
            } else if lower.contains("fourth") || lower.contains("4th") {
                targetOrdinal = 3
            } else if lower.contains("fifth") || lower.contains("5th") {
                targetOrdinal = 4
            } else if lower.contains("sixth") || lower.contains("6th") {
                targetOrdinal = 5
            } else if lower.contains("seventh") || lower.contains("7th") {
                targetOrdinal = 6
            } else if lower.contains("eighth") || lower.contains("8th") {
                targetOrdinal = 7
            } else if lower.contains("ninth") || lower.contains("9th") {
                targetOrdinal = 8
            } else if lower.contains("tenth") || lower.contains("10th") {
                targetOrdinal = 9
            } else if lower.contains("last") || lower.contains("bottom") || lower.contains("bottommost") {
                isLast = true
            }
        }

        if isLast, let lastIndex = candidateIndices.last {
            return [lastIndex]
        } else if let ord = targetOrdinal {
            if ord < candidateIndices.count {
                return [candidateIndices[ord]]
            } else if let lastIndex = candidateIndices.last {
                return [lastIndex]
            }
        }

        return nil
    }

    private func resolveOrdinalIndex(from text: String, position: String? = nil, onlyFolders: Bool = false) -> Int? {
        resolveOrdinalIndices(from: text, position: position, onlyFolders: onlyFolders)?.first
    }

    private func resolveExtensionOrTypeIndices(from text: String) -> (indices: [Int], label: String)? {
        guard !visibleEntries.isEmpty else { return nil }
        let lower = text.lowercased()

        let clean = lower.replacingOccurrences(of: "select all ", with: "")
            .replacingOccurrences(of: "choose all ", with: "")
            .replacingOccurrences(of: "delete all ", with: "")
            .replacingOccurrences(of: "copy all ", with: "")
            .replacingOccurrences(of: "deselect all ", with: "")
            .replacingOccurrences(of: "all ", with: "")
            .trimmingCharacters(in: .punctuationCharacters)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var targetType = clean
        for suffix in [" files", " file", " items", " item", " documents", " document"] {
            if targetType.hasSuffix(suffix) {
                targetType = String(targetType.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        targetType = targetType.replacingOccurrences(of: "dot ", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "."))

        guard !targetType.isEmpty else {
            if lower.contains("all") {
                return (Array(visibleEntries.indices), "all")
            }
            return nil
        }

        if targetType == "folder" || targetType == "folders" || targetType == "directories" || targetType == "directory" {
            let indices = visibleEntries.indices.filter { visibleEntries[$0].canBrowse }
            return (indices, "folder")
        }

        if targetType == "file" || targetType == "files" {
            let indices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse }
            return (indices, "file")
        }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "tiff", "bmp", "ico"]
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "wmv"]
        let audioExts: Set<String> = ["mp3", "m4a", "wav", "flac", "aac", "ogg"]
        let docExts: Set<String> = ["pdf", "docx", "doc", "txt", "rtf", "md", "pages", "numbers", "key", "xlsx", "xls", "csv"]

        if targetType == "image" || targetType == "images" || targetType == "picture" || targetType == "pictures" || targetType == "photo" || targetType == "photos" {
            let indices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse && imageExts.contains(visibleEntries[$0].url.pathExtension.lowercased()) }
            return (indices, "image")
        }

        if targetType == "video" || targetType == "videos" || targetType == "movie" || targetType == "movies" {
            let indices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse && videoExts.contains(visibleEntries[$0].url.pathExtension.lowercased()) }
            return (indices, "video")
        }

        if targetType == "audio" || targetType == "music" || targetType == "sound" || targetType == "song" || targetType == "songs" {
            let indices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse && audioExts.contains(visibleEntries[$0].url.pathExtension.lowercased()) }
            return (indices, "audio")
        }

        if targetType == "document" || targetType == "documents" || targetType == "doc" || targetType == "docs" {
            let indices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse && docExts.contains(visibleEntries[$0].url.pathExtension.lowercased()) }
            return (indices, "document")
        }

        let matchedIndices = visibleEntries.indices.filter {
            let entry = visibleEntries[$0]
            guard !entry.canBrowse else { return false }
            return entry.url.pathExtension.localizedCaseInsensitiveCompare(targetType) == .orderedSame
        }

        if !matchedIndices.isEmpty {
            return (matchedIndices, ".\(targetType)")
        }

        if lower.contains("all") {
            let fallback = visibleEntries.indices.filter {
                let entry = visibleEntries[$0]
                return entry.url.pathExtension.localizedCaseInsensitiveContains(targetType) ||
                       entry.name.localizedCaseInsensitiveContains(targetType)
            }
            if !fallback.isEmpty {
                return (fallback, targetType)
            }
        }

        return nil
    }

    func handleVoiceCommand(_ command: String, originalText: String) -> VoiceCommandResult {
        let lower = command.lowercased().trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)

        if lower != "deselect" && lower != "unselect" {
            pendingDeselectWorkItem?.cancel()
            pendingDeselectWorkItem = nil
        }

        // 0. Active Name Sheet/Dialog interaction (New Folder or Rename modal dialog)
        if let activeAlert = activeNameAlert {
            pendingNewFolderWorkItem?.cancel()
            pendingNewFolderWorkItem = nil

            // Cancel / Dismiss commands
            let isCancel = lower == "cancel" ||
                           lower == "cancel that" ||
                           lower == "escape" ||
                           lower == "close" ||
                           lower == "dismiss" ||
                           lower == "never mind" ||
                           lower == "nevermind" ||
                           lower == "abort" ||
                           lower == "exit" ||
                           lower == "stop" ||
                           lower == "go back" ||
                           lower == "back" ||
                           lower.contains("cancel") ||
                           lower.contains("escape") ||
                           lower.contains("never mind") ||
                           lower.contains("nevermind") ||
                           lower.contains("abort") ||
                           lower.contains("dismiss") ||
                           lower.hasSuffix(" close") ||
                           lower.hasSuffix(" stop") ||
                           lower.hasSuffix(" exit")
            if isCancel {
                view.window?.endSheet(activeAlert.alert.window, returnCode: .alertSecondButtonReturn)
                activeNameAlert = nil
                showVoiceFeedback("Cancelled")
                return .handledAndCycle
            }

            // Confirm / Create / Save commands
            let confirmWords = ["create", "save", "confirm", "rename", "done", "ok", "okay", "enter", "finish", "finished", "submit"]
            if confirmWords.contains(lower) {
                view.window?.endSheet(activeAlert.alert.window, returnCode: .alertFirstButtonReturn)
                activeNameAlert = nil
                return .handledAndCycle
            }
            for word in confirmWords {
                let suffix = " " + word
                if lower.hasSuffix(suffix) {
                    let directName = String(originalText.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
                    if !directName.isEmpty {
                        activeAlert.input.stringValue = directName
                    }
                    view.window?.endSheet(activeAlert.alert.window, returnCode: .alertFirstButtonReturn)
                    activeNameAlert = nil
                    return .handledAndCycle
                }
            }

            // Clear text field
            if lower == "clear" || lower == "clear name" || lower == "clear text" || lower == "erase" || lower == "delete name" {
                activeAlert.input.stringValue = ""
                showVoiceFeedback("Cleared name")
                return .handledAndCycle
            }
            for prefix in ["new folder ", "create folder ", "make folder "] {
                if lower.starts(with: prefix) {
                    let directName = String(originalText.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
                    if !directName.isEmpty {
                        activeAlert.input.stringValue = directName
                        view.window?.endSheet(activeAlert.alert.window, returnCode: .alertFirstButtonReturn)
                        activeNameAlert = nil
                        return .handledAndCycle
                    }
                }
            }
            var newName: String? = nil
            for prefix in ["name it ", "call it ", "set name to ", "set name ", "name "] {
                if lower.starts(with: prefix) {
                    newName = String(originalText.dropFirst(prefix.count))
                    break
                }
            }
            if let name = newName {
                let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
                if !trimmed.isEmpty {
                    activeAlert.input.stringValue = trimmed
                    activeAlert.input.selectText(nil)
                    showVoiceFeedback("Name: \"\(trimmed)\"")
                    return .handledKeepListening
                }
            }
            // If the user speaks any other phrase while the dialog is open, treat it as the folder/file name!
            let trimmed = originalText.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
            if !trimmed.isEmpty {
                activeAlert.input.stringValue = trimmed
                activeAlert.input.selectText(nil)
                showVoiceFeedback("Name: \"\(trimmed)\"")
                return .handledKeepListening
            }
            return .handledKeepListening // While modal is active, swallow other commands to preserve dialog state
        }

        // 1. Navigation History
        if lower == "go back" || lower == "back" {
            if historyIndex > 0 {
                goBack()
                showVoiceFeedback("Went back")
            } else {
                showVoiceFeedback("At start of history")
            }
            return .handledAndCycle
        }
        if lower == "go forward" || lower == "forward" {
            if historyIndex + 1 < history.count {
                goForward()
                showVoiceFeedback("Went forward")
            } else {
                showVoiceFeedback("At end of history")
            }
            return .handledAndCycle
        }
        if lower == "go up" || lower == "parent folder" || lower == "enclosing folder" || lower == "up" {
            if let url = currentURL, url.path != "/" {
                goUp()
                showVoiceFeedback("Enclosing folder")
                return .handledAndCycle
            }
        }
        if lower == "refresh" || lower == "reload" {
            refresh()
            showVoiceFeedback("Refreshed")
            return .handledAndCycle
        }

        // 2. Search / Filter
        if lower == "clear filter" || lower == "reset filter" || lower == "show all" || lower == "clear search" {
            filterField.stringValue = ""
            applyFilter()
            showVoiceFeedback("Filter cleared")
            return .handledAndCycle
        }
        if lower.hasPrefix("filter ") || lower.hasPrefix("search ") || lower.hasPrefix("find ") {
            var query = lower
            for prefix in ["filter ", "search ", "find "] {
                if query.hasPrefix(prefix) {
                    query = String(query.dropFirst(prefix.count))
                    break
                }
            }
            query = query.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !query.isEmpty {
                filterField.stringValue = query
                applyFilter()
                showVoiceFeedback("Filtered: \"\(query)\"")
                return .handledAndCycle
            }
        }

        // 3. Selection
        if lower == "select this" || lower == "select this file" || lower == "select this item" {
            if let window = view.window,
               let sourcePoint = eyeTrackingActive ? gazePoint.map({ table.convert($0, from: view) })
                                                 : Optional(table.convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                let point = sourcePoint
                let row = table.visibleRect.contains(point) ? table.row(at: point) : -1
                if visibleEntries.indices.contains(row) {
                    window.makeFirstResponder(table)
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    updateInspector()
                    showVoiceFeedback("Selected \"\(visibleEntries[row].name)\"")
                    return .handledAndCycle
                }
            }
            showVoiceFeedback(eyeTrackingActive ? "No file at gaze point" : "No file under the pointer")
            return .handledAndCycle
        }

        if lower == "select all" ||
           lower == "select all files" ||
           lower == "select all items" ||
           lower == "select everything" ||
           lower == "select all of them" ||
           lower == "choose all" ||
           lower == "highlight all" ||
           lower == "select all rows" {
            view.window?.makeFirstResponder(table)
            if !visibleEntries.isEmpty {
                table.selectRowIndexes(IndexSet(integersIn: 0..<visibleEntries.count), byExtendingSelection: false)
                updateInspector()
                showVoiceFeedback("Selected all (\(visibleEntries.count) items)")
            } else {
                showVoiceFeedback("No items to select")
            }
            return .handledAndCycle
        }

        // Select all by type/extension (e.g. "select all png", "select all swift", "select all folders")
        if lower.starts(with: "select all ") || lower.starts(with: "choose all ") {
            let prefix = lower.starts(with: "select all ") ? "select all " : "choose all "
            let rawTarget = lower.dropFirst(prefix.count).trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTarget.isEmpty {
                let matchingIndices: [Int]
                if rawTarget == "folders" || rawTarget == "folder" || rawTarget == "directories" {
                    matchingIndices = visibleEntries.indices.filter { visibleEntries[$0].canBrowse }
                } else if rawTarget == "files" {
                    matchingIndices = visibleEntries.indices.filter { !visibleEntries[$0].canBrowse }
                } else {
                    matchingIndices = visibleEntries.indices.filter {
                        let entry = visibleEntries[$0]
                        return entry.url.pathExtension.lowercased() == rawTarget ||
                               entry.name.localizedCaseInsensitiveContains(rawTarget)
                    }
                }
                if !matchingIndices.isEmpty {
                    view.window?.makeFirstResponder(table)
                    table.selectRowIndexes(IndexSet(matchingIndices), byExtendingSelection: false)
                    updateInspector()
                    showVoiceFeedback("Selected \(matchingIndices.count) \(rawTarget) item(s)")
                    return .handledAndCycle
                }
            }
        }

        // Explicit Deselect all: "deselect all", "clear selection", "unselect all"
        if lower == "deselect all" ||
           lower == "clear selection" ||
           lower == "unselect all" {
            pendingDeselectWorkItem?.cancel()
            pendingDeselectWorkItem = nil
            table.deselectAll(nil)
            updateInspector()
            showVoiceFeedback("Deselected all")
            return .handledAndCycle
        }

        // Deselect specific item: "deselect <name>", "unselect <name>", "remove from selection <name>"
        if lower.starts(with: "deselect ") || lower.starts(with: "unselect ") || lower.starts(with: "remove from selection ") {
            pendingDeselectWorkItem?.cancel()
            pendingDeselectWorkItem = nil
            var target = lower
            for prefix in ["deselect ", "unselect ", "remove from selection "] {
                if target.starts(with: prefix) {
                    target = String(target.dropFirst(prefix.count))
                    break
                }
            }
            target = target.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
            if target != "all" {
                if target.contains(" and ") {
                    let parts = target.components(separatedBy: " and ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    var newSelection = table.selectedRowIndexes
                    var deselectedCount = 0
                    for part in parts {
                        if let index = findFileIndex(matching: part) {
                            if newSelection.contains(index) {
                                newSelection.remove(index)
                                deselectedCount += 1
                            }
                        }
                    }
                    if deselectedCount > 0 {
                        table.selectRowIndexes(newSelection, byExtendingSelection: false)
                        updateInspector()
                        showVoiceFeedback("Deselected \(deselectedCount) item(s)")
                        return .handledAndCycle
                    }
                } else if let index = findFileIndex(matching: target) {
                    var newSelection = table.selectedRowIndexes
                    newSelection.remove(index)
                    table.selectRowIndexes(newSelection, byExtendingSelection: false)
                    updateInspector()
                    showVoiceFeedback("Deselected \"\(visibleEntries[index].name)\"")
                    return .handledAndCycle
                }
            }
        }

        // Standalone "deselect" / "unselect":
        // Debounce by 0.5s so if the user is mid-sentence saying "deselect <filename>", we don't prematurely deselect all!
        if lower == "deselect" || lower == "unselect" {
            pendingDeselectWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.table.deselectAll(nil)
                self.updateInspector()
                self.showVoiceFeedback("Deselected all")
                VoiceCommandManager.shared.cycleRecognitionTask()
                self.pendingDeselectWorkItem = nil
            }
            pendingDeselectWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
            return .handledKeepListening
        }

        // Add to selection: "also select <name>", "add <name> to selection", "select <name> also"
        if lower.starts(with: "also select ") || lower.starts(with: "add ") || lower.starts(with: "select also ") {
            var target = lower
            for prefix in ["also select ", "add ", "select also "] {
                if target.starts(with: prefix) {
                    target = String(target.dropFirst(prefix.count))
                    break
                }
            }
            if target.hasSuffix(" to selection") {
                target = String(target.dropLast(" to selection".count))
            }
            target = target.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = findFileIndex(matching: target) {
                view.window?.makeFirstResponder(table)
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: true)
                table.scrollRowToVisible(index)
                updateInspector()
                showVoiceFeedback("Added \"\(visibleEntries[index].name)\" to selection (\(table.selectedRowIndexes.count) selected)")
                return .handledAndCycle
            }
        }

        // Select multiple items with "and" or single item
        if lower.hasPrefix("select ") || lower.hasPrefix("choose ") {
            if let ordinalIndices = resolveOrdinalIndices(from: lower), !ordinalIndices.isEmpty {
                view.window?.makeFirstResponder(table)
                table.selectRowIndexes(IndexSet(ordinalIndices), byExtendingSelection: false)
                if let first = ordinalIndices.first { table.scrollRowToVisible(first) }
                updateInspector()
                if ordinalIndices.count == 1 {
                    showVoiceFeedback("Selected \"\(visibleEntries[ordinalIndices[0]].name)\"")
                } else {
                    showVoiceFeedback("Selected \(ordinalIndices.count) files")
                }
                return .handledAndCycle
            }

            var target = lower
            for prefix in ["select ", "choose "] {
                if target.hasPrefix(prefix) {
                    target = String(target.dropFirst(prefix.count))
                    break
                }
            }
            target = target.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)

            if target.contains(" and ") {
                let parts = target.components(separatedBy: " and ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                var matchedIndices: [Int] = []
                for part in parts {
                    if let index = findFileIndex(matching: part) {
                        matchedIndices.append(index)
                    }
                }
                if !matchedIndices.isEmpty {
                    view.window?.makeFirstResponder(table)
                    table.selectRowIndexes(IndexSet(matchedIndices), byExtendingSelection: false)
                    updateInspector()
                    showVoiceFeedback("Selected \(matchedIndices.count) items")
                    return .handledAndCycle
                }
            }

            if let index = findFileIndex(matching: target) {
                view.window?.makeFirstResponder(table)
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
                updateInspector()
                showVoiceFeedback("Selected \"\(visibleEntries[index].name)\"")
                return .handledAndCycle
            }
        }

        // 4. File Actions
        if lower == "preview" || lower == "quick look" {
            if !selectedURLs.isEmpty {
                toggleQuickLook()
                showVoiceFeedback("Quick Look")
                return .handledAndCycle
            } else {
                showVoiceFeedback("No file selected to preview")
                return .handledAndCycle
            }
        }
        if lower == "close preview" || lower == "dismiss preview" {
            if let panel = controlledPreviewPanel, panel.isVisible {
                panel.orderOut(nil)
                view.window?.makeFirstResponder(table)
                showVoiceFeedback("Preview closed")
                return .handledAndCycle
            }
        }
        if lower == "open" || lower == "open file" || lower == "open selection" {
            if !selectedURLs.isEmpty {
                openSelected()
                showVoiceFeedback("Opened selection")
                return .handledAndCycle
            }
        }

        // Check for direct folder creation with name: "create folder <name>", "new folder <name>", "make folder <name>"
        var directFolderName: String? = nil
        for prefix in ["new folder ", "create folder ", "make folder "] {
            if lower.starts(with: prefix) {
                directFolderName = String(originalText.dropFirst(prefix.count))
                break
            }
        }
        if let rawName = directFolderName {
            pendingNewFolderWorkItem?.cancel()
            pendingNewFolderWorkItem = nil
            let trimmed = rawName.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
            if !trimmed.isEmpty {
                guard let parent = currentURL else { return .handledAndCycle }
                performOperation("Create folder", sources: [parent], revealResult: true, undoKind: .newFolder) {
                    try FileActions.createFolder(in: $0, name: trimmed)
                }
                showVoiceFeedback("Created folder \"\(trimmed)\"")
                return .handledAndCycle
            }
        }

        // Standalone "new folder" / "create folder" / "make folder":
        // Debounce by 0.6s so if the user is mid-sentence saying "create folder test", we don't prematurely open the dialog!
        if lower == "new folder" || lower == "create folder" || lower == "make folder" {
            pendingNewFolderWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.newFolder()
                self.showVoiceFeedback("New Folder")
                VoiceCommandManager.shared.cycleRecognitionTask()
            }
            pendingNewFolderWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: workItem)
            return .handledKeepListening
        }

        if lower.starts(with: "rename to ") {
            let rawName = String(originalText.dropFirst("rename to ".count))
            let trimmed = rawName.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,;\"'").union(.whitespacesAndNewlines))
            if !trimmed.isEmpty, selectedURLs.count == 1 {
                let source = selectedURLs[0]
                performOperation("Rename", sources: [source], undoKind: .rename) {
                    try FileActions.rename($0, to: trimmed)
                }
                showVoiceFeedback("Renamed to \"\(trimmed)\"")
                return .handledAndCycle
            }
        }
        if lower == "rename" || lower == "rename file" || lower == "rename selection" {
            renameSelected()
            showVoiceFeedback("Rename")
            return .handledAndCycle
        }
        if lower == "move to trash" || lower == "trash" || lower == "delete" || lower == "delete selection" || lower.starts(with: "delete ") || lower.starts(with: "trash ") {
            if let ordinalIndices = resolveOrdinalIndices(from: lower), !ordinalIndices.isEmpty {
                view.window?.makeFirstResponder(table)
                table.selectRowIndexes(IndexSet(ordinalIndices), byExtendingSelection: false)
                if let first = ordinalIndices.first { table.scrollRowToVisible(first) }
                updateInspector()
            }
            if !selectedURLs.isEmpty {
                promptDeleteConfirmation(for: selectedURLs)
                return .handledAndCycle
            } else {
                showVoiceFeedback("No file selected to delete")
                return .handledAndCycle
            }
        }
        // Copy file(s): "copy", "copy file", "copy selection", "copy <name>", "copy file <name>"
        if lower == "copy" || lower == "copy file" || lower == "copy selection" || lower.starts(with: "copy ") {
            view.window?.makeFirstResponder(table)
            if let ordinalIndices = resolveOrdinalIndices(from: lower), !ordinalIndices.isEmpty {
                table.selectRowIndexes(IndexSet(ordinalIndices), byExtendingSelection: false)
                if let first = ordinalIndices.first { table.scrollRowToVisible(first) }
                updateInspector()
            } else {
                var target: String? = nil
                for prefix in ["copy file ", "copy "] {
                    if lower.starts(with: prefix) {
                        target = String(lower.dropFirst(prefix.count))
                        break
                    }
                }
                if let targetName = target {
                    let trimmed = targetName.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let index = findFileIndex(matching: trimmed) {
                        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                        table.scrollRowToVisible(index)
                        updateInspector()
                    }
                }
            }
            let urls = selectedURLs
            if !urls.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
                if urls.count == 1 {
                    showVoiceFeedback("Copied \"\(urls[0].lastPathComponent)\"")
                } else {
                    showVoiceFeedback("Copied \(urls.count) item(s)")
                }
                return .handledAndCycle
            } else {
                showVoiceFeedback("No file selected to copy")
                return .handledAndCycle
            }
        }

        // Paste file(s): "paste", "paste file", "paste here", "paste selection"
        if lower == "paste" || lower == "paste file" || lower == "paste here" || lower == "paste selection" {
            guard let destination = currentURL else {
                showVoiceFeedback("No destination folder")
                return .handledAndCycle
            }
            let sources = clipboardURLs
            if !sources.isEmpty {
                performOperation("Paste", sources: sources, revealResult: true) { try FileActions.copy($0, into: destination) }
                if sources.count == 1 {
                    showVoiceFeedback("Pasted \"\(sources[0].lastPathComponent)\"")
                } else {
                    showVoiceFeedback("Pasted \(sources.count) item(s)")
                }
                return .handledAndCycle
            } else {
                showVoiceFeedback("Clipboard is empty")
                return .handledAndCycle
            }
        }

        if lower == "duplicate" || lower == "duplicate selection" {
            if !selectedURLs.isEmpty {
                view.window?.makeFirstResponder(table)
                performOperation("Duplicate", sources: selectedURLs, revealResult: true) {
                    try FileActions.copy($0, into: $0.deletingLastPathComponent())
                }
                showVoiceFeedback("Duplicated \(selectedURLs.count) item(s)")
                return .handledAndCycle
            }
        }

        if lower == "compress" || lower == "zip" || lower == "compress folder" || lower == "zip folder" || lower == "compress selection" || lower == "zip selection" {
            if !selectedURLs.isEmpty {
                view.window?.makeFirstResponder(table)
                compressSelected(nil)
                showVoiceFeedback("Compressing \(selectedURLs.count) item(s)")
                return .handledAndCycle
            } else {
                showVoiceFeedback("No file or folder selected to compress")
                return .handledAndCycle
            }
        }

        // 5. View & Sorting
        if lower == "show hidden files" || lower == "hide hidden files" || lower == "toggle hidden files" || lower == "hidden files" {
            toggleHidden()
            showVoiceFeedback(showHidden ? "Hidden files shown" : "Hidden files hidden")
            return .handledAndCycle
        }
        if lower == "sort by name" {
            sort = .name; ascending = true; table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]; refresh()
            showVoiceFeedback("Sorted by name")
            return .handledAndCycle
        }
        if lower == "sort by date" || lower == "sort by modified" {
            sort = .modified; ascending = false; table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: false)]; refresh()
            showVoiceFeedback("Sorted by date")
            return .handledAndCycle
        }
        if lower == "sort by size" {
            sort = .size; ascending = false; table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]; refresh()
            showVoiceFeedback("Sorted by size")
            return .handledAndCycle
        }

        // 6. Tabs & Window
        if lower == "new tab" {
            (NSApp.delegate as? AppDelegate)?.newTab(nil)
            showVoiceFeedback("New Tab")
            return .handledAndCycle
        }
        if lower == "next tab" {
            view.window?.selectNextTab(nil)
            showVoiceFeedback("Next Tab")
            return .handledAndCycle
        }
        if lower == "previous tab" {
            view.window?.selectPreviousTab(nil)
            showVoiceFeedback("Previous Tab")
            return .handledAndCycle
        }
        if lower == "close tab" {
            view.window?.performClose(nil)
            showVoiceFeedback("Closed Tab")
            return .handledAndCycle
        }

        // 7. Dynamic Subfolder Opening (e.g. "open AndroidApp", "open Game", "open 3DModel")
        if lower.hasPrefix("open ") || lower.hasPrefix("go to ") {
            var target = lower
            for prefix in ["open ", "go to "] {
                if target.hasPrefix(prefix) {
                    target = String(target.dropFirst(prefix.count))
                    break
                }
            }
            target = target.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespacesAndNewlines)

            // Check visible subfolders
            if let index = findFileIndex(matching: target, onlyFolders: true) {
                let entry = visibleEntries[index]
                navigate(entry.url)
                showVoiceFeedback("Opened \(entry.name)")
                return .handledAndCycle
            }
        }

        // 8. Help & Commands Reference
        if lower == "help" || lower == "show commands" || lower == "voice commands" || lower == "command list" || lower == "commands" || lower == "what can i say" {
            showVoiceCommandsReference()
            showVoiceFeedback("Voice Commands Reference")
            return .handledAndCycle
        }

        return .notHandled
    }
    @objc func openSelected() {
        if view.window?.firstResponder === tree,
           let node = tree.item(atRow: tree.selectedRow) as? FolderNode, let url = node.url { navigate(url); return }
        guard !selectedURLs.isEmpty else { return }
        if selectedURLs.count == 1, let entry = visibleEntries.first(where: { $0.url == selectedURLs[0] }), entry.canBrowse {
            navigate(entry.url)
        } else { selectedURLs.forEach { NSWorkspace.shared.open($0) } }
    }

    private var selectedURLs: [URL] {
        table.selectedRowIndexes.compactMap { visibleEntries.indices.contains($0) ? visibleEntries[$0].url : nil }
    }

    @objc func toggleQuickLook() {
        if let panel = controlledPreviewPanel, panel.isVisible {
            panel.orderOut(nil)
            view.window?.makeFirstResponder(table)
            return
        }
        guard !selectedURLs.isEmpty, view.window?.attachedSheet == nil else { return }
        previewURLs = selectedURLs
        view.window?.makeFirstResponder(table)
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.makeKeyAndOrderFront(nil)
        if controlledPreviewPanel === panel {
            panel.reloadData(); panel.currentPreviewItemIndex = 0
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        view.window != nil && !previewURLs.isEmpty
    }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        controlledPreviewPanel = panel
        panel.dataSource = self; panel.delegate = self
        panel.reloadData()
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil; panel.delegate = nil
        controlledPreviewPanel = nil
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURLs.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard previewURLs.indices.contains(index) else { return nil }
        return previewURLs[index] as NSURL
    }
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        if event.keyCode == 49 || event.keyCode == 53 {
            if !event.isARepeat { panel.orderOut(nil); view.window?.makeFirstResponder(table) }
            return true
        }
        if event.keyCode == 125 || event.keyCode == 126 { table.keyDown(with: event); return true }
        return false
    }
    private func updateQuickLookSelection() {
        guard let panel = controlledPreviewPanel, panel.isVisible else { return }
        let urls = selectedURLs
        guard !urls.isEmpty else { panel.orderOut(nil); return }
        guard urls != previewURLs else { return }
        previewURLs = urls; panel.reloadData(); panel.currentPreviewItemIndex = 0
    }
    private var clipboardURLs: [URL] {
        (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func menuItem(_ menu: NSMenu, _ title: String, _ action: Selector, object: Any? = nil) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self; item.representedObject = object
    }
    private func folderMenu() -> NSMenu {
        let menu = NSMenu()
        menuItem(menu, "New Folder…", #selector(newFolder))
        menuItem(menu, "Paste", #selector(paste(_:)))
        menuItem(menu, "Move Items Here", #selector(moveHere(_:)))
        menu.addItem(.separator())
        menuItem(menu, "Refresh", #selector(refresh))
        menuItem(menu, "Show / Hide Hidden Files", #selector(toggleHidden))
        return menu
    }
    private func fileMenu() -> NSMenu {
        guard !selectedURLs.isEmpty else { return folderMenu() }
        let menu = NSMenu()
        menuItem(menu, "Open", #selector(openSelected))
        let openWithItem = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        openWithItem.submenu = makeOpenWithMenu(); menu.addItem(openWithItem)
        menuItem(menu, "Quick Look", #selector(toggleQuickLook))
        menuItem(menu, "Share…", #selector(shareSelected(_:)))
        let chatsItem = NSMenuItem(title: "Saved Chats", action: nil, keyEquivalent: "")
        chatsItem.submenu = makeSavedChatsMenu(); menu.addItem(chatsItem)
        menuItem(menu, "Open WhatsApp", #selector(openWhatsApp(_:)))
        menuItem(menu, "Open Discord", #selector(openDiscord(_:)))
        menuItem(menu, "Rename…", #selector(renameSelected))
        if selectedURLs.count == 1 {
            menuItem(menu, "Compress “\(selectedURLs[0].lastPathComponent)”", #selector(compressSelected(_:)))
        } else {
            menuItem(menu, "Compress \(selectedURLs.count) Items", #selector(compressSelected(_:)))
        }
        menuItem(menu, "Copy", #selector(copy(_:)))
        menuItem(menu, "Duplicate", #selector(duplicateSelected(_:)))
        menuItem(menu, "Copy Path", #selector(copyPath(_:)), object: selectedURLs)
        menuItem(menu, "Reveal in Finder", #selector(revealInFinder(_:)), object: selectedURLs)
        menu.addItem(.separator())
        menuItem(menu, "Move to Trash", #selector(trashSelected))
        menu.addItem(.separator())
        menuItem(menu, "New Folder…", #selector(newFolder))
        menuItem(menu, "Paste", #selector(paste(_:)))
        menuItem(menu, "Move Items Here", #selector(moveHere(_:)))
        return menu
    }
    private func sidebarMenu(row: Int) -> NSMenu {
        guard let node = tree.item(atRow: row) as? FolderNode, let url = node.url else { return folderMenu() }
        let menu = NSMenu()
        menuItem(menu, "Open Folder", #selector(openSidebarFolder(_:)), object: url)
        menuItem(menu, "Compress Folder", #selector(compressSidebarFolder(_:)), object: url)
        menuItem(menu, "Copy Path", #selector(copyPath(_:)), object: [url])
        menuItem(menu, "Reveal in Finder", #selector(revealInFinder(_:)), object: [url])
        return menu
    }
    @objc private func openSidebarFolder(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { navigate(url) } }
    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let urls = sender.representedObject as? [URL] else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
    }
    @objc private func revealInFinder(_ sender: NSMenuItem) {
        if let urls = sender.representedObject as? [URL] { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
    private var savedChats: [SavedChat] {
        guard let data = UserDefaults.standard.data(forKey: "sharing.savedChats"),
              let chats = try? JSONDecoder().decode([SavedChat].self, from: data) else { return [] }
        return chats
    }
    private func storeChats(_ chats: [SavedChat]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(chats), forKey: "sharing.savedChats")
    }
    private struct OpenWithRequest {
        let urls: [URL]
        let appURL: URL
        let appName: String
    }
    private func makeOpenWithMenu(popup: Bool = false) -> NSMenu {
        let menu = NSMenu(title: popup ? "Open With Popup" : "Open With")
        menu.delegate = self
        if popup { menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "") }
        return menu
    }
    private func appDisplayName(for appURL: URL) -> String {
        let displayName = FileManager.default.displayName(atPath: appURL.path)
        if displayName.hasSuffix(".app") { return String(displayName.dropLast(4)) }
        return displayName.isEmpty ? appURL.deletingPathExtension().lastPathComponent : displayName
    }
    private func openWithApps(for urls: [URL]) -> [OpenWithApp] {
        let candidates = urls.map { NSWorkspace.shared.urlsForApplications(toOpen: $0) }
        let defaults = urls.map { NSWorkspace.shared.urlForApplication(toOpen: $0) }
        return OpenWith.orderedApps(
            candidatesByFile: candidates,
            defaultAppByFile: defaults,
            nameForApp: { appDisplayName(for: $0) },
            versionForApp: { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
        )
    }
    func populateOpenWithMenu(_ menu: NSMenu, popup: Bool = false) {
        menu.removeAllItems()
        if popup { menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "") }
        let urls = selectedURLs
        guard !urls.isEmpty else {
            let empty = menu.addItem(withTitle: "No selection", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            return
        }
        let apps = openWithApps(for: urls)
        if apps.isEmpty {
            let empty = menu.addItem(withTitle: "No compatible apps found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
        } else {
            for (index, app) in apps.enumerated() {
                let item = menu.addItem(withTitle: app.displayTitle, action: #selector(openSelectedWithApp(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = OpenWithRequest(urls: urls, appURL: app.url, appName: app.name)
                if let icon = NSWorkspace.shared.icon(forFile: app.url.path).copy() as? NSImage {
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                }
                if app.isDefault && index == 0 && apps.count > 1 {
                    menu.addItem(.separator())
                }
            }
        }
        menu.addItem(.separator())
        menuItem(menu, "Other…", #selector(chooseAppToOpenSelected(_:)), object: urls)
    }
    @objc private func openSelectedWithApp(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? OpenWithRequest else { return }
        openURLs(request.urls, withAppAt: request.appURL, appName: request.appName)
    }
    @objc private func chooseAppToOpenSelected(_ sender: NSMenuItem) {
        let urls = (sender.representedObject as? [URL]) ?? selectedURLs
        guard !urls.isEmpty, let window = view.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.prompt = "Open"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let appURL = panel.url, let self else { return }
            self.openURLs(urls, withAppAt: appURL, appName: self.appDisplayName(for: appURL))
        }
    }
    private func openURLs(_ urls: [URL], withAppAt appURL: URL, appName: String) {
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { [weak self] _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.status.stringValue = "Couldn’t open with \(appName)"
                    guard let window = self.view.window, window.attachedSheet == nil else { return }
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t open with \(appName)"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                } else {
                    let target = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
                    self.status.stringValue = "Opened \(target) with \(appName)"
                }
            }
        }
    }
    private func makeSavedChatsMenu(popup: Bool = false) -> NSMenu {
        let menu = NSMenu(title: popup ? "Saved Chats Popup" : "Saved Chats")
        menu.delegate = self; menuNeedsUpdate(menu)
        return menu
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Open With" || menu.title == "Open With Popup" {
            populateOpenWithMenu(menu, popup: menu.title == "Open With Popup")
            return
        }
        guard menu.title == "Saved Chats" || menu.title == "Saved Chats Popup" else { return }
        menu.removeAllItems()
        if menu.title == "Saved Chats Popup" { menu.addItem(withTitle: "Saved Chats", action: nil, keyEquivalent: "") }
        let chats = savedChats
        for chat in chats { menuItem(menu, "\(chat.name) · \(chat.service.rawValue)", #selector(openSavedChat(_:)), object: chat.id.uuidString) }
        if chats.isEmpty {
            let empty = menu.addItem(withTitle: "No saved chats yet", action: nil, keyEquivalent: ""); empty.isEnabled = false
        }
        menu.addItem(.separator())
        menuItem(menu, "Add Chat…", #selector(addSavedChat(_:)))
        if !chats.isEmpty {
            let remove = NSMenuItem(title: "Remove Chat", action: nil, keyEquivalent: ""), submenu = NSMenu()
            for chat in chats { menuItem(submenu, "\(chat.name) · \(chat.service.rawValue)", #selector(removeSavedChat(_:)), object: chat.id.uuidString) }
            remove.submenu = submenu; menu.addItem(remove)
        }
        menu.addItem(.separator())
        menuItem(menu, "Open WhatsApp", #selector(openWhatsApp(_:)))
        menuItem(menu, "Open Discord", #selector(openDiscord(_:)))
    }
    @objc private func addSavedChat(_ sender: Any?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert(); alert.messageText = "Add Saved Chat"
        let instructions = "WhatsApp: enter a phone number with country code. Discord: paste a channel link or Copy Message Link from a conversation."
        alert.informativeText = instructions
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 118))
        let name = NSTextField(frame: NSRect(x: 0, y: 88, width: 380, height: 24))
        name.placeholderString = "Chat name"; name.setAccessibilityLabel("Chat name")
        let service = NSPopUpButton(frame: NSRect(x: 0, y: 46, width: 180, height: 30))
        service.addItems(withTitles: ["WhatsApp", "Discord"]); service.setAccessibilityLabel("Chat app")
        let destination = NSTextField(frame: NSRect(x: 0, y: 8, width: 380, height: 24))
        destination.placeholderString = "Phone number or Discord conversation link"
        destination.setAccessibilityLabel("Phone number or Discord conversation link")
        [name, service, destination].forEach { form.addSubview($0) }
        alert.accessoryView = form; alert.window.initialFirstResponder = name
        Task {
            while await alert.beginSheetModal(for: window) == .alertFirstButtonReturn {
                do {
                    let chat = try SavedChat(name: name.stringValue, service: service.indexOfSelectedItem == 0 ? .whatsapp : .discord, destination: destination.stringValue)
                    try self.storeChats(self.savedChats + [chat])
                    self.status.stringValue = "Saved \(chat.name). Open it from Saved Chats."
                    break
                } catch { alert.informativeText = error.localizedDescription + "\n\n" + instructions }
            }
        }
    }
    @objc private func removeSavedChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do { try storeChats(savedChats.filter { $0.id.uuidString != id }) }
        catch { status.stringValue = "Couldn’t remove chat: \(error.localizedDescription)" }
    }
    @objc private func openSavedChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let chat = savedChats.first(where: { $0.id.uuidString == id }) else { return }
        do {
            let link = try chat.link()
            guard NSWorkspace.shared.open(link) else { throw CocoaError(.fileReadUnknown) }
            status.stringValue = "Opened \(chat.name). Drag files into the conversation when ready."
        } catch {
            guard let window = view.window, window.attachedSheet == nil else { return }
            let alert = NSAlert(); alert.messageText = "Couldn’t open saved chat"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window, completionHandler: nil)
        }
    }
    @objc func openWhatsApp(_ sender: Any?) { openChatApp("WhatsApp", identifier: "net.whatsapp.WhatsApp") }
    @objc func openDiscord(_ sender: Any?) { openChatApp("Discord", identifier: "com.hnc.Discord") }
    private func openChatApp(_ name: String, identifier: String) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
            let alert = NSAlert(); alert.messageText = "\(name) isn’t installed"
            alert.informativeText = "Install the macOS app to use this shortcut."
            alert.beginSheetModal(for: window, completionHandler: nil)
            return
        }
        Task {
            do {
                let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
                self.status.stringValue = "Choose a chat in \(name), then drag your files into it."
            } catch {
                let alert = NSAlert(); alert.messageText = "Couldn’t open \(name)"
                alert.informativeText = error.localizedDescription
                if window.attachedSheet == nil { alert.beginSheetModal(for: window, completionHandler: nil) }
            }
        }
    }
    @objc func shareSelected(_ sender: Any?) {
        let urls = selectedURLs
        guard !urls.isEmpty, !operationInProgress, view.window?.attachedSheet == nil else { return }
        let picker = NSSharingServicePicker(items: urls)
        sharingPicker = picker
        if let button = sender as? NSButton {
            picker.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else {
            let rowRect = table.rect(ofRow: table.selectedRow).intersection(table.visibleRect)
            let anchor = rowRect.isEmpty ? NSRect(x: table.visibleRect.minX + 16, y: table.visibleRect.minY + 16, width: 1, height: 1) : rowRect
            picker.show(relativeTo: anchor, of: table, preferredEdge: .maxY)
        }
    }
    @objc func copy(_ sender: Any?) {
        let urls = copyURLs
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
    }
    private var copyURLs: [URL] {
        if view.window?.firstResponder === tree {
            return (tree.item(atRow: tree.selectedRow) as? FolderNode)?.url.map { [$0] } ?? []
        }
        return selectedURLs
    }
    @objc func paste(_ sender: Any?) {
        guard let destination = currentURL, !operationInProgress else { return }
        let sources = clipboardURLs
        guard !sources.isEmpty else { return }
        performOperation("Copy", sources: sources) { try FileActions.copy($0, into: destination) }
    }

    @objc func duplicateSelected(_ sender: Any?) {
        guard !operationInProgress, view.window?.attachedSheet == nil,
              view.window?.firstResponder === table, !selectedURLs.isEmpty else { return }
        performOperation("Duplicate", sources: selectedURLs, revealResult: true) {
            try FileActions.copy($0, into: $0.deletingLastPathComponent())
        }
    }

    @objc func compressSelected(_ sender: Any?) {
        guard !operationInProgress, view.window?.attachedSheet == nil,
              view.window?.firstResponder === table, !selectedURLs.isEmpty else { return }
        let sources = selectedURLs
        guard let parent = currentURL else { return }

        if sources.count == 1 {
            let single = sources[0]
            performOperation("Compress", sources: [single], revealResult: true) {
                try FileActions.zip($0, into: parent)
            }
        } else {
            operationInProgress = true
            status.stringValue = "Compressing \(sources.count) items…"
            let originalFolder = currentURL
            Task {
                let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                    Result { try FileActions.zip(sources, into: parent) }
                }.value
                self.operationInProgress = false
                switch result {
                case .success(let zipURL):
                    if self.currentURL == originalFolder, let originalFolder {
                        self.navigate(originalFolder, addHistory: false, selecting: zipURL)
                    }
                    self.status.stringValue = "Created \(zipURL.lastPathComponent)"
                case .failure(let error):
                    if let window = self.view.window {
                        let alert = NSAlert()
                        alert.messageText = "Compress failed"
                        alert.informativeText = error.localizedDescription
                        alert.beginSheetModal(for: window, completionHandler: nil)
                    }
                }
            }
        }
    }

    @objc private func compressSidebarFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, !operationInProgress else { return }
        let parent = url.deletingLastPathComponent()
        let originalFolder = currentURL
        operationInProgress = true
        status.stringValue = "Compressing \(url.lastPathComponent)…"
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                Result { try FileActions.zip(url, into: parent) }
            }.value
            self.operationInProgress = false
            switch result {
            case .success(let zipURL):
                if self.currentURL == originalFolder, let originalFolder {
                    self.navigate(originalFolder, addHistory: false, selecting: zipURL)
                }
                self.status.stringValue = "Created \(zipURL.lastPathComponent)"
            case .failure(let error):
                if let window = self.view.window {
                    let alert = NSAlert()
                    alert.messageText = "Compress failed"
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    @objc func moveHere(_ sender: Any?) {
        guard let destination = currentURL else { return }
        moveItems(clipboardURLs, into: destination, clipboardVersion: NSPasteboard.general.changeCount)
    }

    private func moveItems(_ sources: [URL], into destination: URL, clipboardVersion: Int? = nil) {
        guard !sources.isEmpty, !operationInProgress, let window = view.window, window.attachedSheet == nil else { return }
        operationInProgress = true
        Task {
            let conflicts = await Task.detached { FileActions.moveConflicts(sources, into: destination) }.value
            var policy = FileActions.MoveConflict.fail
            if !conflicts.isEmpty {
                let alert = NSAlert(); alert.messageText = "\(conflicts.count) items already exist in \(destination.lastPathComponent)"
                alert.informativeText = "Keep Both gives incoming items new names. Skip leaves conflicting items in their original folders.\n\n" + conflicts.prefix(8).joined(separator: "\n")
                alert.addButton(withTitle: "Keep Both"); alert.addButton(withTitle: "Skip"); alert.addButton(withTitle: "Cancel")
                let response = await alert.beginSheetModal(for: window)
                if response == .alertFirstButtonReturn { policy = .keepBoth }
                else if response == .alertSecondButtonReturn { policy = .skip }
                else { self.operationInProgress = false; return }
            }
            self.operationInProgress = false
            let selectedPolicy = policy
            self.performOperation("Move", sources: sources, revealResult: true, undoKind: .move, completion: { [weak self] moved in
                guard !moved.isEmpty else { return }
                let affectedFolders = moved.map { $0.deletingLastPathComponent() } + [destination]
                self?.secondaryPane?.refreshAfterMove(in: affectedFolders)
                self?.onMovedFiles?(affectedFolders)
                if let clipboardVersion, NSPasteboard.general.changeCount == clipboardVersion {
                    let paths = Set(moved.map { $0.path })
                    let remaining = sources.filter { !paths.contains($0.path) }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects(remaining.map { $0 as NSURL })
                }
            }) { try FileActions.move($0, into: destination, conflict: selectedPolicy) }
        }
    }

    func refreshAfterMove(in folders: [URL]) {
        guard let currentURL, !operationInProgress,
              folders.contains(where: { $0.resolvingSymlinksInPath().path == currentURL.resolvingSymlinksInPath().path }) else { return }
        navigate(currentURL, addHistory: false, preserveViewState: true)
    }

    private func draggedURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func dropOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        guard !operationInProgress, view.window?.attachedSheet == nil, !draggedURLs(info).isEmpty else { return [] }
        let modifiers = NSEvent.modifierFlags
        let wantsMove = !modifiers.contains(.option) && (info.draggingSource is FileTable || modifiers.contains(.command))
        if wantsMove && info.draggingSourceOperationMask.contains(.move) { return .move }
        return info.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }
    private func acceptFiles(_ info: NSDraggingInfo, into destination: URL) -> Bool {
        let operation = dropOperation(info), urls = draggedURLs(info)
        if operation == .move { moveItems(urls, into: destination); return true }
        if operation == .copy {
            performOperation("Copy", sources: urls) { try FileActions.copy($0, into: destination) }
            return true
        }
        return false
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard !operationInProgress, visibleEntries.indices.contains(row) else { return nil }
        return visibleEntries[row].url as NSURL
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard currentURL != nil else { return [] }
        if operation != .on || !visibleEntries.indices.contains(row) || !visibleEntries[row].canBrowse {
            tableView.setDropRow(-1, dropOperation: .on)
        }
        return dropOperation(info)
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation operation: NSTableView.DropOperation) -> Bool {
        let destination = operation == .on && visibleEntries.indices.contains(row) && visibleEntries[row].canBrowse ? visibleEntries[row].url : currentURL
        guard let destination else { return false }
        return acceptFiles(info, into: destination)
    }
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard (item as? FolderNode)?.url != nil else { return [] }
        outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return dropOperation(info)
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let destination = (item as? FolderNode)?.url else { return false }
        return acceptFiles(info, into: destination)
    }
    private func requestName(title: String, initial: String, accept: String, completion: @escaping (String) -> Void) {
        guard let window = view.window, window.attachedSheet == nil, !operationInProgress else { return }
        let alert = NSAlert(); alert.messageText = title
        alert.addButton(withTitle: accept); alert.addButton(withTitle: "Cancel")
        let input = NSTextField(string: initial); input.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = input; alert.window.initialFirstResponder = input
        activeNameAlert = (alert, input, completion)
        VoiceCommandManager.shared.cycleRecognitionTask()
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.activeNameAlert = nil
            VoiceCommandManager.shared.cycleRecognitionTask()
            if response == .alertFirstButtonReturn { completion(input.stringValue) }
        }
        input.selectText(nil)
    }
    @objc func newFolder() {
        guard let parent = currentURL else { return }
        var name = "untitled folder", suffix = 2
        let names = Set(entries.map(\.name))
        while names.contains(name) { name = "untitled folder \(suffix)"; suffix += 1 }
        requestName(title: "New Folder", initial: name, accept: "Create") { [weak self] name in
            self?.performOperation("Create folder", sources: [parent], revealResult: true, undoKind: .newFolder) { try FileActions.createFolder(in: $0, name: name) }
        }
    }
    @objc func renameSelected() {
        guard selectedURLs.count == 1, view.window?.firstResponder === table else { return }
        let source = selectedURLs[0]
        requestName(title: "Rename", initial: source.lastPathComponent, accept: "Rename") { [weak self] name in
            self?.performOperation("Rename", sources: [source], undoKind: .rename) { try FileActions.rename($0, to: name) }
        }
    }
    private func promptDeleteConfirmation(for urls: [URL]) {
        guard let window = view.window, window.attachedSheet == nil, !operationInProgress else { return }
        let alert = NSAlert()
        if urls.count == 1 {
            let name = urls[0].lastPathComponent
            alert.messageText = "Move \"\(name)\" to Trash?"
            alert.informativeText = "Are you sure you want to delete this file? (Say \"confirm\" or \"cancel\")"
        } else {
            alert.messageText = "Move \(urls.count) items to Trash?"
            alert.informativeText = "Are you sure you want to delete these \(urls.count) items? (Say \"confirm\" or \"cancel\")"
        }
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        activeConfirmAlert = (
            alert: alert,
            onConfirm: { [weak self] in
                guard let self = self else { return }
                self.performOperation("Move to Trash", sources: urls, playTrashSound: true, undoKind: .trash) { try FileUndo.trash($0) }
                self.showVoiceFeedback("Moved to Trash")
            },
            onCancel: { [weak self] in
                self?.showVoiceFeedback("Cancelled")
            }
        )

        VoiceCommandManager.shared.cycleRecognitionTask()
        alert.beginSheetModal(for: window) { [weak self] response in

            guard let self = self else { return }
            let confirmHandler = self.activeConfirmAlert?.onConfirm
            let cancelHandler = self.activeConfirmAlert?.onCancel
            self.activeConfirmAlert = nil
            VoiceCommandManager.shared.cycleRecognitionTask()
            if response == .alertFirstButtonReturn {
                confirmHandler?()
            } else {
                cancelHandler?()
            }
        }
    }

    @objc func trashSelected() {
        guard view.window?.firstResponder === table, !selectedURLs.isEmpty else { return }
        promptDeleteConfirmation(for: selectedURLs)
    }
    private func performOperation(_ title: String, sources: [URL], revealResult: Bool = false, playTrashSound: Bool = false, undoKind: FileUndo.Kind? = nil, completion: (([URL]) -> Void)? = nil, action: @escaping @Sendable (URL) throws -> URL) {
        guard !operationInProgress else { return }
        operationInProgress = true; status.stringValue = "\(title)…"
        let originalFolder = currentURL
        Task {
            let (failures, resultURL, undoRecords, warnings, movedSources) = await Task.detached(priority: .userInitiated) {
                var resultURL: URL?
                var undoRecords: [FileUndo.Record] = []
                var warnings: [String] = []
                var movedSources: [URL] = []
                let failures = sources.compactMap { url -> String? in
                    do {
                        let preparation = try undoKind.map { try FileUndo.Preparation(kind: $0, source: url) }
                        let result = try action(url)
                        if undoKind == .move && result.resolvingSymlinksInPath().path != url.resolvingSymlinksInPath().path { movedSources.append(url) }
                        if revealResult { resultURL = result }
                        if let preparation {
                            do { if let record = try preparation.record(result: result) { undoRecords.append(record) } }
                            catch { warnings.append("\(url.lastPathComponent): completed, but Undo is unavailable. \(error.localizedDescription)") }
                        }
                        return nil
                    }
                    catch FileUndo.UndoError.missingTrashLocation {
                        warnings.append("\(url.lastPathComponent): \(FileUndo.UndoError.missingTrashLocation.localizedDescription)")
                        return nil
                    }
                    catch { return "\(url.lastPathComponent): \(error.localizedDescription)" }
                }
                return (failures, resultURL, undoRecords, warnings, movedSources)
            }.value
            self.operationInProgress = false
            if !undoRecords.isEmpty { self.fileUndoHistory.append((title, undoRecords)) }
            if playTrashSound && failures.isEmpty { self.trashSound?.play() }
            if self.currentURL == originalFolder, let originalFolder {
                self.navigate(originalFolder, addHistory: false, selecting: resultURL)
            }
            completion?(movedSources)
            if !failures.isEmpty || !warnings.isEmpty, let window = self.view.window {
                let alert = NSAlert()
                alert.messageText = failures.isEmpty ? "\(title) completed with limited Undo" : "\(title): \(failures.count) of \(sources.count) items failed"
                alert.informativeText = (failures + warnings).joined(separator: "\n\n") + (["Copy", "Duplicate"].contains(title) ? "\n\nAn interrupted copy may leave an incomplete destination. Source files are unchanged." : "")
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    @objc func undo(_ sender: Any?) {
        guard !operationInProgress, view.window?.attachedSheet == nil, let batch = fileUndoHistory.last else { return }
        operationInProgress = true; status.stringValue = "Undo \(batch.title)…"
        let folder = currentURL
        Task {
            let (remaining, failures, restored) = await Task.detached(priority: .userInitiated) {
                var remaining: [FileUndo.Record] = [], failures: [String] = []
                var restored: URL?
                for record in batch.records.reversed() {
                    do { if let url = try record.undo() { restored = url } }
                    catch { remaining.append(record); failures.append("\(record.item.lastPathComponent): \(error.localizedDescription)") }
                }
                return (Array(remaining.reversed()), failures, restored)
            }.value
            self.fileUndoHistory.removeLast()
            if !remaining.isEmpty { self.fileUndoHistory.append((batch.title, remaining)) }
            self.operationInProgress = false
            if self.currentURL == folder, let folder { self.navigate(folder, addHistory: false, selecting: restored) }
            if batch.title == "Move" {
                let affectedFolders = batch.records.flatMap { $0.affectedFolders }
                self.secondaryPane?.refreshAfterMove(in: affectedFolders)
                self.onMovedFiles?(affectedFolders)
            }
            if !failures.isEmpty, let window = self.view.window {
                let alert = NSAlert(); alert.messageText = "Undo \(batch.title): \(failures.count) of \(batch.records.count) items could not be undone"
                alert.informativeText = failures.joined(separator: "\n\n") + "\n\nThese items remain in Undo history so you can retry after resolving the issue."
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let action = menuItem.action
        let available = !operationInProgress && view.window?.attachedSheet == nil
        if action == #selector(shareSelected(_:)) { return available && !selectedURLs.isEmpty }
        if action == #selector(undo(_:)) {
            menuItem.title = fileUndoHistory.last.map { "Undo \($0.title)" } ?? "Undo"
            return available && !fileUndoHistory.isEmpty
        }
        if action == #selector(newFolder) { return available && currentURL != nil }
        if action == #selector(paste(_:)) { return available && currentURL != nil && !clipboardURLs.isEmpty }
        if action == #selector(moveHere(_:)) { return available && currentURL != nil && !clipboardURLs.isEmpty }
        if action == #selector(renameSelected) { return available && view.window?.firstResponder === table && selectedURLs.count == 1 }
        if action == #selector(compressSelected(_:)) {
            if selectedURLs.count == 1 {
                menuItem.title = "Compress “\(selectedURLs[0].lastPathComponent)”"
            } else if selectedURLs.count > 1 {
                menuItem.title = "Compress \(selectedURLs.count) Items"
            } else {
                menuItem.title = "Compress"
            }
            return available && view.window?.firstResponder === table && !selectedURLs.isEmpty
        }
        if action == #selector(trashSelected) { return available && view.window?.firstResponder === table && !selectedURLs.isEmpty }
        if action == #selector(duplicateSelected(_:)) { return available && view.window?.firstResponder === table && !selectedURLs.isEmpty }
        if action == #selector(copy(_:)) { return !copyURLs.isEmpty }
        if action == #selector(toggleQuickLook) { return view.window?.attachedSheet == nil && !selectedURLs.isEmpty }
        if action == #selector(openSelectedWithApp(_:)) || action == #selector(chooseAppToOpenSelected(_:)) {
            return available && !selectedURLs.isEmpty
        }
        if action == #selector(openSelected) {
            if view.window?.firstResponder === tree { return (tree.item(atRow: tree.selectedRow) as? FolderNode)?.url != nil }
            return !selectedURLs.isEmpty
        }
        if action == #selector(goBack) { return historyIndex > 0 }
        if action == #selector(goForward) { return historyIndex + 1 < history.count }
        if action == #selector(goUp) { return currentURL != nil && currentURL?.path != "/" }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleEntries.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SelectionRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = visibleEntries[row], key = tableColumn?.identifier.rawValue ?? "name"
        let identifier = NSUserInterfaceItemIdentifier(key)
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = identifier
            let text = label("", size: 13, secondary: key != "name"); text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text); cell.textField = text
            var leading = cell.leadingAnchor
            if key == "name" {
                let icon = NSImageView(); icon.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(icon); cell.imageView = icon
                NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 22), icon.heightAnchor.constraint(equalToConstant: 22)])
                leading = icon.trailingAnchor
            }
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: leading, constant: 12),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8), text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        }
        cell.textField?.stringValue = key == "name" ? entry.name : key == "modified" ? formatDate(entry.modified) : sizeText(for: entry)
        if key == "name" { cell.imageView?.image = NSWorkspace.shared.icon(forFile: entry.url.path) }
        cell.toolTip = entry.url.path
        if key == "size", entry.isDirectory && !entry.isSymbolicLink {
            cell.toolTip = "\(sizeText(for: entry)). Total file sizes, including hidden files and packages. Symbolic links are excluded. ≥ means some contents could not be read. Refresh to recalculate."
        }
        return cell
    }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key, let value = FileSort(rawValue: key) else { return }
        sort = value; ascending = descriptor.ascending; applyFilter()
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateInspector() }
    private func formatDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
    private func updateInspector() {
        updateQuickLookSelection()
        let count = table.selectedRowIndexes.count
        shareButton.isEnabled = count > 0 && !operationInProgress
        openWithButton.isEnabled = count > 0 && !operationInProgress
        status.stringValue = "\(visibleEntries.count) items\(count > 0 ? "  ·  \(count) selected" : "")\(showHidden ? "  ·  Hidden files shown" : "")"
        guard count == 1, visibleEntries.indices.contains(table.selectedRow) else {
            inspectorName.stringValue = count > 1 ? "\(count) items selected" : "Select a file"
            inspectorType.stringValue = ""; inspectorDetails.stringValue = ""; previewIcon.image = nil; openButton.isEnabled = false; return
        }
        let item = visibleEntries[table.selectedRow]
        inspectorName.stringValue = item.name
        inspectorType.stringValue = item.canBrowse ? "Folder · \(sizeText(for: item))" : "\(item.url.pathExtension.uppercased()) file · \(sizeText(for: item))"
        inspectorDetails.stringValue = "Modified\n\(formatDate(item.modified))\n\nCreated\n\(formatDate(item.created))\n\nLocation\n\(item.url.deletingLastPathComponent().path)"
        previewIcon.image = NSWorkspace.shared.icon(forFile: item.url.path)
        openButton.title = item.canBrowse ? "Open Folder" : "Open in Default App"; openButton.isEnabled = true
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? FolderNode)?.children?.count ?? (item == nil ? roots.count : 0) }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? FolderNode)?.children?[index] ?? roots[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? FolderNode else { return false }
        return node.children.map { !$0.isEmpty } ?? (node.url != nil)
    }
    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? FolderNode, node.children == nil, let url = node.url, !node.loading else { return true }
        node.loading = true
        Task {
            let result = await Task.detached { Result { try DirectoryReader.read(url) } }.value
            node.loading = false
            if case .success(let items) = result {
                node.children = DirectoryReader.sorted(items.filter { $0.canBrowse && !$0.isSymbolicLink }, by: .name, ascending: true)
                    .map { FolderNode($0.name, url: $0.url) }
                self.tree.reloadItem(node, reloadChildren: true); self.tree.expandItem(node)
            } else { self.status.stringValue = "Can’t expand \(node.title). Open the folder to see the access error." }
        }
        return false
    }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? FolderNode)?.url != nil }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FolderNode else { return nil }
        let cell = NSTableCellView()
        let text = label(node.title, size: node.url == nil ? 10 : 13, bold: node.url == nil, secondary: node.url == nil)
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text); cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
    @objc private func selectFolder() {
        if let node = tree.item(atRow: tree.clickedRow) as? FolderNode, let url = node.url { navigate(url) }
    }
}

struct VoiceCommandItem {
    let category: String
    let command: String
    let description: String
    let example: String
}

@MainActor
final class VoiceCommandsWindowController: NSWindowController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = VoiceCommandsWindowController()

    private let searchField = NSSearchField()
    private let countLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let allCommands: [VoiceCommandItem] = [
        // Navigation & History
        VoiceCommandItem(category: "Navigation", command: "open <folder>", description: "Opens any visible subfolder or sidebar folder", example: "open my projects, open downloads, open desktop"),
        VoiceCommandItem(category: "Navigation", command: "go to <folder>", description: "Alternative to open", example: "go to pictures, go to documents"),
        VoiceCommandItem(category: "Navigation", command: "go back / back", description: "Navigates back in folder history", example: "go back"),
        VoiceCommandItem(category: "Navigation", command: "go forward / forward", description: "Navigates forward in folder history", example: "go forward"),
        VoiceCommandItem(category: "Navigation", command: "go up / enclosing folder", description: "Navigates to the parent directory", example: "go up, enclosing folder"),
        VoiceCommandItem(category: "Navigation", command: "refresh / reload", description: "Reloads current folder contents", example: "refresh"),

        // Folder & File Creation
        VoiceCommandItem(category: "Folder Creation", command: "create folder <name>", description: "Directly creates a folder with the spoken name (no dialog)", example: "create folder Test, create folder Projects"),
        VoiceCommandItem(category: "Folder Creation", command: "new folder <name>", description: "Directly creates a folder with the spoken name", example: "new folder Photos, new folder Invoices"),
        VoiceCommandItem(category: "Folder Creation", command: "make folder <name>", description: "Directly creates a folder with the spoken name", example: "make folder Assets"),
        VoiceCommandItem(category: "Folder Creation", command: "new folder / create folder", description: "Opens the New Folder dialog with a default name", example: "new folder"),

        // Dialog & Dictation
        VoiceCommandItem(category: "Dialog & Dictation", command: "<speak any name>", description: "When New Folder or Rename prompt is open, dictates name directly", example: "Test, Client Reports 2026"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "name it <name> / call it <name>", description: "Sets the name in the active dialog", example: "name it Final Draft"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "create / confirm / save", description: "Confirms and creates/renames in the dialog", example: "create, confirm"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "cancel / close / dismiss", description: "Cancels and dismisses the active dialog", example: "cancel"),

        // File Actions & Selection
        VoiceCommandItem(category: "File Actions", command: "select this", description: "Selects the file at the gaze marker or pointer", example: "select this file"),
        VoiceCommandItem(category: "File Actions", command: "select <name>", description: "Selects matching file or folder on screen", example: "select package swift, select readme"),
        VoiceCommandItem(category: "File Actions", command: "select <name1> and <name2>", description: "Selects multiple specific files at once", example: "select package swift and readme"),
        VoiceCommandItem(category: "File Actions", command: "also select <name> / add <name>", description: "Adds another file to the existing selection", example: "also select main swift, add notes"),
        VoiceCommandItem(category: "File Actions", command: "select all <type>", description: "Selects all files of a specific type or extension", example: "select all swift, select all png, select all folders"),
        VoiceCommandItem(category: "File Actions", command: "select all", description: "Selects all items in current view", example: "select all"),
        VoiceCommandItem(category: "File Actions", command: "deselect <name>", description: "Removes a specific file from the selection", example: "deselect readme"),
        VoiceCommandItem(category: "File Actions", command: "deselect / clear selection", description: "Clears current selection", example: "deselect"),
        VoiceCommandItem(category: "File Actions", command: "open / open selection", description: "Opens selected file(s) with default application", example: "open, open selection"),
        VoiceCommandItem(category: "File Actions", command: "preview / quick look", description: "Opens Quick Look preview for selected item", example: "preview, quick look"),
        VoiceCommandItem(category: "File Actions", command: "close preview", description: "Closes the Quick Look preview panel", example: "close preview"),
        VoiceCommandItem(category: "File Actions", command: "rename to <name>", description: "Directly renames the selected item", example: "rename to Final Draft"),
        VoiceCommandItem(category: "File Actions", command: "rename / rename file", description: "Opens the rename dialog for the selected item", example: "rename"),
        VoiceCommandItem(category: "File Actions", command: "copy / copy file <name>", description: "Copies selected or specified file to clipboard", example: "copy file image_1234m, copy selection, copy first file"),
        VoiceCommandItem(category: "File Actions", command: "paste / paste file", description: "Pastes latest file(s) from clipboard into current folder", example: "paste file, paste, paste here"),
        VoiceCommandItem(category: "File Actions", command: "duplicate", description: "Duplicates the selected file or folder", example: "duplicate"),
        VoiceCommandItem(category: "File Actions", command: "compress / zip", description: "Compresses selected folder(s) or file(s) into a zip archive", example: "compress, zip, compress folder, zip folder"),
        VoiceCommandItem(category: "File Actions", command: "move to trash / delete", description: "Moves selected items to Trash (supports ⌘Z Undo)", example: "move to trash, delete"),

        // Search & Filter
        VoiceCommandItem(category: "Search & Filter", command: "search <query> / filter <query>", description: "Filters current folder items in real time", example: "search swift, filter png"),
        VoiceCommandItem(category: "Search & Filter", command: "clear filter / show all", description: "Clears active search filter and shows all items", example: "clear filter, show all"),

        // View & Sorting
        VoiceCommandItem(category: "View & Sorting", command: "sort by name", description: "Sorts items alphabetically by name", example: "sort by name"),
        VoiceCommandItem(category: "View & Sorting", command: "sort by date", description: "Sorts items by modification date", example: "sort by date"),
        VoiceCommandItem(category: "View & Sorting", command: "sort by size", description: "Sorts items by file size", example: "sort by size"),
        VoiceCommandItem(category: "View & Sorting", command: "toggle hidden files", description: "Shows or hides dotfiles and hidden system files", example: "toggle hidden files, show hidden files"),

        // Tabs
        VoiceCommandItem(category: "Tabs", command: "new tab", description: "Opens a new tab at current location", example: "new tab"),
        VoiceCommandItem(category: "Tabs", command: "next tab", description: "Switches to the next open tab", example: "next tab"),
        VoiceCommandItem(category: "Tabs", command: "previous tab", description: "Switches to the previous open tab", example: "previous tab"),
        VoiceCommandItem(category: "Tabs", command: "close tab", description: "Closes the current tab", example: "close tab"),

        // Dialog & Dictation (New Folder / Rename)
        VoiceCommandItem(category: "Dialog & Dictation", command: "cancel / escape / dismiss", description: "Cancels and closes the name dialog", example: "cancel, escape, dismiss"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "create / confirm / done / save", description: "Confirms the entered name and creates/renames", example: "create, confirm, done"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "clear / clear name", description: "Clears the text in the name input field", example: "clear, clear name"),
        VoiceCommandItem(category: "Dialog & Dictation", command: "<speak name>", description: "Dictates the folder/file name directly into the field", example: "My Project, Photos 2026"),

        // Help
        VoiceCommandItem(category: "Help", command: "help / show commands", description: "Opens this Voice Commands Reference window", example: "help, show commands, what can i say")
    ]
    private var filteredCommands: [VoiceCommandItem] = []

    init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 560),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered,
                           defer: false)
        win.title = "Voice Commands Reference"
        win.minSize = NSSize(width: 600, height: 400)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        filteredCommands = allCommands
        buildUI()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        searchField.stringValue = ""
        applyFilter()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildUI() {
        guard let win = window, let contentView = win.contentView else { return }

        let topBar = Surface(Theme.chrome)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(topBar)

        searchField.placeholderString = "Search commands (e.g. folder, trash, sort, tab)..."
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(searchField)

        countLabel.font = .systemFont(ofSize: 12)
        countLabel.textColor = Theme.secondary
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(countLabel)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scroll)

        let bottomBar = Surface(Theme.chrome)
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bottomBar)

        let tipLabel = NSTextField(labelWithString: "💡 Tip: Click 🎙️ in toolbar or speak any command while listening is active.")
        tipLabel.font = .systemFont(ofSize: 11)
        tipLabel.textColor = Theme.secondary
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(tipLabel)

        let closeBtn = NSButton(title: "Done", target: self, action: #selector(closeWindow))
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\r"
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(closeBtn)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 52),

            searchField.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 18),
            searchField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            searchField.widthAnchor.constraint(equalToConstant: 340),

            countLabel.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -18),
            countLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 44),

            tipLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 18),
            tipLabel.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -18),
            closeBtn.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor)
        ])

        let colCategory = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("category"))
        colCategory.title = "Category"
        colCategory.width = 120

        let colCommand = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        colCommand.title = "Voice Command & Example"
        colCommand.width = 340

        let colDesc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("description"))
        colDesc.title = "Action / Description"
        colDesc.width = 240

        tableView.addTableColumn(colCategory)
        tableView.addTableColumn(colCommand)
        tableView.addTableColumn(colDesc)
        tableView.rowHeight = 44
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredCommands.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredCommands.indices.contains(row) else { return nil }
        let item = filteredCommands[row]
        let key = tableColumn?.identifier.rawValue ?? "command"
        let cell = NSTableCellView()

        if key == "category" {
            let badge = NSTextField(labelWithString: item.category)
            badge.font = .boldSystemFont(ofSize: 11)
            badge.textColor = Theme.secondary
            badge.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        } else if key == "command" {
            let cmdLabel = NSTextField(labelWithString: item.command)
            cmdLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
            cmdLabel.textColor = NSColor.labelColor
            cmdLabel.translatesAutoresizingMaskIntoConstraints = false

            let exLabel = NSTextField(labelWithString: "e.g. \(item.example)")
            exLabel.font = .systemFont(ofSize: 11)
            exLabel.textColor = Theme.secondary
            exLabel.translatesAutoresizingMaskIntoConstraints = false

            let stack = NSStackView(views: [cmdLabel, exLabel])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        } else if key == "description" {
            let descLabel = NSTextField(labelWithString: item.description)
            descLabel.font = .systemFont(ofSize: 12)
            descLabel.textColor = NSColor.labelColor
            descLabel.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(descLabel)
            NSLayoutConstraint.activate([
                descLabel.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                descLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                descLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        return cell
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    private func applyFilter() {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filteredCommands = allCommands
        } else {
            filteredCommands = allCommands.filter {
                $0.command.lowercased().contains(q) ||
                $0.description.lowercased().contains(q) ||
                $0.category.lowercased().contains(q) ||
                $0.example.lowercased().contains(q)
            }
        }
        countLabel.stringValue = "\(filteredCommands.count) command\(filteredCommands.count == 1 ? "" : "s")"
        tableView.reloadData()
    }

    @objc private func closeWindow() {
        window?.orderOut(nil)
    }
}

@MainActor
final class BrowserWindow: NSWindow {
    override func newWindowForTab(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.newTab(sender)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var windows: [BrowserWindow] = []
    private var restoringSession = false
    private var terminating = false
    private var readyForExternalOpen = false
    private var pendingExternalOpens: [(urls: [URL], reveal: Bool)] = []
    private var changingDefaultViewer = false
    var activeWindow: BrowserWindow? { (NSApp.mainWindow as? BrowserWindow) ?? windows.first }

    func openBetterFinderFolder(fromVoice: Bool = true) {
        let betterFinderURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MyProjects/BetterFinder")
        navigateToFolder(betterFinderURL, feedback: "Opened BetterFinder", fromVoice: fromVoice)
    }

    func openProjectsFolder(fromVoice: Bool = true) {
        let projectsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MyProjects")
        navigateToFolder(projectsURL, feedback: "Opened MyProjects", fromVoice: fromVoice)
    }

    func navigateToFolder(_ url: URL, feedback: String, fromVoice: Bool) {
        if let activeWindow, let explorer = activeWindow.contentViewController as? ExplorerController {
            explorer.openFolder(url)
            if fromVoice {
                NotificationCenter.default.post(name: .voiceFeedback, object: "Heard command → \(feedback)")
            }
        } else {
            _ = makeWindow(at: url)
            if fromVoice {
                NotificationCenter.default.post(name: .voiceFeedback, object: "Heard command → \(feedback)")
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openProjectsMenuAction(_ sender: Any?) {
        openProjectsFolder(fromVoice: false)
    }

    @objc func toggleVoiceCommandsAction(_ sender: Any?) {
        VoiceCommandManager.shared.toggle(window: activeWindow)
    }

    @objc func showVoiceCommandsAction(_ sender: Any?) {
        VoiceCommandsWindowController.shared.show()
    }

    @objc private func toggleSplitViewAction(_ sender: Any?) {
        (activeWindow?.contentViewController as? ExplorerController)?.toggleSplitView()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleRevealEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible))
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            NSApp.applicationIconImage = NSImage(contentsOf: iconURL)
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        let menu = NSMenu(), appMenu = NSMenu(), fileMenu = NSMenu(), viewMenu = NSMenu(), goMenu = NSMenu()
        for (title, submenu) in [("BetterFinder", appMenu), ("File", fileMenu), ("View", viewMenu), ("Go", goMenu)] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.submenu = submenu; menu.addItem(item)
        }
        let folderAccess = appMenu.addItem(withTitle: "Full Disk Access…", action: #selector(configureFolderAccess(_:)), keyEquivalent: "")
        folderAccess.target = self
        appMenu.addItem(.separator())
        let useDefault = appMenu.addItem(withTitle: "Use BetterFinder as Default File Viewer…", action: #selector(useAsDefaultViewer(_:)), keyEquivalent: "")
        useDefault.target = self
        let restoreDefault = appMenu.addItem(withTitle: "Restore Previous File Viewer…", action: #selector(restoreDefaultViewer(_:)), keyEquivalent: "")
        restoreDefault.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit BetterFinder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String, modifiers: NSEvent.ModifierFlags = .command) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key); item.keyEquivalentModifierMask = modifiers
        }
        let newTabItem = fileMenu.addItem(withTitle: "New Tab", action: #selector(newTab(_:)), keyEquivalent: "t")
        newTabItem.target = self
        add(fileMenu, "New Folder…", #selector(ExplorerController.newFolder), "n", modifiers: [.command, .shift])
        add(fileMenu, "Open", #selector(ExplorerController.openSelected), "o")
        let fileOpenWithItem = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let fileOpenWithMenu = NSMenu(title: "Open With")
        fileOpenWithMenu.delegate = self
        fileOpenWithItem.submenu = fileOpenWithMenu
        fileMenu.addItem(fileOpenWithItem)
        add(fileMenu, "Quick Look", #selector(ExplorerController.toggleQuickLook), "y")
        add(fileMenu, "Share…", #selector(ExplorerController.shareSelected(_:)), "")
        add(fileMenu, "Open WhatsApp", #selector(ExplorerController.openWhatsApp(_:)), "")
        add(fileMenu, "Open Discord", #selector(ExplorerController.openDiscord(_:)), "")
        add(fileMenu, "Choose Folder…", #selector(ExplorerController.chooseFolder), "")
        add(fileMenu, "Rename…", #selector(ExplorerController.renameSelected), "")
        add(fileMenu, "Compress", #selector(ExplorerController.compressSelected(_:)), "")
        add(fileMenu, "Duplicate", #selector(ExplorerController.duplicateSelected(_:)), "d")
        add(fileMenu, "Move to Trash", #selector(ExplorerController.trashSelected), String(UnicodeScalar(NSBackspaceCharacter)!))
        fileMenu.addItem(withTitle: "Close Tab", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        add(viewMenu, "Refresh", #selector(ExplorerController.refresh), "r")
        let splitItem = viewMenu.addItem(withTitle: "Show or Hide Second Pane", action: #selector(toggleSplitViewAction(_:)), keyEquivalent: "\\")
        splitItem.target = self
        add(viewMenu, "Show / Hide Hidden Files", #selector(ExplorerController.toggleHidden), ".", modifiers: [.command, .shift])
        add(viewMenu, "Filter This Folder", #selector(ExplorerController.focusFilter), "f")
        add(goMenu, "Back", #selector(ExplorerController.goBack), "[")
        add(goMenu, "Forward", #selector(ExplorerController.goForward), "]")
        add(goMenu, "Edit Path", #selector(ExplorerController.focusPath), "l")
        add(goMenu, "Go to Folder…", #selector(ExplorerController.focusPath), "g", modifiers: [.command, .shift])
        add(goMenu, "Enclosing Folder", #selector(ExplorerController.goUp), String(UnicodeScalar(NSUpArrowFunctionKey)!))
        add(goMenu, "Open Selection", #selector(ExplorerController.openSelected), String(UnicodeScalar(NSDownArrowFunctionKey)!))
        let projectsItem = goMenu.addItem(withTitle: "My Projects", action: #selector(openProjectsMenuAction(_:)), keyEquivalent: "p")
        projectsItem.keyEquivalentModifierMask = [.command, .shift]
        projectsItem.target = self
        let voiceItem = goMenu.addItem(withTitle: "Voice Navigation", action: #selector(toggleVoiceCommandsAction(_:)), keyEquivalent: "")
        voiceItem.target = self
        let cmdRefGo = goMenu.addItem(withTitle: "Voice Commands Reference…", action: #selector(showVoiceCommandsAction(_:)), keyEquivalent: "/")
        cmdRefGo.target = self
        add(goMenu, "Next Tab", #selector(NSWindow.selectNextTab(_:)), "\t", modifiers: [.control])
        add(goMenu, "Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "\t", modifiers: [.control, .shift])
        // Standard edit commands are needed for the path and filter text fields.
        let editMenu = NSMenu(title: "Edit"), editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = editMenu; menu.insertItem(editItem, at: 2)
        editMenu.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(.separator())
        add(editMenu, "Move Items Here", #selector(ExplorerController.moveHere(_:)), "v", modifiers: [.command, .option])
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let helpMenu = NSMenu(title: "Help"), helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        helpItem.submenu = helpMenu; menu.addItem(helpItem)
        let cmdRefHelp = helpMenu.addItem(withTitle: "Voice Commands Reference…", action: #selector(showVoiceCommandsAction(_:)), keyEquivalent: "/")
        cmdRefHelp.target = self
        NSApp.mainMenu = menu
        restoreTabs()
        VoiceCommandManager.shared.requestPermissionAndStart(window: activeWindow)
        readyForExternalOpen = true
        let queued = pendingExternalOpens; pendingExternalOpens.removeAll()
        for request in queued { openExternal(request.urls, reveal: request.reveal) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) { openExternal(urls, reveal: false) }
    @objc private func handleRevealEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return }
        func urls(_ descriptor: NSAppleEventDescriptor) -> [URL] {
            if descriptor.descriptorType == typeAEList {
                guard descriptor.numberOfItems > 0 else { return [] }
                return (1...descriptor.numberOfItems).flatMap { descriptor.atIndex($0).map(urls) ?? [] }
            }
            guard let file = descriptor.coerce(toDescriptorType: DescType(typeFileURL)),
                  let string = String(data: file.data, encoding: .utf8),
                  let url = URL(string: string.trimmingCharacters(in: .controlCharacters)), url.isFileURL else { return [] }
            return [url]
        }
        let files = urls(direct)
        if files.isEmpty { reply.setParam(NSAppleEventDescriptor(int32: -1700), forKeyword: AEKeyword(keyErrorNumber)) }
        else { openExternal(files, reveal: true) }
    }
    private func openExternal(_ urls: [URL], reveal: Bool) {
        guard readyForExternalOpen else { pendingExternalOpens.append((urls, reveal)); return }
        var groups: [(folder: URL, selection: [URL])] = []
        for url in urls where url.isFileURL {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let openFolder = !reveal && values?.isDirectory == true && values?.isPackage != true
            let folder = openFolder ? url : url.deletingLastPathComponent()
            if let index = groups.firstIndex(where: { $0.folder.standardizedFileURL.path == folder.standardizedFileURL.path }) {
                if !openFolder { groups[index].selection.append(url) }
            } else { groups.append((folder, openFolder ? [] : [url])) }
        }
        for group in groups {
            let existing = windows.first { ($0.contentViewController as? ExplorerController)?.sessionURL.standardizedFileURL.path == group.folder.standardizedFileURL.path }
            let window = existing ?? makeWindow(at: group.folder, beside: activeWindow)
            (window.contentViewController as? ExplorerController)?.revealExternally(group.selection, in: group.folder)
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func configureFolderAccess(_ sender: Any?) {
        guard let window = activeWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Allow access across folders"
        alert.informativeText = "Enable BetterFinder in System Settings → Privacy & Security → Full Disk Access. This covers protected folders such as Desktop, Documents, and Downloads.\n\nIf BetterFinder isn’t listed, drag BetterFinder.app from the file viewer into the Full Disk Access list, or use the + button to add it. We’ll show you the app when you open settings.\n\nQuit and reopen BetterFinder after enabling access. macOS requires you to grant this permission yourself."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
            if !NSWorkspace.shared.open(settingsURL) {
                let failure = NSAlert()
                failure.messageText = "Open Full Disk Access in System Settings"
                failure.informativeText = "Open System Settings manually, then choose Privacy & Security → Full Disk Access and enable BetterFinder."
                failure.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    @objc private func useAsDefaultViewer(_ sender: Any?) { changeDefaultViewer(enable: true) }
    @objc private func restoreDefaultViewer(_ sender: Any?) { changeDefaultViewer(enable: false) }
    private func changeDefaultViewer(enable: Bool) {
        guard !changingDefaultViewer, let window = activeWindow, window.attachedSheet == nil else { return }
        changingDefaultViewer = true
        Task {
            let alert = NSAlert()
            do {
                if enable { try await DefaultFileViewer.enable() } else { try await DefaultFileViewer.restore() }
                alert.messageText = enable ? "Default file viewer preference saved" : "Previous file viewer preference restored"
                alert.informativeText = "Restart your Mac to apply the change, then try Reveal in Finder in Cursor. System Open/Save dialogs remain unchanged."
            } catch {
                alert.messageText = "Couldn’t change the default file viewer"
                alert.informativeText = error.localizedDescription
            }
            self.changingDefaultViewer = false
            if window.attachedSheet == nil { alert.beginSheetModal(for: window, completionHandler: nil) }
        }
    }

    private func makeWindow(at url: URL, beside existing: BrowserWindow? = nil) -> BrowserWindow {
        let explorer = ExplorerController(initialURL: url)
        explorer.onLocationChange = { [weak self] in self?.saveSession() }
        explorer.onMovedFiles = { [weak self, weak explorer] folders in
            guard let self else { return }
            for window in self.windows {
                if let other = window.contentViewController as? ExplorerController, other !== explorer { other.refreshAfterMove(in: folders) }
            }
        }
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = url.path == "/" ? "Macintosh HD" : url.lastPathComponent
        window.minSize = NSSize(width: 960, height: 640)
        window.isReleasedWhenClosed = false; window.delegate = self
        window.tabbingIdentifier = "BetterFinder.Browser"
        window.tabbingMode = .preferred
        window.contentViewController = explorer
        windows.append(window)
        if let existing { existing.addTabbedWindow(window, ordered: .above) }
        else { window.center() }
        window.makeKeyAndOrderFront(nil)
        if window.tabGroup?.isTabBarVisible == false { window.toggleTabBar(nil) }
        return window
    }

    @objc func newTab(_ sender: Any?) {
        let existing = activeWindow
        let url = (existing?.contentViewController as? ExplorerController)?.sessionURL ?? FileManager.default.homeDirectoryForCurrentUser
        _ = makeWindow(at: url, beside: existing)
        saveSession()
    }

    private func restoreTabs() {
        restoringSession = true
        let saved = UserDefaults.standard.stringArray(forKey: "session.tabPaths") ?? []
        let paths = saved.filter { $0.hasPrefix("/") }
        let urls = paths.isEmpty ? [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MyProjects/BetterFinder")] : paths.map { URL(fileURLWithPath: $0) }
        var previous: BrowserWindow?
        for url in urls { previous = makeWindow(at: url, beside: previous) }
        let index = max(0, min(UserDefaults.standard.integer(forKey: "session.selectedTab"), windows.count - 1))
        windows[index].tabGroup?.selectedWindow = windows[index]
        windows[index].makeKeyAndOrderFront(nil)
        restoringSession = false
        saveSession()
    }

    private func saveSession() {
        guard !restoringSession, !terminating, !windows.isEmpty else { return }
        var ordered: [BrowserWindow] = []
        for window in windows {
            for member in window.tabGroup?.windows ?? [window] {
                if let browser = member as? BrowserWindow, windows.contains(where: { $0 === browser }),
                   !ordered.contains(where: { $0 === browser }) { ordered.append(browser) }
            }
        }
        let paths = ordered.compactMap { ($0.contentViewController as? ExplorerController)?.sessionURL.path }
        UserDefaults.standard.set(paths, forKey: "session.tabPaths")
        UserDefaults.standard.set(ordered.firstIndex(where: { $0 === activeWindow }) ?? 0, forKey: "session.selectedTab")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Open With" else { return }
        if let controller = activeWindow?.contentViewController as? ExplorerController {
            controller.populateOpenWithMenu(menu, popup: false)
        } else {
            menu.removeAllItems()
            let empty = menu.addItem(withTitle: "No selection", action: nil, keyEquivalent: "")
            empty.isEnabled = false
        }
    }

    func windowDidBecomeMain(_ notification: Notification) { saveSession() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard (sender.contentViewController as? ExplorerController)?.hasPendingFileOperation != true else {
            NSSound.beep(); return false
        }
        return true
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? BrowserWindow else { return }
        // Preserve the final tab for the next launch; closing other tabs removes them from the saved session.
        if windows.count == 1 { saveSession() }
        windows.removeAll { $0 === window }
        if !windows.isEmpty { DispatchQueue.main.async { [weak self] in self?.saveSession() } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if windows.contains(where: { ($0.contentViewController as? ExplorerController)?.hasPendingFileOperation == true }) {
            NSSound.beep(); return .terminateCancel
        }
        saveSession(); terminating = true
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}
