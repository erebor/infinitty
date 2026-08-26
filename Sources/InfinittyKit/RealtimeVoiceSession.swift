import AVFoundation
import Foundation

/// A live speech-to-speech session over the OpenAI Realtime wire protocol.
///
/// Both providers we support speak the same protocol, so this one client drives
/// them and only the URL / model / voice differ:
///   OpenAI  wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1
///   xAI     wss://api.x.ai/v1/realtime?model=grok-voice-think-fast-2.0
///
/// Audio is PCM16 mono @24kHz in both directions, base64 in JSON frames.
/// Mic capture and speaker playback share one AVAudioEngine; the socket receive
/// loop and all mutable state live on `queue`, and every callback out of here is
/// hopped to main by the owner (VoiceController).
///
/// Not @MainActor on purpose: the audio tap runs on a render thread and the
/// receive loop on URLSession's delegate queue.
final class RealtimeVoiceSession: NSObject, VoiceSessionHandle, @unchecked Sendable {

  // MARK: - Configuration

  struct Config {
    var provider: VoiceProvider
    var url: URL
    var apiKey: String
    var voice: String
    var instructions: String
    var tools: [[String: Any]]
    /// "server_vad" (endpoint on silence) or "semantic_vad" (model decides).
    var turnDetection: String = "server_vad"
  }

  /// Audio the model produces and consumes, in both directions.
  static let sampleRate: Double = 24000

  // MARK: - Callbacks (invoked off the main thread)

  var onTranscript: ((VoiceTranscriptTurn) -> Void)?
  var onToolEvent: ((VoiceToolEvent) -> Void)?
  var onActivity: ((String?) -> Void)?
  var onAudioLevel: ((Float) -> Void)?
  var onError: ((String) -> Void)?
  var onConnected: (() -> Void)?
  /// Runs a tool and returns the string handed back to the model.
  var toolDispatch: ((String, [String: Any]) async -> String)?

  // MARK: - State

  private let config: Config
  private let queue = DispatchQueue(label: "com.jasonkneen.infinitty.voice")
  private var socket: URLSessionWebSocketTask?
  private var urlSession: URLSession?
  private var isStopped = false
  private var handledCallIds = Set<String>()

  // Audio
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private var converter: AVAudioConverter?
  private var captureFormat: AVAudioFormat?
  private var playbackFormat: AVAudioFormat?
  private var micTapInstalled = false

  // Partial assistant transcript, accumulated across deltas.
  private var assistantTranscript = ""

  init(config: Config) {
    self.config = config
    super.init()
  }

  // MARK: - Lifecycle

  /// Opens the socket and starts mic capture. Throws if the mic is denied or
  /// audio can't start; socket failures arrive later via `onError`.
  func start() throws {
    var request = URLRequest(url: config.url)
    request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 30

    let session = URLSession(configuration: .default)
    let task = session.webSocketTask(with: request)
    urlSession = session
    socket = task
    task.resume()

    receiveNext()
    sendSessionUpdate()

    try startAudio()
  }

  func stop() {
    queue.async { [self] in
      guard !isStopped else { return }
      isStopped = true
      socket?.cancel(with: .goingAway, reason: nil)
      socket = nil
      urlSession?.invalidateAndCancel()
      urlSession = nil
    }
    stopAudio()
  }

  // MARK: - VoiceSessionHandle

  func syncContext(_ context: VoiceContextSnapshot) {
    // Given to the model as a system-side note; it does not trigger a reply.
    sendJSON([
      "type": "conversation.item.create",
      "item": [
        "type": "message",
        "role": "system",
        "content": [["type": "input_text", "text": "App state update:\n\(context.toJSON())"]],
      ],
    ])
  }

  func notify(_ text: String) {
    sendUserText(text)
  }

  /// Injects a text turn and asks for a spoken reply. Also the self-test path:
  /// it exercises the whole loop without a microphone.
  func sendUserText(_ text: String) {
    sendJSON([
      "type": "conversation.item.create",
      "item": [
        "type": "message",
        "role": "user",
        "content": [["type": "input_text", "text": text]],
      ],
    ])
    sendJSON(["type": "response.create"])
  }

  // MARK: - Session configuration

