import AVFoundation
import AppKit
import Foundation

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
  func finishInput()
  func syncContext(_ context: VoiceContextSnapshot)
  func notify(_ text: String)
}

/// Snapshot of current app state sent to voice model
struct VoiceContextSnapshot: Codable {
  let activePane: String?
  let visiblePanes: [String]
  let selectedText: String?
  let recentTerminalOutput: String?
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

  /// Runs tool calls the model makes (cursor, agents, commands).
  weak var toolHandler: FloatingCursorToolHandler?
  /// Supplies a snapshot of app state for `syncContext()`.
  var contextProvider: (() -> VoiceContextSnapshot?)?

  // Session handle (kept alive while voice is active)
  private var sessionHandle: VoiceSessionHandle?

  override init() {
    super.init()
  }

  // MARK: - Public API

  /// Start voice session
  func startSession() async throws {
    guard sessionHandle == nil else { return }

    updateStatus(.connecting)

    do {
      try await startRealtimeSession(provider: voiceProvider)
    } catch {
      updateStatus(.error(error.localizedDescription))
      throw error
    }
  }

  /// Stop voice session immediately.
  func stopSession() {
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
    guard let sessionHandle else { return }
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
      instructions: buildSystemInstructions(),
      tools: buildToolDefinitions(),
      inputDeviceID: VoiceSettingsStore.shared.selectedInputDevice?.id,
      turnDetection: UserDefaults.standard.string(forKey: "VoiceTurnDetection") ?? "manual")

    let session = RealtimeVoiceSession(config: config)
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
    session.onError = { [weak self] message in
      print("[Voice] \(message)")
      self?.updateStatus(.error(message))
      // Drop the dead session so the next ⌘⇧V starts a fresh one.
      DispatchQueue.main.async {
        self?.sessionHandle?.stop()
        self?.sessionHandle = nil
        self?.isListening = false
        self?.audioLevel = 0
      }
    }
    session.toolDispatch = { [weak self] name, args in
      await self?.runTool(name: name, args: args) ?? "Tool handler unavailable"
    }

    try session.start()
    sessionHandle = session
    print("[Voice] connecting to \(url.absoluteString)")
  }

  /// Runs a model tool call against the cursor/agent tool handler.
  private func runTool(name: String, args: [String: Any]) async -> String {
    guard let handler = toolHandler else {
      return "Tool \(name) is unavailable: no tool handler is installed"
    }
    do {
      let result = try await handler.dispatchTool(name: name, args: args)
      return String(describing: result)
    } catch {
      return "Tool \(name) failed: \(error.localizedDescription)"
    }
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

  /// Push current app state to the model without prompting a reply.
  func syncContext() {
    guard let context = contextProvider?() else { return }
    sessionHandle?.syncContext(context)
  }

  // MARK: - System Instructions & Tools

  private func buildSystemInstructions() -> String {
    """
    You are a voice assistant integrated into the Infinitty terminal application.
    You have access to tools to:
    - Point the cursor at UI elements ("point at the login button")
    - Click buttons, tabs and controls ("click the settings button")
    - Draw annotations (circles, rectangles) to highlight things
    - Detect and describe what's on screen
    - Schedule and manage work for agents
    - Execute terminal commands
    - Navigate between panes

    Be direct and concise. Speak in short sentences. Use tools actively — when the user
    mentions a UI element, point at it. When they ask about something visual, describe it.

    Available tools: point_at, annotate_screen, click_element, list_panes, get_context,
    schedule_work, execute_command
    """
  }

  private func buildToolDefinitions() -> [[String: Any]] {
    [
      [
        "type": "function",
        "name": "point_at",
        "description": "Point the cursor at a specific UI element on screen",
        "parameters": [
          "type": "object",
          "properties": [
            "target": [
              "type": "string",
              "description":
                "Description of what to point at (e.g., 'login button', 'error message')"
            ],
            "caption": [
              "type": "string",
              "description": "Optional caption to show when pointing"
            ]
          ],
          "required": ["target"]
        ]
      ],
      [
        "type": "function",
        "name": "annotate_screen",
        "description": "Draw a circle, rectangle, or line to highlight something on screen",
        "parameters": [
          "type": "object",
          "properties": [
            "shape": [
              "type": "string", "enum": ["circle", "rectangle", "line"],
              "description": "Shape to draw"
            ],
            "target": [
              "type": "string",
              "description": "What to annotate (e.g., 'the error message')"
            ]
          ],
          "required": ["shape", "target"]
        ]
      ],
      [
        "type": "function",
        "name": "click_element",
        "description":
          "Click a button, tab, or control in the app by describing it. Use this to actually "
          + "operate the UI, not just point at it.",
        "parameters": [
          "type": "object",
          "properties": [
            "target": [
              "type": "string",
              "description": "What to click (e.g., 'settings button', 'close tab')"
            ]
          ],
          "required": ["target"]
        ]
      ],
      [
        "type": "function",
        "name": "list_panes",
        "description": "List all open panes and their current focus state"
      ],
      [
        "type": "function",
        "name": "get_context",
        "description": "Get the current state of the app: active pane, selected text, recent output"
      ],
      [
        "type": "function",
        "name": "schedule_work",
        "description": "Schedule work for an agent to do",
        "parameters": [
          "type": "object",
          "properties": [
            "agent": [
              "type": "string",
              "description": "Agent name or 'claude', 'grok', etc."
            ],
            "work": [
              "type": "string",
              "description": "Description of work to schedule"
            ]
          ],
          "required": ["agent", "work"]
        ]
      ],
      [
        "type": "function",
        "name": "execute_command",
        "description": "Execute a terminal command in the active pane",
        "parameters": [
          "type": "object",
          "properties": [
            "command": [
              "type": "string",
              "description": "Shell command to execute"
            ]
          ],
          "required": ["command"]
        ]
      ]
    ]
  }

  // MARK: - Event Handlers

  private func handleTranscript(_ turn: VoiceTranscriptTurn) {
    DispatchQueue.main.async { [weak self] in
      self?.transcript.append(turn)
      self?.onTranscript?(turn)
    }
  }

  private func handleToolEvent(_ event: VoiceToolEvent) {
    DispatchQueue.main.async { [weak self] in
      switch event.phase {
      case .start:
        self?.updateActivity("Tool: \(event.name)")
      case .done:
        self?.updateActivity(nil)
      case .error:
        self?.updateActivity("Error in \(event.name): \(event.errorMessage ?? "unknown")")
      }
      self?.onToolEvent?(event)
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
