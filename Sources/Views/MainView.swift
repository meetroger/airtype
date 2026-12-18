import AppKit
import ApplicationServices
import HotKey
import ServiceManagement
import SwiftUI

// MARK: - Design Tokens

enum Theme {
    static let bg = Color(NSColor.windowBackgroundColor)
    static let cardBg = Color(NSColor.controlBackgroundColor)
    static let border = Color(NSColor.separatorColor)
    static let textPrimary = Color(NSColor.labelColor)
    static let textSecondary = Color(NSColor.secondaryLabelColor)
    static let textTertiary = Color(NSColor.tertiaryLabelColor)
    static let brand = Color(red: 52/255, green: 211/255, blue: 153/255)     // #34D399
    static let statusGreen = brand
    static let statusOrange = Color(red: 1.0, green: 0.624, blue: 0.039)    // #FF9F0A
    static let statusRed = Color(red: 1.0, green: 0.271, blue: 0.227)       // #FF453A
}

// MARK: - Main View

@MainActor
private final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var isRegistered = false
    @Published private(set) var requiresApproval = false
    @Published private(set) var errorMessage: String?

    init() {
        refresh()
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func refresh() {
        switch SMAppService.mainApp.status {
        case .enabled:
            isRegistered = true
            requiresApproval = false
        case .requiresApproval:
            isRegistered = true
            requiresApproval = true
        case .notRegistered, .notFound:
            isRegistered = false
            requiresApproval = false
        @unknown default:
            isRegistered = false
            requiresApproval = false
        }
    }
}

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case voice = "Voice"
    case ai = "AI"
    case window = "Window"
    case shortcuts = "Shortcuts"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .voice: return "mic.fill"
        case .ai: return "wand.and.stars"
        case .window: return "macwindow"
        case .shortcuts: return "keyboard"
        }
    }
}

struct MainView: View {
    static let windowSize = CGSize(width: 676, height: 700)
    private static let automationSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    @ObservedObject private var editLearning = EditLearningStore.shared
    @ObservedObject var settings: Settings
    @ObservedObject var hotkeyManager: HotkeyManager
    @ObservedObject var audioRecorder: AudioRecorder
    @State private var hasAccessibility = AXIsProcessTrusted()
    @StateObject private var updateChecker = UpdateChecker()
    @StateObject private var localModelManager = LocalModelManager()
    @StateObject private var launchAtLoginManager = LaunchAtLoginManager()
    @State private var availableCustomModels: [String] = []
    @State private var customModelLoadError: String?
    @State private var isLoadingCustomModels = false
    @State private var isEditingEnhancementPrompt = false
    @State private var enhancementPromptDraft = ""
    @State private var selectedSettingsTab: SettingsTab = .general

    var body: some View {
        VStack(spacing: 0) {
            dashboardHeader
            Divider().overlay(Theme.border)
            settingsTabPicker
            Divider().overlay(Theme.border)
            ScrollView {
                VStack(spacing: 16) {
                    if updateChecker.updateAvailable {
                        updateBanner
                    }
                    if selectedSettingsTab == .general && !hasAccessibility {
                        accessibilityBanner
                    }
                    if selectedSettingsTab == .general, let error = settings.configurationError {
                        statusBanner(message: error)
                    }
                    selectedSettingsContent
                }
                .padding(24)
            }
        }
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
        .background(Theme.bg)
        .tint(Theme.brand)
        .onAppear { updateChecker.check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAccessibility = AXIsProcessTrusted()
            launchAtLoginManager.refresh()
        }
        .sheet(isPresented: $isEditingEnhancementPrompt) {
            EnhancementPromptEditor(
                prompt: $enhancementPromptDraft,
                onSave: {
                    settings.enhancementPrompt = enhancementPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    isEditingEnhancementPrompt = false
                },
                onCancel: { isEditingEnhancementPrompt = false }
            )
        }
    }

