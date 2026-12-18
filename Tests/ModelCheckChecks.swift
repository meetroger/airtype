import Foundation

// Minimal application stubs isolate the production service for network contract checks.
enum EnhancementProvider: String {
 case preset = "OpenAI", custom = "Custom", claude = "Claude"
 var requiresApiKey: Bool { self != .custom }
}
enum TranslationTargetLanguage: String { case english = "English", japanese = "Japanese" }
struct Entry { var pair: Pair }; struct Pair { var to: String }
class EditLearningStore { static let shared = EditLearningStore(); var entries = [Entry(pair: Pair(to: "PRIVATE_LEARNED"))] }
struct LearnedWordPair: Codable, Equatable, Sendable { let from: String; let to: String }
class Settings {
 static let shared = Settings(); static let defaultEnhancementPrompt = "PRIVATE_PROMPT"
 var enhancementEnabled = false; var enhancementProvider = EnhancementProvider.preset
 var currentEnhancementApiKey = "test-key"; var currentEnhancementBaseURL = "https://model-check.invalid/v1"
 var enhancementRequestBaseURL: String { currentEnhancementBaseURL }
 var currentEnhancementModel = "gpt-6-luna"; var cursorContextEnabled = true; var allowCloudContext = true
 var customVocabularyTerms = ["PRIVATE_VOCABULARY"]; var enhancementPrompt = "PRIVATE_PROMPT"
 var backupLLMProvider: EnhancementProvider?
 var backupLLMBaseURL = ""; var backupLLMModel = ""; var backupLLMAPIKey = ""
 var enhancementClaudeWorkspaceID = ""; var backupClaudeWorkspaceID = ""
}
struct OpenAIErrorResponse: Decodable { var error: Detail; struct Detail: Decodable { var message: String } }
private var modelLogs: [String] = []
func debugLog(_ text: String) { modelLogs.append(text) }
class MockProtocol: URLProtocol {
 static var status = 200
 static var body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Connection check.\"}}]}"
 static var requests: [ChatCompletionRequest] = []
 static var destinations: [(host: String?, authorization: String?)] = []
 static var claudeRequests: [(request: URLRequest, body: [String: Any])] = []
 static var claudeStreamFinishes = true
 static var failingModels: Set<String> = []
 static var emptyModels: Set<String> = []
 static var interruptedModels: Set<String> = []
 static var disconnectedModels: Set<String> = []
 static var modelsWithoutText: Set<String> = []
 static var healthRequests: [URLRequest] = []
 static var healthStatuses: [String: Int] = [:]
 static var healthServerHeader: String?
 static var prewarmDelayMilliseconds = 0
 static var completedPrewarms = 0
 static var modelsSupportingTransientContext: Set<String> = []
 static var transientStreamParts: (first: Data, last: Data)?
 static var streamParts: (first: Data, last: Data)?
 override class func canInit(with request: URLRequest) -> Bool { true }
 override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
 override func startLoading() {
  if request.httpMethod == "GET", let url = request.url, ["/ready", "/health"].contains(url.path) {
   let status = Self.healthStatuses[url.path, default: 404]
   Self.healthRequests.append(request)
   if status == 0 {
    client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
   } else {
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                   headerFields: Self.healthServerHeader.map { ["Server": $0] })!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
   }
   return
  }
  var data = request.httpBody ?? Data()
  if let stream = request.httpBodyStream {
   stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096)
   while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
  }
  if request.url?.path == "/v1/messages" {
   let body = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
   Self.claudeRequests.append((request, body))
   let streaming = body["stream"] as? Bool == true
   let response = HTTPURLResponse(
    url: request.url!, statusCode: 200, httpVersion: nil,
    headerFields: ["Content-Type": streaming ? "text/event-stream" : "application/json"]
   )!
   let events = [
    "event: ping\ndata: {\"type\":\"ping\"}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"not transcript\"}}\n\n",
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Translated\"}}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\" text.\"}}\n\n"
   ].joined()
   let reply = streaming
    ? events + (Self.claudeStreamFinishes ? "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n" : "")
    : "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"not transcript\"},{\"type\":\"text\",\"text\":\"Connection check.\"}],\"stop_reason\":\"end_turn\"}"
   client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: Data(reply.utf8))
   client?.urlProtocolDidFinishLoading(self)
   return
  }
  precondition(request.url?.path == "/v1/chat/completions")
  let body = try! JSONDecoder().decode(ChatCompletionRequest.self, from: data)
  Self.requests.append(body)
  Self.destinations.append((request.url?.host, request.value(forHTTPHeaderField: "Authorization")))
  let probeMarker = body.transientContext.flatMap {
   try? JSONDecoder().decode([String: String].self, from: Data($0.utf8))
  }?["transcript"]
  if body.maxCompletionTokens == 1, Self.prewarmDelayMilliseconds > 0 {
   let streamsProgress = body.returnProgress == true
   let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                  headerFields: ["Content-Type": streamsProgress ? "text/event-stream" : "application/json"])!
   client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
   if streamsProgress {
    let progress = "data: {\"prompt_progress\":{\"total\":2100,\"cache\":0,\"processed\":0}}\n\n"
    client?.urlProtocol(self, didLoad: Data(progress.utf8))
   }
   DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Self.prewarmDelayMilliseconds)) {
    Self.completedPrewarms += 1
    let response = streamsProgress ? "data: [DONE]\n\n" : Self.body
    self.client?.urlProtocol(self, didLoad: Data(response.utf8))
    self.client?.urlProtocolDidFinishLoading(self)
   }
   return
  }
  if Self.modelsWithoutText.contains(body.model), probeMarker?.hasPrefix("AirType-") != true {
   let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                  headerFields: ["Content-Type": "text/event-stream"])!
   client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
   let events = ": heartbeat\n\ndata: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"hidden\"}}]}\n\n"
   client?.urlProtocol(self, didLoad: Data(events.utf8))
   return
  }
  if Self.disconnectedModels.contains(body.model) {
   client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
   return
  }
  if Self.failingModels.contains(body.model) {
   client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil,
                                                        headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: Data("Provider unavailable".utf8))
   client?.urlProtocolDidFinishLoading(self)
   return
  }
  if Self.emptyModels.contains(body.model) {
   client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                        headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: Data("{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\" \"}}]}".utf8))
   client?.urlProtocolDidFinishLoading(self)
   return
  }
  if Self.interruptedModels.contains(body.model) {
   client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                        headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: Data("data: {\"choices\":[{\"delta\":{\"content\":\"Partial primary text\"}}]}\n\n".utf8))
   client?.urlProtocolDidFinishLoading(self)
   return
  }
  if let marker = probeMarker, marker.hasPrefix("AirType-") {
   let content = Self.modelsSupportingTransientContext.contains(body.model) ? marker : "I am ready. Please provide the transcript JSON."
   let response = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": content]]]])
   client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                        headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: response)
   client?.urlProtocolDidFinishLoading(self)
   return
  }
  if let parts = (body.transientContext == nil ? nil : Self.transientStreamParts) ?? Self.streamParts {
   let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                  headerFields: ["Content-Type": "text/event-stream; charset=utf-8"])!
   client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
   client?.urlProtocol(self, didLoad: parts.first)
   DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) {
    if !parts.last.isEmpty { self.client?.urlProtocol(self, didLoad: parts.last) }
    self.client?.urlProtocolDidFinishLoading(self)
   }
   return
  }
  client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
  client?.urlProtocol(self, didLoad: Data(Self.body.utf8)); client?.urlProtocolDidFinishLoading(self)
 }
 override func stopLoading() {}
}
@main struct Checks {
 static func main() async throws {
  URLProtocol.registerClass(MockProtocol.self)
  let settings = Settings()
  let service = EnhancementService(settings: settings)
  try await service.checkModel()
  let modelCheckRequest = MockProtocol.requests[0]
  precondition(modelCheckRequest.temperature == nil && modelCheckRequest.transientContext == nil)
  precondition(modelCheckRequest.messages.allSatisfy { !$0.content.contains("PRIVATE_") })
  precondition(modelCheckRequest.messages.last?.content.contains("Connection check.") == true)
  MockProtocol.body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\" \"}}]}"
  do { try await service.checkModel(); fatalError("Empty output accepted") } catch EnhancementError.noContent {}
  MockProtocol.status = 401; MockProtocol.body = "private server error"
  do { try await service.checkModel(); fatalError("HTTP failure accepted") } catch EnhancementError.httpError(401) {}
  MockProtocol.status = 200; MockProtocol.body = "{}"
  do { try await service.checkModel(); fatalError("Malformed response accepted") } catch is DecodingError {}
  precondition(modelLogs.isEmpty)
  print("Model check tests passed: success, empty output, HTTP failure, malformed response, and request privacy.")

  await checkEditCorrectionValidation()
  try await checkMLXVLMRequests(settings: settings, service: service)
  try await checkStreaming(service: service)
  try await checkNetworkPrewarm(settings: settings, service: service)
  try await checkBackup(settings: settings, service: service)
  try await checkCrossProviderBackup(settings: settings, service: service)
  try await checkFirstTextTimeout()
  try await checkPrimaryHealth()
  try await checkColdStartDeadline()
  try await checkPrewarmHandoff()
 }

