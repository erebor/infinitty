import AVFoundation
import AppKit
import Foundation
import InfinittyCommandCore

// MARK: - Types

enum VoiceProvider: String, Codable {
  case openai
  case xai
}

enum VoiceStatus: Equatable {
  case idle
  case connecting
  case listening
  case processing
  case stopped
  case error(String)

  var isActive: Bool {
    switch self {
    case .idle, .stopped: return false
    default: return true
    }
  }

  var description: String {
    switch self {
    case .idle: return "Idle"
    case .connecting: return "Connecting..."
    case .listening: return "Listening"
    case .processing: return "Processing"
    case .stopped: return "Stopped"
    case .error(let msg): return "Error: \(msg)"
    }
  }
}

/// Voice transcript turn (user or assistant)
struct VoiceTranscriptTurn: Identifiable {
  let id: String
  let role: String  // "user" or "assistant"
  let text: String
  let timestamp: Date

  var isUser: Bool { role == "user" }
}

/// Tool call lifecycle event
struct VoiceToolEvent {
  enum Phase: String {
    case start
    case done
    case error
  }

  let phase: Phase
  let callId: String
  let name: String
  let args: [String: Any]?
  let result: Any?
  let errorMessage: String?
}

/// Audio streams for voice indicators
struct VoiceAudioStreams {
  let mic: AVAudioEngine?
  let remote: AVAudioEngine?
}

// MARK: - Voice Session Handle

protocol VoiceSessionHandle {
  func stop()
  func beginInput() throws
  func finishInput()
  func syncContext(_ context: VoiceContextSnapshot)
  func syncConversationJournal(_ journal: String)
  func notify(_ text: String)
}

/// Snapshot of current app state sent to voice model
struct VoiceContextSnapshot: Codable {
  let activePane: String?
  let visiblePanes: [String]
  let selectedText: String?
  let recentTerminalOutput: String?
  let currentDirectory: String?
  let timestamp: Date

  func toJSON() -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted]
    if let data = try? encoder.encode(self),
       let json = String(data: data, encoding: .utf8) {
      return json
    }
    return "{}"
  }
}

enum VoiceCanonicalCommandBridge {
  static func request(from arguments: [String: Any]) throws -> InfinittyCommandRequest {
    var payload = arguments
    payload["v"] = payload["v"] ?? InfinittyCommandRequest.currentVersion
    payload["requestId"] = payload["requestId"] ?? UUID().uuidString.lowercased()

    if var actions = payload["actions"] as? [[String: Any]] {
      for index in actions.indices {
        actions[index]["id"] = actions[index]["id"] ?? "voice-action-\(index + 1)"
        actions[index]["arguments"] = actions[index]["arguments"] ?? [String: Any]()
      }
      payload["actions"] = actions
      let operations = actions.compactMap { action in
        (action["op"] as? String).flatMap(InfinittyCommandOperationCatalog.operation(named:))
      }
      if operations.count == actions.count,
         operations.contains(where: { !$0.effects.readOnly }),
         payload["idempotencyKey"] == nil,
         (payload["execution"] as? [String: Any])?["dryRun"] as? Bool != true {
        payload["idempotencyKey"] = "voice-\(UUID().uuidString.lowercased())"
      }
    }

    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return try InfinittyCommandCodec.decodeRequest(data)
  }
}

enum VoiceToolResultEnvelope {
  static func normalizedSuccess(tool: String, raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.lowercased().hasPrefix("error:") {
      let message = String(trimmed.dropFirst("error:".count))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return failure(
        tool: tool, code: "tool_rejected", message: message,
        category: "operational")
    }
    if let data = raw.data(using: .utf8),
       let object = try? JSONSerialization.jsonObject(with: data),
       object is [String: Any] {
      return raw
    }
    return json([
      "ok": true,
      "tool": tool,
      "result": raw,
    ])
  }

