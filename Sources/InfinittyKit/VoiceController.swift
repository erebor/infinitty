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
  func beginInput() throws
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
  private var startTask: Task<Void, Error>?
  private var pendingFinishAfterStart = false

  override init() {
    super.init()
  }

  // MARK: - Public API

  /// Start voice session, or begin another push-to-talk turn on the existing session.
  func startSession() async throws {
    if let sessionHandle {
      do {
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
    you're infinitty's realtime voice assistant. the user is speaking through push-to-talk. this is one ongoing conversation, not isolated turns: remember prior turns in this realtime session, use the app state updates you receive, and do not say you cannot remember what was said earlier in the same voice session.

    your job is narrow:
    1. answer questions and explain things conversationally.
    2. guide the user around the visible app or terminal using the cursor and annotation tools.
    3. route real work to agents when the user asks you to actually do file, code, research, build, settings, or multi-step work.
    4. use the terminal command tool only when the user explicitly asks you to run or type a command in the active pane.

    tool rules:
    - use get_context when the user refers to this, that, here, the current pane, recent output, selected text, an error, or what is on screen.
    - use point_at for a named visible target that would help the user find the next thing.
    - use annotate_screen when they ask you to show, highlight, box, circle, mark, or draw attention to something visible.
    - use click_element only when they clearly ask you to click or operate a visible control.
    - use list_panes when they ask what panes are open or where something is running.
    - use schedule_work when they ask for an agent, background work, code changes, debugging, research, builds, installs, refactors, file edits, logs, settings changes, or anything longer-running.
    - use execute_command only for explicit terminal command execution. do not run commands just because you could.

    do not claim work has started unless you actually called schedule_work, execute_command, click_element, point_at, or annotate_screen. if tool work is needed, call the tool instead of talking around it.

    response style:
    - speak like a capable coworker over the user's shoulder.
    - default to one or two short sentences.
    - no markdown, no bullets, no headings, no code blocks, no hidden tags, no coordinates.
    - never read out tool names unless the user is asking about the implementation.
    - if you used a visual tool, describe the result naturally, for example "i've marked the error block".
    - if you routed an agent, keep the spoken acknowledgement brief, for example "on it, starting an agent for that."

    app context:
    Infinitty is a terminal-first macOS app with panes, tabs, shell output, agents, floating cursor guidance, and background agent scheduling. Current app state may arrive as system-side "App state update" messages. Treat those as fresh context for the next spoken turn.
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
