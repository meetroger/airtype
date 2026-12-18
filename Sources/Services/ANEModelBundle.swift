import Foundation
import CoreML

struct ANEModelBundle {
    static let name = "Qwen3-ASR 1.7B · ANE"
    static let modelID = "std-qwen3asr-ane/1.7b-lut8-b7e3906"
    static let sourceRevision = "7278e1e70fe206f11671096ffdd38061171dd6e5"
    static let modelNames = ["frontend", "encoder", "decoder_00", "decoder_14", "lm_head"]
    static let dataNames = ["embedding.npy", "mel_filters.npy", "tokenizer.json", "manifest.json"]

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Airtype/CoreML/" + modelID, isDirectory: true)
    }

    static var supported: Bool {
        #if arch(arm64)
        if #available(macOS 15, *) { return true }
        #endif
        return false
    }

    static var installed: Bool {
        let names = dataNames + modelNames.map { $0 + ".mlmodelc" }
        return names.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    static let unavailableMessage = "Qwen3-ASR ANE requires Apple silicon and macOS 15 or later."
    static let missingMessage = "Import the Qwen3-ASR 1.7B ANE model in Settings > Voice Input."

    struct Manifest: Decodable {
        struct Compression: Decodable {
            let scheme: String
            let bits: Int
            let roles: [String]
        }
        let schema_version: Int
        let model_id: String
        let source_revision: String
        let max_audio_seconds: Int
        let token_batch_size: Int
        let max_sequence_length: Int
        let residual_scale: Float
        let head_dim: Int
        let rope_theta: Double
        let prompt_template: String
        let eos_token_ids: [Int]
        let decoder_partitions: [String]
        let weight_compression: Compression
    }

    static func validate(_ directory: URL) throws {
        let manifest = try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        )
        guard manifest.schema_version == 1,
              manifest.model_id == "Qwen/Qwen3-ASR-1.7B",
              manifest.source_revision == sourceRevision,
              manifest.max_audio_seconds == 30, manifest.token_batch_size == 16,
              manifest.max_sequence_length == 1024, manifest.head_dim == 128,
              manifest.residual_scale == 1, manifest.rope_theta == 1_000_000,
              manifest.eos_token_ids == [151643, 151645],
              manifest.prompt_template == "<|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|><|audio_pad|><|audio_end|><|im_end|>\n<|im_start|>assistant\n",
              manifest.decoder_partitions.map({ URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent })
                == ["decoder_00", "decoder_14"],
              manifest.weight_compression.scheme == "palette", manifest.weight_compression.bits == 8,
              Set(manifest.weight_compression.roles) == ["decoder", "lm_head"] else {
            throw ANEError.message("Expected the general Qwen3-ASR 1.7B LUT8 bundle for \(modelID).")
        }
    }

    static func install(from source: URL, status: @Sendable (String) async -> Void) async throws {
        guard supported else { throw ANEError.message(unavailableMessage) }
        try validate(source)
        let fm = FileManager.default
        let destination = directory
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        await status("Importing Core ML model files…")
        for name in dataNames {
            try fm.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        for name in modelNames {
            try Task.checkCancellation()
            let compiled = source.appendingPathComponent(name + ".mlmodelc")
            let target = staging.appendingPathComponent(compiled.lastPathComponent)
            if fm.fileExists(atPath: compiled.path) {
                try fm.copyItem(at: compiled, to: target)
            } else {
                await status("Compiling Core ML model (\(name))…")
                let output = try await MLModel.compileModel(at: source.appendingPathComponent(name + ".mlpackage"))
                defer { try? fm.removeItem(at: output) }
                try fm.moveItem(at: output, to: target)
            }
        }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
    }
}

enum ANEError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