 @MainActor
 static func checkEditCorrectionValidation() async {
  let settings = Settings()
  let service = EnhancementService(settings: settings)
  let candidates = [LearnedWordPair(from: "杰森", to: "JSON"), LearnedWordPair(from: "下周", to: "明天")]
  let initialBody = MockProtocol.body
  modelLogs.removeAll()
  defer { MockProtocol.body = initialBody; MockProtocol.status = 200; modelLogs.removeAll() }
  func respond(_ content: String) {
   let data = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": content]]]])
   MockProtocol.body = String(decoding: data, as: UTF8.self)
  }
  settings.allowCloudContext = false
  MockProtocol.requests.removeAll()
  let blocked = await service.validateEditCorrections(candidates)
  precondition(blocked.isEmpty && MockProtocol.requests.isEmpty)

  settings.enhancementProvider = .custom
  settings.currentEnhancementBaseURL = "http://127.0.0.1:8080/v1"
  respond("[true, false]")
  let accepted = await service.validateEditCorrections(candidates)
  precondition(!settings.enhancementEnabled && accepted == [candidates[0]])
  let request = MockProtocol.requests.last!
  let sent = try! JSONDecoder().decode([LearnedWordPair].self, from: Data(request.messages.last!.content.utf8))
  precondition(sent == candidates && request.transientContext == nil)
  precondition(request.messages.first?.content.contains("pinyin") == true)
  precondition(request.messages.allSatisfy { !$0.content.contains("PRIVATE_") })

  for invalid in ["[true]", "[true, true, false]", "[true, \"yes\"]", "{\"to\":\"unverified\"}"] {
   respond(invalid)
   let rejected = await service.validateEditCorrections(candidates)
   precondition(rejected.isEmpty)
  }
  MockProtocol.status = 503
  let failed = await service.validateEditCorrections(candidates)
  precondition(failed.isEmpty && modelLogs.contains { $0.contains("HTTP 503") })
  precondition(modelLogs.contains { $0.contains("model accepted 1 of 2") })
  precondition(modelLogs.contains { $0.contains("invalid verdicts") })
  precondition(modelLogs.allSatisfy { line in
   candidates.allSatisfy { !line.contains($0.from) && !line.contains($0.to) }
  })
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1"
  settings.backupLLMModel = "edit-backup"
  MockProtocol.status = 200
  MockProtocol.failingModels = [settings.currentEnhancementModel]
  defer { MockProtocol.failingModels = [] }
  respond("[true, false]")
  MockProtocol.requests.removeAll()
  let blockedFallback = await service.validateEditCorrections(candidates)
  precondition(blockedFallback.isEmpty && MockProtocol.requests.map(\.model) == [settings.currentEnhancementModel])
  settings.allowCloudContext = true
  MockProtocol.requests.removeAll()
  let allowedFallback = await service.validateEditCorrections(candidates)
  precondition(allowedFallback == [candidates[0]] && MockProtocol.requests.last?.model == "edit-backup")
  print("Edit correction model checks passed: phonetic prompt, pair-only payload, strict verdicts, failure and remote access.")
 }

