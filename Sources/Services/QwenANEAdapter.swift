import Accelerate
import AVFoundation
import CoreML
import Foundation

struct QwenANEAdapter: LocalASRAdapter {
    var recordingID: UUID? = nil
    var useConfirmedSegments = true

    func transcribe(
        audioURL: URL,
        language: LocalMLXLanguage,
        computeMode: LocalMLXComputeMode
    ) async throws -> String {
        guard ANEModelBundle.supported, #available(macOS 15, *) else {
            throw ANEError.message(ANEModelBundle.unavailableMessage)
        }
        return try await QwenANERunner.shared.transcribe(
            audioURL, language: language, recordingID: recordingID, useConfirmedSegments: useConfirmedSegments
        )
    }
}

struct QwenANERecordingPreview {
    let confirmed: String
    let draft: String
}

@available(macOS 15, *)
actor QwenANERunner {
    static let shared = QwenANERunner()
    private var runtime: QwenANERuntime?
    private var loadedManifest: Date?
    private var cachedRecording: UUID?
    private var encoding = QwenANEEncodingCache()
    private var encodedSamples = 0
    private var confirmedEnd = 0
    private var confirmedSegments: [String] = []
    private var recordingLanguage: LocalMLXLanguage?
    private var candidate: (speechEnd: Int, text: String)?
    private var checkedPause: Int?
    private let quietThreshold: Float = 0.01 // -40 dBFS RMS.
    private let levelBlock = 800 // 50 ms at 16 kHz.

    func isLoaded() -> Bool {
        runtime != nil && loadedManifest == Self.manifestDate
    }

    private static var manifestDate: Date? {
        try? ANEModelBundle.directory.appendingPathComponent("manifest.json")
            .resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    func unload() {
        runtime = nil
        loadedManifest = nil
        if let cachedRecording { discardEncoding(for: cachedRecording) }
    }

    func discardEncoding(for id: UUID) {
        guard cachedRecording == id else { return }
        cachedRecording = nil
        encoding = QwenANEEncodingCache()
        encodedSamples = 0
        confirmedEnd = 0
        confirmedSegments = []
        recordingLanguage = nil
        candidate = nil
        checkedPause = nil
    }

    func processPause(
        _ pcm: Data, endByteOffset: UInt64, recordingID: UUID,
        language: LocalMLXLanguage, showDraft: Bool, confirmSegments: Bool
    ) throws -> QwenANERecordingPreview? {
        try Task.checkCancellation()
        guard let runtime, isLoaded() else { return nil }
        if cachedRecording != recordingID || recordingLanguage != language {
            if let cachedRecording { discardEncoding(for: cachedRecording) }
            cachedRecording = recordingID
            recordingLanguage = language
        }
        let samples = pcm.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 }
        }
        let end = Int(endByteOffset / 2)
        let offset = end - samples.count
        let start = max(offset, confirmedEnd)
        let minimumConfirmationSilence = 19_200 // 1.2 seconds.

        if confirmSegments, start == confirmedEnd, let candidate,
           candidate.speechEnd - start >= 32_000,
           end - candidate.speechEnd >= minimumConfirmationSilence,
           checkedPause != candidate.speechEnd {
            // A decode can outlast the pause that launched it. Check the
            // recorded interval at the candidate, even if speech has resumed.
            let quietStart = candidate.speechEnd - offset
            let quietEnd = quietStart + minimumConfirmationSilence
            checkedPause = candidate.speechEnd
            if stride(from: quietStart, to: quietEnd, by: levelBlock).allSatisfy({ isQuiet(samples, at: $0) }) {
                // Keep 400 ms of verified quiet on the earlier side of the cut.
                let cut = candidate.speechEnd + 6_400
                let segment = Array(samples[(start - offset)..<(cut - offset)])
                let verified = try decodeRecordingWindow(segment, start: start, language: language, runtime: runtime)
                try Task.checkCancellation()
                if verified == candidate.text, verified.filter({ $0.isLetter || $0.isNumber }).count >= 4 {
                    confirmedSegments.append(verified)
                    confirmedEnd = cut
                    encoding = QwenANEEncodingCache()
                    self.candidate = nil
                    debugLog("ANE segment confirmed: count=\(confirmedSegments.count), endSamples=\(cut)")
                    return QwenANERecordingPreview(confirmed: confirmedSegments.joined(separator: " "), draft: "")
                }
                // A later pause can verify the larger open segment. The final
                // pass hears the whole remainder if the boundary stays unclear.
                debugLog("ANE segment deferred: unstable confirmation at sample \(candidate.speechEnd)")
            }
        }

        // Align blocks to the original recording so snapshots agree on where silence began.
        let levelEnd = end - end % levelBlock
        var speechEnd = levelEnd
        while speechEnd - levelBlock >= start,
              isQuiet(samples, at: speechEnd - offset - levelBlock) {
            speechEnd -= levelBlock
        }
        guard levelEnd - speechEnd >= 8_000 else { return nil }
        let newSpeechStart = max(start, encodedSamples)
        guard speechEnd - newSpeechStart >= 3_200,
              samples[(newSpeechStart - offset)..<(speechEnd - offset)].contains(where: { abs($0) > 0.015 }) else {
            return nil
        }
        // Only contiguous segments can be confirmed; a sliding preview may
        // have dropped the start of the current unconfirmed segment.
        let canConfirm = confirmSegments && start == confirmedEnd
        guard start == confirmedEnd || showDraft else { return nil }
        let prefix = Array(samples[(start - offset)..<(speechEnd - offset)])
        let text = try decodeRecordingWindow(
            prefix, start: start, language: showDraft || canConfirm ? language : nil, runtime: runtime
        )
        try Task.checkCancellation()
        encodedSamples = speechEnd
        if canConfirm, !text.isEmpty {
            candidate = (speechEnd, text)
        }
        guard showDraft, !text.isEmpty else { return nil }
        return QwenANERecordingPreview(confirmed: confirmedSegments.joined(separator: " "), draft: text)
    }

    private func isQuiet(_ samples: [Float], at start: Int) -> Bool {
        let energy = samples[start..<(start + levelBlock)].reduce(Float.zero) { $0 + $1 * $1 }
        return energy < quietThreshold * quietThreshold * Float(levelBlock)
    }

    private func decodeRecordingWindow(
        _ samples: [Float], start: Int, language: LocalMLXLanguage?, runtime: QwenANERuntime
    ) throws -> String {
        var windowCache = QwenANEEncodingCache()
        let began = ContinuousClock.now
        let audio = start == confirmedEnd
            ? try runtime.encode(samples, cache: &encoding)
            : try runtime.encode(samples, cache: &windowCache)
        debugLog("ANE recording window encoded: samples=\(start + samples.count), elapsed=\(began.duration(to: .now))")
        guard let language else { return "" }
        let decodingStart = ContinuousClock.now
        let text = try runtime.transcribeChunk(audio, language: language)
        try Task.checkCancellation()
        debugLog("ANE draft decoded: samples=\(start + samples.count), elapsed=\(decodingStart.duration(to: .now))")
        return text
    }

    func prepare() throws {
        try Task.checkCancellation()
        guard ANEModelBundle.installed else {
            unload()
            throw ANEError.message(ANEModelBundle.missingMessage)
        }
        if !isLoaded() {
            let start = ContinuousClock.now
            unload()
            do {
                runtime = try QwenANERuntime(directory: ANEModelBundle.directory)
                loadedManifest = Self.manifestDate
                debugLog("ANE model loaded with cpuAndNeuralEngine in \(start.duration(to: .now))")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ANEError.message("Could not load Qwen3-ASR ANE. Reimport the model in Voice Input. \(error.localizedDescription)")
            }
        }
    }

    func transcribe(
        _ url: URL, language: LocalMLXLanguage, recordingID: UUID?, useConfirmedSegments: Bool = true
    ) throws -> String {
        defer {
            if let recordingID { discardEncoding(for: recordingID) }
        }
        try prepare()
        try Task.checkCancellation()
        guard let runtime else { throw ANEError.message(ANEModelBundle.missingMessage) }
        let start = ContinuousClock.now
        let samples = try runtime.readAudio(url)
        let belongsToRecording = cachedRecording == recordingID && recordingLanguage == language
        let reuse = useConfirmedSegments && belongsToRecording && confirmedEnd <= samples.count
        let startSample = reuse ? confirmedEnd : 0
        let confirmed = reuse ? confirmedSegments : []
        var cache = belongsToRecording && startSample == confirmedEnd ? encoding : QwenANEEncodingCache()
        let remainder = samples[startSample...]
        debugLog("ANE final audio: confirmed=\(confirmed.count), reusedSamples=\(startSample), remainingSamples=\(remainder.count)")
        let tail = !confirmed.isEmpty && remainder.allSatisfy { $0 == 0 }
            ? ""
            : try runtime.transcribe(Array(remainder), language: language, cache: &cache)
        let text = (confirmed + [tail]).filter { !$0.isEmpty }.joined(separator: " ")
        try Task.checkCancellation()
        debugLog("ANE transcription completed in \(start.duration(to: .now))")
        return text
    }
}

