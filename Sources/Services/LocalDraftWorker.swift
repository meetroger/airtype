import Darwin
import Foundation

/// One child process per recording, with one outstanding preview request at a time.
@MainActor
final class LocalDraftWorker {
    nonisolated static let command = "--local-transcription-preview"
    nonisolated static let isWorkerProcess = CommandLine.arguments.dropFirst().first == command

    private struct Reply: Codable {
        let text: String?
    }

    private let process = Process()
    private let input: FileHandle
    private var replies: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator
    private var stopped = false

    init(model: LocalMLXModel, language: LocalMLXLanguage, executableURL: URL? = Bundle.main.executableURL) throws {
        guard let executableURL else { throw CocoaError(.fileNoSuchFile) }
        let requests = Pipe()
        let responses = Pipe()
        input = requests.fileHandleForWriting
        replies = responses.fileHandleForReading.bytes.lines.makeAsyncIterator()
        // A crash between isRunning and write must produce EPIPE in the parent,
        // never SIGPIPE.
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.executableURL = executableURL
        process.arguments = [Self.command, model.rawValue, language.rawValue]
        process.standardInput = requests
        process.standardOutput = responses
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func transcribe(audioURL: URL) async throws -> String? {
        try Task.checkCancellation()
        guard !stopped, process.isRunning else { throw WorkerError.exited }
        var request = try JSONEncoder().encode(audioURL.path)
        request.append(0x0A)
        try input.write(contentsOf: request)
        var iterator = replies
        guard let line = try await iterator.next() else { throw WorkerError.exited }
        replies = iterator
        return try JSONDecoder().decode(Reply.self, from: Data(line.utf8)).text
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        if process.isRunning { process.terminate() }
        try? input.close()
    }

    nonisolated static func run(arguments: [String]) async -> Never {
        guard arguments.count == 2,
              let model = LocalMLXModel(rawValue: arguments[0]),
              let language = LocalMLXLanguage(rawValue: arguments[1]) else { exit(64) }
        // MLX and its dependencies can write informational messages to stdout.
        // Keep the reply pipe exclusively for the newline-delimited protocol.
        let replyDescriptor = dup(STDOUT_FILENO)
        guard replyDescriptor >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(74) }
        let replies = FileHandle(fileDescriptor: replyDescriptor, closeOnDealloc: true)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        do {
            try await MLXAudioRunner.prewarmPreview(modelID: model.repoID)
            while let line = readLine() {
                let path = try decoder.decode(String.self, from: Data(line.utf8))
                let text: String?
                do {
                    text = try await MLXAudioRunner.transcribe(
                        modelID: model.repoID, audioPath: path,
                        languageCode: language == .auto ? nil : language.rawValue
                    )
                } catch LocalMLXTranscriptionError.emptyRecording {
                    text = nil
                }
                var response = try encoder.encode(Reply(text: text))
                response.append(0x0A)
                try replies.write(contentsOf: response)
            }
            exit(0)
        } catch {
            exit(1)
        }
    }

    private enum WorkerError: LocalizedError {
        case exited

        var errorDescription: String? { "The local preview process exited before returning a result." }
    }
}
