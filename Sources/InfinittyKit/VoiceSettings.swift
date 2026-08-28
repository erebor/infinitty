import AppKit
import Combine
import CoreAudio

struct AudioInputDevice: Identifiable, Equatable {
  let id: AudioDeviceID
  let uid: String
  let name: String
}

enum AudioInputDeviceCatalog {
  static func devices() -> [AudioInputDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else {
      return []
    }

    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    guard count > 0 else { return [] }

    var ids = Array(repeating: AudioDeviceID(), count: count)
    let status = ids.withUnsafeMutableBufferPointer { buffer in
      guard let baseAddress = buffer.baseAddress else { return OSStatus(kAudioHardwareBadObjectError) }
      return AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, baseAddress)
    }
    guard status == noErr else { return [] }

    return ids.compactMap(device).sorted { first, second in
      first.name.localizedCaseInsensitiveCompare(second.name) == .orderedAscending
    }
  }

  static func defaultInputDevice() -> AudioInputDevice? {
    var deviceID = AudioDeviceID()
    var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceID) == noErr else {
      return nil
    }
    return device(deviceID)
  }

  static func device(matchingUID uid: String?) -> AudioInputDevice? {
    guard let uid, !uid.isEmpty else { return nil }
    return devices().first { $0.uid == uid }
  }

  static func selectOptions(includeDefault: Bool) -> [(value: String, label: String)] {
    var options: [(value: String, label: String)] = []
    if includeDefault {
      let defaultName = defaultInputDevice()?.name ?? "System default"
      options.append(("", "System default (\(defaultName))"))
    }
    options.append(contentsOf: devices().map { ($0.uid, $0.name) })
    return options
  }

  private static func device(_ id: AudioDeviceID) -> AudioInputDevice? {
    guard hasInputStreams(id),
          let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: id),
          let name = stringProperty(kAudioObjectPropertyName, for: id)
    else { return nil }
    return AudioInputDevice(id: id, uid: uid, name: name)
  }

  private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain)
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &dataSize) == noErr else {
      return false
    }
    return dataSize > 0
  }

  private static func stringProperty(_ selector: AudioObjectPropertySelector, for id: AudioDeviceID) -> String? {
    var value: Unmanaged<CFString>?
    var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &dataSize, &value) == noErr,
          let value
    else { return nil }
    let string = value.takeUnretainedValue() as String
    return string.isEmpty ? nil : string
  }
}

/// Everything the voice feature reads, in one place, backed by UserDefaults.
///
/// These live outside AppConfig on purpose: API keys have no business in a
/// config file that gets copied between machines, and the defaults domain is
/// also the only channel that reaches Infinitty.app when it's launched from
/// Finder (a shell `export` does not).
@MainActor
final class VoiceSettingsStore: ObservableObject {
  static let shared = VoiceSettingsStore()
  private let secrets: InfinittySecretStore

  enum Key {
    static let provider = "VoiceProvider"
    static let openAIKey = "OpenAIAPIKey"
    static let xaiKey = "XAIAPIKey"
    static let openAIModel = "VoiceModelOpenAI"
    static let xaiModel = "VoiceModelXai"
    static let activation = "VoiceActivationShortcut"
    static let inputDeviceUID = "VoiceInputDeviceUID"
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

  private let defaults: UserDefaults

  init(
    defaults: UserDefaults = .standard,
    secrets: InfinittySecretStore = InfinittyKeychainStore()
  ) {
    self.defaults = defaults
    self.secrets = secrets
  }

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
    get { secret(Key.openAIKey) }
    set { setSecret(newValue, account: Key.openAIKey) }
  }

  var xaiKey: String {
    get { secret(Key.xaiKey) }
    set { setSecret(newValue, account: Key.xaiKey) }
  }

  var openAIModel: String {
    get { defaults.string(forKey: Key.openAIModel) ?? Self.defaultOpenAIModel }
    set { set(newValue.isEmpty ? Self.defaultOpenAIModel : newValue, forKey: Key.openAIModel) }
  }

  var xaiModel: String {
    get { defaults.string(forKey: Key.xaiModel) ?? Self.defaultXaiModel }
    set { set(newValue.isEmpty ? Self.defaultXaiModel : newValue, forKey: Key.xaiModel) }
  }

  var inputDeviceUID: String? {
    get {
      guard let uid = defaults.string(forKey: Key.inputDeviceUID), !uid.isEmpty else { return nil }
      return uid
    }
    set { set(newValue ?? "", forKey: Key.inputDeviceUID) }
  }

  var selectedInputDevice: AudioInputDevice? {
    AudioInputDeviceCatalog.device(matchingUID: inputDeviceUID)
  }

  /// The floating cursor companion. On by default, with an explicit opt-out.
  var cursorEnabled: Bool {
    get {
      guard defaults.object(forKey: Key.cursorEnabled) != nil else { return true }
      return defaults.bool(forKey: Key.cursorEnabled)
    }
    set {
      defaults.set(newValue, forKey: Key.cursorEnabled)
      publishLater()
      if newValue {
        if let window = NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }) {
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

  private func secret(_ account: String) -> String {
    if let stored = secrets.get(account), !stored.isEmpty { return stored }
    if let legacy = defaults.string(forKey: account), !legacy.isEmpty {
      secrets.set(legacy, account: account)
      defaults.removeObject(forKey: account)
      return legacy
    }
    return ""
  }

  private func setSecret(_ value: String, account: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    secrets.set(trimmed.isEmpty ? nil : trimmed, account: account)
    defaults.removeObject(forKey: account)
    publishLater()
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