    private var settingsTabPicker: some View {
        Picker("Settings category", selection: $selectedSettingsTab) {
            ForEach(SettingsTab.allCases) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.large)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var selectedSettingsContent: some View {
        switch selectedSettingsTab {
        case .general:
            applicationSection
            permissionsSection
        case .voice:
            voiceInputSection
        case .ai:
            enhancementSection
        case .window:
            floatingWindowSection
        case .shortcuts:
            shortcutsSection
        }
    }

    // MARK: - Application

    private var applicationSection: some View {
        SettingsSection(title: "Application", icon: "gearshape.fill") {
            SettingsCard {
                Toggle(isOn: Binding(
                    get: { launchAtLoginManager.isRegistered },
                    set: { launchAtLoginManager.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at login")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Start Airtype silently in the menu bar when you sign in")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .toggleStyle(.switch)

                if launchAtLoginManager.requiresApproval {
                    SettingsCardDivider()
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.statusOrange)
                        Text("Approval required in System Settings → General → Login Items")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                    }
                } else if let errorMessage = launchAtLoginManager.errorMessage {
                    SettingsCardDivider()
                    HStack(spacing: 8) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.statusRed)
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                    }
                }
            }
        }
    }

    // MARK: - Header

    private var dashboardHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.circle.fill")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(settings.isConfigured ? Theme.statusGreen : Theme.statusOrange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Airtype")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                HStack(spacing: 4) {
                    Circle()
                        .fill(settings.isConfigured ? Theme.statusGreen : Theme.statusOrange)
                        .frame(width: 6, height: 6)
                    Text(settings.isConfigured ? "Ready" : "Setup required")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    // MARK: - Status Banner

    private func statusBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.statusOrange)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
        }
        .padding(12)
        .background(Theme.statusOrange.opacity(0.1))
        .clipShape(.rect(cornerRadius: 8))
    }

    // MARK: - Accessibility Banner

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.statusOrange)
            Text("Accessibility permission required for text insertion")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("Grant Access") {
                openAccessibilitySettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(Theme.statusOrange.opacity(0.1))
        .clipShape(.rect(cornerRadius: 8))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAccessibility = AXIsProcessTrusted()
        }
    }

    // MARK: - Update Banner

    private var updateBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.brand)
            Text("Airtype \(updateChecker.latestVersion) available")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("Download") {
                if let url = updateChecker.downloadURL {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(Theme.brand.opacity(0.1))
        .clipShape(.rect(cornerRadius: 8))
    }

    // MARK: - Voice Input

    private var voiceInputSection: some View {
        SettingsSection(title: "Voice Input", icon: "mic.fill") {
            SettingsCard {
                SettingsCardRow(label: "Service") {
                    Picker("", selection: $settings.transcriptionProvider) {
                        ForEach(TranscriptionProvider.allCases) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .labelsHidden()
                }

                SettingsCardDivider()

                if settings.transcriptionProvider == .elevenlabs {
                    elevenlabsSettings
                } else if settings.transcriptionProvider == .mistral {
                    mistralTranscriptionSettings
                } else if settings.transcriptionProvider == .doubao {
                    doubaoSettings
                } else if settings.transcriptionProvider == .localMLX {
                    localASRSettings
                } else {
                    openaiTranscriptionSettings
                }

                if let error = settings.configurationError {
                    SettingsCardDivider()
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.statusOrange)
                }
            }

            SettingsCard {
                Toggle(isOn: $settings.pauseAndMuteDuringDictation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pause media and mute system audio")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Pause Apple Music, Spotify, and Google Chrome while you dictate, then resume and fade audio back in.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .toggleStyle(.switch)

                if settings.pauseAndMuteDuringDictation {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("When macOS asks, allow AirType to control your player.")
                        Link("Open Automation Settings", destination: Self.automationSettingsURL)
                        Text("For Chrome, enable View → Developer → Allow JavaScript from Apple Events.")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }

                SettingsCardDivider()

                SettingsCardRow(label: "Recording History") {
                    HStack(spacing: 10) {
                        Text("Completed recordings are saved locally")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Open in Finder") {
                            openRecordingsFolder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func openRecordingsFolder() {
        do {
            let directoryURL = try AudioRecorder.ensureRecordingsDirectory()
            guard NSWorkspace.shared.selectFile(
                nil,
                inFileViewerRootedAtPath: directoryURL.path
            ) else {
                throw CocoaError(.fileNoSuchFile)
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn’t Open Recordings Folder"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private var elevenlabsSettings: some View {
        Group {
            SettingsCardRow(label: "API Key") {
                HStack(spacing: 6) {
                    SecureField("xi-...", text: $settings.elevenlabsApiKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    apiKeyLink(url: settings.transcriptionProvider.apiKeyURL)
                }
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Model") {
                Picker("", selection: $settings.elevenlabsModel) {
                    ForEach(Settings.elevenlabsModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private var openaiTranscriptionSettings: some View {
        Group {
            SettingsCardRow(label: "API Key") {
                HStack(spacing: 6) {
                    SecureField("sk-...", text: $settings.openaiTranscriptionApiKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    apiKeyLink(url: settings.transcriptionProvider.apiKeyURL)
                }
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Model") {
                Picker("", selection: $settings.openaiTranscriptionModel) {
                    ForEach(Settings.openaiTranscriptionModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private var mistralTranscriptionSettings: some View {
        Group {
            SettingsCardRow(label: "API Key") {
                HStack(spacing: 6) {
                    SecureField("...mistral key...", text: $settings.mistralTranscriptionApiKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    apiKeyLink(url: settings.transcriptionProvider.apiKeyURL)
                }
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Model") {
                Picker("", selection: $settings.mistralTranscriptionModel) {
                    ForEach(Settings.mistralTranscriptionModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private var doubaoSettings: some View {
        Group {
            SettingsCardRow(label: "App ID") {
                HStack(spacing: 6) {
                    TextField("123456789", text: $settings.doubaoAppId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    apiKeyLink(url: settings.transcriptionProvider.apiKeyURL)
                }
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Access Token") {
                SecureField("your-access-token", text: $settings.doubaoAccessKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Resource ID") {
                Picker("", selection: $settings.doubaoResourceId) {
                    ForEach(Settings.doubaoResourceIds, id: \.self) { rid in
                        Text(rid).tag(rid)
                    }
                }
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Language") {
                Picker("", selection: $settings.doubaoLanguage) {
                    ForEach(Settings.doubaoLanguages, id: \.self) { lang in
                        Text(lang).tag(lang)
                    }
                }
                .labelsHidden()
            }
        }
    }

    private var localASRSettings: some View {
        Group {
            SettingsCardRow(label: "Backend") {
                Picker("", selection: $settings.localASRBackend) {
                    ForEach(Settings.LocalASRBackend.allCases) { backend in
                        Text(backend.title).tag(backend)
                    }
                }
                .labelsHidden()
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Language") {
                Picker("", selection: $settings.localMLXLanguage) {
                    ForEach(LocalMLXLanguage.allCases) { language in
                        Text(language.rawValue).tag(language)
                    }
                }
                .labelsHidden()
            }
            SettingsCardDivider()
            if settings.localASRBackend == .ane {
                localANESettings
            } else {
                localMLXSettings
            }
        }
    }

    private var localANESettings: some View {
        Group {
            SettingsCardRow(label: "Compute") {
                Text("Core ML · CPU + Neural Engine")
            }
            SettingsCardDivider()
            Toggle("Live transcription preview", isOn: $settings.aneDraftsEnabled)
                .toggleStyle(.switch)
                .help("Shows a draft after about half a second of quiet. AirType transcribes the full recording when you stop.")
            Toggle("Confirm segments while recording", isOn: $settings.aneConfirmSegmentsEnabled)
                .toggleStyle(.switch)
                .help("Reuses stable speech segments after longer pauses so only unresolved audio needs transcription when you stop.")
            SettingsCardDivider()
            SettingsCardRow(label: "Model Files") {
                HStack {
                    Text(ANEModelBundle.supported
                         ? (ANEModelBundle.installed ? "Installed" : "Import required")
                         : ANEModelBundle.unavailableMessage)
                    Spacer()
                    Button("Import Folder…") {
                        let picker = NSOpenPanel()
                        picker.canChooseDirectories = true
                        picker.canChooseFiles = false
                        picker.message = "Choose the general Qwen3-ASR 1.7B LUT8 Core ML model folder."
                        picker.begin { response in
                            if response == .OK, let url = picker.url {
                                Task { await localModelManager.importANEModel(from: url) }
                            }
                        }
                    }
                    .disabled(!ANEModelBundle.supported || localModelManager.isImportingANE)
                }
            }
            if let status = localModelManager.aneStatus {
                SettingsCardDivider()
                Text(status).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            if let error = localModelManager.aneError {
                SettingsCardDivider()
                Text(error).font(.system(size: 11)).foregroundStyle(Theme.statusRed)
            }
            SettingsCardDivider()
            SettingsCardRow(label: "Model Source") {
                Link("Standard ASR · 1.7B LUT8",
                     destination: URL(string: "https://github.com/standard-voice/std_qwen3asr_ane/tree/b7e3906#install-and-transcribe")!)
            }
        }
    }

    private var localMLXSettings: some View {
        Group {
            SettingsCardRow(label: "Model") {
                Picker("", selection: $settings.localMLXModel) {
                    ForEach(LocalMLXModel.allCases) { model in
                        Text(model.rawValue).tag(model)
                    }
                }
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
            }
            SettingsCardDivider()
            Toggle("Live transcription preview", isOn: $settings.localDraftsEnabled)
                .toggleStyle(.switch)
                .help("Previews recent speech while recording. The final transcript uses the full recording.")
            SettingsCardDivider()
            SettingsCardRow(label: "Model Files") {
                HStack(spacing: 8) {
                    Text(settings.selectedLocalModelInstalled ? "Installed" : "Not installed")
                        .font(.system(size: 11))
                        .foregroundStyle(settings.selectedLocalModelInstalled ? Theme.statusGreen : Theme.textSecondary)
                    if settings.selectedLocalModelInstalled {
                        Text("(\(ByteCountFormatter.string(fromByteCount: settings.selectedLocalModelFileSizeBytes, countStyle: .file)))")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button("Install") {
                        Task { await localModelManager.installSelectedModel(settings: settings) }
                    }
                    .disabled(settings.selectedLocalModelInstalled || localModelManager.isInstalling)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            if let status = localModelManager.statusMessage {
                SettingsCardDivider()
                SettingsCardRow(label: "Install Status") {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if let error = localModelManager.lastError {
                SettingsCardDivider()
                SettingsCardRow(label: "Install Error") {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.statusRed)
                }
            }
            SettingsCardDivider()
            SettingsDisclosure(title: "Advanced Local Model Settings") {
                SettingsCardRow(label: "Compute") {
                    Picker("", selection: $settings.localMLXComputeMode) {
                        ForEach(LocalMLXComputeMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
                SettingsCardDivider()
                SettingsCardRow(label: "Model Repo") {
                    Text(settings.localMLXModel.repoID)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                SettingsCardDivider()
                SettingsCardRow(label: "Local Path") {
                    HStack(spacing: 8) {
                        Text(Settings.localModelDirectoryURL(for: settings.localMLXModel).path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Reveal") {
                            let directoryURL = Settings.localModelDirectoryURL(for: settings.localMLXModel)
                            if !FileManager.default.fileExists(atPath: directoryURL.path) {
                                try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                            }
                            NSWorkspace.shared.activateFileViewerSelecting([directoryURL])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                if settings.selectedLocalModelInstalled {
                    SettingsCardDivider()
                    Button("Remove Local Model") {
                        Task { await localModelManager.removeSelectedModel(settings: settings) }
                    }
                    .disabled(localModelManager.isRemoving)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Enhancement

    private var enhancementSection: some View {
        SettingsSection(title: "AI Processing", icon: "wand.and.stars") {
            SettingsCard {
                Toggle(isOn: $settings.enhancementEnabled) {
                    Text("Enhance transcription").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .help("Correct recognition errors, add punctuation, and format text.")
                SettingsCardDivider()
                Toggle(isOn: $settings.reviewBeforeInsertion) {
                    Text("Review before inserting").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
            }

            if settings.enhancementEnabled || settings.translateOnLongPress || settings.hasCustomVocabulary {
                primaryLLMSettings
            }

            SettingsCard {
                SettingsDisclosure(title: "Fallback LLM") {
                    backupLLMSettings
                }
                SettingsCardDivider()
                SettingsDisclosure(title: "Vocabulary & Replacements") {
                    vocabularySettings
                }
                SettingsCardDivider()
                SettingsDisclosure(title: "Advanced AI Settings") {
                    advancedAISettings
                }
            }
        }
    }

    private var primaryLLMSettings: some View {
        SettingsCard {
            SettingsCardRow(label: "Primary Provider", horizontal: true) {
                Picker("Primary Provider", selection: $settings.enhancementProvider) {
                    ForEach(EnhancementProvider.allCases) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }
                .labelsHidden()
            }

            if settings.enhancementProvider.requiresApiKey || settings.enhancementProvider == .custom {
                SettingsCardRow(label: "API Key", horizontal: true) {
                    HStack(spacing: 6) {
                        SecureField(settings.enhancementProvider.apiKeyPlaceholder, text: Binding(
                            get: { settings.currentEnhancementApiKey },
                            set: { settings.currentEnhancementApiKey = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        apiKeyLink(url: settings.enhancementProvider.apiKeyURL)
                    }
                }
            }

            if settings.enhancementProvider.requiresCustomURL {
                SettingsCardRow(label: "Base URL", horizontal: true) {
                    TextField(settings.enhancementProvider.baseURL, text: Binding(
                        get: { settings.currentEnhancementBaseURL },
                        set: {
                            settings.currentEnhancementBaseURL = $0
                            availableCustomModels = []
                            customModelLoadError = nil
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                }
            }

            SettingsCardRow(label: "Model", horizontal: true) {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        TextField(settings.enhancementProvider.defaultModel, text: Binding(
                            get: { settings.currentEnhancementModel },
                            set: { settings.currentEnhancementModel = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))

                        ModelCheckView(settings: settings)

                        if settings.enhancementProvider == .custom {
                            Menu {
                                ForEach(availableCustomModels, id: \.self) { model in
                                    Button(model) { settings.currentEnhancementModel = model }
                                }
                            } label: {
                                Image(systemName: "list.bullet")
                            }
                            .menuStyle(.borderlessButton)
                            .frame(width: 24)
                            .disabled(availableCustomModels.isEmpty)
                            .help("Select a model returned by the endpoint")

                            Button(action: loadCustomModels) {
                                if isLoadingCustomModels {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(isLoadingCustomModels)
                            .help("Load models from /models")
                        }
                    }

                    if settings.enhancementProvider == .custom {
                        if let customModelLoadError {
                            Text(customModelLoadError)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.statusRed)
                        } else if !availableCustomModels.isEmpty {
                            Text("\(availableCustomModels.count) models available")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }

            if settings.enhancementProvider.requiresApiKey && settings.currentEnhancementApiKey.isEmpty {
                Label("API key required", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.statusOrange)
            }
        }
    }

    @ViewBuilder
    private var backupLLMSettings: some View {
        SettingsCardRow(label: "Provider", horizontal: true) {
            Picker("Fallback Provider", selection: $settings.backupLLMProvider) {
                Text("Off").tag(nil as EnhancementProvider?)
                ForEach(EnhancementProvider.allCases) { provider in
                    Text(provider.rawValue).tag(Optional(provider))
                }
            }
            .labelsHidden()
        }

        if let provider = settings.backupLLMProvider {
            Text("AirType sends the transcript to this provider if the primary request fails.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            if provider.requiresCustomURL {
                SettingsCardRow(label: "Base URL", horizontal: true) {
                    TextField(provider.baseURL, text: $settings.backupLLMBaseURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }
            if provider.requiresApiKey || provider == .custom {
                SettingsCardRow(label: "API Key", horizontal: true) {
                    HStack(spacing: 6) {
                        SecureField(provider.apiKeyPlaceholder, text: $settings.backupLLMAPIKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        apiKeyLink(url: provider.apiKeyURL)
                    }
                }
            }
            if provider == .claude {
                claudeWorkspaceField($settings.backupClaudeWorkspaceID)
            }
            SettingsCardRow(label: "Model", horizontal: true) {
                HStack(spacing: 6) {
                    TextField(provider.defaultModel, text: $settings.backupLLMModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    ModelCheckView(settings: settings, checksBackup: true)
                }
            }
        }
    }

    @ViewBuilder
    private var vocabularySettings: some View {
        SettingsCardRow(label: "Preferred Spellings") {
            Text("Enter one term per line. The model uses matching spellings even if enhancement is off.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            settingsTextEditor($settings.customVocabulary, height: 100)
                .accessibilityLabel("Preferred spellings")
        }
        SettingsCardRow(label: "Local Replacements") {
            Text("Enter one exact, case-sensitive pair per line, in the form misheard => correct.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            settingsTextEditor($settings.correctionPairs, height: 80)
                .accessibilityLabel("Local replacements")
        }
        SettingsCardDivider()
        Toggle("Learn corrections made after insertion", isOn: $settings.automaticEditLearningEnabled)
            .onChange(of: settings.automaticEditLearningEnabled) { _, enabled in
                if !enabled {
                    EditLearningTracker.shared.abandon()
                    EditLearningNoticeController.shared.hide()
                }
            }
        Text("Checks short word pairs with your AI model and saves corrections you approve on this Mac.")
            .font(.system(size: 11)).foregroundStyle(.secondary)
        if editLearning.canUndo {
            Button("Undo last learned correction") {
                EditLearningTracker.shared.abandon()
                editLearning.undoLast()
                EditLearningNoticeController.shared.hide()
            }
        }
        if !editLearning.entries.isEmpty {
            Text("Automatically learned (\(editLearning.entries.count))")
                .font(.system(size: 12, weight: .medium))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(editLearning.entries) { entry in
                        HStack {
                            Text("\(entry.pair.from) → \(entry.pair.to)")
                                .font(.system(size: 11)).textSelection(.enabled)
                            Spacer()
                            Button("Remove") {
                                EditLearningTracker.shared.abandon()
                                editLearning.remove(entry.id)
                                EditLearningNoticeController.shared.hide()
                            }.controlSize(.small)
                        }
                    }
                }
            }.frame(maxHeight: 150)
            Button("Clear learned corrections") {
                EditLearningTracker.shared.abandon()
                editLearning.clear()
                EditLearningNoticeController.shared.hide()
            }.controlSize(.small)
        }
    }

    @ViewBuilder
    private var advancedAISettings: some View {
        if settings.enhancementProvider == .claude {
            claudeWorkspaceField($settings.enhancementClaudeWorkspaceID)
            SettingsCardDivider()
        }
        SettingsCardRow(label: "Correction Prompt") {
            Button("Edit Prompt…") {
                enhancementPromptDraft = settings.enhancementPrompt
                isEditingEnhancementPrompt = true
            }
            .controlSize(.small)
            .disabled(!settings.enhancementEnabled)
        }
        SettingsCardDivider()
        Toggle("Use nearby cursor text for spelling", isOn: $settings.cursorContextEnabled)
        Toggle("Allow editor text to be sent to remote AI", isOn: $settings.allowCloudContext)
            .disabled(!settings.cursorContextEnabled && !settings.automaticEditLearningEnabled)
        Text("Applies to nearby cursor text and word pairs checked for correction learning.")
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
        SettingsCardDivider()
        Picker("Output style", selection: $settings.dictationScene) {
            ForEach(DictationScene.allCases, id: \.rawValue) { scene in
                Text(scene.rawValue).tag(scene.rawValue)
            }
        }
        SettingsCardRow(label: "App Overrides") {
            Text("Enter a bundle identifier followed by => Chat, Email, Search, or Coding / Prompt.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            settingsTextEditor($settings.appSceneOverrides, height: 55)
                .accessibilityLabel("App overrides")
        }
    }

    private func claudeWorkspaceField(_ workspaceID: Binding<String>) -> some View {
        SettingsCardRow(label: "Claude Workspace ID", horizontal: true) {
            TextField("Required for keys without a workspace scope", text: workspaceID)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func settingsTextEditor(_ text: Binding<String>, height: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(height: height)
            .background(Theme.bg)
            .clipShape(.rect(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.border, lineWidth: 1))
    }

    private func loadCustomModels() {
        isLoadingCustomModels = true
        customModelLoadError = nil

        Task { @MainActor in
            do {
                let models = try await EnhancementService(settings: settings).fetchAvailableModels()
                availableCustomModels = models
                if models.isEmpty {
                    customModelLoadError = "The endpoint returned no models"
                }
            } catch {
                availableCustomModels = []
                customModelLoadError = error.localizedDescription
            }
            isLoadingCustomModels = false
        }
    }

    // MARK: - Floating Window

    private var floatingWindowSection: some View {
        SettingsSection(title: "Floating Window", icon: "macwindow") {
            SettingsCard {
                SettingsCardRow(label: "Position") {
                    Picker("", selection: $settings.floatingWindowPosition) {
                        ForEach(FloatingWindowPosition.allCases) { position in
                            Text(position.rawValue).tag(position)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
        }
    }

    // MARK: - Shortcuts

    private var shortcutsSection: some View {
        SettingsSection(title: "Shortcuts", icon: "keyboard") {
            SettingsCard {
                Toggle(isOn: $settings.translateOnLongPress) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Translate on long press")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("When enabled, hold and release to translate into the selected language; otherwise, hold and release to transcribe")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .toggleStyle(.switch)

                if settings.translateOnLongPress {
                    SettingsCardDivider()

                    SettingsCardRow(label: "Target language") {
                        Picker("", selection: $settings.translationTargetLanguage) {
                            ForEach(TranslationTargetLanguage.allCases) { language in
                                Text(language.rawValue).tag(language)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                    }
                }
            }

            SettingsCard {
                ShortcutRecorderRow(
                    name: "Push-to-talk",
                    description: settings.translateOnLongPress
                        ? "Hold to record, release to translate into \(settings.translationTargetLanguage.rawValue)"
                        : "Hold to record, release to transcribe in the original language",
                    currentKeyCode: settings.pushToTalkKeyCode,
                    currentModifiers: settings.pushToTalkModifiers,
                    defaultKeyCode: Settings.defaultPushToTalkKeyCode,
                    defaultModifiers: Settings.defaultPushToTalkModifiers,
                    hotkeyManager: hotkeyManager,
                    onSave: { keyCode, modifiers in
                        settings.pushToTalkKeyCode = keyCode
                        settings.pushToTalkModifiers = modifiers
                        hotkeyManager.rebindHotkeys()
                    }
                )

                SettingsCardDivider()

                ShortcutRecorderRow(
                    name: "Toggle mode",
                    description: "Press to start/stop and transcribe in the original language",
                    currentKeyCode: settings.toggleModeKeyCode,
                    currentModifiers: settings.toggleModeModifiers,
                    defaultKeyCode: Settings.defaultToggleModeKeyCode,
                    defaultModifiers: Settings.defaultToggleModeModifiers,
                    hotkeyManager: hotkeyManager,
                    onSave: { keyCode, modifiers in
                        settings.toggleModeKeyCode = keyCode
                        settings.toggleModeModifiers = modifiers
                        hotkeyManager.rebindHotkeys()
                    }
                )
            }

            if settings.pushToTalkKeyCode == settings.toggleModeKeyCode
                && settings.pushToTalkModifiers == settings.toggleModeModifiers {
                SettingsCard {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "hand.tap")
                            .foregroundStyle(Theme.brand)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Shared shortcut mode")
                                .font(.system(size: 12, weight: .medium))
                            Text(settings.translateOnLongPress
                                ? "Tap to start or stop normal transcription. Hold to translate to \(settings.translationTargetLanguage.rawValue), then release to insert."
                                : "Tap to start or stop normal transcription. Hold to record, then release to transcribe and insert.")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        SettingsSection(title: "Permissions", icon: "lock.shield") {
            SettingsCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Microphone")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Required for voice recording")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    if audioRecorder.hasPermission {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.statusGreen)
                    } else {
                        Button("Grant Access") {
                            Task {
                                let granted = await audioRecorder.requestPermission()
                                if !granted {
                                    openMicrophoneSettings()
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                SettingsCardDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accessibility")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Required for text insertion")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button(hasAccessibility ? "Open Settings" : "Grant Access") {
                        openAccessibilitySettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func apiKeyLink(url: URL?) -> some View {
        if let url {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10))
                    Text("Get API Key")
                        .font(.system(size: 11))
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.brand)
            .controlSize(.small)
        }
    }

    private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openAccessibilitySettings() {
        if !AXIsProcessTrusted() {
            // Ask TCC for trust before opening System Settings. Merely opening
            // the pane does not initiate an Accessibility permission request.
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptKey: true] as CFDictionary
            let trusted = AXIsProcessTrustedWithOptions(options)
            debugLog("Accessibility permission request returned: \(trusted)")
        }

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct EnhancementPromptEditor: View {
    @Binding var prompt: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Correction Prompt")
                    .font(.system(size: 16, weight: .semibold))
                Text("This system prompt controls transcription correction, filler words, self-corrections, and formatting.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }

            TextEditor(text: $prompt)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Theme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Theme.border, lineWidth: 1)
                )

            HStack {
                Button("Restore Default") {
                    prompt = Settings.defaultEnhancementPrompt
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 600, height: 520)
        .background(Theme.bg)
    }
}

// MARK: - Components

struct SettingsSection<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    init(title: String, icon: String = "gear", @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
            }

            content
        }
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(Theme.cardBg)
        .clipShape(.rect(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Theme.border, lineWidth: 1)
        )
    }
}

private struct SettingsDisclosure<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @State private var isExpanded = false

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
        }
    }
}

struct SettingsCardRow<Content: View>: View {
    let label: String
    var horizontal = false
    @ViewBuilder let content: Content

    var body: some View {
        if horizontal {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                labelText.frame(width: 120, alignment: .leading)
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                labelText
                content
            }
        }
    }

    private var labelText: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
    }
}

struct SettingsCardDivider: View {
    var body: some View {
        Divider()
            .overlay(Theme.border)
    }
}

struct ShortcutRecorderRow: View {
    let name: String
    let description: String
    let currentKeyCode: UInt32
    let currentModifiers: UInt32
    let defaultKeyCode: UInt32
    let defaultModifiers: UInt32
    let hotkeyManager: HotkeyManager
    let onSave: (UInt32, UInt32) -> Void

    @State private var isRecording = false
    @State private var eventMonitor: Any?

    private var displayString: String {
        Settings.shortcutDisplayString(keyCode: currentKeyCode, modifiers: currentModifiers)
    }

    private var isDefault: Bool {
        currentKeyCode == defaultKeyCode && currentModifiers == defaultModifiers
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                Text(description)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if !isDefault {
                Button("Reset") {
                    onSave(defaultKeyCode, defaultModifiers)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            }
            Button(action: { startRecording() }) {
                Text(isRecording ? "Press shortcut..." : displayString)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(isRecording ? Color.accentColor.opacity(0.2) : Theme.bg)
                    .clipShape(.rect(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(isRecording ? Color.accentColor : Theme.border, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
    }

    @MainActor private func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        hotkeyManager.disable()

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            let keyCode = UInt32(event.keyCode)
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            if keyCode == 53 && modifiers.isEmpty {
                stopRecording()
                return nil
            }

            let carbonMods = modifiers.carbonFlags
            if carbonMods == 0 {
                return nil
            }

            let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
            if modifierKeyCodes.contains(event.keyCode) {
                return nil
            }

            onSave(keyCode, carbonMods)
            stopRecording()
            return nil
        }
    }

    @MainActor private func stopRecording() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        isRecording = false
        hotkeyManager.enable()
    }
}