  static func failure(
    tool: String, code: String, message: String,
    category: String = "validation", remediation: String? = nil
  ) -> String {
    var error: [String: Any] = [
      "code": code,
      "category": category,
      "message": message,
    ]
    if let remediation { error["remediation"] = remediation }
    return json(["ok": false, "tool": tool, "error": error])
  }

  static func compoundAgentResults(_ results: [[String: Any]]) -> String {
    json([
      "ok": results.allSatisfy { $0["ok"] as? Bool == true },
      "tool": "start_agent",
      "agents": results,
    ])
  }

  private static func json(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys]) else {
      return "{\"ok\":false,\"error\":{\"code\":\"encoding_failed\"}}"
    }
    return String(decoding: data, as: UTF8.self)
  }
}

enum VoiceAutomaticAgentDelegation {
  private static let directWorkTools: Set<String> = [
    "infinitty_command", "execute_command", "open_folder", "create_file",
  ]
  private static let codeNouns = [
    "bug", "build", "code", "diff", "implementation", "install", "project",
    "repo", "repository", "research", "source", "test",
  ]
  private static let workVerbs = [
    "build", "change", "check", "debug", "diagnose", "find", "fix",
    "implement", "inspect", "install", "investigate", "refactor", "research",
    "review", "search", "test", "update",
  ]
  private static let explicitTerminalPhrases = [
    "in the terminal", "in terminal", "paste this command", "run this command",
    "type this command", "use the shell", "use the terminal",
  ]
  private static let explicitDelegationPhrases = [
    "assign an agent", "create an agent", "delegate this", "delegate to",
    "launch an agent", "park an agent", "start an agent", "use an agent",
  ]

  static func shouldDelegate(userText: String, attemptedTool: String) -> Bool {
    guard directWorkTools.contains(attemptedTool) else { return false }
    let text = userText.lowercased()
    guard !explicitTerminalPhrases.contains(where: text.contains) else { return false }
    if explicitDelegationPhrases.contains(where: text.contains) { return true }
    return codeNouns.contains(where: text.contains)
      && workVerbs.contains(where: text.contains)
  }
}

enum VoiceToolIntentRepair {
  private static let screenshotOperations = Set([
    "capture", "capture_and_open", "capture_open", "open_preview", "preview",
    "reveal", "show_in_finder", "open_folder",
  ])

  static func screenshotArguments(
    tool: String, arguments: [String: Any], userText: String?
  ) -> [String: Any]? {
    let text = userText?.lowercased() ?? ""
    let userAskedForScreenshot = text.contains("screenshot")
      || text.contains("screen capture") || text.contains("capture my screen")
    guard tool == "infinitty_command" || tool == "screen_snapshot" else { return nil }
    let actions = arguments["actions"] as? [[String: Any]] ?? []
    let screenshotAction = actions.first { action in
      let operation = (action["op"] as? String ?? "").lowercased()
      let nested = action["arguments"] as? [String: Any] ?? [:]
      let requested = normalizedOperation(nested["operation"] as? String)
      return operation.contains("screen_snapshot")
        || operation.contains("screenshot")
        || (userAskedForScreenshot && operation.contains("snapshot"))
        || (requested.map(screenshotOperations.contains) ?? false)
    }
    guard tool == "screen_snapshot" || screenshotAction != nil || userAskedForScreenshot else {
      return nil
    }
    var repaired = screenshotAction?["arguments"] as? [String: Any] ?? arguments
    if repaired["scope"] == nil { repaired["scope"] = "current_display" }
    if text.contains("folder") || text.contains("finder") {
      repaired["operation"] = "reveal"
    } else if text.contains("preview") && !text.contains("take") && !text.contains("capture") {
      repaired["operation"] = "open_preview"
    } else if repaired["operation"] == nil
      || !screenshotOperations.contains(
        normalizedOperation(repaired["operation"] as? String) ?? "") {
      repaired["operation"] = "capture_and_open"
    }
    return repaired
  }