  private func sendSessionUpdate() {
    var audio: [String: Any] = [
      "input": [
        "format": ["type": "audio/pcm", "rate": Int(Self.sampleRate)],
        "turn_detection": ["type": config.turnDetection],
        "transcription": ["model": "whisper-1"],
      ],
      "output": [
        "format": ["type": "audio/pcm", "rate": Int(Self.sampleRate)],
        "voice": config.voice,
      ],
    ]

    // xAI documents turn_detection at the top level of `session`; OpenAI nests
    // it under audio.input. Sending both keeps one payload valid for both.
    var session: [String: Any] = [
      "type": "realtime",
      "instructions": config.instructions,
      "output_modalities": ["audio"],
      "audio": audio,
      "tools": config.tools,
      "tool_choice": "auto",
    ]
    if config.provider == .xai {
      // xAI's session object has no `type` discriminator, puts voice and
      // turn_detection at the top level, and documents no transcription model.
      session.removeValue(forKey: "type")
      session["voice"] = config.voice
      session["turn_detection"] = ["type": config.turnDetection]
      audio["input"] = [
        "format": ["type": "audio/pcm", "rate": Int(Self.sampleRate)]
      ]
      session["audio"] = audio
    }

    sendJSON(["type": "session.update", "session": session])
  }

  // MARK: - Socket I/O

  private func sendJSON(_ payload: [String: Any]) {
    queue.async { [self] in
      guard let socket, !isStopped else { return }
      guard let data = try? JSONSerialization.data(withJSONObject: payload),
        let text = String(data: data, encoding: .utf8)
      else { return }
      socket.send(.string(text)) { [weak self] error in
        if let error {
          self?.onError?("send failed: \(error.localizedDescription)")
        }
      }
    }
  }