private struct QwenANEEncodingCache {
    struct Frontend {
        let input: [Float]
        let output: [[Float16]]
    }

    struct Encoder {
        let input: [[Float16]]
        let output: [[Float16]]
    }

    var frontend: [Int: Frontend] = [:]
    var encoder: [Int: Encoder] = [:]
    var frontendHits = 0
    var encoderHits = 0
}

// Offline inference for the general LUT8 export from std_qwen3asr_ane b7e3906.
@available(macOS 15, *)
private final class QwenANERuntime {
    private static let sampleRate = 16_000
    private static let audioLimit = 30 * sampleRate
    private static let vocabularySize = 151_936
    private static let channels = 2048
    private static let cacheLength = 1024
    private static let batchWidth = 16
    private let frontend: MLModel
    private let encoder: MLModel
    private let decoders: [MLModel]
    private let head: MLModel
    private let logitsNames: [String]
    private let embedding: NPY
    private let melFilters: [Float]
    private let tokenizer: QwenANEByteDecoder
    private let transform: [Float]
    private let frequencies = (0..<64).map { pow(1_000_000, -Double($0) / 64) }

    init(directory: URL) throws {
        try ANEModelBundle.validate(directory)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        func load(_ name: String) throws -> MLModel {
            try Task.checkCancellation()
            return try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        embedding = try NPY(directory.appendingPathComponent("embedding.npy"), type: "<f2",
                            rows: Self.vocabularySize, columns: Self.channels, bytesPerElement: 2)
        let filters = try NPY(directory.appendingPathComponent("mel_filters.npy"), type: "<f4",
                              rows: 201, columns: 128, bytesPerElement: 4)
        melFilters = filters.data.withUnsafeBytes {
            Array(UnsafeBufferPointer(start: $0.baseAddress!.advanced(by: filters.offset)
                .assumingMemoryBound(to: Float.self), count: 201 * 128))
        }
        tokenizer = try QwenANEByteDecoder(directory.appendingPathComponent("tokenizer.json"))
        frontend = try load("frontend")
        encoder = try load("encoder")
        decoders = try ["decoder_00", "decoder_14"].map(load)
        head = try load("lm_head")
        logitsNames = (0..<head.modelDescription.outputDescriptionsByName.count).map { "logits_\($0)" }
        guard Set(logitsNames) == Set(head.modelDescription.outputDescriptionsByName.keys) else {
            throw ANEError.message("Unexpected Core ML language head outputs.")
        }

        // A 400-point real DFT, with the periodic Hann window folded into its basis.
        let window = (0..<400).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / 400)) }
        transform = (0..<402).flatMap { row in
            (0..<400).map { sample in
                let phase = 2 * Double.pi * Double((row / 2) * sample) / 400
                return window[sample] * Float(row.isMultiple(of: 2) ? cos(phase) : sin(phase))
            }
        }
    }

    func transcribe(_ samples: [Float], language: LocalMLXLanguage, cache: inout QwenANEEncodingCache) throws -> String {
        var segments: [String] = []
        var start = 0
        while start < samples.count {
            try Task.checkCancellation()
            let limit = min(start + Self.audioLimit, samples.count)
            // Prefer a low-energy cut during the last five seconds of a full chunk.
            let end = limit == samples.count ? limit : quietBoundary(samples, near: limit)
            if start > 0 { cache = QwenANEEncodingCache() }
            cache.frontendHits = 0
            cache.encoderHits = 0
            let encodingStart = ContinuousClock.now
            let audio = try encode(Array(samples[start..<end]), cache: &cache)
            let decodingStart = ContinuousClock.now
            debugLog("ANE audio encoding: \(encodingStart.duration(to: decodingStart)), frontend hits=\(cache.frontendHits), encoder hits=\(cache.encoderHits)")
            let text = try transcribeChunk(audio, language: language)
            debugLog("ANE text decoding: \(decodingStart.duration(to: .now))")
            if !text.isEmpty { segments.append(text) }
            start = end
        }
        return segments.joined(separator: " ")
    }

    func readAudio(_ url: URL) throws -> [Float] {
        // ExtAudioFile reads the recording as mono, 16 kHz, Float32.
        var file: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &file) == noErr, let file else {
            throw LocalMLXTranscriptionError.invalidAudioFile
        }
        defer { ExtAudioFileDispose(file) }
        var format = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        guard ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                      UInt32(MemoryLayout.size(ofValue: format)), &format) == noErr else {
            throw LocalMLXTranscriptionError.invalidAudioFile
        }
        var samples: [Float] = []
        var buffer = [Float](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            var count = UInt32(buffer.count)
            let status = buffer.withUnsafeMutableBytes { bytes in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
                ))
                return ExtAudioFileRead(file, &count, &buffers)
            }
            guard status == noErr else { throw LocalMLXTranscriptionError.invalidAudioFile }
            if count == 0 { break }
            samples.append(contentsOf: buffer.prefix(Int(count)))
        }
        guard samples.allSatisfy(\.isFinite) else { throw LocalMLXTranscriptionError.invalidAudioFile }
        return samples
    }

    private func quietBoundary(_ samples: [Float], near limit: Int) -> Int {
        let step = Self.sampleRate / 10
        return stride(from: limit, through: limit - 5 * Self.sampleRate, by: -step).min { left, right in
            func energy(_ end: Int) -> Float {
                samples[(end - step)..<end].reduce(0) { $0 + $1 * $1 }
            }
            return energy(left) < energy(right)
        } ?? limit
    }

    private func mel(_ samples: [Float]) -> (values: [Float], frames: Int) {
        let padded = samples + [Float](repeating: 0, count: max(0, 8000 - samples.count))
        let frames = padded.count / 160
        var windows = [Float](repeating: 0, count: frames * 400)
        for frame in 0..<frames {
            for sample in 0..<400 {
                let index = frame * 160 + sample - 200
                let reflected = index < 0 ? -index : min(index, 2 * padded.count - 2 - index)
                windows[frame * 400 + sample] = padded[reflected]
            }
        }
        var spectrum = [Float](repeating: 0, count: frames * 402)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(frames), 402, 400, 1,
                    windows, 400, transform, 400, 0, &spectrum, 402)
        var power = [Float](repeating: 0, count: frames * 201)
        for index in power.indices {
            let re = spectrum[index * 2]
            let im = spectrum[index * 2 + 1]
            power[index] = re * re + im * im
        }
        var values = [Float](repeating: 0, count: frames * 128)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(frames), 128, 201, 1,
                    power, 201, melFilters, 128, 0, &values, 128)
        for index in values.indices { values[index] = log10(max(values[index], 1e-10)) }
        let floor = (values.max() ?? -10) - 8
        for index in values.indices { values[index] = (max(floor, values[index]) + 4) / 4 }
        return (values, frames)
    }

    func encode(_ samples: [Float], cache: inout QwenANEEncodingCache) throws -> [[Float16]] {
        let (values, frames) = mel(samples)
        let masks = try [50, 25].enumerated().map { index, width in
            let factor = 1 << (index + 1)
            let valid = (min(100, frames) + factor - 1) / factor
            return try tensor([1, 1, 1, width], type: .float32) { $0 < valid ? 1 : 0 }
        }
        var frontendRows: [[Float16]] = []
        for start in stride(from: 0, to: frames, by: 100) {
            let count = min(100, frames - start)
            try Task.checkCancellation()
            // Compare normalized features, which include the utterance-wide peak and
            // the right-edge STFT padding. Partial chunks also change the masks.
            let features = Array(values[(start * 128)..<((start + count) * 128)])
            if count == 100, let hit = cache.frontend[start], hit.input == features {
                frontendRows += hit.output
                cache.frontendHits += 1
                continue
            }
            let input = try tensor([1, 1, 128, 100], type: .float32) { index in
                let time = index % 100
                return time < count ? features[time * 128 + index / 100] : 0
            }
            let result = try prediction(frontend, [
                "mel_features": input, "conv1_mask": masks[0], "conv2_mask": masks[1]
            ])
            let output = try array(result, "chunk_embeddings", shape: [1, 1024, 1, 13])
            let resultRows = rows(output, valid: (count + 7) / 8)
            if count == 100 {
                cache.frontend[start] = .init(input: features, output: resultRows)
            }
            frontendRows += resultRows
        }

        var audioRows: [[Float16]] = []
        for start in stride(from: 0, to: frontendRows.count, by: 104) {
            let count = min(104, frontendRows.count - start)
            try Task.checkCancellation()
            let inputRows = Array(frontendRows[start..<(start + count)])
            if let hit = cache.encoder[start], hit.input == inputRows {
                audioRows += hit.output
                cache.encoderHits += 1
                continue
            }
            let input = try tensor([1, 1024, 1, 104], type: .float32) { index in
                let time = index % 104
                return time < count ? Float(inputRows[time][index / 104]) : 0
            }
            let mask = try tensor([1, 104, 1, 1], type: .float32) { $0 < count ? 0 : -10_000 }
            let result = try prediction(encoder, ["hidden_states": input, "key_mask": mask])
            let output = try array(result, "audio_embeddings", shape: [1, Self.channels, 1, 104])
            let resultRows = rows(output, valid: count)
            cache.encoder[start] = .init(input: inputRows, output: resultRows)
            audioRows += resultRows
        }
        return audioRows
    }

    func transcribeChunk(_ audio: [[Float16]], language: LocalMLXLanguage) throws -> String {
        // Pretokenized fixed portions of the pinned tokenizer's chat template.
        let prefix = [151644, 8948, 198, 151645, 198, 151644, 872, 198, 151669]
        var suffix = [151670, 151645, 198, 151644, 77091, 198]
        switch language {
        case .auto: break
        case .english: suffix += [11528, 6364, 151704]
        case .chinese: suffix += [11528, 8453, 151704]
        }
        let prompt = prefix.map(embeddingRow) + audio + suffix.map(embeddingRow)
        let states = decoders.map { $0.makeState() }
        var hidden: MLMultiArray?
        for start in stride(from: 0, to: prompt.count, by: Self.batchWidth) {
            hidden = try decode(prompt[start..<min(start + Self.batchWidth, prompt.count)], at: start, states: states)
        }

        var tokens: [Int] = []
        for index in 0..<(Self.cacheLength - prompt.count) {
            guard let input = hidden else { throw ANEError.message("Empty Core ML decoder prompt.") }
            let result = try prediction(head, ["hidden_states": input])
            let token = try bestToken(result)
            if token == 151643 || token == 151645 {
                let transcript = tokenizer.decode(tokens)
                if language == .auto, let marker = transcript.range(of: "<asr_text>") {
                    return transcript[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            tokens.append(token)
            hidden = try decode([embeddingRow(token)][...], at: prompt.count + index, states: states)
        }
        throw ANEError.message("The Core ML decoder reached its token limit before completing a segment.")
    }

    private func embeddingRow(_ token: Int) -> [Float16] {
        embedding.data.withUnsafeBytes { bytes in
            let offset = embedding.offset + token * Self.channels * 2
            let start = bytes.baseAddress!.advanced(by: offset).assumingMemoryBound(to: Float16.self)
            return Array(UnsafeBufferPointer(start: start, count: Self.channels))
        }
    }

    private func decode(_ input: ArraySlice<[Float16]>, at position: Int, states: [MLState]) throws -> MLMultiArray {
        let width = Self.batchWidth
        let positions = (0..<width).map { position + min($0, input.count - 1) }
        let hidden = try tensor([1, Self.channels, 1, width]) { index in
            let time = index % width
            return time < input.count ? Float(input[input.startIndex + time][index / width]) : 0
        }
        let cosine = try tensor([1, 64, 1, width]) { Float(cos(frequencies[$0 / width] * Double(positions[$0 % width]))) }
        let sine = try tensor([1, 64, 1, width]) { Float(sin(frequencies[$0 / width] * Double(positions[$0 % width]))) }
        let maskShape = [1, 1, width, Self.cacheLength]
        let attention = try tensor(maskShape) { $0 % Self.cacheLength <= positions[$0 / Self.cacheLength] ? 0 : -10_000 }
        let update = try tensor(maskShape) { index in
            let row = index / Self.cacheLength
            return row < input.count && index % Self.cacheLength == positions[row] ? 1 : 0
        }

        var inputs = ["hidden_states": hidden, "cosine": cosine, "sine": sine,
                      "attention_mask": attention, "update_mask": update]
        var result = hidden
        for (model, state) in zip(decoders, states) {
            let output = try prediction(model, inputs, state: state)
            result = try array(output, "output_hidden_states", shape: [1, Self.channels, 1, width])
            inputs["hidden_states"] = result
        }
        let last = rows(result, valid: input.count, start: input.count - 1)[0]
        return try tensor([1, Self.channels, 1, 1]) { Float(last[$0]) }
    }

    private func bestToken(_ output: MLFeatureProvider) throws -> Int {
        var best = -Float.infinity
        var token = 0
        var offset = 0
        for name in logitsNames {
            guard let chunk = output.featureValue(for: name)?.multiArrayValue else {
                throw ANEError.message("Core ML did not return \(name).")
            }
            guard chunk.dataType == .float16, chunk.shape.count == 2, chunk.shape[0].intValue == 1 else {
                throw ANEError.message("Incompatible Core ML vocabulary logits.")
            }
            let stride = chunk.strides[1].intValue
            let count = chunk.count
            chunk.withUnsafeBufferPointer(ofType: Float16.self) { logits in
                for index in 0..<count {
                    let value = Float(logits[index * stride])
                    if value > best {
                        best = value
                        token = offset + index
                    }
                }
            }
            offset += chunk.count
        }
        guard offset == Self.vocabularySize, best.isFinite else {
            throw ANEError.message("Invalid Core ML vocabulary logits.")
        }
        return token
    }

    private func prediction(_ model: MLModel, _ inputs: [String: MLMultiArray], state: MLState? = nil) throws -> MLFeatureProvider {
        try Task.checkCancellation()
        let features = try MLDictionaryFeatureProvider(dictionary: inputs)
        if let state { return try model.prediction(from: features, using: state) }
        return try model.prediction(from: features)
    }

    private func array(_ output: MLFeatureProvider, _ name: String, shape: [Int]) throws -> MLMultiArray {
        guard let value = output.featureValue(for: name)?.multiArrayValue,
              value.shape.map(\.intValue) == shape,
              value.dataType == .float16 || value.dataType == .float32 else {
            throw ANEError.message("Incompatible Core ML output \(name).")
        }
        return value
    }

    private func rows(_ array: MLMultiArray, valid: Int, start: Int = 0) -> [[Float16]] {
        let channels = array.shape[1].intValue
        let channelStride = array.strides[1].intValue
        let timeStride = array.strides[3].intValue
        func read<T: BinaryFloatingPoint>(_ buffer: UnsafeBufferPointer<T>) -> [[Float16]] {
            (start..<valid).map { time in
                (0..<channels).map { channel in Float16(buffer[channel * channelStride + time * timeStride]) }
            }
        }
        if array.dataType == .float16 { return array.withUnsafeBufferPointer(ofType: Float16.self, read) }
        return array.withUnsafeBufferPointer(ofType: Float.self, read)
    }

    private func tensor(_ shape: [Int], type: MLMultiArrayDataType = .float16,
                        _ value: (Int) -> Float) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        if type == .float16 {
            array.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, _ in
                for index in 0..<array.count { buffer[index] = Float16(value(index)) }
            }
        } else {
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                for index in 0..<array.count { buffer[index] = value(index) }
            }
        }
        return array
    }
}