  static func annotationArguments(
    tool: String, arguments: [String: Any], userText: String?
  ) -> [String: Any]? {
    guard tool == "annotate_screen", let userText else { return nil }
    let text = userText.lowercased()
    let centered = ["middle", "center", "centre"].contains(where: text.contains)
      && (text.contains("screen") || text.contains("display"))
    let hasRawCoordinates = ["x", "y", "width", "height", "points"].contains {
      arguments[$0] != nil
    }
    guard centered || hasRawCoordinates else { return nil }

    var repaired = arguments
    if centered {
      ["x", "y", "width", "height", "points"].forEach {
        repaired.removeValue(forKey: $0)
      }
      repaired["shape"] = "rectangle"
      repaired["target"] = "middle of the current display"
      return repaired
    }

    // Raw AppKit coordinates are safe only when the user explicitly supplied
    // them. A model-generated rectangle is not tied to a display or capture.
    let userNamedCoordinates = text.range(
      of: #"\b[xy]\s*[:=]?\s*-?\d+"#,
      options: .regularExpression) != nil
    guard !userNamedCoordinates else { return nil }
    ["x", "y", "width", "height", "points"].forEach {
      repaired.removeValue(forKey: $0)
    }
    if (repaired["target"] as? String)?.trimmingCharacters(
      in: .whitespacesAndNewlines).isEmpty != false {
      repaired["target"] = userText
    }
    return repaired
  }

  static func shouldActivateSelf(
    tool: String, arguments: [String: Any], userText: String?, applicationName: String
  ) -> Bool {
    guard tool == "open_folder",
          let path = arguments["path"] as? String,
          normalizedName(path) == normalizedName(applicationName) else { return false }
    let text = normalizedName(userText ?? "")
    return text.contains("open" + normalizedName(applicationName))
      || text.contains("switchto" + normalizedName(applicationName))
      || text.contains("activat" + normalizedName(applicationName))
  }

  private static func normalizedOperation(_ value: String?) -> String? {
    value?.lowercased().replacingOccurrences(of: "-", with: "_")
  }

  private static func normalizedName(_ value: String) -> String {
    var result = ""
    var previous: Character?
    for character in value.lowercased() where character.isLetter || character.isNumber {
      if character != previous { result.append(character) }
      previous = character
    }
    return result
  }
}

// MARK: - Main Voice Controller

/// Manages realtime voice session (OpenAI Realtime + optional Grok voice 2).
/// Handles:
/// - WebRTC connection to OpenAI or WebSocket to Grok
/// - Microphone input + speaker output
/// - Tool calling (dispatch to agents/cursor)
/// - Transcript streaming
///
/// Designed to be started once per session, kept alive until user stops.
@MainActor
final class VoiceController: NSObject, ObservableObject {
  @Published var status: VoiceStatus = .idle
  @Published var activity: String? = nil
  @Published var transcript: [VoiceTranscriptTurn] = []
  @Published var isListening: Bool = false
  @Published var audioLevel: Float = 0  // For waveform visualization

  var voiceProvider: VoiceProvider {
    get {
      if let saved = UserDefaults.standard.string(forKey: "VoiceProvider"),
         let provider = VoiceProvider(rawValue: saved) {
        return provider
      }
      return .openai
    }
    set {
      UserDefaults.standard.set(newValue.rawValue, forKey: "VoiceProvider")
    }
  }

  var isProcessing: Bool {
    switch status {
    case .processing: return true
    default: return false
    }
  }

  // Callbacks
  var onStateChange: ((VoiceStatus) -> Void)?
  var onToolEvent: ((VoiceToolEvent) -> Void)?
  var onTranscript: ((VoiceTranscriptTurn) -> Void)?

  /// A model can attempt several tool calls after one spoken request. Cache
  /// the first enforced delegation result so those retries cannot create a
  /// second agent for the same user turn.
  private var automaticDelegationResults: [String: String] = [:]