 @MainActor
 static func checkFirstTextTimeout() async throws {
  let settings = Settings()
  settings.enhancementEnabled = true
  settings.currentEnhancementModel = "quiet-primary"
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1"
  settings.backupLLMModel = "responsive-backup"
  let timeout: Duration = .milliseconds(300)
  let service = EnhancementService(settings: settings, firstTextTimeout: timeout)
  MockProtocol.modelsWithoutText = ["quiet-primary"]
  let clock = ContinuousClock()
  let start = clock.now
  var fallbackTime: Duration?
  MockProtocol.requests.removeAll()
  let result = try await service.enhance(text: "测试首字超时。", onFallback: { _ in
   fallbackTime = start.duration(to: clock.now)
  })
  precondition(!result.isEmpty && fallbackTime.map { $0 >= timeout && $0 < .seconds(3) } == true)
  precondition(MockProtocol.requests.map(\.model) == ["quiet-primary", "responsive-backup"])

  MockProtocol.modelsWithoutText = ["quiet-primary", "responsive-backup"]
  do {
   _ = try await service.enhance(text: "两个模型都没有正文。")
   fatalError("A reasoning-only backup should time out too")
  } catch EnhancementError.firstTextTimeout {}
  MockProtocol.modelsWithoutText = []

  let first = "data: {\"choices\":[{\"delta\":{\"content\":\"第一段\"}}]}\n\n"
  let last = "data: {\"choices\":[{\"delta\":{\"content\":\"第二段\"}}]}\n\ndata: [DONE]\n\n"
  MockProtocol.streamParts = (Data(first.utf8), Data(last.utf8))
  defer { MockProtocol.streamParts = nil }
  let streamStart = clock.now
  var previews = [String]()
  let streamed = try await service.enhance(text: "测试持续输出。", onFallback: { _ in
   fatalError("A model that started returning text should finish past the first-text deadline")
  }, onPartialText: { previews.append($0) })
  precondition(streamed == "第一段第二段" && previews == ["第一段", "第一段第二段"])
  precondition(streamStart.duration(to: clock.now) >= timeout)
  print("First-text deadline tests passed: heartbeat and reasoning ignored, backup deadline, and continued streaming.")
 }

 @MainActor
 static func checkPrimaryHealth() async throws {
  let settings = Settings()
  settings.enhancementEnabled = true
  settings.enhancementProvider = .custom
  settings.currentEnhancementBaseURL = "http://192.168.5.108:8080/v1"
  settings.currentEnhancementModel = "health-primary"
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1"
  settings.backupLLMModel = "health-backup"
  let service = EnhancementService(settings: settings)

  // A backend that explicitly reports unready or refuses the connection is skipped.
  for (status, prefetch) in [(500, false), (503, true), (0, true)] {
   MockProtocol.healthStatuses = ["/ready": status]
   MockProtocol.healthRequests.removeAll()
   if prefetch { await service.refreshPrimaryHealth() }
   MockProtocol.requests.removeAll()
   let result = try await service.enhance(text: "测试主模型不可用。")
   precondition(!result.isEmpty && MockProtocol.requests.map(\.model) == ["health-backup"])
   precondition(MockProtocol.healthRequests.map { $0.url?.path } == ["/ready"])
   precondition(MockProtocol.healthRequests.allSatisfy {
    $0.value(forHTTPHeaderField: "Authorization") == nil && $0.httpBody == nil
   })
  }

  // A different model at the same address and backends without health routes still get real requests.
  settings.currentEnhancementModel = "another-model"
  MockProtocol.healthStatuses = ["/ready": 200]
  MockProtocol.requests.removeAll()
  _ = try await service.enhance(text: "测试同地址的新模型。")
  precondition(MockProtocol.requests.last?.model == "another-model")

  settings.currentEnhancementModel = "health-primary"
  for healthStatus in [200, 404] {
   MockProtocol.healthStatuses = ["/ready": 404, "/health": healthStatus]
   MockProtocol.healthRequests.removeAll()
   await service.refreshPrimaryHealth()
   MockProtocol.requests.removeAll()
   _ = try await service.enhance(text: "测试恢复后的主模型。")
   precondition(MockProtocol.requests.last?.model == "health-primary")
   precondition(MockProtocol.healthRequests.map { $0.url?.path } == ["/ready", "/health"])
  }
  MockProtocol.healthStatuses = [:]
  print("Primary health tests passed: unready, transport failure, endpoint compatibility, recovery, and model changes.")
 }

