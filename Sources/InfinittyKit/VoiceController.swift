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

  // Session handle (kept alive while voice is active)
  private var sessionHandle: VoiceSessionHandle?
  private var audioEngine: AVAudioEngine?

  override init() {
    super.init()
  }

  // MARK: - Public API

  /// Start voice session
  func startSession() async throws {
    guard status == .idle else { return }

    updateStatus(.connecting)

    do {
      switch voiceProvider {
      case .openai:
        try await startOpenAISession()
      case .xai:
        try await startXaiSession()
      }
    } catch {
      updateStatus(.error(error.localizedDescription))
      throw error
    }
  }

  /// Stop voice session
  func stopSession() {
    sessionHandle?.stop()
    sessionHandle = nil
    updateStatus(.stopped)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.updateStatus(.idle)
    }
  }

  /// Toggle voice on/off
  func toggleListening() async throws {
    if status.isActive {
      stopSession()
    } else {
      try await startSession()
    }
  }

  // MARK: - OpenAI Realtime Integration

  private func startOpenAISession() async throws {
    // 1. Mint ephemeral key from server
    guard let sessionData = try await mintEphemeralSession(provider: .openai) else {
      throw NSError(domain: "VoiceController", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Failed to mint ephemeral session"
      ])
    }

    print("[Voice] OpenAI Realtime session acquired")
    updateStatus(.listening)
    updateActivity("Listening...")

    // 2. Set up WebRTC peer connection
    // NOTE: Full implementation would use WebRTC framework
    // For now, placeholder that shows the pattern

    // 3. Send system instructions to model
    let instructions = buildSystemInstructions()
    let tools = buildToolDefinitions()

    // 4. Keep session alive
    // (Real implementation would use WebRTC callbacks)
    sessionHandle = OpenAIVoiceSession(
      ephemeralKey: sessionData.ephemeralKey,
      model: sessionData.model,
      onTranscript: { [weak self] turn in
        self?.handleTranscript(turn)
      },
      onToolEvent: { [weak self] event in
        self?.handleToolEvent(event)
      }
    )
  }

  private func startXaiSession() async throws {
    // Similar to OpenAI, but uses WebSocket to Grok voice 2
    guard let sessionData = try await mintEphemeralSession(provider: .xai) else {
      throw NSError(domain: "VoiceController", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "Failed to mint Grok session"
      ])
    }

    print("[Voice] Grok voice session acquired")
    updateStatus(.listening)
    updateActivity("Grok Voice 2 listening...")

    let instructions = buildSystemInstructions()
    let tools = buildToolDefinitions()

    sessionHandle = XaiVoiceSession(
      ephemeralKey: sessionData.ephemeralKey,
      wsUrl: sessionData.wsUrl,
      onTranscript: { [weak self] turn in
        self?.handleTranscript(turn)
      },
      onToolEvent: { [weak self] event in
        self?.handleToolEvent(event)
      }
    )
  }

  // MARK: - Server Communication

  /// Request ephemeral session key from server
  private func mintEphemeralSession(provider: VoiceProvider) async throws
    -> (ephemeralKey: String, wsUrl: String?, model: String)?
  {
    let url = URL(string: "http://localhost:3000/api/realtime/session")!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")

    let payload: [String: Any] = [
      "provider": provider.rawValue,
      "model": provider == .xai ? "grok-voice-2" : nil,
      "voice": provider == .xai ? "eve" : nil
    ].compactMapValues { $0 }

    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
      throw NSError(domain: "VoiceController", code: 3)
    }

    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let ephemeralKey = json?["value"] as? String ?? json?["ephemeralKey"] as? String
    let wsUrl = json?["wsUrl"] as? String
    let model = json?["model"] as? String ?? "gpt-realtime-2.1-mini"

    guard let key = ephemeralKey else {
      throw NSError(domain: "VoiceController", code: 4)
    }

    return (key, wsUrl, model)
  }

  // MARK: - System Instructions & Tools

  private func buildSystemInstructions() -> String {
    """
    You are a voice assistant integrated into the Infinitty terminal application.
    You have access to tools to:
    - Point the cursor at UI elements ("point at the login button")
    - Draw annotations (circles, rectangles) to highlight things
    - Detect and describe what's on screen
    - Schedule and manage work for agents
    - Execute terminal commands
    - Navigate between panes

    Be direct and concise. Speak in short sentences. Use tools actively — when the user
    mentions a UI element, point at it. When they ask about something visual, describe it.

    Available tools: point_at, annotate_screen, list_panes, get_context, schedule_work,
    execute_command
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

// MARK: - Placeholder Session Implementations

// These would be expanded to full WebRTC/WebSocket implementations

private class OpenAIVoiceSession: NSObject, VoiceSessionHandle {
  private let ephemeralKey: String
  private let model: String
  private var onTranscript: (VoiceTranscriptTurn) -> Void
  private var onToolEvent: (VoiceToolEvent) -> Void

  init(
    ephemeralKey: String,
    model: String,
    onTranscript: @escaping (VoiceTranscriptTurn) -> Void,
    onToolEvent: @escaping (VoiceToolEvent) -> Void
  ) {
    self.ephemeralKey = ephemeralKey
    self.model = model
    self.onTranscript = onTranscript
    self.onToolEvent = onToolEvent
    super.init()
    // TODO: Set up WebRTC connection to api.openai.com
  }

  func stop() {
    // TODO: Close WebRTC connection
  }

  func syncContext(_ context: VoiceContextSnapshot) {
    // TODO: Send context update over data channel
  }

  func notify(_ text: String) {
    // TODO: Send notification text to model
  }
}

private class XaiVoiceSession: NSObject, VoiceSessionHandle {
  private let ephemeralKey: String
  private let wsUrl: String
  private var webSocket: URLSessionWebSocketTask?
  private var onTranscript: (VoiceTranscriptTurn) -> Void
  private var onToolEvent: (VoiceToolEvent) -> Void

  init(
    ephemeralKey: String,
    wsUrl: String,
    onTranscript: @escaping (VoiceTranscriptTurn) -> Void,
    onToolEvent: @escaping (VoiceToolEvent) -> Void
  ) {
    self.ephemeralKey = ephemeralKey
    self.wsUrl = wsUrl
    self.onTranscript = onTranscript
    self.onToolEvent = onToolEvent
    super.init()
    // TODO: Set up WebSocket connection to Grok
  }

  func stop() {
    webSocket?.cancel(with: .goingAway, reason: nil)
    webSocket = nil
  }

  func syncContext(_ context: VoiceContextSnapshot) {
    // TODO: Send context update over WebSocket
  }

  func notify(_ text: String) {
    // TODO: Send notification over WebSocket
  }
}