private struct NPY {
    let data: Data
    let offset: Int

    init(_ url: URL, type: String, rows: Int, columns: Int, bytesPerElement: Int) throws {
        let bytes = try Data(contentsOf: url, options: .alwaysMapped)
        let error = ANEError.message("Incompatible model array \(url.lastPathComponent).")
        guard bytes.count >= 10, Array(bytes.prefix(8)) == [0x93, 78, 85, 77, 80, 89, 1, 0] else {
            throw error
        }
        let start = 10 + Int(bytes[8]) + Int(bytes[9]) * 256
        guard start.isMultiple(of: 4), bytes.count == start + rows * columns * bytesPerElement,
              let header = String(data: bytes[10..<start], encoding: .ascii),
              header.contains("'descr': '\(type)'"), header.contains("'fortran_order': False"),
              header.contains("'shape': (\(rows), \(columns))") else { throw error }
        data = bytes
        offset = start
    }
}

private struct QwenANEByteDecoder {
    private struct Tokenizer: Decodable {
        struct Model: Decodable { let vocab: [String: Int] }
        struct Token: Decodable { let id: Int; let content: String; let special: Bool }
        struct Decoder: Decodable { let type: String }
        let model: Model
        let added_tokens: [Token]
        let decoder: Decoder
    }

    private let vocabulary: [Int: String]
    private let byteMap: [Unicode.Scalar: UInt8]
    private let special: Set<Int>