 @MainActor
 static func checkColdStartDeadline() async throws {
  let settings = Settings()
  settings.enhancementEnabled = true
  settings.enhancementProvider = .custom
  settings.currentEnhancementBaseURL = "http://192.168.5.108:8080/v1"
  settings.currentEnhancementModel = "cold-primary"
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1"
  settings.backupLLMModel = "cold-backup"
  let warmTimeout: Duration = .milliseconds(300)
  let coldTimeout: Duration = .seconds(2)
  let service = EnhancementService(settings: settings, firstTextTimeout: warmTimeout, coldStartFirstTextTimeout: coldTimeout)
  let clock = ContinuousClock()
  defer { MockProtocol.healthStatuses = [:] }

  func expectSlowPrimaryResponse() async throws {
   let first = ": heartbeat\n\n"
   let last = "data: {\"choices\":[{\"delta\":{\"content\":\"冷启动完成。\"}}]}\n\ndata: [DONE]\n\n"
   MockProtocol.streamParts = (Data(first.utf8), Data(last.utf8))
   defer { MockProtocol.streamParts = nil }
   let start = clock.now
   let result = try await service.enhance(text: "测试冷启动。", onFallback: { _ in
    fatalError("The confirmed-ready primary should have time for its first response")
   })
   precondition(result == "冷启动完成。" && start.duration(to: clock.now) > warmTimeout)
  }

  func expectFallback(after expectedTimeout: Duration, before upperBound: Duration) async throws {
   MockProtocol.modelsWithoutText = [settings.currentEnhancementModel]
   defer { MockProtocol.modelsWithoutText = [] }
   let start = clock.now
   var elapsed: Duration?
   _ = try await service.enhance(text: "测试无正文的请求。", onFallback: { model in
    precondition(model.model == "cold-backup")
    elapsed = start.duration(to: clock.now)
   })
   precondition(elapsed.map { $0 >= expectedTimeout && $0 < upperBound } == true,
                "Expected fallback for \(settings.currentEnhancementModel) at \(expectedTimeout)..<\(upperBound), got \(String(describing: elapsed))")
  }

  MockProtocol.healthStatuses = ["/ready": 200]
  MockProtocol.healthRequests.removeAll()
  try await expectSlowPrimaryResponse()
  precondition(MockProtocol.healthRequests.map { $0.url?.path } == ["/ready"])
  await service.refreshPrimaryHealth()
  try await expectFallback(after: warmTimeout, before: coldTimeout)

  MockProtocol.healthStatuses = ["/ready": 503]
  await service.refreshPrimaryHealth()
  MockProtocol.requests.removeAll()
  _ = try await service.enhance(text: "模型重启。")
  precondition(MockProtocol.requests.map(\.model) == ["cold-backup"])

  MockProtocol.healthStatuses = ["/ready": 200]
  await service.refreshPrimaryHealth()
  try await expectSlowPrimaryResponse()

  settings.currentEnhancementModel = "another-cold-primary"
  try await expectFallback(after: coldTimeout, before: .seconds(4))
  await service.refreshPrimaryHealth()
  try await expectFallback(after: warmTimeout, before: coldTimeout)

  settings.currentEnhancementModel = "no-health-route-primary"
  MockProtocol.healthStatuses = [:]
  try await expectFallback(after: warmTimeout, before: coldTimeout)
  print("Cold-start deadline tests passed: first request, steady state, recovery, model changes, and unsupported health routes.")
 }

