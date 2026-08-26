import AppKit
import Combine

/// Everything the voice feature reads, in one place, backed by UserDefaults.
///
/// These live outside AppConfig on purpose: API keys have no business in a
/// config file that gets copied between machines, and the defaults domain is
/// also the only channel that reaches Infinitty.app when it's launched from
/// Finder (a shell `export` does not).
@MainActor
final class VoiceSettingsStore: ObservableObject {
  static let shared = VoiceSettingsStore()

  enum Key {
    static let provider = "VoiceProvider"
    static let openAIKey = "OpenAIAPIKey"
    static let xaiKey = "XAIAPIKey"
    static let openAIModel = "VoiceModelOpenAI"
    static let xaiModel = "VoiceModelXai"
    static let activation = "VoiceActivationShortcut"
    static let cursorEnabled = FloatingCursorSettingKey.enabled.rawValue
  }

  static let defaultOpenAIModel = "gpt-realtime-2.1-mini"
  static let defaultXaiModel = "grok-voice-think-fast-2.0"

  /// How you start talking. Default matches openclicky: hold ctrl + option.
  enum Activation: String, CaseIterable {
    case controlOption
    case commandShiftV
    case off

    var label: String {
      switch self {
      case .controlOption: "Hold ⌃⌥ (push to talk)"
      case .commandShiftV: "⌘⇧V toggles"
      case .off: "Menu only"
      }
    }
  }

  private let defaults = UserDefaults.standard

  var provider: VoiceProvider {
    get { VoiceProvider(rawValue: defaults.string(forKey: Key.provider) ?? "") ?? .openai }
    set {
      defaults.set(newValue.rawValue, forKey: Key.provider)
      publishLater()
    }
  }

  var activation: Activation {
    get { Activation(rawValue: defaults.string(forKey: Key.activation) ?? "") ?? .controlOption }
    set {
      defaults.set(newValue.rawValue, forKey: Key.activation)
      VoicePushToTalk.shared.refresh()
      publishLater()
    }
  }

  var openAIKey: String {
    get { defaults.string(forKey: Key.openAIKey) ?? "" }
    set { set(newValue, forKey: Key.openAIKey) }
  }

  var xaiKey: String {
    get { defaults.string(forKey: Key.xaiKey) ?? "" }
    set { set(newValue, forKey: Key.xaiKey) }
  }

  var openAIModel: String {
    get { defaults.string(forKey: Key.openAIModel) ?? Self.defaultOpenAIModel }
    set { set(newValue.isEmpty ? Self.defaultOpenAIModel : newValue, forKey: Key.openAIModel) }
  }

  var xaiModel: String {
    get { defaults.string(forKey: Key.xaiModel) ?? Self.defaultXaiModel }
    set { set(newValue.isEmpty ? Self.defaultXaiModel : newValue, forKey: Key.xaiModel) }
  }

  /// The floating cursor companion. Off by default — it's a screen-wide overlay.
  var cursorEnabled: Bool {
    get { defaults.bool(forKey: Key.cursorEnabled) }
    set {
      defaults.set(newValue, forKey: Key.cursorEnabled)
      publishLater()
      if newValue {
        if let window = NSApp.keyWindow ?? NSApp.windows.first {
          FloatingCursorIntegration.installIn(window)
        }
      } else {
        FloatingCursorIntegration.uninstall()
      }
    }
  }

  /// True when the active provider has a key from either source.
  var activeProviderHasKey: Bool {
    let env = ProcessInfo.processInfo.environment
    switch provider {
    case .openai: return !openAIKey.isEmpty || env["OPENAI_API_KEY"]?.isEmpty == false
    case .xai: return !xaiKey.isEmpty || env["XAI_API_KEY"]?.isEmpty == false
    }
  }

  /// Publishing straight from a SwiftUI binding's setter re-enters the update
  /// pass ("Publishing changes from within view updates is not allowed") and
  /// can spin the main thread — every keystroke in a settings field hit this.
  /// Announce on the next runloop turn instead.
  private func publishLater() {
    DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
  }

  private func set(_ value: String, forKey key: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      defaults.set(trimmed, forKey: key)
    }
  }
}

/// Push-to-talk: hold the shortcut, talk, let go.
///
/// openclicky's default is the modifier-only combo **ctrl + option** (see
/// spec/06-voice-input.md §`BuddyPushToTalkShortcut`), so that's the default
/// here too. The local monitor covers the case where Infinitty is focused; the
/// global one only delivers events once the user grants Accessibility, which
/// macOS requires for observing keys aimed at other apps.
@MainActor
final class VoicePushToTalk {
  static let shared = VoicePushToTalk()

  private var localMonitor: Any?
  private var globalMonitor: Any?
  private var isHeld = false

  private init() {}

  func install() {
    refresh()
  }

  /// Re-read the setting and rewire the monitors.
  func refresh() {
    teardown()
    guard VoiceSettingsStore.shared.activation == .controlOption else { return }

    localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
      [weak self] event in
      self?.handle(event.modifierFlags)
      return event
    }
    globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) {
      [weak self] event in
      self?.handle(event.modifierFlags)
    }
  }

  private func teardown() {
    if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
    localMonitor = nil
    globalMonitor = nil
    isHeld = false
  }

  private func handle(_ flags: NSEvent.ModifierFlags) {
    let active = flags.intersection(.deviceIndependentFlagsMask)
    // Exactly ctrl+option — ⌃⌥⌘ or ⌃⌥⇧ are somebody else's shortcut.
    let pressed = active == [.control, .option]
    guard pressed != isHeld else { return }
    isHeld = pressed

    let hub = VoiceHub.shared
    if pressed {
      hub.startFromShortcut()
    } else {
      hub.stopFromShortcut()
    }
  }
}