  private func receiveNext() {
    socket?.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure(let error):
        if !self.isStopped {
          // xAI authenticates during the HTTP upgrade, so a bad key shows up
          // as a handshake failure with no body — say so rather than
          // "bad response from the server".
          // The socket is gone: stop capturing, or the tap keeps firing sends
          // that each fail and each report an error.
          self.isStopped = true
          self.stopAudio()
          let nsError = error as NSError
          if nsError.code == NSURLErrorBadServerResponse {
            self.onError?(
              "\(self.config.provider.rawValue) rejected the connection — check the API key "
                + "and model (\(self.config.url.absoluteString))")
          } else {
            self.onError?("socket closed: \(error.localizedDescription)")
          }
        }
      case .success(let message):
        switch message {
        case .string(let text):
          self.handle(text: text)
        case .data(let data):
          if let text = String(data: data, encoding: .utf8) { self.handle(text: text) }
        @unknown default:
          break
        }
        self.receiveNext()
      }
    }
  }

  private func handle(text: String) {
    guard let data = text.data(using: .utf8),
      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = event["type"] as? String
    else { return }

    switch type {
    case "session.created":
      print("[Voice] session.created (\(config.provider.rawValue))")
      onConnected?()

    case "session.updated":
      print("[Voice] session.updated")

    case "error":
      // The only diagnostic signal a live socket gives us — never swallow it.
      let detail = (event["error"] as? [String: Any])?["message"] as? String ?? text
      print("[Voice] error event: \(text)")
      onError?(detail)

    // The user started talking: cut off whatever the model is saying.
    case "input_audio_buffer.speech_started":
      flushPlayback()
      onActivity?("Listening…")

    case "input_audio_buffer.speech_stopped":
      onActivity?("Thinking…")

    // Assistant audio. GA calls it response.output_audio.delta; the beta
    // protocol (and some xAI builds) use response.audio.delta.
    case "response.output_audio.delta", "response.audio.delta":
      if let b64 = event["delta"] as? String, let pcm = Data(base64Encoded: b64) {
        schedulePlayback(pcm16: pcm)
      }

    case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
      if let delta = event["delta"] as? String { assistantTranscript += delta }

    case "response.output_audio_transcript.done", "response.audio_transcript.done":
      let final = (event["transcript"] as? String) ?? assistantTranscript
      assistantTranscript = ""
      if !final.isEmpty { emitTranscript(role: "assistant", text: final) }

    case "conversation.item.input_audio_transcription.completed":
      if let transcript = event["transcript"] as? String, !transcript.isEmpty {
        emitTranscript(role: "user", text: transcript)
      }

    case "response.function_call_arguments.done":
      let callId = event["call_id"] as? String ?? ""
      let name = event["name"] as? String ?? ""
      let argsJSON = event["arguments"] as? String ?? "{}"
      runTool(callId: callId, name: name, argumentsJSON: argsJSON)

    case "response.done":
      onActivity?(nil)
      // Some builds only report the call in the finished response.
      if let response = event["response"] as? [String: Any],
        let output = response["output"] as? [[String: Any]]
      {
        for item in output where item["type"] as? String == "function_call" {
          let callId = item["call_id"] as? String ?? ""
          let name = item["name"] as? String ?? ""
          let argsJSON = item["arguments"] as? String ?? "{}"
          runTool(callId: callId, name: name, argumentsJSON: argsJSON)
        }
      }

    default:
      break
    }
  }

  private func emitTranscript(role: String, text: String) {
    onTranscript?(
      VoiceTranscriptTurn(
        id: UUID().uuidString, role: role, text: text, timestamp: Date()))
  }

  // MARK: - Tool calls

  private func runTool(callId: String, name: String, argumentsJSON: String) {
    guard !name.isEmpty else { return }
    // Both response.function_call_arguments.done and response.done can carry
    // the same call; run it once.
    var alreadyRan = false
    queue.sync {
      alreadyRan = handledCallIds.contains(callId)
      if !alreadyRan { handledCallIds.insert(callId) }
    }
    guard !alreadyRan else { return }

    let args =
      (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any])
      ?? [:]

    onToolEvent?(
      VoiceToolEvent(
        phase: .start, callId: callId, name: name, args: args, result: nil, errorMessage: nil))

    Task { [weak self] in
      guard let self else { return }
      let output = await self.toolDispatch?(name, args) ?? "Tool \(name) is not available"

      self.onToolEvent?(
        VoiceToolEvent(
          phase: .done, callId: callId, name: name, args: args, result: output,
          errorMessage: nil))

      // Hand the result back, then ask the model to speak it. Without the
      // second event the model waits forever.
      self.sendJSON([
        "type": "conversation.item.create",
        "item": [
          "type": "function_call_output",
          "call_id": callId,
          "output": output,
        ],
      ])
      self.sendJSON(["type": "response.create"])
    }
  }

  // MARK: - Audio capture

  private func startAudio() throws {
    guard
      let capture = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate, channels: 1,
        interleaved: true),
      let playback = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1)
    else {
      throw NSError(
        domain: "RealtimeVoiceSession", code: 10,
        userInfo: [NSLocalizedDescriptionKey: "Could not build 24kHz audio formats"])
    }
    captureFormat = capture
    playbackFormat = playback

    // Playback path: the mixer resamples 24kHz mono up to the output device.
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: playback)

    // Capture path: tap the input in its own format (asking for another
    // crashes on macOS), then convert to what the model expects.
    let input = engine.inputNode
    let inputFormat = input.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0 else {
      throw NSError(
        domain: "RealtimeVoiceSession", code: 11,
        userInfo: [NSLocalizedDescriptionKey: "No microphone input available"])
    }
    converter = AVAudioConverter(from: inputFormat, to: capture)

    input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
      self?.handleMicBuffer(buffer)
    }
    micTapInstalled = true

    engine.prepare()
    try engine.start()
    player.play()
  }

  private func stopAudio() {
    if micTapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      micTapInstalled = false
    }
    player.stop()
    engine.stop()
  }

  private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
    reportLevel(buffer)
    guard let pcm = convertToPCM16(buffer), !pcm.isEmpty else { return }
    sendJSON([
      "type": "input_audio_buffer.append",
      "audio": pcm.base64EncodedString(),
    ])
  }

  private func convertToPCM16(_ buffer: AVAudioPCMBuffer) -> Data? {
    guard let converter, let capture = captureFormat else { return nil }
    let ratio = capture.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
    guard let out = AVAudioPCMBuffer(pcmFormat: capture, frameCapacity: capacity) else {
      return nil
    }

    var supplied = false
    var conversionError: NSError?
    converter.convert(to: out, error: &conversionError) { _, status in
      if supplied {
        status.pointee = .noDataNow
        return nil
      }
      supplied = true
      status.pointee = .haveData
      return buffer
    }
    if let conversionError {
      onError?("audio convert failed: \(conversionError.localizedDescription)")
      return nil
    }
    guard out.frameLength > 0, let channel = out.int16ChannelData else { return nil }
    return Data(bytes: channel[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
  }

  private func reportLevel(_ buffer: AVAudioPCMBuffer) {
    guard let onAudioLevel, let data = buffer.floatChannelData else { return }
    let frames = Int(buffer.frameLength)
    guard frames > 0 else { return }
    var sum: Float = 0
    let samples = data[0]
    for i in 0..<frames { sum += samples[i] * samples[i] }
    let rms = (sum / Float(frames)).squareRoot()
    onAudioLevel(min(1, rms * 8))
  }

  // MARK: - Audio playback

  private func schedulePlayback(pcm16: Data) {
    guard let playback = playbackFormat else { return }
    let frames = pcm16.count / MemoryLayout<Int16>.size
    guard frames > 0,
      let buffer = AVAudioPCMBuffer(
        pcmFormat: playback, frameCapacity: AVAudioFrameCount(frames))
    else { return }
    buffer.frameLength = AVAudioFrameCount(frames)

    pcm16.withUnsafeBytes { raw in
      let source = raw.bindMemory(to: Int16.self)
      guard let destination = buffer.floatChannelData?[0] else { return }
      for i in 0..<frames {
        destination[i] = Float(source[i]) / 32768.0
      }
    }

    player.scheduleBuffer(buffer, completionHandler: nil)
    if !player.isPlaying { player.play() }
  }

  /// Drop queued assistant audio — used for barge-in.
  private func flushPlayback() {
    player.stop()
    player.play()
  }
}