 @MainActor
 static func checkPrewarmHandoff() async throws {
  let settings = Settings()
  settings.enhancementEnabled = true
  settings.enhancementProvider = .custom
  settings.currentEnhancementBaseURL = "http://192.168.5.108:8080/v1"
  settings.currentEnhancementModel = "prewarm-primary"
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1"
  settings.backupLLMModel = "prewarm-backup"
  let timeout: Duration = .milliseconds(300)
  let service = EnhancementService(settings: settings, firstTextTimeout: timeout, coldStartFirstTextTimeout: .milliseconds(400))
  let operation = EnhancementService.ProcessingTask.enhancement(.prompt)
  MockProtocol.healthStatuses = ["/ready": 200]
  MockProtocol.healthServerHeader = "Splash/1.7.0"
  MockProtocol.prewarmDelayMilliseconds = 650
  MockProtocol.completedPrewarms = 0
  defer {
   MockProtocol.healthStatuses = [:]
   MockProtocol.healthServerHeader = nil
   MockProtocol.prewarmDelayMilliseconds = 0
  }

  MockProtocol.requests.removeAll()
  let first = service.startPrewarm(for: operation, reusing: nil)
  precondition(first != nil)
  _ = try await service.enhance(text: "短录音马上结束。", scene: .prompt, prewarm: first, onFallback: { _ in
   fatalError("The foreground request should reuse the running prewarm")
  })
  precondition(MockProtocol.completedPrewarms == 1)
  precondition(MockProtocol.requests.map(\.maxCompletionTokens) == [96, 1, 2048])
  precondition(MockProtocol.requests.map(\.returnProgress) == [nil, true, nil])

  MockProtocol.requests.removeAll()
  MockProtocol.prewarmDelayMilliseconds = 900
  let second = service.startPrewarm(for: operation, reusing: first)
  precondition(second != nil && second !== first)
  let clock = ContinuousClock()
  let start = clock.now
  var fallbackAfter: Duration?
  _ = try await service.enhance(text: "这次预热比正式请求的等待时间长。", scene: .prompt, prewarm: second, onFallback: { _ in
   fallbackAfter = start.duration(to: clock.now)
  })
  precondition(fallbackAfter.map { $0 >= timeout && $0 < .milliseconds(900) } == true)
  precondition(MockProtocol.requests.map(\.model) == ["prewarm-primary", "prewarm-backup"])
  precondition(service.startPrewarm(for: operation, reusing: second) === second)

  try await Task.sleep(for: .milliseconds(950))
  precondition(MockProtocol.completedPrewarms == 2)
  _ = try await service.enhance(text: "下一次请求可以使用缓存。", scene: .prompt, prewarm: second, onFallback: { _ in
   fatalError("The prewarm should survive the previous foreground timeout")
  })
  precondition(MockProtocol.requests.map(\.model) == ["prewarm-primary", "prewarm-backup", "prewarm-primary"])
  print("Prewarm handoff tests passed: serialized submission, bounded fallback, and continued cache preparation.")
 }

 static func checkMLXVLMRequests(settings: Settings, service: EnhancementService) async throws {
  settings.currentEnhancementBaseURL = "http://127.0.0.1:8080/v1"
  settings.currentEnhancementModel = "qwen-uncensored"
  settings.enhancementProvider = .custom
  MockProtocol.modelsSupportingTransientContext = ["qwen-uncensored"]
  settings.enhancementEnabled = true
  settings.customVocabularyTerms = ["Arion"]
  MockProtocol.body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Connection check.\"}}]}"
  MockProtocol.requests.removeAll()

  let compatible = try await service.checkModel()
  precondition(compatible == .mlxVLM && MockProtocol.requests.count == 1)
  let check = MockProtocol.requests[0]
  precondition(check.stream == true)
  let checkPayload = try transcriptPayload(check.transientContext!)
  let marker = checkPayload["transcript"] as! String
  precondition(checkPayload.count == 1 && marker.hasPrefix("AirType-"))
  precondition(check.messages.allSatisfy { !$0.content.contains("PRIVATE_") && !$0.content.contains(marker) })
  MockProtocol.requests.removeAll()

  let short = "今天整理会议记录。"
  let long = "我们要核对 A R I O N 项目的进度。" + String(repeating: "请保留所有项目细节。", count: 60)
  try await service.prewarm(for: .enhancement(.email))
  _ = try await service.enhance(text: short, scene: .email)
  _ = try await service.enhance(text: long, scene: .email, context: "editor\u{0000} text")
  try await service.prewarm(for: .translation(.english))
  _ = try await service.translate(text: short, to: .english)
  _ = try await service.enhance(text: short, scene: .search)
  settings.enhancementEnabled = false
  _ = try await service.translate(text: short, to: .japanese)
  _ = try await service.alignVocabulary(text: long)
  let requests = MockProtocol.requests
  precondition(requests.count == 8 && requests[0].maxCompletionTokens == 1 && requests[3].maxCompletionTokens == 1)
  let fixedMessages = requests[0].messages.map(\.content)
  precondition(fixedMessages.first?.contains(DictationScene.email.rules) == true)
  precondition(requests.allSatisfy { $0.messages.map(\.role) == ["system", "user"] && $0.messages.map(\.content) == fixedMessages })
  let shortPayload = try transcriptPayload(requests[1].transientContext!)
  precondition(shortPayload.count == 2 && shortPayload["transcript"] as? String == short)
  let longPayload = try transcriptPayload(requests[2].transientContext!)
  precondition(longPayload["transcript"] as? String == long)
  precondition(longPayload["preferredTerms"] as? [String] == ["Arion"])
  precondition(longPayload["referenceContext"] as? String == "editor text")
  let tasks = try requests.map { try transcriptPayload($0.transientContext!)["task"] as! [String: AnyHashable] }
  precondition(tasks[0...2].allSatisfy { $0 == ["mode": "dictation", "scene": "Email"] })
  precondition(tasks[3...4].allSatisfy { $0 == ["mode": "translation", "targetLanguage": "English", "enhance": true] })
  precondition(tasks[5] == ["mode": "dictation", "scene": "Search"])
  precondition(tasks[6] == ["mode": "translation", "targetLanguage": "Japanese", "enhance": false])
  precondition(tasks[7] == ["mode": "vocabularyAlignment"])

  settings.enhancementEnabled = true
  settings.currentEnhancementModel = "standard-model"
  MockProtocol.requests.removeAll()
  try await service.prewarm(for: .enhancement(.email))
  _ = try await service.enhance(text: long, scene: .email, context: "editor text")
  _ = try await service.translate(text: short, to: .japanese)
  precondition(MockProtocol.requests.count == 5 && MockProtocol.requests[0].model == "standard-model")
  let switchedProbe = try transcriptPayload(MockProtocol.requests[0].transientContext!)
  precondition((switchedProbe["transcript"] as? String)?.hasPrefix("AirType-") == true)
  let legacyRequests = Array(MockProtocol.requests.dropFirst())
  precondition(legacyRequests.count == 4 && legacyRequests.allSatisfy { $0.transientContext == nil })
  precondition(legacyRequests[2].messages.first?.content == legacyRequests[0].messages.first?.content)
  let legacyPayload = try transcriptPayload(legacyRequests[2].messages.last!.content)
  precondition(legacyPayload["transcript"] as? String == long)
  precondition(legacyPayload["referenceContext"] as? String == "editor text" && legacyPayload["task"] == nil)
  precondition(legacyPayload["preferredTerms"] as? [String] == ["Arion"])
  precondition(legacyRequests[3].messages.first?.content.contains("Japanese") == true)
  precondition(legacyRequests[3].messages.first?.content.contains("top-level task object") == false)

  MockProtocol.requests.removeAll()
  let incompatible = try await service.checkModel()
  precondition(incompatible == .standard && MockProtocol.requests.count == 2)
  precondition(MockProtocol.requests[0].transientContext != nil && MockProtocol.requests[1].transientContext == nil)
  precondition(MockProtocol.requests.flatMap(\.messages).allSatisfy { !$0.content.contains("PRIVATE_") })

  settings.currentEnhancementModel = "qwen-uncensored"
  MockProtocol.requests.removeAll()
  let restored = try await service.checkModel()
  precondition(restored == .mlxVLM && MockProtocol.requests.count == 1)
  print("MLX-VLM request tests passed: shared prompt across tasks and prewarms, transient data, model check, and legacy compatibility.")
 }