    init(_ url: URL) throws {
        let tokenizer = try JSONDecoder().decode(Tokenizer.self, from: Data(contentsOf: url))
        guard tokenizer.decoder.type == "ByteLevel",
              tokenizer.added_tokens.contains(where: { $0.id == 151704 && $0.content == "<asr_text>" }) else {
            throw ANEError.message("Incompatible Qwen3-ASR byte-level tokenizer.")
        }
        var vocabulary: [Int: String] = [:]
        for (piece, id) in tokenizer.model.vocab { vocabulary[id] = piece }
        for token in tokenizer.added_tokens { vocabulary[token.id] = token.content }
        self.vocabulary = vocabulary
        special = Set(tokenizer.added_tokens.filter(\.special).map(\.id))

        let printable = Set(Array(33...126) + Array(161...172) + Array(174...255))
        var next = 256
        var map: [Unicode.Scalar: UInt8] = [:]
        for byte in 0...255 {
            let codePoint = printable.contains(byte) ? byte : next
            map[Unicode.Scalar(codePoint)!] = UInt8(byte)
            if codePoint == next { next += 1 }
        }
        byteMap = map
    }

    func decode(_ ids: [Int]) -> String {
        let bytes = ids.filter { !special.contains($0) }.compactMap { vocabulary[$0] }.flatMap { token in
            token.unicodeScalars.flatMap { scalar -> [UInt8] in
                if let byte = byteMap[scalar] { return [byte] }
                return Array(String(scalar).utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