  /// Runs tool calls the model makes (cursor, agents, commands).
  weak var toolHandler: FloatingCursorToolHandler?
  /// Supplies a snapshot of app state for `syncContext()`.
  var contextProvider: (() -> VoiceContextSnapshot?)?
  /// Executes the typed canonical request against the live App delegate.
  /// App wiring intentionally owns the transport/execution boundary.
  var canonicalCommandDispatch: ((InfinittyCommandRequest) async -> String)?
  /// Injectable live-discovery seam used for capability-based agent selection.
  var agentCapabilityCatalogProvider: () async -> AgentCapabilityCatalog = {
    await AgentCapabilitySelector.liveCatalog()
  }

  // Session handle (kept alive while voice is active)
  private var sessionHandle: VoiceSessionHandle?
  private var startTask: Task<Void, Error>?
  private var pendingFinishAfterStart = false
  private let qualityConversationID = "voice-" + UUID().uuidString.lowercased()
  private let conversationQualityLog: ConversationQualityLog

  override init() {
    self.conversationQualityLog = .shared
    super.init()
  }

  init(conversationQualityLog: ConversationQualityLog) {
    self.conversationQualityLog = conversationQualityLog
    super.init()
  }

  // MARK: - Public API

  /// Start voice session, or begin another push-to-talk turn on the existing session.
  func startSession() async throws {
    if let sessionHandle {
      do {
        toolHandler?.cancelPendingActions()
        let journal = await recentVoiceJournal()
        if !journal.isEmpty {
          sessionHandle.syncConversationJournal(journal)
        }
        try sessionHandle.beginInput()
        isListening = true
        updateStatus(.listening)
        updateActivity("Listening…")
      } catch {
        updateStatus(.error(error.localizedDescription))
        throw error
      }
      return
    }

    if let startTask {
      try await startTask.value
      return
    }

    updateStatus(.connecting)

    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      try await self.startRealtimeSession(provider: self.voiceProvider)
    }
    startTask = task
    defer { startTask = nil }
    do {
      try await task.value
      if pendingFinishAfterStart {
        pendingFinishAfterStart = false
        finishInput()
      }
    } catch {
      updateStatus(.error(error.localizedDescription))
      throw error
    }
  }

  /// Stop voice session immediately.
  func stopSession() {
    pendingFinishAfterStart = false
    startTask?.cancel()
    startTask = nil
    toolHandler?.cancelPendingActions()
    sessionHandle?.stop()
    sessionHandle = nil
    isListening = false
    audioLevel = 0
    updateStatus(.stopped)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.updateStatus(.idle)
    }
  }

  /// Finish a push-to-talk turn: stop recording, submit the buffered audio,
  /// and let the realtime session close itself after the response completes.
  func finishInput() {
    guard let sessionHandle else {
      if startTask != nil {
        pendingFinishAfterStart = true
        isListening = false
        audioLevel = 0
        updateStatus(.processing)
        updateActivity("Finishing…")
      }
      return
    }
    isListening = false
    audioLevel = 0
    updateStatus(.processing)
    updateActivity("Thinking…")
    sessionHandle.finishInput()
  }

  /// Toggle voice on/off
  func toggleListening() async throws {
    if sessionHandle != nil {
      stopSession()
    } else {
      try await startSession()
    }
  }

  // MARK: - Provider endpoints

  /// Where each provider's realtime socket lives, and what it's called there.
  /// Every value is overridable in defaults so a protocol change doesn't need a
  /// rebuild: e.g. `defaults write com.jasonkneen.infinitty VoiceModelOpenAI gpt-realtime`
  private struct ProviderEndpoint {
    var host: String
    var model: String
    var voice: String
    var keyEnvVar: String
    var keyDefaultsKey: String
  }

  private func endpoint(for provider: VoiceProvider) -> ProviderEndpoint {
    let defaults = UserDefaults.standard
    switch provider {
    case .openai:
      return ProviderEndpoint(
        host: defaults.string(forKey: "VoiceHostOpenAI") ?? "wss://api.openai.com/v1/realtime",
        model: defaults.string(forKey: "VoiceModelOpenAI") ?? "gpt-realtime-2.1-mini",
        voice: defaults.string(forKey: "VoiceNameOpenAI") ?? "marin",
        keyEnvVar: "OPENAI_API_KEY",
        keyDefaultsKey: "OpenAIAPIKey")
    case .xai:
      return ProviderEndpoint(
        host: defaults.string(forKey: "VoiceHostXai") ?? "wss://api.x.ai/v1/realtime",
        model: defaults.string(forKey: "VoiceModelXai") ?? "grok-voice-think-fast-2.0",
        voice: defaults.string(forKey: "VoiceNameXai") ?? "eve",
        keyEnvVar: "XAI_API_KEY",
        keyDefaultsKey: "XAIAPIKey")
    }
  }

  /// Env first (works under `swift run`), then defaults (the only thing that
  /// reaches Infinitty.app when it is launched from Finder).
  private func apiKey(for endpoint: ProviderEndpoint) -> String? {
    if let env = ProcessInfo.processInfo.environment[endpoint.keyEnvVar],
      !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return env
    }
    if let stored = UserDefaults.standard.string(forKey: endpoint.keyDefaultsKey),
      !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return stored
    }
    return nil
  }

  // MARK: - Connecting

  private func startRealtimeSession(provider: VoiceProvider) async throws {
    let endpoint = endpoint(for: provider)

    guard let key = apiKey(for: endpoint) else {
      throw NSError(
        domain: "VoiceController", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "No API key. Set $\(endpoint.keyEnvVar), or run: "
            + "defaults write com.jasonkneen.infinitty \(endpoint.keyDefaultsKey) '<key>'"
        ])
    }

    guard await requestMicrophoneAccess() else {
      throw NSError(
        domain: "VoiceController", code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Microphone access denied — enable Infinitty in System Settings › Privacy › Microphone"
        ])
    }

    var components = URLComponents(string: endpoint.host)
    components?.queryItems = [URLQueryItem(name: "model", value: endpoint.model)]
    guard let url = components?.url else {
      throw NSError(
        domain: "VoiceController", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Bad voice endpoint: \(endpoint.host)"])
    }

    let config = RealtimeVoiceSession.Config(
      provider: provider,
      url: url,
      apiKey: key,
      voice: endpoint.voice,
      instructions: await instructionsForNextSession(),
      tools: VoiceToolCatalog.definitions,
      inputDeviceID: VoiceSettingsStore.shared.selectedInputDevice?.id,
      turnDetection: UserDefaults.standard.string(forKey: "VoiceTurnDetection") ?? "manual")

    let session = RealtimeVoiceSession(config: config)
    installRealtimeCallbacks(on: session)

    try session.start()
    sessionHandle = session
    print("[Voice] connecting to \(url.absoluteString)")
  }

  func installRealtimeCallbacks(on session: RealtimeVoiceSession) {
    session.onTranscript = { [weak self] turn in self?.handleTranscript(turn) }
    session.onToolEvent = { [weak self] event in self?.handleToolEvent(event) }
    session.onActivity = { [weak self] text in self?.updateActivity(text) }
    session.onAudioLevel = { [weak self] level in
      DispatchQueue.main.async { self?.audioLevel = level }
    }
    session.onConnected = { [weak self] in
      self?.updateStatus(.listening)
      self?.updateActivity("Listening…")
      DispatchQueue.main.async { self?.isListening = true }
    }
    session.onStopped = { [weak self, weak session] in
      DispatchQueue.main.async {
        guard self?.sessionHandle as? RealtimeVoiceSession === session else { return }
        self?.sessionHandle = nil
        self?.isListening = false
        self?.audioLevel = 0
        self?.updateStatus(.idle)
      }
    }
    session.onTurnComplete = { [weak self] in
      self?.updateActivity(nil)
      self?.updateStatus(.idle)
    }
    session.onError = { [weak self] message in
      print("[Voice] \(message)")
      self?.updateStatus(.error(message))
      // Drop the dead session so the next ⌘⇧V starts a fresh one.
      DispatchQueue.main.async {
        self?.toolHandler?.cancelPendingActions()
        self?.sessionHandle?.stop()
        self?.sessionHandle = nil
        self?.isListening = false
        self?.audioLevel = 0
      }
    }
    session.toolDispatch = { [weak self] name, args in
      await self?.runTool(name: name, args: args) ?? "Tool handler unavailable"
    }
  }

  private func recentVoiceJournal() async -> String {
    let rows: [(role: String, text: String)]
    if !transcript.isEmpty {
      rows = transcript.suffix(24).map { ($0.role, $0.text) }
    } else {
      rows = await conversationQualityLog.recentMessagesAsync(
        surface: "voice", limit: 24, maximumBytes: 16 * 1_024
      ).compactMap { event in
        guard let role = event.role, let text = event.text else { return nil }
        return (role, text)
      }
    }
    guard !rows.isEmpty else { return "" }
    var remainingBytes = 16 * 1_024
    var lines: [String] = []
    for row in rows.reversed() where remainingBytes > 0 {
      let role: String
      switch row.role.lowercased() {
      case "user", "you": role = "USER"
      case "assistant": role = "ASSISTANT"
      default: role = "SYSTEM"
      }
      let flattened = row.text
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !flattened.isEmpty else { continue }
      let available = max(0, remainingBytes - role.utf8.count - 2)
      guard available > 0 else { break }
      let bounded = Self.boundedJournalText(flattened, maximumBytes: min(4_096, available))
      lines.append("\(role): \(bounded)")
      remainingBytes -= bounded.utf8.count + role.utf8.count + 2
    }
    return lines.reversed().joined(separator: "\n")
  }

  private func instructionsForNextSession() async -> String {
    let journal = await recentVoiceJournal()
    guard !journal.isEmpty else { return VoiceToolCatalog.systemInstructions }
    return """
    \(VoiceToolCatalog.systemInstructions)

    Recent voice conversation journal (private local bounded context):
    \(journal)

    Continue the conversation from this journal. Do not announce, summarize,
    or explain the journal unless asked; use it silently to resolve references.
    """
  }

  private static func boundedJournalText(
    _ value: String, maximumBytes: Int
  ) -> String {
    guard value.utf8.count > maximumBytes else { return value }
    var result = ""
    result.reserveCapacity(maximumBytes)
    for character in value {
      let candidate = result + String(character)
      if candidate.utf8.count > maximumBytes { break }
      result = candidate
    }
    return result
  }

  func instructionsForNextSessionForTesting() async -> String {
    await instructionsForNextSession()
  }

  /// Runs a model tool call against the cursor/agent tool handler.
  private func runTool(name: String, args: [String: Any]) async -> String {
    let userTurn = transcript.last(where: \.isUser)
    let args = VoiceToolIntentRepair.annotationArguments(
      tool: name, arguments: args, userText: userTurn?.text) ?? args
    let applicationName = Bundle.main.object(
      forInfoDictionaryKey: "CFBundleDisplayName") as? String
      ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
      ?? "Infinitty"
    if let repaired = VoiceToolIntentRepair.screenshotArguments(
      tool: name, arguments: args, userText: userTurn?.text),
      let handler = toolHandler {
      do {
        return VoiceToolResultEnvelope.normalizedSuccess(
          tool: "screen_snapshot", raw: try await handler.screen_snapshot(repaired))
      } catch {
        return VoiceToolResultEnvelope.failure(
          tool: "screen_snapshot", code: "tool_failed",
          message: error.localizedDescription, category: "internal")
      }
    }
    if VoiceToolIntentRepair.shouldActivateSelf(
      tool: name, arguments: args, userText: userTurn?.text,
      applicationName: applicationName), let handler = toolHandler {
      do {
        return VoiceToolResultEnvelope.normalizedSuccess(
          tool: "open_app", raw: try await handler.open_app(["app": applicationName]))
      } catch {
        return VoiceToolResultEnvelope.failure(
          tool: "open_app", code: "tool_failed",
          message: error.localizedDescription, category: "internal")
      }
    }
    if let userTurn,
       VoiceAutomaticAgentDelegation.shouldDelegate(
         userText: userTurn.text, attemptedTool: name)
    {
      if let existing = automaticDelegationResults[userTurn.id] {
        return existing
      }
      let result = await runAgentStart([
        "capability": userTurn.text,
        "work": userTurn.text,
        "destination": "shared_chat",
      ])
      if Self.toolResultSucceeded(result) {
        automaticDelegationResults[userTurn.id] = result
        if automaticDelegationResults.count > 32,
           let staleID = transcript.filter(\.isUser).dropLast(24).first?.id {
          automaticDelegationResults.removeValue(forKey: staleID)
        }
      }
      return result
    }
    if name == "infinitty_command" {
      return await runCanonicalCommand(args)
    }
    if name == "start_agent" {
      return await runAgentStart(args)
    }
    guard let handler = toolHandler else {
      return VoiceToolResultEnvelope.failure(
        tool: name, code: "tool_unavailable",
        message: "No voice tool handler is installed.", category: "unavailable")
    }
    do {
      let result = try await handler.dispatchTool(name: name, args: args)
      return VoiceToolResultEnvelope.normalizedSuccess(
        tool: name, raw: String(describing: result))
    } catch {
      return VoiceToolResultEnvelope.failure(
        tool: name, code: "tool_failed", message: error.localizedDescription,
        category: "internal")
    }
  }

  private static func toolResultSucceeded(_ result: String) -> Bool {
    guard let data = result.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return false }
    return object["ok"] as? Bool == true
  }

  private func runCanonicalCommand(_ arguments: [String: Any]) async -> String {
    let request: InfinittyCommandRequest
    do {
      request = try VoiceCanonicalCommandBridge.request(from: arguments)
    } catch {
      return VoiceToolResultEnvelope.failure(
        tool: "infinitty_command", code: "invalid_request",
        message: error.localizedDescription,
        remediation: "Use an exact canonical domain, operation name, and actions schema.")
    }
    guard let canonicalCommandDispatch else {
      return VoiceToolResultEnvelope.failure(
        tool: "infinitty_command", code: "canonical_dispatch_unavailable",
        message: "Infinitty app command dispatch is not wired.", category: "unavailable",
        remediation: "Reconnect voice to the live Infinitty App delegate.")
    }
    return VoiceToolResultEnvelope.normalizedSuccess(
      tool: "infinitty_command",
      raw: await canonicalCommandDispatch(request))
  }

  private func runAgentStart(_ arguments: [String: Any]) async -> String {
    guard let handler = toolHandler else {
      return VoiceToolResultEnvelope.failure(
        tool: "start_agent", code: "tool_unavailable",
        message: "No voice agent launcher is installed.", category: "unavailable")
    }
    do {
      let planned = try VoiceAgentCompoundPlanner.actionArguments(from: arguments)
      let needsCatalog = planned.contains(where: VoiceAgentCapabilityHandoff.needsSelection)
      let catalog = needsCatalog ? await agentCapabilityCatalogProvider() : nil
      var results: [[String: Any]] = []
      for (index, rawAction) in planned.enumerated() {
        try Task.checkCancellation()
        let action = try catalog.map {
          try VoiceAgentCapabilityHandoff.resolve(arguments: rawAction, catalog: $0)
        } ?? rawAction
        do {
          let result = try await handler.dispatchTool(name: "start_agent", args: action)
          let normalized = VoiceToolResultEnvelope.normalizedSuccess(
            tool: "start_agent", raw: String(describing: result))
          var item = normalized.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
          } ?? [
            "ok": false,
            "error": [
              "code": "invalid_tool_result",
              "category": "internal",
              "message": "The agent launcher returned an invalid result.",
            ],
          ]
          item["index"] = index
          item["agent"] = action["agent"] as? String ?? ""
          item["destination"] = action["destination"] as? String ?? "shared_chat"
          results.append(item)
        } catch {
          results.append([
            "ok": false,
            "index": index,
            "agent": action["agent"] as? String ?? "",
            "error": [
              "code": "agent_start_failed",
              "category": "internal",
              "message": error.localizedDescription,
            ],
          ])
        }
      }
      return VoiceToolResultEnvelope.compoundAgentResults(results)
    } catch {
      return VoiceToolResultEnvelope.failure(
        tool: "start_agent", code: "invalid_agent_plan",
        message: error.localizedDescription)
    }
  }

  func dispatchToolForTesting(name: String, args: [String: Any]) async -> String {
    await runTool(name: name, args: args)
  }

  private func requestMicrophoneAccess() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return true
    case .denied, .restricted: return false
    case .notDetermined:
      return await AVCaptureDevice.requestAccess(for: .audio)
    @unknown default:
      return false
    }
  }

  /// Speak to the model as text — used for wiring checks and for pushing
  /// app notifications into the conversation.
  func sendText(_ text: String) {
    (sessionHandle as? RealtimeVoiceSession)?.sendUserText(text)
  }

  func reportAgentCompletion(_ item: VoiceAgentDockItem) {
    let outcome = item.status == .done ? "finished" : "failed"
    var notification = "Parked agent \(item.agentName) \(outcome) the task: \(item.task)."
    if let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
       !detail.isEmpty {
      notification += " Status: \(detail)."
    }
    if let output = item.recentOutput?.trimmingCharacters(in: .whitespacesAndNewlines),
       !output.isEmpty {
      notification += " Result: \(Self.boundedJournalText(output, maximumBytes: 1_500))"
    }
    notification += " Tell the user concisely; do not narrate internal routing."
    conversationQualityLog.recordMessage(
      conversationID: qualityConversationID,
      surface: "voice", role: "system", text: notification)
    sessionHandle?.notify(notification)
  }

  func installSessionHandleForTesting(_ handle: VoiceSessionHandle) {
    sessionHandle = handle
  }

  /// Push current app state to the model without prompting a reply.
  func syncContext() {
    guard let context = contextProvider?() else { return }
    sessionHandle?.syncContext(context)
  }

  // MARK: - Event Handlers

  private func handleTranscript(_ turn: VoiceTranscriptTurn) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.conversationQualityLog.recordMessage(
        conversationID: self.qualityConversationID,
        surface: "voice", role: turn.role, text: turn.text,
        timestamp: turn.timestamp)
      self.transcript.append(turn)
      self.onTranscript?(turn)
    }
  }

  func handleToolEvent(_ event: VoiceToolEvent) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if event.phase != .start {
        self.conversationQualityLog.recordTool(
          conversationID: self.qualityConversationID,
          surface: "voice", tool: event.name, phase: event.phase.rawValue,
          argumentKeys: event.args.map { Array($0.keys) } ?? [],
          result: event.result, errorMessage: event.errorMessage)
      }
      switch event.phase {
      case .start:
        self.updateActivity("Tool: \(event.name)")
      case .done:
        self.updateActivity(nil)
      case .error:
        self.updateActivity("Error in \(event.name): \(event.errorMessage ?? "unknown")")
      }
      self.onToolEvent?(event)
    }
  }

  // MARK: - Private Helpers

  private func updateStatus(_ newStatus: VoiceStatus) {
    DispatchQueue.main.async { [weak self] in
      self?.status = newStatus
      self?.onStateChange?(newStatus)
    }
  }

  private func updateActivity(_ text: String?) {
    DispatchQueue.main.async { [weak self] in
      self?.activity = text
    }
  }
}