 @MainActor
 static func checkStreaming(service: EnhancementService) async throws {
  let first = ": keepalive\r\n\r\n"
      + "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"hidden\"}}]}\n\n"
      + "data: {\"choices\":[\r\ndata: {\"index\":0,\"delta\":{\"content\":\"第一段\"}}]}\r\n\r\n"
  let last = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\\n第二段\"}}]}\n\n"
      + "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
      + "data: {\"choices\":[],\"usage\":{\"completion_tokens\":2}}\n\n"
      + "data: [DONE]\n\n"
  let remainingBytes = Data(last.utf8)
  let split = remainingBytes.firstIndex { $0 >= 0x80 }! + 1
  MockProtocol.streamParts = (Data(first.utf8) + remainingBytes.prefix(split), Data(remainingBytes.dropFirst(split)))
  defer { MockProtocol.streamParts = nil }
  var previews: [String] = []
  let clock = ContinuousClock()
  var firstPreview: ContinuousClock.Instant?
  let result = try await service.enhance(text: "测试流式改写。", onPartialText: { text in
   if firstPreview == nil { firstPreview = clock.now }
   previews.append(text)
  })
  precondition(MockProtocol.requests.last?.stream == true && MockProtocol.requests.last?.transientContext != nil)
  precondition(previews == ["第一段", "第一段\n第二段"] && result == previews.last)
  precondition(firstPreview!.duration(to: clock.now) >= .milliseconds(200),
               "First text must arrive while the completion is still in progress")

  MockProtocol.streamParts = (Data(first.utf8), Data())
  do {
   _ = try await service.enhance(text: "测试流式中断。", onPartialText: { _ in })
   fatalError("An unterminated stream was accepted as final text")
  } catch EnhancementError.incompleteStream {}

  MockProtocol.streamParts = nil
  MockProtocol.body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"完整结果。\"}}]}"
  let fallback = try await service.enhance(text: "测试普通响应。", onPartialText: { _ in
   fatalError("A non-streaming response should not publish a partial update")
  })
  precondition(fallback == "完整结果。")

  // The service can change behind an unchanged URL and model ID.
  MockProtocol.requests.removeAll()
  MockProtocol.modelsSupportingTransientContext.removeAll()
  MockProtocol.transientStreamParts = (
   Data("data: {\"choices\":[{\"delta\":{\"content\":\"I am ready. \"}}]}\n\n".utf8),
   Data("data: {\"choices\":[{\"delta\":{\"content\":\"Please provide the transcript JSON.\"}}]}\n\ndata: [DONE]\n\n".utf8)
  )
  defer { MockProtocol.transientStreamParts = nil }
  let retried = try await service.enhance(text: "测试同名后端切换。", onFallback: { _ in
   fatalError("An MLX-VLM format retry should not report a provider fallback")
  }) { _ in
   fatalError("A missing-transcript response reached the live preview")
  }
  precondition(retried == "完整结果。" && MockProtocol.requests.count == 2)
  precondition(MockProtocol.requests[0].transientContext != nil && MockProtocol.requests[1].transientContext == nil)
  let next = try await service.translate(text: "测试下一次请求。", to: .english)
  precondition(next == "完整结果。" && MockProtocol.requests.count == 4)
  precondition(MockProtocol.requests[2].transientContext != nil && MockProtocol.requests[3].transientContext == nil)

  MockProtocol.modelsSupportingTransientContext = ["qwen-uncensored"]
  let format = try await service.checkModel()
  precondition(format == .mlxVLM)
  let wrapped = "```json\n{\"transcript\":\"Please provide the transcript JSON.\"}\n```"
  let event = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": wrapped]]]])
  MockProtocol.transientStreamParts = (Data("data: ".utf8) + event + Data("\n\ndata: [DONE]\n\n".utf8), Data())
  let recovered = try await service.enhance(text: "测试包装过的错误回复。", onPartialText: { _ in
   fatalError("A wrapped missing-transcript response reached the live preview")
  })
  precondition(recovered == "完整结果。" && MockProtocol.requests.last?.transientContext == nil)
  print("Streaming tests passed: early text, interruption, JSON responses, and recovery after a same-ID backend change.")
 }

