import SwiftUI
import Combine
import CoreAudio
import os.log

private let logFile = FileManager.default.temporaryDirectory.appendingPathComponent("airtype_debug.log")
private let logQueue = DispatchQueue(label: "com.airtype.debuglog")

func debugLog(_ message: String) {
    guard !LocalDraftWorker.isWorkerProcess else { return }
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(message)\n"
    fputs(line, stderr)

    guard let data = line.data(using: .utf8) else { return }
    logQueue.async {
        if FileManager.default.fileExists(atPath: logFile.path) {
            if let handle = try? FileHandle(forWritingTo: logFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: logFile)
        }
    }
}

/// Print transcription output to stdout (for terminal streaming)
func streamOutput(_ text: String, newline: Bool = true) {
    if newline {
        print(text)
    } else {
        print(text, terminator: "")
    }
    fflush(stdout)
}

/// Converts explicitly dictated punctuation names into the symbols the speaker
/// intended before enhancement or translation. This keeps the behavior working
/// even when LLM enhancement is disabled.
enum SpokenPunctuationFormatter {
    static func format(_ text: String) -> String {
        var result = text

        // Longer phrases must be replaced first because some contain shorter
        // command names (for example, "左双引号" contains "引号").
        let chineseCommands: [(String, String)] = [
            ("另起一行", "\n"), ("另起一段", "\n\n"),
            ("新的一行", "\n"), ("新的一段", "\n\n"),
            ("換行符", "\n"), ("换行符", "\n"),
            ("左雙引號", "“"), ("左双引号", "“"),
            ("右雙引號", "”"), ("右双引号", "”"),
            ("左括號", "（"), ("左括号", "（"),
            ("右括號", "）"), ("右括号", "）"),
            ("感嘆號", "！"), ("感叹号", "！"),
            ("驚嘆號", "！"), ("惊叹号", "！"),
            ("省略號", "……"), ("省略号", "……"),
            ("破折號", "——"), ("破折号", "——"),
            ("問號", "？"), ("问号", "？"),
            ("句號", "。"), ("句号", "。"),
            ("逗號", "，"), ("逗号", "，"),
            ("頓號", "、"), ("顿号", "、"),
            ("分號", "；"), ("分号", "；"),
            ("冒號", "："), ("冒号", "："),
            ("換行", "\n"), ("换行", "\n"),
            ("空格符", " "), ("空格", " ")
        ]
        for (spoken, symbol) in chineseCommands {
            result = result.replacingOccurrences(of: spoken, with: symbol)
        }

        let englishCommands: [(String, String)] = [
            (#"new\s+paragraph"#, "\n\n"),
            (#"new\s+line|newline"#, "\n"),
            (#"question\s+mark"#, "? "),
            (#"exclamation\s+(?:mark|point)"#, "! "),
            (#"full\s+stop|period"#, ". "),
            (#"semicolon"#, "; "),
            (#"colon"#, ": "),
            (#"comma"#, ", "),
            (#"open\s+(?:parenthesis|paren)"#, "("),
            (#"close\s+(?:parenthesis|paren)"#, ") "),
            (#"open\s+(?:quote|quotation\s+mark)"#, "\""),
            (#"close\s+(?:quote|quotation\s+mark)"#, "\" "),
            (#"backslash"#, "\\"),
            (#"forward\s+slash"#, "/"),
            (#"hyphen"#, "-")
        ]
        for (command, symbol) in englishCommands {
            result = result.replacingOccurrences(
                of: #"(?i)[ \t]*\b(?:"# + command + #")\b[ \t]*"#,
                with: symbol,
                options: .regularExpression
            )
        }

        // Remove recognition-added spaces around Chinese punctuation without
        // otherwise rewriting the user's spacing or code-like content.
        result = result.replacingOccurrences(
            of: #"[ \t]+([，。？！：；、）”])"#,
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"([（“])[ \t]+"#,
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"[ \t]*\n[ \t]*"#,
            with: "\n",
            options: .regularExpression
        )

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState?
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appState = AppState()
        self.appState = appState
        statusBarController = StatusBarController(appState: appState)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainWindowController.shared.show()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.stopBackgroundTasks()
        EditLearningTracker.shared.abandon()
        EditLearningNoticeController.shared.hide()
        statusBarController = nil
        appState = nil
    }
}

@main
enum AirtypeEntryPoint {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if LocalDraftWorker.isWorkerProcess {
            Task.detached { await LocalDraftWorker.run(arguments: Array(arguments.dropFirst())) }
            dispatchMain()
        }
        AirtypeApp.main()
    }
}

struct AirtypeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        SwiftUI.Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    MainWindowController.shared.show()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Owns the native status item so its artwork has an exact pixel footprint and
/// its button action can distinguish a single click from a double click.
@MainActor
final class StatusBarController: NSObject {
    private let appState: AppState
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()
    private var lastStatusItemClickTime: TimeInterval = 0

    init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: 32)
        super.init()

        configureButton()
        configurePopover()
        observeAppState()
        updateIcon()
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: .leftMouseUp)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.toolTip = "Airtype — double-click to open Settings"
        button.setAccessibilityLabel("Airtype")
    }

    private func configurePopover() {
        let menuView = MenuBarView(appState: appState)
        let hostingController = NSHostingController(rootView: menuView)
        hostingController.sizingOptions = [.preferredContentSize]

        popover.contentViewController = hostingController
        popover.behavior = .transient
        popover.animates = true
    }

    private func observeAppState() {
        appState.$isRecording
            .combineLatest(appState.$isProcessing)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateIcon()
            }
            .store(in: &cancellables)
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let clickTime = ProcessInfo.processInfo.systemUptime
        let isRapidSecondClick = lastStatusItemClickTime > 0
            && clickTime - lastStatusItemClickTime <= NSEvent.doubleClickInterval
        let isDoubleClick = (NSApp.currentEvent?.clickCount ?? 1) >= 2 || isRapidSecondClick
        lastStatusItemClickTime = isDoubleClick ? 0 : clickTime

        if isDoubleClick {
            debugLog("Menu bar double-click: opening Settings")
            popover.performClose(nil)
            MainWindowController.shared.show()
            return
        }

        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(relativeTo: sender)
        }
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        MainWindowController.shared.prepareHistoryTarget()
        let fittingSize = popover.contentViewController?.view.fittingSize ?? .zero
        if fittingSize.width > 0, fittingSize.height > 0 {
            popover.contentSize = fittingSize
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        // All status artwork is a template image. Leave its tint unset in every
        // app state so AppKit can choose a legible color for the current menu
        // bar appearance and its highlighted state.
        button.contentTintColor = nil

        let glyphName: String
        let glyphPointSize: CGFloat
        if appState.isRecording {
            glyphName = "circle.fill"
            glyphPointSize = 8
        } else if appState.isProcessing {
            glyphName = "ellipsis"
            glyphPointSize = 12
        } else {
            glyphName = "mic.fill"
            glyphPointSize = 12
        }

        button.image = Self.makeStatusImage(
            glyphName: glyphName,
            glyphPointSize: glyphPointSize
        )
    }

    /// Produce a 22-point template image whose visible outer disc reaches the
    /// canvas edges. The inner SF Symbol is punched out of that disc.
    private static func makeStatusImage(glyphName: String, glyphPointSize: CGFloat) -> NSImage {
        let imageSize = NSSize(width: 22, height: 22)
        let image = NSImage(size: imageSize, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()

            guard let glyph = NSImage(systemSymbolName: glyphName, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: glyphPointSize, weight: .black)
                ) else {
                return true
            }

            let glyphSize = glyph.size
            let glyphRect = NSRect(
                x: rect.midX - glyphSize.width / 2,
                y: rect.midY - glyphSize.height / 2,
                width: glyphSize.width,
                height: glyphSize.height
            )
            glyph.draw(in: glyphRect, from: .zero, operation: .destinationOut, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Manages the floating window lifecycle within the app
@MainActor
class FloatingWindowManager: ObservableObject {
    static let shared = FloatingWindowManager()

    private var panel: FloatingPanel?
    @Published var isVisible = false

    private init() {}

    func show(with appState: AppState) {
        if panel == nil {
            createPanel(with: appState)
        }

        updateContent(with: appState)
        panel?.setContentSize(FloatingView.pillSize)
        panel?.orderFront(nil)
        panel?.position(at: appState.settings.floatingWindowPosition, on: FocusedScreenLocator.current())
        isVisible = true
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    func updateContent(with appState: AppState) {
        guard let panel = panel else { return }

        let floatingView = FloatingView(appState: appState)
            .ignoresSafeArea()
        let hostingView = NSHostingView(rootView: floatingView)

        // Make hosting view background fully transparent
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        hostingView.layer?.isOpaque = false

        panel.contentView = hostingView
        panel.onReviewInsert = { [weak appState] in
            guard let appState, appState.isReviewing, appState.canInsertReview, !appState.isProcessing else { return false }
            Task { await appState.finishReview(insert: true) }
            return true
        }
        panel.backgroundColor = NSColor.clear
        panel.applyRoundedMask()
    }

    func reposition(to position: FloatingWindowPosition) {
        panel?.position(at: position)
    }

    func resize(to size: NSSize) {
        panel?.animateResize(to: size, position: Settings.shared.floatingWindowPosition)
    }

    /// The app that was frontmost before the panel became key (for paste targeting).
    private var previousApp: NSRunningApplication?

    func makeKeyable(_ keyable: Bool) {
        if keyable {
            // Remember the frontmost app before we steal focus
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
                previousApp = front
            }
        }
        panel?.becomesKeyOnlyIfNeeded = !keyable
        if keyable { panel?.makeKey() }
    }

    func resignKeyAndActivatePreviousApp() {
        resignKey()
        previousApp?.activate()
        previousApp = nil
    }

    func resignKey() {
        panel?.resignKey()
        panel?.becomesKeyOnlyIfNeeded = true
    }

    private func createPanel(with appState: AppState) {
        let initialSize = NSSize(
            width: FloatingView.pillSize.width,
            height: FloatingView.pillSize.height
        )
        let contentRect = NSRect(origin: .zero, size: initialSize)

        panel = FloatingPanel(contentRect: contentRect)

        let floatingView = FloatingView(appState: appState)
            .ignoresSafeArea()
        let hostingView = NSHostingView(rootView: floatingView)
        hostingView.frame = contentRect

        // Make hosting view background fully transparent
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        hostingView.layer?.isOpaque = false

        // Set after contentView is assigned for proper transparency
        panel?.contentView = hostingView
        panel?.backgroundColor = NSColor.clear
        panel?.applyRoundedMask()
    }
}

/// Main application state coordinator
@MainActor
class AppState: ObservableObject {
    enum RecordingMode {
        case transcribe
        case pushToTalkTranscribe
        case translateToTargetLanguage

        var recordingHint: String {
            switch self {
            case .transcribe:
                return "Press the toggle shortcut again to transcribe"
            case .pushToTalkTranscribe:
                return "Release to transcribe"
            case .translateToTargetLanguage:
                return "Release to translate"
            }
        }

        var isPushToTalk: Bool {
            switch self {
            case .transcribe:
                return false
            case .pushToTalkTranscribe, .translateToTargetLanguage:
                return true
            }
        }
    }

    @Published var isRecording = false
    @Published var isProcessing = false
    @Published var processingStage = ""
    @Published var processingProgress: Double = 0.0  // 0.0 to 1.0
    @Published var transcriptionChunkInfo = ""       // e.g., "Chunk 2/5"
    @Published private(set) var anePreview: QwenANERecordingPreview?
    @Published var partialTranscription = ""         // Accumulated text during chunked transcription
    @Published private(set) var partialModelText = ""
    @Published private(set) var activeFallbackModel: EnhancementService.FallbackModel?
    @Published var lastError: String?
    @Published var lastNotice: String?
    @Published var recordingStartTime: Date?
    @Published private(set) var recordingMode: RecordingMode?

    // For streaming output tracking
    private var lastStreamedLength = 0
    // Accumulated finalized utterances from streaming (Doubao resets text per utterance)
    private var finalizedStreamText = ""

    let settings = Settings.shared
    let audioInputDeviceManager = AudioInputDeviceManager()
    let audioRecorder = AudioRecorder()
    let whisperService = WhisperService()
    let elevenlabsService = ElevenLabsService()
    let mistralTranscriptionService = MistralTranscriptionService()
    let mlxTranscriptionService = MLXTranscriptionService()
    let enhancementService = EnhancementService()
    let textInserter = TextInserter()
    private var deliverySession = UUID()
    private var cursorContextTask: Task<String, Never>?
    private var localDraftTask: Task<Void, Never>?
    private var localDraftWorker: LocalDraftWorker?
    private var localDraftSession = UUID()
    private var dictationTarget: DictationTarget?
    private var targetCaptureError: String?
    private var reviewHistoryID: UUID?
    private var sessionIsTranslation = false
    var reviewDestination: String { dictationTarget?.applicationName ?? "original app" }
    var canInsertReview: Bool { dictationTarget != nil }
    var reviewUsesWindowFallback: Bool { dictationTarget?.usesWindowFallback == true }
    @Published var activeScene: DictationScene = .chat
    @Published var isReviewing = false
    @Published var reviewOriginal = ""
    @Published var correctionToRemember = ""
    @Published var correctionReplacement = ""
    @Published var canUndoCorrection = false
    private var learnedCorrectionPairs: String?
    private var previousCorrectionPairs: String?
    private let systemAudioMuter = SystemAudioMuter()
    private let mediaPlaybackPauser = MediaPlaybackPauser()
    private var dictationAudioSession: UUID?
    let hotkeyManager = HotkeyManager()
    let floatingWindowManager = FloatingWindowManager.shared
    private var streamingCapture: StreamingAudioCapture?
    private var streamingService: (any StreamingTranscriptionService)?
    private var streamingEventTask: Task<Void, Never>?
    private var preconnectedStreamingService: DoubaoStreamingService?
    private var preconnectTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    private var aneEncodingTask: Task<Void, Never>?
    private var aneRecordingID: UUID?
    private var localASRPrewarmRequest: (id: UUID, task: Task<Void, Never>)?
    private var localLLMPrewarmRequest: (
        operation: EnhancementService.ProcessingTask,
        task: Task<Void, Never>
    )?
    private var primaryLLMHealthTask: Task<Void, Never>?
    private var isStartingPushToTalk = false
    private var isPreparingRecording = false
    var canChangeAudioSource: Bool { !isRecording && !isPreparingRecording }
    private var pushToTalkReleasePending = false
    private var isStopRequested = false
    private var sharedShortcutHoldTask: Task<Void, Never>?
    private var sharedShortcutStartedRecording = false
    private var sharedShortcutStopsToggle = false
    private let sharedShortcutHoldDelay: UInt64 = 350_000_000
    private let minimumRecordingDuration: TimeInterval = 1.0

    var menuBarIcon: String {
        if isRecording {
            return "mic.fill"
        } else if isProcessing {
            return "ellipsis.circle"
        } else {
            return "mic"
        }
    }

    private var audioSourceObserver: AnyCancellable?
    @Published private(set) var bleMicrophoneStatus = ""
    @Published private(set) var hasSearchedForBLEMicrophones = false
    @Published private(set) var bleMicrophoneSources: [MicSource] = []
    @Published private(set) var selectedBLEMicrophoneID: UUID?
    @Published private(set) var connectedBLEMicrophoneID: UUID?

    func selectBLEMicrophone(_ id: UUID) {
        guard canChangeAudioSource,
              bleMicrophoneSources.contains(where: { $0.id == id }) else { return }
        // Pin the chosen identity before enabling reception, so the previous
        // BLE selection cannot briefly reconnect when switching from CoreAudio.
        BLEMicReceiver.shared.selectSource(id)
        audioInputDeviceManager.selectDevice(uid: AudioInputDeviceManager.bleDeviceUID)
    }

    func searchForBLEMicrophones() {
        guard canChangeAudioSource else { return }
        hasSearchedForBLEMicrophones = true
        BLEMicReceiver.shared.searchForSources()
    }

    private var providerObserver: AnyCancellable?
    private var localBackendObserver: AnyCancellable?
    private var floatingVisibilityObserver: AnyCancellable?
    private var focusActivationObserver: AnyCancellable?

    init() {
        setupHotkeyCallbacks()
        BLEMicReceiver.shared.onStatus = { [weak self] message in self?.bleMicrophoneStatus = message }
        BLEMicReceiver.shared.onSourcesChanged = { [weak self] in
            guard let self else { return }
            self.bleMicrophoneSources = BLEMicReceiver.shared.sources
            self.selectedBLEMicrophoneID = BLEMicReceiver.shared.selectedSourceID
            self.connectedBLEMicrophoneID = BLEMicReceiver.shared.connectedSourceID
        }
        BLEMicReceiver.shared.onFailure = { [weak self] message in
            guard let self, self.isRecording else { return }
            self.lastError = message
            if self.isRecording, let mode = self.recordingMode { self.requestStop(for: mode) }
        }
        audioSourceObserver = audioInputDeviceManager.$selectedDeviceUID.sink { uid in
            BLEMicReceiver.shared.setInputSelected(uid == AudioInputDeviceManager.bleDeviceUID)
        }
        focusActivationObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                Task.detached(priority: .utility) { DictationTarget.prepareAccessibility(for: app) }
            }
        if let app = NSWorkspace.shared.frontmostApplication {
            Task.detached(priority: .utility) { DictationTarget.prepareAccessibility(for: app) }
        }
        EditLearningTracker.shared.validate = { [service = enhancementService] pairs in
            await service.validateEditCorrections(pairs)
        }
        EditLearningTracker.shared.onProposal = { pairs, accept in
            EditLearningNoticeController.shared.show(pairs, onAccept: accept)
        }
        floatingVisibilityObserver = floatingWindowManager.$isVisible.sink { [weak self] visible in
            self?.hotkeyManager.setEscapeEnabled(visible)
        }
        MainWindowController.shared.hotkeyManager = hotkeyManager
        MainWindowController.shared.audioRecorder = audioRecorder
        Task { @MainActor in
            if !settings.hasCompletedSetup {
                MainWindowController.shared.showWizard()
            }
        }
        // Pre-connect streaming when Doubao is selected; tear down otherwise
        preconnectStreamingIfNeeded()
        providerObserver = settings.$transcriptionProvider.sink { [weak self] _ in
            Task { @MainActor in
                self?.preconnectStreamingIfNeeded()
            }
        }
        localBackendObserver = settings.$localASRBackend.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self, self.settings.transcriptionProvider == .localMLX else { return }
            if self.isProcessing || self.isReviewing {
                self.cancelProcessing()
            } else if self.isRecording || self.isPreparingRecording {
                self.cancelRecording()
            }
        }
        primaryLLMHealthTask = Task(priority: .utility) { [service = enhancementService] in
            while !Task.isCancelled {
                await service.refreshPrimaryHealth()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func setupHotkeyCallbacks() {
        hotkeyManager.onEscape = { [weak self] in self?.dismissFloatingWindow() }
        // Push-to-talk: start recording on key down
        hotkeyManager.onPushToTalkStart = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.hotkeyManager.usesSharedShortcut {
                    await self.handleSharedShortcutDown()
                    return
                }
                debugLog("Push-to-talk key down")
                if self.isProcessing {
                    self.cancelProcessing()
                } else {
                    let mode = self.pushToTalkRecordingMode
                    self.pushToTalkReleasePending = false
                    self.isStartingPushToTalk = true
                    await self.startRecording(mode: mode)
                    self.isStartingPushToTalk = false

                    // A quick release can arrive while microphone permission or
                    // the recorder is still starting. Honor it as soon as startup
                    // completes instead of requiring a second key press.
                    if self.pushToTalkReleasePending || !self.hotkeyManager.isPushToTalkPressed {
                        self.pushToTalkReleasePending = false
                        self.requestStop(for: mode)
                    }
                }
            }
        }

        // Push-to-talk: stop and process on key up
        hotkeyManager.onPushToTalkEnd = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.hotkeyManager.usesSharedShortcut {
                    self.handleSharedShortcutUp()
                    return
                }
                debugLog("Push-to-talk key up, starting: \(self.isStartingPushToTalk), recording: \(self.isRecording), mode: \(String(describing: self.recordingMode))")
                if self.isStartingPushToTalk {
                    self.pushToTalkReleasePending = true
                    return
                }
                guard let mode = self.recordingMode, mode.isPushToTalk else { return }
                self.requestStop(for: mode)
            }
        }

        // Toggle mode: toggle recording state
        hotkeyManager.onToggle = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.isProcessing {
                    self.cancelProcessing()
                } else if self.isRecording {
                    self.requestStop(for: .transcribe)
                } else {
                    await self.startRecording(mode: .transcribe)
                }
            }
        }
    }

    private var pushToTalkRecordingMode: RecordingMode {
        settings.translateOnLongPress ? .translateToTargetLanguage : .pushToTalkTranscribe
    }

    private func handleSharedShortcutDown() async {
        debugLog("Shared shortcut key down")
        sharedShortcutHoldTask?.cancel()
        sharedShortcutHoldTask = nil
        sharedShortcutStartedRecording = false
        sharedShortcutStopsToggle = false

        if isProcessing {
            cancelProcessing()
            return
        }

        if isRecording {
            // A tap while Toggle recording is active stops that recording.
            sharedShortcutStopsToggle = recordingMode == .transcribe
            return
        }

        sharedShortcutStartedRecording = true
        pushToTalkReleasePending = false
        isStartingPushToTalk = true

        // Recording begins immediately as normal transcription so the first
        // syllable is never lost. Holding past the threshold promotes the same
        // recording to push-to-talk, with optional one-pass English translation.
        sharedShortcutHoldTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.sharedShortcutHoldDelay ?? 350_000_000)
            } catch {
                return
            }
            guard let self,
                  self.hotkeyManager.isPushToTalkPressed,
                  self.sharedShortcutStartedRecording,
                  self.recordingMode == .transcribe else { return }
            let promotedMode = self.pushToTalkRecordingMode
            self.recordingMode = promotedMode
            debugLog("Shared shortcut promoted to Push-to-talk mode: \(String(describing: self.recordingMode))")
            if self.isRecording {
                self.prewarmLocalLLMIfNeeded(for: promotedMode)
            }
        }

        await startRecording(mode: .transcribe)
        isStartingPushToTalk = false

        if pushToTalkReleasePending,
           let mode = recordingMode,
           mode.isPushToTalk {
            pushToTalkReleasePending = false
            requestStop(for: mode)
        }
    }

    private func handleSharedShortcutUp() {
        debugLog("Shared shortcut key up, recording: \(isRecording), mode: \(String(describing: recordingMode))")
        sharedShortcutHoldTask?.cancel()
        sharedShortcutHoldTask = nil

        if sharedShortcutStopsToggle {
            sharedShortcutStopsToggle = false
            requestStop(for: .transcribe)
        } else if let mode = recordingMode, mode.isPushToTalk {
            if isStartingPushToTalk {
                pushToTalkReleasePending = true
            } else {
                requestStop(for: mode)
            }
        }

        // If this was a quick initial tap, intentionally leave the transcription
        // recording active until the next tap.
        sharedShortcutStartedRecording = false
    }

    private func requestStop(for expectedMode: RecordingMode) {
        guard !isStopRequested,
              isRecording,
              recordingMode == expectedMode else {
            debugLog("Ignoring stop request, requested: \(expectedMode), recording: \(isRecording), mode: \(String(describing: recordingMode)), alreadyRequested: \(isStopRequested)")
            return
        }

        isStopRequested = true
        let session = deliverySession
        processingTask = Task { @MainActor [weak self] in
            guard let self, self.deliverySession == session, !Task.isCancelled else { return }
            await self.stopAndProcess()
            if self.deliverySession == session {
                self.isStopRequested = false
            }
        }
    }

    // MARK: - Streaming Pre-connect

    /// Pre-establish a Doubao WebSocket connection so recording starts instantly
    func preconnectStreamingIfNeeded() {
        // Only pre-connect when Doubao is selected and configured
        guard shouldUseStreaming, settings.isConfigured else {
            disconnectPreconnected()
            return
        }
        // Already have a ready connection
        if preconnectedStreamingService != nil { return }

        preconnectTask?.cancel()
        preconnectTask = Task { [weak self] in
            guard let self = self else { return }
            let service = DoubaoStreamingService(
                appId: self.settings.doubaoAppId,
                accessKey: self.settings.doubaoAccessKey,
                resourceId: self.settings.doubaoResourceId,
                language: self.settings.doubaoLanguage
            )
            do {
                try await service.connect()
                guard !Task.isCancelled else {
                    await service.disconnect()
                    return
                }
                await MainActor.run {
                    self.preconnectedStreamingService = service
                    debugLog("Streaming pre-connected")
                }
            } catch {
                debugLog("Streaming pre-connect failed: \(error)")
            }
        }
    }

    private func disconnectPreconnected() {
        preconnectTask?.cancel()
        preconnectTask = nil
        if let service = preconnectedStreamingService {
            preconnectedStreamingService = nil
            Task { await service.disconnect() }
        }
    }

    // MARK: - Recording Flow

    private var shouldUseStreaming: Bool {
        settings.transcriptionProvider.supportsStreaming
    }

    func startRecording(mode: RecordingMode) async {
        debugLog("startRecording called, mode: \(mode)")
        guard !isRecording && !isProcessing && !isReviewing && !isPreparingRecording else {
            debugLog("Already recording or processing, skipping")
            return
        }
        guard settings.isConfigured else {
            let message = settings.configurationError ?? "Please configure API keys in Settings"
            debugLog("Voice input unavailable: \(message)")
            lastError = message
            if settings.transcriptionProvider == .localMLX, settings.localASRBackend == .ane {
                floatingWindowManager.show(with: self)
            }
            return
        }
        // Set the intent before awaiting microphone permission so a key-up
        // event that arrives during startup still belongs to this recording.
        EditLearningTracker.shared.settle()
        restoreDictationAudio()
        sessionIsTranslation = mode == .translateToTargetLanguage
        recordingMode = mode
        deliverySession = UUID()
        let session = deliverySession
        reviewHistoryID = nil
        isPreparingRecording = true
        defer { isPreparingRecording = false }

        do {
            cursorContextTask?.cancel()
            cursorContextTask = nil
            dictationTarget = nil
            targetCaptureError = nil
            activeScene = .chat
            do {
                dictationTarget = try await DictationTarget.captureForRecording()
            } catch TextInsertionError.targetUnavailable {
                targetCaptureError = TextInsertionError.targetUnavailable.localizedDescription
            } catch TextInsertionError.noAccessibilityPermission {
                targetCaptureError = TextInsertionError.noAccessibilityPermission.localizedDescription
            }
            // Editor inspection is optional. Unsupported browser AX providers
            // must not prevent microphone capture; keep their output for review.
            guard session == deliverySession else { return }
            if settings.cursorContextEnabled,
               (enhancementService.usesLoopbackEndpoint || settings.allowCloudContext),
               let target = dictationTarget {
                cursorContextTask = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return "" }
                    return target.readCursorContext()
                }
            }
            if let target = dictationTarget {
                activeScene = DictationScene.resolve(choice: settings.dictationScene,
                    bundleID: target.application.bundleIdentifier ?? "", searchField: target.isSearchField,
                    overrides: settings.appSceneOverrides)
            }
            if !audioInputDeviceManager.usesBLE, !(await audioRecorder.requestPermission()) {
                throw RecordingError.noPermission
            }
            guard session == deliverySession else { return }

            let selectedDeviceID = audioInputDeviceManager.deviceIDForRecording()
            if shouldUseStreaming {
                try await startStreamingRecording(deviceID: selectedDeviceID)
            } else {
                let url: URL
                do {
                    url = try audioRecorder.startRecording(deviceID: selectedDeviceID, useBLE: audioInputDeviceManager.usesBLE)
                } catch where selectedDeviceID != nil {
                    audioInputDeviceManager.fallbackToSystemDefault()
                    url = try audioRecorder.startRecording()
                }
                debugLog("Recording started, saving to: \(url.path)")
            }

            dictationAudioSession = session
            if settings.pauseAndMuteDuringDictation {
                systemAudioMuter.mute()
                mediaPlaybackPauser.pause()
            } else {
                systemAudioMuter.restore()
            }

            isRecording = true
            isStopRequested = false
            recordingStartTime = Date()
            lastError = nil
            lastNotice = targetCaptureError == nil ? nil : "Original editor unavailable. Recording will be kept in the preview for copying."
            partialTranscription = ""

            startLocalDraftsIfNeeded()
            prewarmLocalASRIfNeeded()
            startANEEncodingIfNeeded()
            prewarmLocalLLMIfNeeded(for: recordingMode ?? mode)
            floatingWindowManager.show(with: self)
        } catch {
            guard session == deliverySession else { return }
            cursorContextTask?.cancel()
            cursorContextTask = nil
            dictationTarget = nil
            debugLog("Failed to start recording: \(error)")
            recordingMode = nil
            lastError = error.localizedDescription
        }
    }

    private func startStreamingRecording(deviceID: AudioDeviceID?) async throws {
        let service: DoubaoStreamingService
        if let preconnected = preconnectedStreamingService, await !preconnected.isStale() {
            service = preconnected
            preconnectedStreamingService = nil
            debugLog("Using pre-connected streaming service")
        } else {
            // Discard stale pre-connected service if any
            if let stale = preconnectedStreamingService {
                preconnectedStreamingService = nil
                Task { await stale.disconnect() }
            }
            service = DoubaoStreamingService(
                appId: settings.doubaoAppId,
                accessKey: settings.doubaoAccessKey,
                resourceId: settings.doubaoResourceId,
                language: settings.doubaoLanguage
            )
            try await service.connect()
            debugLog("Streaming WebSocket connected (fresh)")
        }
        // Send init message now — starts the server's audio timeout
        try await service.startSession()
        self.streamingService = service

        finalizedStreamText = ""

        // Listen for events (task runs on @MainActor to avoid per-event hops)
        streamingEventTask = Task { @MainActor [weak self] in
            for await event in service.events {
                guard let self = self else { break }
                switch event {
                case .partial(let text):
                    let fullText = self.finalizedStreamText + text
                    self.partialTranscription = fullText
                    self.processingStage = "Listening..."
                case .final_(let text):
                    self.finalizedStreamText += text
                case .error(let error):
                    debugLog("Streaming error: \(error)")
                    self.lastError = error.localizedDescription
                }
            }
        }

        // Start audio capture and feed to WebSocket
        let capture = StreamingAudioCapture()
        self.streamingCapture = capture
        let levelHandler: (Float, Float) -> Void = { [weak self] average, peak in
            Task { @MainActor [weak self] in
                self?.audioRecorder.updateCapturedLevels(average: average, peak: peak)
            }
        }
        let chunkHandler: (Data) -> Void = { [weak service] data in
            Task { await service?.sendAudio(data) }
        }

        do {
            let recordingURL: URL
            do {
                recordingURL = try capture.start(
                    deviceID: deviceID,
                    useBLE: audioInputDeviceManager.usesBLE,
                    onLevel: levelHandler,
                    onChunk: chunkHandler
                )
            } catch where deviceID != nil {
                audioInputDeviceManager.fallbackToSystemDefault()
                recordingURL = try capture.start(
                    onLevel: levelHandler,
                    onChunk: chunkHandler
                )
            }
            audioRecorder.beginCaptureMonitoring(at: recordingURL)
        } catch {
            streamingCapture = nil
            streamingEventTask?.cancel()
            streamingEventTask = nil
            streamingService = nil
            await service.disconnect()
            throw error
        }
        debugLog("Streaming audio capture started")
    }

    private func startANEEncodingIfNeeded() {
        guard #available(macOS 15, *), settings.transcriptionProvider == .localMLX,
              settings.localASRBackend == .ane, ANEModelBundle.supported, ANEModelBundle.installed else { return }
        let id = deliverySession
        anePreview = nil
        aneRecordingID = id
        aneEncodingTask = Task { [weak self] in
            do {
                // A load already in progress can be used after the hotkey is released.
                try await Task { try await QwenANERunner.shared.prepare() }.value
                var lastByteOffset: UInt64 = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(100))
                    guard let self, self.aneRecordingID == id, self.isRecording else { return }
                    guard self.settings.transcriptionProvider == .localMLX, self.settings.localASRBackend == .ane else {
                        self.anePreview = nil
                        return
                    }
                    let showDraft = self.settings.aneDraftsEnabled
                    let confirmSegments = self.settings.aneConfirmSegmentsEnabled
                    if !showDraft {
                        self.anePreview = nil
                        if !confirmSegments, lastByteOffset >= 30 * 32_000 { continue }
                    }
                    guard let snapshot = await self.audioRecorder.aneSnapshot(after: lastByteOffset) else { continue }
                    try Task.checkCancellation()
                    lastByteOffset = snapshot.endByteOffset
                    do {
                        let preview = try await QwenANERunner.shared.processPause(
                            snapshot.pcm, endByteOffset: lastByteOffset, recordingID: id,
                            language: self.settings.localMLXLanguage, showDraft: showDraft, confirmSegments: confirmSegments
                        )
                        try Task.checkCancellation()
                        guard self.aneRecordingID == id, self.isRecording else { return }
                        if let preview, self.settings.aneDraftsEnabled,
                           self.settings.transcriptionProvider == .localMLX, self.settings.localASRBackend == .ane {
                            self.anePreview = QwenANERecordingPreview(
                                confirmed: SpokenPunctuationFormatter.format(preview.confirmed),
                                draft: SpokenPunctuationFormatter.format(preview.draft)
                            )
                            debugLog("ANE preview visible: confirmed=\(!preview.confirmed.isEmpty), draft=\(!preview.draft.isEmpty)")
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        debugLog("ANE draft update failed: \(error.localizedDescription)")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                debugLog("ANE recording preparation failed: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    private func finishANEEncoding(keepCache: Bool = false) -> UUID? {
        aneEncodingTask?.cancel()
        aneEncodingTask = nil
        let id = aneRecordingID
        aneRecordingID = nil
        if !keepCache {
            anePreview = nil
            if let id, #available(macOS 15, *) {
                Task { await QwenANERunner.shared.discardEncoding(for: id) }
            }
        }
        return id
    }

    private func prewarmLocalASRIfNeeded() {
        guard localDraftWorker == nil, settings.transcriptionProvider == .localMLX,
              settings.localASRBackend == .mlx,
              settings.selectedLocalModelInstalled else { return }
        let recordingID = UUID()
        let modelID = settings.localMLXModel.repoID
        let task = Task {
            await MLXAudioRunner.beginRecordingPrewarm(modelID: modelID, recordingID: recordingID)
        }
        localASRPrewarmRequest = (recordingID, task)
    }

    private func finishLocalASRPrewarm() {
        guard let request = localASRPrewarmRequest else { return }
        localASRPrewarmRequest = nil
        Task {
            await request.task.value
            await MLXAudioRunner.finishRecordingPrewarm(recordingID: request.id)
        }
    }

    private func localLLMPrewarmOperation(
        for mode: RecordingMode
    ) -> EnhancementService.ProcessingTask? {
        if mode == .translateToTargetLanguage {
            return .translation(settings.translationTargetLanguage)
        }
        if settings.enhancementEnabled {
            return .enhancement(activeScene)
        }
        if settings.hasCustomVocabulary {
            return .vocabularyAlignment
        }
        return nil
    }

    private func prewarmLocalLLMIfNeeded(for mode: RecordingMode) {
        guard enhancementService.canPrepareForRecording,
              let operation = localLLMPrewarmOperation(for: mode) else {
            cancelLocalLLMPrewarm()
            return
        }
        if localLLMPrewarmRequest?.operation == operation { return }

        cancelLocalLLMPrewarm()
        debugLog("Preparing LLM request for \(operation)")
        let service = enhancementService
        let task = Task {
            do {
                try await service.prewarm(for: operation)
                try Task.checkCancellation()
                debugLog("Prepared LLM request for \(operation)")
            } catch is CancellationError {
                debugLog("LLM preparation cancelled for \(operation)")
            } catch {
                debugLog("LLM preparation failed for \(operation): \(error.localizedDescription)")
            }
        }
        localLLMPrewarmRequest = (operation, task)
    }

    private func cancelLocalLLMPrewarm() {
        localLLMPrewarmRequest?.task.cancel()
        localLLMPrewarmRequest = nil
    }

    private func stopStreamingAndProcess() async {
        let mode = recordingMode ?? .transcribe
        let wavURL = streamingCapture?.stop()
        streamingCapture = nil
        audioRecorder.endCaptureMonitoring()
        let archiveTask = Task { () throws -> URL? in
            guard let wavURL else { return nil }
            return try await audioRecorder.finalizeRecording(wavURL: wavURL)
        }

        let recordedDuration = audioRecorder.recordingDuration
        if recordedDuration < minimumRecordingDuration {
            streamingEventTask?.cancel()
            streamingEventTask = nil
            await streamingService?.disconnect()
            streamingService = nil
            isRecording = false
            recordingStartTime = nil
            recordingMode = nil
            processingStage = ""
            processingProgress = 0.0
            partialTranscription = ""
            do {
                _ = try await archiveTask.value
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
            lastNotice = shortRecordingNotice(duration: recordedDuration)
            preconnectStreamingIfNeeded()
            return
        }

        isRecording = false
        recordingStartTime = nil
        isProcessing = true
        processingStage = "Finalizing..."

        do {
            try await streamingService?.endAudio()
            debugLog("Sent end-of-audio signal")
            _ = try await archiveTask.value

            // Wait briefly for final result
            try await Task.sleep(nanoseconds: 1_000_000_000)

            streamingEventTask?.cancel()
            streamingEventTask = nil

            // Use the most complete text: partialTranscription has the latest
            // partial view, finalizedStreamText has all locked-in utterances.
            let rawTranscription = partialTranscription.count >= finalizedStreamText.count
                ? partialTranscription : finalizedStreamText
            let transcription = SpokenPunctuationFormatter.format(rawTranscription)
            await streamingService?.disconnect()
            streamingService = nil

            debugLog("Streaming raw transcription result: \(rawTranscription)")
            streamOutput("\n--- Raw transcription (streaming) ---")
            streamOutput(rawTranscription)
            if transcription != rawTranscription {
                debugLog("Spoken punctuation formatted: \(transcription)")
                streamOutput("\n--- Punctuation formatted ---")
                streamOutput(transcription)
            }
            if transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw WhisperError.emptyRecording
            }

            let finalText = try await prepareFinalText(from: transcription, mode: mode)

            // Insert (bail out if cancelled while enhancing)
            try Task.checkCancellation()
            processingProgress = 0.95
            if !finalText.isEmpty {
                if !(try await deliver(text: finalText)) {
                    isProcessing = false
                    recordingMode = nil
                    processingStage = ""
                    return
                }
                debugLog("Inserted text (\(finalText.count) chars)")
            }
            streamOutput("Done!\n")

            lastError = nil
            isProcessing = false
            recordingMode = nil
            processingStage = ""
            processingProgress = 0.0
            partialTranscription = ""

            hideFloatingWindowAfterFeedback(showNotice: lastNotice != nil)
        } catch is CancellationError {
            debugLog("Streaming processing cancelled")
            return
        } catch {
            debugLog("Streaming processing error: \(error)")
            if case WhisperError.emptyRecording = error {
                lastNotice = error.localizedDescription
            } else {
                lastError = error.localizedDescription
            }
            isProcessing = false
            recordingMode = nil
            processingStage = ""
            processingProgress = 0.0
            streamingEventTask?.cancel()
            streamingEventTask = nil
            await streamingService?.disconnect()
            streamingService = nil
        }

        // Pre-connect for next recording
        preconnectStreamingIfNeeded()
    }

    func stopAndProcess() async {
        debugLog("stopAndProcess called, isRecording: \(isRecording)")
        guard isRecording else {
            debugLog("Not recording, skipping")
            return
        }
        let mode = recordingMode ?? .transcribe
        let session = deliverySession
        let stoppedAt = ContinuousClock.now
        let useANE = settings.transcriptionProvider == .localMLX && settings.localASRBackend == .ane
        let recordingID = finishANEEncoding(keepCache: useANE)
        var aneAudioURL: URL?
        stopLocalDrafts()
        finishLocalASRPrewarm()

        defer {
            if let aneAudioURL { try? FileManager.default.removeItem(at: aneAudioURL) }
            if let recordingID, #available(macOS 15, *) {
                Task { await QwenANERunner.shared.discardEncoding(for: recordingID) }
            }
            if session == deliverySession {
                if useANE { anePreview = nil }
                if !partialModelText.isEmpty { partialModelText = "" }
                if activeFallbackModel != nil { activeFallbackModel = nil }
                cursorContextTask?.cancel()
                cursorContextTask = nil
                // A requested review is part of dictation. Release audio if a failure shows the preview.
                if !isReviewing || lastError != nil {
                    restoreDictationAudio()
                }
            }
            cancelLocalLLMPrewarm()
        }

        if shouldUseStreaming {
            await stopStreamingAndProcess()
            return
        }

        let audioURL: URL
        do {
            let completedURL = try await audioRecorder.stopRecording(keepWAV: useANE)
            if useANE {
                aneAudioURL = completedURL?.deletingPathExtension().appendingPathExtension("wav")
            }
            guard session == deliverySession, !Task.isCancelled else { return }
            guard let completedURL else {
                debugLog("No audio URL returned")
                lastError = "No recording to process"
                isRecording = false
                recordingStartTime = nil
                recordingMode = nil
                return
            }
            audioURL = completedURL
        } catch {
            guard session == deliverySession, !Task.isCancelled else { return }
            debugLog("Failed to finalize recording: \(error)")
            lastError = error.localizedDescription
            isRecording = false
            recordingStartTime = nil
            recordingMode = nil
            return
        }

        debugLog("Recording stopped, file: \(audioURL.path)")

        let recordedDuration = audioRecorder.recordingDuration
        if recordedDuration < minimumRecordingDuration {
            debugLog("Recording skipped because duration was \(recordedDuration)s")
            isRecording = false
            recordingStartTime = nil
            recordingMode = nil
            lastError = nil
            lastNotice = shortRecordingNotice(duration: recordedDuration)
            return
        }

        // Check file size and validate
        var fileSize: Int64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: audioURL.path),
           let size = attrs[.size] as? Int64 {
            fileSize = size
            debugLog("Audio file size: \(size) bytes")
        }

        // Check for empty/too short recording
        if fileSize < 1000 {  // Less than 1KB is likely empty
            debugLog("Recording file was empty or invalid, skipping")
            lastNotice = "Recording skipped because the audio file was empty or invalid. No transcription or translation was performed."
            isRecording = false
            recordingStartTime = nil
            recordingMode = nil
            return
        }

        // Check for silence (valid file but no speech detected)
        if audioRecorder.recordingWasSilent {
            debugLog("Recording was silent (max level: \(audioRecorder.maxLevelDuringRecording)), skipping API call")
            lastNotice = "No speech detected. Check that the correct microphone is selected in System Settings → Sound → Input."
            isRecording = false
            recordingStartTime = nil
            recordingMode = nil
            return
        }

        isRecording = false
        recordingStartTime = nil
        isProcessing = true
        processingProgress = 0.0
        partialTranscription = ""
        transcriptionChunkInfo = ""

        do {
            // Step 1: Transcribe using selected provider (with progress for OpenAI)
            debugLog("Starting transcription with \(settings.transcriptionProvider.rawValue)...")
            processingStage = "Transcribing..."
            streamOutput("\n--- Transcribing (\(settings.transcriptionProvider.rawValue))... ---")
            lastStreamedLength = 0
            let rawTranscription: String

            switch settings.transcriptionProvider {
            case .openai:
                rawTranscription = try await whisperService.transcribeWithProgress(audioURL: audioURL) { [weak self] progress in
                    Task { @MainActor in
                        guard let self = self else { return }
                        self.processingProgress = progress.progress * 0.7  // Transcription is 70% of total
                        self.partialTranscription = progress.partialText

                        // Stream partial results to terminal (chunk by chunk)
                        if progress.totalChunks > 1 && !progress.partialText.isEmpty {
                            let currentLength = progress.partialText.count
                            if currentLength > self.lastStreamedLength {
                                let startIndex = progress.partialText.index(progress.partialText.startIndex, offsetBy: self.lastStreamedLength)
                                let newText = String(progress.partialText[startIndex...])
                                streamOutput(newText, newline: false)
                                self.lastStreamedLength = currentLength
                            }
                        }

                        // Track chunk info internally for debugging
                        if progress.totalChunks > 1 {
                            self.transcriptionChunkInfo = "(\(progress.currentChunk)/\(progress.totalChunks))"
                        }
                    }
                }
            case .elevenlabs:
                rawTranscription = try await elevenlabsService.transcribe(audioURL: audioURL)
            case .mistral:
                rawTranscription = try await mistralTranscriptionService.transcribe(audioURL: audioURL)
            case .doubao:
                throw WhisperError.emptyRecording // Doubao is streaming-only; non-streaming path shouldn't reach here
            case .localMLX:
                if settings.localASRBackend == .ane {
                    let language = settings.localMLXLanguage
                    if #available(macOS 15, *), ANEModelBundle.supported {
                        if !(await QwenANERunner.shared.isLoaded()) {
                            try Task.checkCancellation()
                            processingStage = "Loading Qwen3-ASR ANE model…"
                        }
                        try await QwenANERunner.shared.prepare()
                        try Task.checkCancellation()
                        processingStage = "Transcribing with Neural Engine…"
                    }
                    rawTranscription = try await QwenANEAdapter(
                        recordingID: recordingID, useConfirmedSegments: settings.aneConfirmSegmentsEnabled
                    ).transcribe(
                        audioURL: aneAudioURL ?? audioURL, language: language, computeMode: settings.localMLXComputeMode
                    )
                    debugLog("ANE stop to raw transcript: \(stoppedAt.duration(to: .now))")
                } else {
                    rawTranscription = try await mlxTranscriptionService.transcribe(
                        audioURL: audioURL,
                        model: settings.localMLXModel,
                        language: settings.localMLXLanguage,
                        computeMode: settings.localMLXComputeMode,
                        installedModelIDs: Set(settings.localMLXInstalledModels)
                    )
                }
            }

            guard session == deliverySession else { return }
            try Task.checkCancellation()
            let transcription = SpokenPunctuationFormatter.format(rawTranscription)

            debugLog("Raw transcription result: \(rawTranscription)")
            streamOutput("\n\n--- Raw transcription ---")
            streamOutput(rawTranscription)
            if transcription != rawTranscription {
                debugLog("Spoken punctuation formatted: \(transcription)")
                streamOutput("\n--- Punctuation formatted ---")
                streamOutput(transcription)
            }
            // Check for empty transcription
            if transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw WhisperError.emptyRecording
            }

            // Step 2: Correct and optionally translate according to the hotkey mode.
            let finalText = try await prepareFinalText(from: transcription, mode: mode)

            // Step 3: Insert at cursor
            guard session == deliverySession else { return }
            try Task.checkCancellation()
            if useANE {
                anePreview = nil
                debugLog("ANE stop to final text ready: \(stoppedAt.duration(to: .now))")
            }
            debugLog("Inserting text...")
            streamOutput("\n--- Inserting at cursor ---")
            processingProgress = 0.95
            if !(try await deliver(text: finalText)) {
                    isProcessing = false
                    recordingMode = nil
                    processingStage = ""
                    return
                }
            debugLog("Text inserted successfully")
            streamOutput("Done!\n")
            processingProgress = 1.0

            lastError = nil

            // Cleanup
            isProcessing = false
            recordingMode = nil
            processingStage = ""
            processingProgress = 0.0
            partialTranscription = ""
            transcriptionChunkInfo = ""

            // Hide floating window after successful insert (with delay for feedback)
            hideFloatingWindowAfterFeedback(showNotice: lastNotice != nil)
        } catch is CancellationError {
            debugLog("Processing cancelled")
            if session == deliverySession { cancelProcessing() }
            return
        } catch {
            guard session == deliverySession, !Task.isCancelled else { return }
            debugLog("Error: \(error)")
            let isEmptyRecording: Bool
            if case WhisperError.emptyRecording = error { isEmptyRecording = true }
            else if case MistralTranscriptionError.emptyRecording = error { isEmptyRecording = true }
            else if case LocalMLXTranscriptionError.emptyRecording = error { isEmptyRecording = true }
            else { isEmptyRecording = false }

            if isEmptyRecording {
                lastNotice = error.localizedDescription
            } else {
                lastError = error.localizedDescription
            }
            isProcessing = false
            recordingMode = nil
            processingStage = ""
            processingProgress = 0.0
        }

        transcriptionChunkInfo = ""
        debugLog("Processing complete")
    }

    fileprivate func stopBackgroundTasks() {
        primaryLLMHealthTask?.cancel()
        cancelLocalLLMPrewarm()
        finishANEEncoding()
        stopLocalDrafts()
        dictationAudioSession = nil
        systemAudioMuter.restore(fadeIn: false)
        mediaPlaybackPauser.shutDown()
    }

    private func restoreDictationAudio() {
        guard let session = dictationAudioSession else { return }
        mediaPlaybackPauser.resume { [weak self] in
            guard let self, self.dictationAudioSession == session else { return }
            self.dictationAudioSession = nil
            self.systemAudioMuter.restore()
        }
    }

    private func stopLocalDrafts() {
        localDraftSession = UUID()
        localDraftTask?.cancel()
        localDraftTask = nil
        localDraftWorker?.stop()
        localDraftWorker = nil
    }

    private func startLocalDraftsIfNeeded() {
        stopLocalDrafts()
        guard settings.localDraftsEnabled, settings.transcriptionProvider == .localMLX,
              settings.localASRBackend == .mlx,
              settings.selectedLocalModelInstalled else { return }
        let session = localDraftSession
        let worker: LocalDraftWorker
        do {
            worker = try LocalDraftWorker(model: settings.localMLXModel, language: settings.localMLXLanguage)
            localDraftWorker = worker
        } catch {
            debugLog("Could not start live transcription preview: \(error.localizedDescription)")
            return
        }
        localDraftTask = Task { [weak self] in
            defer { worker.stop() }
            guard let self else { return }
            let clock = ContinuousClock()
            let interval = Duration.milliseconds(1250)
            var nextDraft = clock.now + interval
            var lastAudioEnd: UInt64 = 0
            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: nextDraft)
                    let startedAt = clock.now
                    // Include inference in the interval and leave a pause if it overruns.
                    defer { nextDraft = max(startedAt + interval, clock.now + .milliseconds(250)) }
                    guard self.isRecording, self.localDraftSession == session else { return }
                    guard let snapshot = await self.audioRecorder.previewSnapshot(after: lastAudioEnd) else { continue }
                    lastAudioEnd = snapshot.endByteOffset
                    defer { try? FileManager.default.removeItem(at: snapshot.url) }
                    try Task.checkCancellation()
                    let text = try await worker.transcribe(audioURL: snapshot.url)
                    try Task.checkCancellation()
                    guard self.isRecording, self.localDraftSession == session else { return }
                    if let text, self.partialTranscription != text { self.partialTranscription = text }
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, self.localDraftSession == session else { return }
                    self.partialTranscription = ""
                    debugLog("Live transcription preview stopped: \(error.localizedDescription)")
                    return
                }
            }
        }
    }

    private func deliver(text: String, reviewed: Bool = false) async throws -> Bool {
        if dictationTarget == nil {
            reviewHistoryID = TranscriptionHistory.shared.save(text: text, inserted: false, id: reviewHistoryID).id
            beginReview(text: text)
            lastError = targetCaptureError ?? TextInsertionError.targetUnavailable.localizedDescription
            return false
        }
        if settings.reviewBeforeInsertion && !reviewed {
            beginReview(text: text)
            return false
        }
        partialTranscription = text
        let session = deliverySession
        let historyID = reviewHistoryID
        do {
            guard let target = dictationTarget else { throw TextInsertionError.targetUnavailable }
            try await textInserter.insert(text: text, target: target, learnEdits: !sessionIsTranslation)
            TranscriptionHistory.shared.save(text: text, inserted: true, id: historyID)
            // Clipboard settling can outlive cancellation or a new recording.
            // Record the posted paste without clearing that newer session.
            guard session == deliverySession else { throw CancellationError() }
            dictationTarget = nil // consume only after the paste was posted
            reviewHistoryID = nil
            return true
        } catch {
            if error is CancellationError { throw error }
            guard session == deliverySession else { throw CancellationError() }
            reviewHistoryID = TranscriptionHistory.shared.save(text: text, inserted: false, id: historyID).id
            beginReview(text: text)
            throw error
        }
    }

    private func beginReview(text: String) {
        if !isReviewing {
            reviewOriginal = text
            correctionToRemember = ""
            correctionReplacement = ""
        }
        partialTranscription = text
        isReviewing = true
        floatingWindowManager.makeKeyable(true)
    }

    var canRememberCorrection: Bool {
        let heard = correctionToRemember.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = correctionReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
        return !heard.isEmpty && !correct.isEmpty && heard != correct
            && heard.count <= 80 && correct.count <= 80
            && !heard.contains("=>") && !correct.contains("=>")
            && !heard.contains(where: { $0.isNewline }) && !correct.contains(where: { $0.isNewline })
            && reviewOriginal.contains(heard) && partialTranscription.contains(correct)
    }

    func rememberCorrection() {
        guard canRememberCorrection else { return }
        let heard = correctionToRemember.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = correctionReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
        previousCorrectionPairs = settings.correctionPairs
        let retained = settings.correctionPairs.components(separatedBy: .newlines).filter {
            $0.components(separatedBy: "=>").first?.trimmingCharacters(in: .whitespaces) != heard
        }
        settings.correctionPairs = (["\(heard) => \(correct)"] + retained).joined(separator: "\n")
        learnedCorrectionPairs = settings.correctionPairs
        canUndoCorrection = true
    }

    func undoCorrection() {
        if let previousCorrectionPairs, settings.correctionPairs == learnedCorrectionPairs {
            settings.correctionPairs = previousCorrectionPairs
        }
        learnedCorrectionPairs = nil
        previousCorrectionPairs = nil
        canUndoCorrection = false
    }

    func finishReview(insert: Bool) async {
        guard isReviewing, !isProcessing else { return }
        if insert {
            guard canInsertReview else { return }
            let session = deliverySession
            let text = partialTranscription
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            isProcessing = true
            lastError = nil
            lastNotice = nil
            processingStage = "Returning to \(reviewDestination)..."
            reviewHistoryID = TranscriptionHistory.shared.save(text: text, inserted: false, id: reviewHistoryID).id
            defer {
                if deliverySession == session {
                    isProcessing = false
                    processingTask = nil
                    if !isReviewing || lastError != nil {
                        restoreDictationAudio()
                    }
                }
            }
            floatingWindowManager.resignKey()
            let insertionTask = Task { @MainActor in
                do {
                    guard let target = dictationTarget else { throw TextInsertionError.targetUnavailable }
                    try await target.restoreFocus()
                    guard session == deliverySession, !Task.isCancelled else { return }
                    _ = try await deliver(text: text, reviewed: true)
                    isReviewing = false
                    lastError = nil
                    partialTranscription = ""
                    floatingWindowManager.hide()
                } catch {
                    guard session == deliverySession else { return }
                    reviewHistoryID = TranscriptionHistory.shared.save(text: text, inserted: false, id: reviewHistoryID).id
                    lastError = error.localizedDescription
                    floatingWindowManager.makeKeyable(true)
                }
            }
            processingTask = insertionTask
            await insertionTask.value
        } else {
            TranscriptionHistory.shared.save(text: partialTranscription, inserted: false, id: reviewHistoryID)
            reviewHistoryID = nil
            dictationTarget = nil
            isReviewing = false
            lastError = nil
            restoreDictationAudio()
            floatingWindowManager.resignKeyAndActivatePreviousApp()
            floatingWindowManager.hide()
        }
    }

    func copyReview() async {
        guard isReviewing, !isProcessing else { return }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(partialTranscription, forType: .string) else {
            lastError = TextInsertionError.clipboardUnavailable.localizedDescription
            return
        }
        await finishReview(insert: false)
    }

    func dismissFloatingWindow() {
        switch FloatingEscapeAction.resolve(visible: floatingWindowManager.isVisible,
            recording: isRecording, processing: isProcessing, reviewing: isReviewing) {
        case .none:
            return
        case .cancelRecording:
            cancelRecording()
        case .cancelProcessing:
            cancelProcessing()
        case .saveReview:
            // Keep the edited draft even if Escape interrupts focus restoration.
            TranscriptionHistory.shared.save(text: partialTranscription, inserted: false, id: reviewHistoryID)
            cancelProcessing()
            lastNotice = "Draft saved in History"
        case .hide:
            break
        }
        hotkeyManager.isToggleActive = false
        floatingWindowManager.resignKeyAndActivatePreviousApp()
        floatingWindowManager.hide()
    }

    private func hideFloatingWindowAfterFeedback(showNotice: Bool = false) {
        let session = deliverySession
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: showNotice ? .seconds(3) : .milliseconds(500))
            guard let self, self.deliverySession == session,
                  !self.isRecording, !self.isProcessing, !self.isReviewing else { return }
            self.floatingWindowManager.hide()
        }
    }

    private func shortRecordingNotice(duration: TimeInterval) -> String {
        let measuredDuration = String(format: "%.1f", max(0, duration))
        return "Recording skipped: \(measuredDuration) seconds is shorter than the 1-second minimum. No transcription or translation was performed."
    }

    private func prepareFinalText(from rawTranscription: String, mode: RecordingMode) async throws -> String {
        let session = deliverySession
        sessionIsTranslation = mode == .translateToTargetLanguage
        let rules = settings.correctionPairs + "\n" + EditLearningStore.shared.rules
        let transcription = VocabularyCorrections.apply(rawTranscription, rules: rules)
        let context = await cursorContextTask?.value ?? ""
        guard session == deliverySession else { throw CancellationError() }
        cursorContextTask = nil
        cancelLocalLLMPrewarm()
        try Task.checkCancellation()
        guard session == deliverySession else { throw CancellationError() }

        let showPartialText: EnhancementService.PartialTextHandler = { [weak self] text in
            guard let self, self.deliverySession == session, !Task.isCancelled else { return }
            self.partialModelText = text
        }
        let showFallback: EnhancementService.FallbackHandler = { [weak self] model in
            guard let self, self.deliverySession == session, !Task.isCancelled else { return }
            self.activeFallbackModel = model
        }
        do {
            let finalText = try await processWithLLM(
                transcription, mode: mode, context: context,
                onFallback: showFallback, onPartialText: showPartialText
            )
            try Task.checkCancellation()
            guard session == deliverySession else { throw CancellationError() }
            if let activeFallbackModel {
                lastNotice = "Used fallback · \(activeFallbackModel.label)"
            }
            return finalText
        } catch {
            try Task.checkCancellation()
            guard session == deliverySession, !(error is CancellationError) else { throw CancellationError() }
            partialModelText = ""
            activeFallbackModel = nil
            processingStage = "Using original transcript..."
            sessionIsTranslation = false
            lastNotice = mode == .translateToTargetLanguage
                ? "Translation unavailable. Using the original transcript."
                : "AI processing unavailable. Using the original transcript."
            debugLog("LLM processing failed; delivering the transcript.")
            streamOutput("\n--- Original transcript ---")
            streamOutput(transcription)
            processingProgress = 0.9
            return transcription
        }
    }

    private func processWithLLM(
        _ transcription: String, mode: RecordingMode, context: String,
        onFallback: @escaping EnhancementService.FallbackHandler,
        onPartialText: @escaping EnhancementService.PartialTextHandler
    ) async throws -> String {
        if mode == .translateToTargetLanguage {
            let targetLanguage = settings.translationTargetLanguage
            let usesEnhancement = settings.enhancementEnabled
            let operation = usesEnhancement ? "Enhancing and translating" : "Translating"
            debugLog("Starting \(usesEnhancement ? "one-pass enhancement and translation" : "direct translation") to \(targetLanguage.rawValue)...")
            processingStage = "\(operation) to \(targetLanguage.rawValue)..."
            processingProgress = 0.75
            streamOutput("\n--- \(operation) to \(targetLanguage.rawValue)... ---")
            let finalText = try await enhancementService.translate(
                text: transcription, to: targetLanguage, context: context,
                onFallback: onFallback, onPartialText: onPartialText
            )
            debugLog("\(targetLanguage.rawValue) result: \(finalText)")
            streamOutput("\n--- \(targetLanguage.rawValue) result ---")
            streamOutput(finalText)
            processingProgress = 0.9
            return finalText
        }

        var finalText = transcription
        if settings.enhancementEnabled {
            debugLog("Starting enhancement...")
            processingStage = "Enhancing..."
            processingProgress = 0.75
            streamOutput("\n--- Enhancing text... ---")
            finalText = try await enhancementService.enhance(
                text: finalText, scene: activeScene, context: context,
                onFallback: onFallback, onPartialText: onPartialText
            )
            debugLog("Enhanced result: \(finalText)")
            streamOutput("\n--- Enhanced text ---")
            streamOutput(finalText)
        } else if settings.hasCustomVocabulary {
            debugLog("Starting vocabulary alignment...")
            processingStage = "Aligning terminology..."
            processingProgress = 0.75
            streamOutput("\n--- Aligning terminology... ---")
            finalText = try await enhancementService.alignVocabulary(
                text: finalText, context: context, onFallback: onFallback, onPartialText: onPartialText
            )
            debugLog("Vocabulary-aligned result: \(finalText)")
            streamOutput("\n--- Vocabulary-aligned text ---")
            streamOutput(finalText)
        }

        processingProgress = 0.9
        return finalText
    }

    func cancelRecording() {
        deliverySession = UUID()
        processingTask?.cancel()
        processingTask = nil
        isReviewing = false
        reviewHistoryID = nil
        dictationTarget = nil
        cursorContextTask?.cancel()
        cursorContextTask = nil
        finishANEEncoding()
        stopLocalDrafts()
        finishLocalASRPrewarm()
        cancelLocalLLMPrewarm()
        if shouldUseStreaming {
            streamingCapture?.stop(discard: true)
            streamingCapture = nil
            audioRecorder.endCaptureMonitoring()
            streamingEventTask?.cancel()
            streamingEventTask = nil
            if let service = streamingService {
                streamingService = nil
                Task { await service.disconnect() }
            }
        } else {
            audioRecorder.cancelRecording()
        }
        isRecording = false
        recordingStartTime = nil
        recordingMode = nil
        isStartingPushToTalk = false
        pushToTalkReleasePending = false
        isStopRequested = false
        sharedShortcutHoldTask?.cancel()
        sharedShortcutHoldTask = nil
        sharedShortcutStartedRecording = false
        sharedShortcutStopsToggle = false
        partialTranscription = ""
        restoreDictationAudio()
    }

    func cancelProcessing() {
        deliverySession = UUID()
        isReviewing = false
        reviewHistoryID = nil
        dictationTarget = nil
        cursorContextTask?.cancel()
        cursorContextTask = nil
        debugLog("Cancelling processing/enhancement")
        finishANEEncoding()
        stopLocalDrafts()
        finishLocalASRPrewarm()
        cancelLocalLLMPrewarm()
        processingTask?.cancel()
        processingTask = nil
        // Tear down any lingering streaming state
        streamingCapture?.stop(discard: true)
        streamingCapture = nil
        audioRecorder.endCaptureMonitoring()
        streamingEventTask?.cancel()
        streamingEventTask = nil
        if let service = streamingService {
            streamingService = nil
            Task { await service.disconnect() }
        }
        isProcessing = false
        recordingMode = nil
        isStartingPushToTalk = false
        pushToTalkReleasePending = false
        isStopRequested = false
        sharedShortcutHoldTask?.cancel()
        sharedShortcutHoldTask = nil
        sharedShortcutStartedRecording = false
        sharedShortcutStopsToggle = false
        processingStage = ""
        processingProgress = 0.0
        partialTranscription = ""
        partialModelText = ""
        activeFallbackModel = nil
        lastError = nil
        lastNotice = "Processing cancelled"
        restoreDictationAudio()
        hideFloatingWindowAfterFeedback()
        // Re-establish streaming pre-connection if needed
        preconnectStreamingIfNeeded()
    }
}
