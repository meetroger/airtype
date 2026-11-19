import Foundation

// Minimal application stubs isolate the production service for network contract checks.
struct EnhancementProvider { var requiresApiKey = true }
enum TranslationTargetLanguage: String { case english = "English" }
struct Entry { var pair: Pair }; struct Pair { var to: String }
class EditLearningStore { static let shared = EditLearningStore(); var entries = [Entry(pair: Pair(to: "PRIVATE_LEARNED"))] }
class Settings {
 static let shared = Settings(); static let defaultEnhancementPrompt = "PRIVATE_PROMPT"
 var enhancementEnabled = false; var enhancementProvider = EnhancementProvider()
 var currentEnhancementApiKey = "test-key"; var currentEnhancementBaseURL = "https://model-check.invalid/v1"
 var enhancementRequestBaseURL: String { currentEnhancementBaseURL }
 var usesMLXVLMTransientContext = false
 var currentEnhancementModel = "gpt-6-luna"; var cursorContextEnabled = true; var allowCloudContext = true
 var customVocabularyTerms = ["PRIVATE_VOCABULARY"]; var enhancementPrompt = "PRIVATE_PROMPT"
}
struct OpenAIErrorResponse: Decodable { var error: Detail; struct Detail: Decodable { var message: String } }
func debugLog(_ text: String) { fatalError("Model check must not log responses") }
class MockProtocol: URLProtocol {
 static var status = 200
 static var body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Connection check.\"}}]}"
 static var requests: [ChatCompletionRequest] = []
 override class func canInit(with request: URLRequest) -> Bool { true }
 override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
 override func startLoading() {
  var data = request.httpBody ?? Data()
  if let stream = request.httpBodyStream {
   stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096)
   while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) }
  }
  precondition(request.url?.path == "/v1/chat/completions")
  Self.requests.append(try! JSONDecoder().decode(ChatCompletionRequest.self, from: data))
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
  print("Model check tests passed: success, empty output, HTTP failure, malformed response, and request privacy.")

  try await checkMLXVLMRequests(settings: settings, service: service)
 }

 static func checkMLXVLMRequests(settings: Settings, service: EnhancementService) async throws {
  settings.currentEnhancementBaseURL = "http://127.0.0.1:8080/v1"
  settings.currentEnhancementModel = "qwen-uncensored"
  settings.usesMLXVLMTransientContext = true
  settings.enhancementEnabled = true
  settings.customVocabularyTerms = ["Arion"]
  MockProtocol.body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Connection check.\"}}]}"
  MockProtocol.requests.removeAll()

  try await service.checkModel()
  let check = MockProtocol.requests[0]
  precondition(check.messages.allSatisfy { !$0.content.contains("PRIVATE_") && !$0.content.contains("Connection check.") })
  let checkPayload = try transcriptPayload(check.transientContext!)
  precondition(checkPayload.count == 1 && checkPayload["transcript"] as? String == "Connection check.")
  MockProtocol.body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Please provide the transcript.\"}}]}"
  do {
   try await service.checkModel()
   fatalError("Model check accepted a response that ignored the transient transcript")
  } catch EnhancementError.unexpectedModelCheckOutput {}
  MockProtocol.requests.removeAll()

  let short = "今天整理会议记录。"
  let long = "我们要核对 A R I O N 项目的进度。" + String(repeating: "请保留所有项目细节。", count: 60)
  try await service.prewarm(for: .enhancement(.email))
  _ = try await service.enhance(text: short, scene: .email)
  _ = try await service.enhance(text: long, scene: .email, context: "editor\u{0000} text")
  let requests = MockProtocol.requests
  precondition(requests.count == 3 && requests[0].maxCompletionTokens == 1)
  let fixedMessages = requests[0].messages.map(\.content)
  precondition(fixedMessages.first?.contains(DictationScene.email.rules) == true)
  precondition(requests.allSatisfy { $0.messages.map(\.role) == ["system", "user"] && $0.messages.map(\.content) == fixedMessages })
  let shortPayload = try transcriptPayload(requests[1].transientContext!)
  precondition(shortPayload.count == 1 && shortPayload["transcript"] as? String == short)
  let longPayload = try transcriptPayload(requests[2].transientContext!)
  precondition(longPayload["transcript"] as? String == long)
  precondition(longPayload["preferredTerms"] as? [String] == ["Arion"])
  precondition(longPayload["referenceContext"] as? String == "editor text")

  settings.usesMLXVLMTransientContext = false
  MockProtocol.requests.removeAll()
  try await service.prewarm(for: .enhancement(.email))
  _ = try await service.enhance(text: long, scene: .email, context: "editor text")
  let legacyRequests = MockProtocol.requests
  precondition(legacyRequests.count == 3 && legacyRequests.allSatisfy { $0.transientContext == nil })
  precondition(legacyRequests[2].messages.first?.content.contains("[\"Arion\"]") == true)
  let legacyPayload = try transcriptPayload(legacyRequests[2].messages.last!.content)
  precondition(legacyPayload["transcript"] as? String == long)
  precondition(legacyPayload["referenceContext"] as? String == "editor text" && legacyPayload["preferredTerms"] == nil)
  print("MLX-VLM request tests passed: fixed prompt, one prewarm, transient data, model check, and legacy compatibility.")
 }

 static func transcriptPayload(_ json: String) throws -> [String: Any] {
  try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
 }
}