 static func checkNetworkPrewarm(settings: Settings, service: EnhancementService) async throws {
  settings.enhancementProvider = .custom
  settings.currentEnhancementModel = "standard-model"
  settings.customVocabularyTerms = ["Orion", "A"]
  for host in ["192.168.5.108", "100.64.1.2", "mac.tailnet.ts.net"] {
   settings.currentEnhancementBaseURL = "http://\(host)/v1"
   MockProtocol.requests.removeAll()
   try await service.prewarm(for: .enhancement(.chat))
   _ = try await service.enhance(text: "Orion", context: "Editor")
   try await service.prewarm(for: .translation(.english))
   _ = try await service.translate(text: "明天见。", to: .english)
   let requests = MockProtocol.requests
   precondition(requests.count == 5 && requests[0].transientContext != nil)
   for (warm, final) in [(requests[1], requests[2]), (requests[3], requests[4])] {
    precondition(warm.transientContext == nil && warm.maxCompletionTokens == 1 && warm.stream == true)
    precondition(warm.messages[0].content == final.messages[0].content)
    let payload = try transcriptPayload(warm.messages[1].content)
    precondition(payload.count == 1 && payload["transcript"] as? String == "A")
   }
   let realPayload = try transcriptPayload(requests[2].messages[1].content)
   precondition(realPayload["preferredTerms"] as? [String] == ["Orion"] && realPayload["referenceContext"] as? String == "Editor")
  }
  settings.currentEnhancementBaseURL = "https://cloud.invalid/v1"
  MockProtocol.requests.removeAll()
  try await service.prewarm(for: .enhancement(.chat))
  precondition(MockProtocol.requests.count == 1 && MockProtocol.requests[0].transientContext != nil)
  print("Private-network prewarm uses the same system prompt as the final request, with a synthetic suffix.")
 }

 @MainActor
 static func checkBackup(settings: Settings, service: EnhancementService) async throws {
  settings.enhancementProvider = .preset
  settings.currentEnhancementBaseURL = "https://primary.invalid/v1"
  settings.currentEnhancementModel = "primary"
  settings.backupLLMProvider = .custom
  settings.backupLLMBaseURL = "https://backup.invalid/v1/"
  settings.backupLLMModel = "backup"
  settings.backupLLMAPIKey = "backup-key"
  settings.allowCloudContext = false
  settings.customVocabularyTerms = ["BespokeProjectTag"]
  let source = "请把 BespokeProjectTag 的测试报告发出去。"
  MockProtocol.requests.removeAll()
  MockProtocol.destinations.removeAll()
  _ = try await service.enhance(text: source, onFallback: { _ in
   fatalError("A successful primary request should not report a fallback")
  })
  precondition(MockProtocol.requests.map(\.model) == ["primary"])

  MockProtocol.requests.removeAll()
  MockProtocol.destinations.removeAll()
  MockProtocol.interruptedModels = ["primary"]
  var previews: [String] = []
  let translated = try await service.translate(text: source, to: .english, context: "PRIVATE_EDITOR", onPartialText: {
   previews.append($0)
  })
  precondition(translated == "完整结果。" && previews == ["Partial primary text", ""])
  precondition(MockProtocol.requests.map(\.model) == ["primary", "backup"])
  precondition(MockProtocol.destinations.map(\.host) == ["primary.invalid", "backup.invalid"])
  precondition(MockProtocol.destinations.map(\.authorization) == ["Bearer test-key", "Bearer backup-key"])
  let backup = MockProtocol.requests[1]
  let payload = try transcriptPayload(backup.messages[1].content)
  precondition(payload["transcript"] as? String == source && payload["referenceContext"] == nil)
  precondition(backup.stream == true && backup.messages[0].content.contains("English"))

  MockProtocol.interruptedModels = []
  MockProtocol.emptyModels = ["primary"]
  MockProtocol.requests.removeAll()
  _ = try await service.alignVocabulary(text: source)
  precondition(MockProtocol.requests.map(\.model) == ["primary", "backup"])

  MockProtocol.emptyModels = []
  MockProtocol.disconnectedModels = ["primary"]
  MockProtocol.requests.removeAll()
  _ = try await service.enhance(text: source)
  precondition(MockProtocol.requests.map(\.model) == ["primary", "backup"])

  MockProtocol.disconnectedModels = []
  MockProtocol.failingModels = ["primary", "backup"]
  MockProtocol.requests.removeAll()
  do {
   _ = try await service.enhance(text: source)
   fatalError("Two failed backends should report failure to the ASR delivery path")
  } catch EnhancementError.apiError {}
  precondition(MockProtocol.requests.map(\.model) == ["primary", "backup"])
  MockProtocol.failingModels = []
  MockProtocol.requests.removeAll()
  try await service.checkModel(usingBackup: true)
  precondition(MockProtocol.requests.map(\.model) == ["backup"])
  precondition(MockProtocol.requests[0].messages.allSatisfy {
   !$0.content.contains("PRIVATE_") && !$0.content.contains("BespokeProjectTag")
  })
  print("Backup model tests passed: primary success, stream failure, empty output, dual failure, and independent configuration.")
 }

