import Foundation

@MainActor
final class LocalModelManager: ObservableObject {
    @Published var isInstalling = false
    @Published var isRemoving = false
    @Published var statusMessage: String?
    @Published var lastError: String?

    @Published private(set) var isImportingANE = false
    @Published private(set) var aneStatus: String?
    @Published private(set) var aneError: String?

    func importANEModel(from source: URL) async {
        guard !isImportingANE else { return }
        isImportingANE = true
        aneError = nil
        defer { isImportingANE = false }
        do {
            try await ANEModelBundle.install(from: source) { [weak self] status in
                await self?.updateANEStatus(status)
            }
            if #available(macOS 15, *) { await QwenANERunner.shared.unload() }
            aneStatus = "Installed \(ANEModelBundle.name)"
        } catch {
            aneStatus = nil
            aneError = "Could not import Core ML model. \(error.localizedDescription)"
        }
    }

    private func updateANEStatus(_ status: String) {
        aneStatus = status
    }

    func installSelectedModel(settings: Settings = .shared) async {
        guard !settings.selectedLocalModelInstalled else { return }
        isInstalling = true
        statusMessage = nil
        lastError = nil
        defer { isInstalling = false }

        do {
            statusMessage = "Downloading native model snapshot..."
            try await MLXAudioRunner.installModel(modelID: settings.localMLXModel.repoID)

            if !settings.localMLXInstalledModels.contains(settings.localMLXModel.rawValue) {
                settings.localMLXInstalledModels.append(settings.localMLXModel.rawValue)
            }
            statusMessage = "Installed \(settings.localMLXModel.rawValue)"
        } catch {
            statusMessage = nil
            lastError = "Failed to install local model files: \(error.localizedDescription)"
        }
    }

    func removeSelectedModel(settings: Settings = .shared) async {
        guard settings.selectedLocalModelInstalled else { return }
        isRemoving = true
        defer { isRemoving = false }

        await MLXAudioRunner.removeModel(modelID: settings.localMLXModel.repoID)
        settings.localMLXInstalledModels.removeAll { $0 == settings.localMLXModel.rawValue }
        statusMessage = "Removed \(settings.localMLXModel.rawValue)"
        lastError = nil
    }
}

enum LocalModelInstallError: LocalizedError {
    case generic(String)

    var errorDescription: String? {
        switch self {
        case .generic(let message):
            return message
        }
    }
}