 @MainActor
 static func checkCrossProviderBackup(settings: Settings, service: EnhancementService) async throws {
  let source = "明天发布更新。"
  settings.enhancementProvider = .custom
  settings.currentEnhancementModel = "private-local"
  settings.currentEnhancementBaseURL = "http://192.168.5.108:8080/v1"
  settings.currentEnhancementApiKey = ""
  settings.backupLLMProvider = .preset
  settings.backupLLMBaseURL = "https://api.openai.com/v1"
  settings.backupLLMModel = "gpt-4o"
  settings.backupLLMAPIKey = "openai-backup-key"
  MockProtocol.requests.removeAll()
  MockProtocol.destinations.removeAll()
  MockProtocol.failingModels = ["private-local"]
  var fallbackLabel: String?
  _ = try await service.enhance(text: source, onFallback: { model in
   precondition(fallbackLabel == nil)
   precondition(MockProtocol.destinations.map(\.host) == ["192.168.5.108", "192.168.5.108"])
   fallbackLabel = model.label
  })
  precondition(fallbackLabel == "OpenAI · gpt-4o")
  precondition(MockProtocol.requests.map(\.model) == ["private-local", "private-local", "gpt-4o"])
  precondition(MockProtocol.destinations.map(\.host) == ["192.168.5.108", "192.168.5.108", "api.openai.com"])
  precondition(MockProtocol.destinations.map(\.authorization) == [nil, nil, "Bearer openai-backup-key"])

  settings.enhancementProvider = .preset
  settings.currentEnhancementBaseURL = "https://api.openai.com/v1"
  settings.currentEnhancementModel = "gpt-4o"
  settings.currentEnhancementApiKey = "openai-primary-key"
  settings.backupLLMProvider = .claude
  settings.backupLLMBaseURL = "https://api.anthropic.com/v1"
  settings.backupLLMModel = "claude-haiku-5-5"
  settings.backupLLMAPIKey = "claude-backup-key"
  settings.backupClaudeWorkspaceID = "wrkspc_synthetic"
  MockProtocol.requests.removeAll()
  MockProtocol.destinations.removeAll()
  MockProtocol.claudeRequests.removeAll()
  MockProtocol.failingModels = ["gpt-4o"]
  var updates: [String] = []
  let result = try await service.translate(text: source, to: .english, context: "PRIVATE_CONTEXT", onFallback: { model in
   precondition(MockProtocol.claudeRequests.isEmpty, "Report the fallback before sending its request")
   updates.append(model.label)
  }) {
   updates.append($0)
  }
  precondition(result == "Translated text." && updates == ["", "Claude · claude-haiku-5-5", "Translated", "Translated text."])
  precondition(MockProtocol.requests.map(\.model) == ["gpt-4o"] && MockProtocol.claudeRequests.count == 1)
  let (request, body) = MockProtocol.claudeRequests[0]
  precondition(request.url?.host == "api.anthropic.com")
  precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer claude-backup-key")
  precondition(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
  precondition(request.value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_synthetic")
  precondition(body["model"] as? String == "claude-haiku-5-5" && body["max_tokens"] as? Int == 2048)
  precondition((body["system"] as? String)?.contains("English") == true)
  precondition(body["transient_context"] == nil && body["max_completion_tokens"] == nil)
  let messages = body["messages"] as! [[String: String]]
  let payload = try transcriptPayload(messages[0]["content"]!)
  precondition(messages.map { $0["role"] } == ["user"] && payload["transcript"] as? String == source && payload["referenceContext"] == nil)

  MockProtocol.claudeStreamFinishes = false
  do {
   _ = try await service.enhance(text: source, onPartialText: { _ in })
   fatalError("Claude output without message_stop should go through the ASR fallback")
  } catch EnhancementError.incompleteStream {}
  let checkedFormat = try await service.checkModel(usingBackup: true)
  precondition(checkedFormat == .standard)
  let check = MockProtocol.claudeRequests.last!.body
  precondition(check["stream"] == nil && (check["system"] as? String)?.contains("PRIVATE_") == false)
  print("Cross-provider fallback works from a local endpoint to OpenAI and from OpenAI to Claude.")
 }

 static func transcriptPayload(_ json: String) throws -> [String: Any] {
  try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
 }
}
