import AppKit
import Combine
import Foundation
import SwiftUI

enum VoiceAgentDockStatus: String, Codable, Equatable {
    case starting
    case running
    case waiting
    case done
    case failed
    case stopped

    var label: String {
        switch self {
        case .starting: return "Starting"
        case .running: return "Working"
        case .waiting: return "Waiting"
        case .done: return "Completed"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }

    var avatarActivity: TitermAgentAvatar.Activity {
        switch self {
        case .starting, .waiting: return .waiting
        case .running: return .working
        case .done, .failed, .stopped: return .resting
        }
    }
}

/// Where the parked worker actually lives. The dock is only a projection of
/// that worker: opening a card must return to this source instead of inventing
/// a new Chat surface or assuming every agent belongs to Voice.
enum VoiceAgentDockSource: Equatable {
    case infinittyChat
    case infinittyTerminal
    case external(displayName: String)
    case unknown

    var openActionTitle: String {
        switch self {
        case .infinittyChat: return "Chat"
        case .infinittyTerminal, .external, .unknown: return "Open"
        }
    }

    var parkActionTitle: String { "Park" }

    var accessibilityTarget: String {
        switch self {
        case .infinittyChat: return "chat"
        case .infinittyTerminal: return "terminal"
        case .external(let displayName): return displayName
        case .unknown: return "source"
        }
    }
}

enum VoiceAgentDockLayout {
    // OpenClicky's agent hover surface is deliberately wide and shallow. Keep
    // the transparent host large enough that the 500-point card is never
    // clipped after it expands to the right of the parked Blobatar.
    static let panelSize = NSSize(width: 606, height: 700)
    static let screenInset: CGFloat = 12
    static let contentInset: CGFloat = 18
    static let avatarSize: CGFloat = 46
    static let itemSpacing: CGFloat = 10
    static let cardSpacing: CGFloat = 12
    static let cardWidth: CGFloat = 500
    static let cardHeight: CGFloat = 236
    static let maximumAgentRows = 8

    static func availableRows(panelHeight: CGFloat) -> Int {
        let contentHeight = max(avatarSize, panelHeight - 2 * contentInset)
        let fitted = Int((contentHeight + itemSpacing) / (avatarSize + itemSpacing))
        return max(1, min(maximumAgentRows, fitted))
    }

    static func pageSize(itemCount: Int, panelHeight: CGFloat) -> Int {
        let rows = availableRows(panelHeight: panelHeight)
        return itemCount > rows ? max(1, rows - 1) : rows
    }

    static func pageCount(itemCount: Int, panelHeight: CGFloat) -> Int {
        let size = pageSize(itemCount: itemCount, panelHeight: panelHeight)
        return max(1, Int(ceil(Double(itemCount) / Double(size))))
    }

    static func panelSize(in visibleFrame: NSRect) -> NSSize {
        NSSize(
            width: min(panelSize.width, max(1, visibleFrame.width - 2 * screenInset)),
            height: min(panelSize.height, max(1, visibleFrame.height - 2 * screenInset)))
    }

    static func panelOrigin(in visibleFrame: NSRect) -> CGPoint {
        let size = panelSize(in: visibleFrame)
        return CGPoint(
            x: visibleFrame.minX + screenInset,
            y: visibleFrame.maxY - size.height - screenInset)
    }

    static func iconCenter(in panelFrame: NSRect, reversedIndex: Int) -> CGPoint {
        CGPoint(
            x: panelFrame.minX + contentInset + avatarSize / 2,
            y: panelFrame.maxY - contentInset - avatarSize / 2
                - CGFloat(reversedIndex) * (avatarSize + itemSpacing))
    }

    static func cardVerticalOffset(reversedIndex: Int, panelHeight: CGFloat) -> CGFloat {
        let rowTop = CGFloat(reversedIndex) * (avatarSize + itemSpacing)
        let availableBottom = panelHeight - contentInset
        return min(0, availableBottom - rowTop - cardHeight)
    }

    static func expandedHitRect(
        in panelFrame: NSRect,
        iconCenter: CGPoint,
        reversedIndex: Int
    ) -> CGRect {
        let swiftOffset = cardVerticalOffset(
            reversedIndex: reversedIndex,
            panelHeight: panelFrame.height)
        let cardTop = iconCenter.y + avatarSize / 2 - swiftOffset
        return CGRect(
            x: panelFrame.minX + contentInset,
            y: cardTop - cardHeight,
            width: avatarSize + cardSpacing + cardWidth,
            height: cardHeight)
    }

    static func pageControlsHitRect(
        in panelFrame: NSRect, reversedIndex: Int
    ) -> CGRect {
        let center = iconCenter(in: panelFrame, reversedIndex: reversedIndex)
        return CGRect(
            x: panelFrame.minX + contentInset,
            y: center.y - avatarSize / 2,
            width: 82,
            height: avatarSize)
    }

    static func shouldIgnoreMouseEvents(
        at point: CGPoint,
        iconCenters: [CGPoint],
        pageControlsRect: CGRect?,
        expandedCardRect: CGRect?
    ) -> Bool {
        let overIcon = iconCenters.contains {
            hypot(point.x - $0.x, point.y - $0.y) <= 30
        }
        return !(overIcon
            || pageControlsRect?.contains(point) == true
            || expandedCardRect?.contains(point) == true)
    }
}

struct VoiceAgentDockExpansionState: Equatable {
    var pinnedID: UUID?
    var hoveredID: UUID?
    private(set) var hoverGeneration = 0
    var visibleID: UUID? { hoveredID ?? pinnedID }

    mutating func togglePin(_ id: UUID) {
        pinnedID = pinnedID == id ? nil : id
    }

    mutating func beginHover(_ id: UUID) {
        hoverGeneration += 1
        hoveredID = id
    }

    mutating func beginHoverExit() -> Int {
        hoverGeneration += 1
        return hoverGeneration
    }

    mutating func completeHoverExit(_ id: UUID, generation: Int) {
        if hoverGeneration == generation, hoveredID == id {
            hoveredID = nil
        }
    }
}

struct VoiceAgentDockItem: Identifiable, Equatable {
    let id: UUID
    let agentName: String
    let task: String
    var status: VoiceAgentDockStatus
    var detail: String?
    var recentOutput: String?
    let source: VoiceAgentDockSource
    let createdAt: Date
}

enum VoiceAgentDockError: LocalizedError {
    case notFound(String)
    case ambiguous(String)
    case actionUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let query): return "No parked agent matches \(query)."
        case .ambiguous(let query): return "More than one parked agent matches \(query); use its id or task."
        case .actionUnavailable(let action): return "The parked agent cannot \(action)."
        }
    }
}

enum VoiceAgentDestination: String, Equatable {
    case sharedChat = "shared_chat"
    case newChat = "new_chat"
    case chat
    case terminal
}

struct VoiceAgentStartRequest: Equatable {
    let agent: String
    let work: String
    let folder: String?
    let destination: VoiceAgentDestination
    let chatID: String?
    let name: String?
    let effort: String

    init(arguments: [String: Any]) throws {
        let agent = (arguments["agent"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicitWork = (arguments["work"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let capability = (arguments["capability"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let work = explicitWork
            ?? capability
            ?? "Join this Chat and wait for the user's next instruction."
        guard !agent.isEmpty else {
            throw VoiceAgentDockError.actionUnavailable(
                "start without a resolved agent")
        }
        let chatID = (arguments["chat_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let rawDestination = (arguments["destination"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let destination: VoiceAgentDestination
        if chatID != nil {
            destination = .chat
        } else if let rawDestination, !rawDestination.isEmpty {
            switch rawDestination.replacingOccurrences(of: "-", with: "_") {
            case "shared", "shared_chat", "shared_workroom": destination = .sharedChat
            case "new_chat", "new_panel", "new_window", "split", "separate_panel":
                destination = .newChat
            case "terminal", "shell": destination = .terminal
            default:
                throw VoiceAgentDockError.actionUnavailable(
                    "start in unknown destination \(rawDestination)")
            }
        } else {
            destination = .sharedChat
        }
        self.agent = agent
        self.work = work
        self.folder = (arguments["folder"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.destination = destination
        self.chatID = chatID
        self.name = (arguments["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let rawEffort = (arguments["effort"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.effort = rawEffort.flatMap {
            NativeReasoningEffort.concreteValue($0) == nil ? nil : $0
        } ?? "Auto"
    }
}

enum VoiceAgentCompoundPlanner {
    static func actionArguments(from arguments: [String: Any]) throws -> [[String: Any]] {
        let placement = ((arguments["placement"] as? String) ?? "shared_workroom")
            .lowercased().replacingOccurrences(of: "-", with: "_")
        let separate: Bool
        switch placement {
        case "shared", "shared_chat", "shared_workroom": separate = false
        case "separate", "separate_panels", "new_panels", "split": separate = true
        default:
            throw VoiceAgentDockError.actionUnavailable(
                "use unknown agent placement \(placement)")
        }

        var defaults = arguments
        defaults.removeValue(forKey: "agents")
        defaults.removeValue(forKey: "placement")
        let rawAgents: [[String: Any]]
        if let values = arguments["agents"] as? [[String: Any]] {
            guard !values.isEmpty, values.count <= 8 else {
                throw VoiceAgentDockError.actionUnavailable(
                    "start an empty group or more than eight agents at once")
            }
            rawAgents = values
        } else {
            rawAgents = [[:]]
        }

        return rawAgents.map { item in
            var merged = defaults
            merged.merge(item) { _, itemValue in itemValue }
            let hasExplicitDestination = item["destination"] != nil
                || item["chat_id"] != nil
                || arguments["destination"] != nil
                || arguments["chat_id"] != nil
            if !hasExplicitDestination {
                merged["destination"] = separate ? "new_chat" : "shared_chat"
                merged.removeValue(forKey: "chat_id")
            }
            return merged
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

@MainActor
final class VoiceAgentDockStore: ObservableObject {
    struct Binding {
        var open: (@MainActor () -> Void)? = nil
        var hide: (@MainActor () -> Void)? = nil
        var isVisible: (@MainActor () -> Bool)? = nil
        var message: (@MainActor (String) throws -> Void)? = nil
        var stop: (@MainActor () -> Void)? = nil
        var acceptsFollowUpsWhenDone = false
    }

    @Published private(set) var items: [VoiceAgentDockItem] = []
    @Published private(set) var page = 0
    var onItemsChanged: (() -> Void)?
    var onCompletion: ((VoiceAgentDockItem) -> Void)?
    private var bindings: [UUID: Binding] = [:]

    @discardableResult
    func park(
        agentName: String,
        task: String,
        source: VoiceAgentDockSource = .unknown,
        binding: Binding = Binding()
    ) -> UUID {
        let id = UUID()
        items.append(VoiceAgentDockItem(
            id: id, agentName: agentName, task: task,
            status: .starting, detail: "Preparing the agent", recentOutput: nil,
            source: source,
            createdAt: Date()))
        page = 0
        bindings[id] = binding
        if items.count > 8 {
            let removable = items.filter { [.done, .failed, .stopped].contains($0.status) }
            for item in removable.prefix(items.count - 8) { dismiss(item.id) }
        }
        changed()
        return id
    }

    func bind(_ id: UUID, binding: Binding) {
        guard items.contains(where: { $0.id == id }) else { return }
        bindings[id] = binding
    }

    func update(
        _ id: UUID,
        status: VoiceAgentDockStatus? = nil,
        detail: String? = nil,
        recentOutput: String? = nil
    ) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var candidate = items[index]
        if let status { candidate.status = status }
        if let detail { candidate.detail = detail }
        if let recentOutput { candidate.recentOutput = recentOutput }
        guard candidate != items[index] else { return }
        let previousStatus = items[index].status
        items[index] = candidate
        changed()
        if candidate.status != previousStatus,
           candidate.status == .done || candidate.status == .failed {
            onCompletion?(candidate)
        }
    }

    func item(matching query: String) -> VoiceAgentDockItem? {
        try? requireItem(matching: query)
    }

    func requireItem(matching query: String) throws -> VoiceAgentDockItem {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { throw VoiceAgentDockError.notFound(query) }
        let matches = items.filter { item in
            item.id.uuidString.lowercased() == needle
                || item.id.uuidString.lowercased().hasPrefix(needle)
                || item.agentName.lowercased().contains(needle)
                || item.task.lowercased().contains(needle)
        }
        guard !matches.isEmpty else { throw VoiceAgentDockError.notFound(query) }
        guard matches.count == 1 else { throw VoiceAgentDockError.ambiguous(query) }
        return matches[0]
    }

    func summary(for query: String? = nil) -> String {
        let selected: [VoiceAgentDockItem]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selected = item(matching: query).map { [$0] } ?? []
        } else {
            selected = items
        }
        guard !selected.isEmpty else { return "No agents are parked." }
        return selected.map { item in
            var line = "\(item.agentName) [\(item.id.uuidString.prefix(8))] — \(item.status.label) — \(item.task)"
            if let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detail.isEmpty { line += " — \(detail)" }
            if let output = item.recentOutput?.trimmingCharacters(in: .whitespacesAndNewlines),
               !output.isEmpty { line += "\nRecent output: \(output.prefix(900))" }
            return line
        }.joined(separator: "\n")
    }

    func open(_ id: UUID) throws {
        guard let action = bindings[id]?.open else {
            throw VoiceAgentDockError.actionUnavailable("open")
        }
        action()
    }

    func canHide(_ id: UUID) -> Bool {
        bindings[id]?.hide != nil && bindings[id]?.isVisible != nil
    }

    func isVisible(_ id: UUID) -> Bool {
        bindings[id]?.isVisible?() == true
    }

    func togglePresentation(_ id: UUID) throws {
        if isVisible(id) {
            guard let action = bindings[id]?.hide else {
                throw VoiceAgentDockError.actionUnavailable("hide")
            }
            action()
        } else {
            try open(id)
        }
        objectWillChange.send()
        onItemsChanged?()
    }

    func send(_ message: String, to id: UUID) throws {
        guard canSend(to: id) else {
            throw VoiceAgentDockError.actionUnavailable("accept messages after it finished")
        }
        guard let action = bindings[id]?.message else {
            throw VoiceAgentDockError.actionUnavailable("accept messages")
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw VoiceAgentDockError.notFound(id.uuidString)
        }
        let original = items[index]
        update(id, status: .running, detail: "Follow-up sent")
        do {
            try action(message)
        } catch {
            if let restoreIndex = items.firstIndex(where: { $0.id == id }) {
                items[restoreIndex] = original
                changed()
            }
            throw error
        }
    }

    func canSend(to id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return item.status == .starting || item.status == .running
            || (item.status == .done
                && bindings[id]?.acceptsFollowUpsWhenDone == true)
    }

    func stop(_ id: UUID) throws {
        guard let item = items.first(where: { $0.id == id }),
              item.status == .starting || item.status == .running else {
            throw VoiceAgentDockError.actionUnavailable("stop after it finished")
        }
        guard let action = bindings[id]?.stop else {
            throw VoiceAgentDockError.actionUnavailable("stop")
        }
        action()
        update(id, status: .stopped, detail: "Stopped by user")
    }

    func dismiss(_ id: UUID) {
        items.removeAll { $0.id == id }
        bindings.removeValue(forKey: id)
        page = min(page, max(0, pageCount(panelHeight: VoiceAgentDockLayout.panelSize.height) - 1))
        changed()
    }

    func pageCount(panelHeight: CGFloat) -> Int {
        VoiceAgentDockLayout.pageCount(itemCount: items.count, panelHeight: panelHeight)
    }

    func visibleItems(panelHeight: CGFloat) -> [VoiceAgentDockItem] {
        let newestFirst = Array(items.reversed())
        // Sort by active status: running agents first, then others
        let sorted = newestFirst.sorted { a, b in
            let aIsActive = a.status == .running
            let bIsActive = b.status == .running
            if aIsActive && !bIsActive { return true }
            if !aIsActive && bIsActive { return false }
            return false // maintain original order for same status
        }
        let size = VoiceAgentDockLayout.pageSize(
            itemCount: sorted.count, panelHeight: panelHeight)
        let clampedPage = min(page, max(0, pageCount(panelHeight: panelHeight) - 1))
        let start = clampedPage * size
        return Array(sorted.dropFirst(start).prefix(size))
    }

    func previousPage(panelHeight: CGFloat) {
        guard page > 0 else { return }
        page -= 1
        changed()
    }

    func nextPage(panelHeight: CGFloat) {
        guard page + 1 < pageCount(panelHeight: panelHeight) else { return }
        page += 1
        changed()
    }

    private func changed() {
        onItemsChanged?()
    }
}

struct VoiceAgentLaunchSpec: Equatable {
    let provider: InfinittyAIProvider
    let executableURL: URL

    func command(work: String) -> String {
        let executable = Self.shellQuote(executableURL.path)
        let prompt = Self.shellQuote(work)
        switch provider {
        case .codex, .claude:
            return "\(executable) \(prompt)"
        case .opencode:
            return "\(executable) run --interactive \(prompt)"
        default:
            return "\(executable) \(prompt)"
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum VoiceAgentLaunchResolver {
    enum ResolutionError: LocalizedError {
        case unsupported(String)
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let value):
                return "Unsupported interactive agent \(value). Use Codex, Claude, or OpenCode."
            case .unavailable(let value):
                return "\(value) is not installed or is unavailable."
            }
        }
    }

    static func resolve(
        _ name: String,
        availability: [ProviderAvailability] = ProviderDiscovery.availability()
    ) throws -> VoiceAgentLaunchSpec {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let provider: InfinittyAIProvider
        switch normalized {
        case "codex", "openai": provider = .codex
        case "claude", "anthropic": provider = .claude
        case "opencode", "open code": provider = .opencode
        default: throw ResolutionError.unsupported(name)
        }
        guard let match = availability.first(where: { $0.provider == provider }),
              match.isAvailable, let executableURL = match.executableURL else {
            throw ResolutionError.unavailable(provider.displayName)
        }
        return VoiceAgentLaunchSpec(provider: provider, executableURL: executableURL)
    }
}

@MainActor
final class VoiceAgentSessionMonitor {
    private weak var session: TerminalSession?
    private let itemID: UUID
    private weak var store: VoiceAgentDockStore?
    private var foregroundObserver: NSObjectProtocol?
    private var timer: Timer?
    private var sawAgentProcess = false
    var onTerminalState: (() -> Void)?

    init(session: TerminalSession, itemID: UUID, store: VoiceAgentDockStore) {
        self.session = session
        self.itemID = itemID
        self.store = store
    }

    func startMonitoring() {
        guard foregroundObserver == nil, timer == nil, let processTracker = session?.processTracker
        else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: ForegroundProcessTracker.didChangeNotification,
            object: processTracker, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func markExited() {
        if store?.item(matching: itemID.uuidString)?.status == .stopped {
            stopMonitoring()
            onTerminalState?()
            return
        } else if sawAgentProcess {
            store?.update(itemID, status: .done, detail: "Agent process finished")
        } else {
            store?.update(itemID, status: .failed, detail: "Agent terminal closed before starting")
        }
        stopMonitoring()
        onTerminalState?()
    }

    private func refresh() {
        guard let session else { stopMonitoring(); return }
        if store?.item(matching: itemID.uuidString)?.status == .stopped {
            stopMonitoring()
            onTerminalState?()
            return
        }
        let info = session.processTracker?.current
        let isAgentProcess = info.map { $0.pid != session.pty.pid } ?? false
        if isAgentProcess {
            sawAgentProcess = true
            store?.update(
                itemID, status: .running,
                detail: info.map { "\($0.displayName) is working" },
                recentOutput: recentOutput(from: session))
        } else if sawAgentProcess {
            store?.update(
                itemID, status: .done, detail: "Agent returned to the shell",
                recentOutput: recentOutput(from: session))
            stopMonitoring()
            onTerminalState?()
        } else {
            store?.update(
                itemID, status: .starting, detail: "Waiting for the agent process",
                recentOutput: recentOutput(from: session))
        }
    }

    private func recentOutput(from session: TerminalSession) -> String? {
        let lines = session.terminal.historyText(lines: 18)
            .split(separator: "\n").map(String.init)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        return Array(lines.suffix(8)).joined(separator: "\n")
    }

    private func stopMonitoring() {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        timer?.invalidate()
        timer = nil
    }

    deinit {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        timer?.invalidate()
    }
}

@MainActor
final class VoiceChatAgentMonitor {
    private weak var assistant: PetAssistant?
    private let agentID: String
    private let threadID: String
    private let itemID: UUID
    private weak var store: VoiceAgentDockStore?
    private var timer: Timer?
    var onFinished: (() -> Void)?

    init(
        assistant: PetAssistant, agentID: String, threadID: String, itemID: UUID,
        store: VoiceAgentDockStore
    ) {
        self.assistant = assistant
        self.agentID = agentID
        self.threadID = threadID
        self.itemID = itemID
        self.store = store
    }

    func startMonitoring() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    private func refresh() {
        guard let store else { stop(); return }
        guard let assistant else {
            store.update(
                itemID, status: .failed,
                detail: "The owning Chat was closed")
            stop()
            return
        }
        if store.item(matching: itemID.uuidString)?.status == .stopped {
            stop()
            return
        }
        let activity = assistant.voiceAgentActivity(
            agentID: agentID, threadID: threadID)
        store.update(
            itemID, status: activity.status, detail: activity.detail,
            recentOutput: activity.recentOutput)
        if activity.status == .done || activity.status == .failed { stop() }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        onFinished?()
    }

    deinit { timer?.invalidate() }
}

private struct VoiceAgentDockRootView: View {
    @ObservedObject var store: VoiceAgentDockStore
    let onExpansionChanged: (UUID?) -> Void
    @State private var expansion = VoiceAgentDockExpansionState()
    @State private var drafts: [UUID: String] = [:]
    @State private var sendErrors: [UUID: String] = [:]

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: VoiceAgentDockLayout.itemSpacing) {
                ForEach(Array(store.visibleItems(
                    panelHeight: geometry.size.height).enumerated()), id: \.element.id) {
                    index, item in
                    HStack(alignment: .top, spacing: VoiceAgentDockLayout.cardSpacing) {
                        dockButton(item)
                            .onHover { setHover($0, for: item.id) }
                        if expansion.visibleID == item.id {
                            card(item)
                                .offset(y: VoiceAgentDockLayout.cardVerticalOffset(
                                    reversedIndex: index,
                                    panelHeight: geometry.size.height))
                                .transition(.move(edge: .leading).combined(with: .opacity))
                                .onHover { setHover($0, for: item.id) }
                        }
                    }
                    .frame(height: VoiceAgentDockLayout.avatarSize, alignment: .top)
                    .zIndex(expansion.visibleID == item.id ? 1 : 0)
                }
                if store.pageCount(panelHeight: geometry.size.height) > 1 {
                    pageControls(panelHeight: geometry.size.height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(VoiceAgentDockLayout.contentInset)
        }
        .onChange(of: expansion.visibleID) { _, value in onExpansionChanged(value) }
        .onChange(of: store.page) { _, _ in
            expansion = VoiceAgentDockExpansionState()
        }
    }

    private func pageControls(panelHeight: CGFloat) -> some View {
        HStack(spacing: 5) {
            Button { store.previousPage(panelHeight: panelHeight) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(store.page == 0)
            .accessibilityLabel("Previous parked agents page")
            .accessibilityHint("Shows the previous page of parked agents")
            .accessibilityIdentifier("voice.agent-dock.previous-page")
            Text("\(store.page + 1)/\(store.pageCount(panelHeight: panelHeight))")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .frame(minWidth: 28)
            Button { store.nextPage(panelHeight: panelHeight) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(store.page + 1 >= store.pageCount(panelHeight: panelHeight))
            .accessibilityLabel("Next parked agents page")
            .accessibilityHint("Shows the next page of parked agents")
            .accessibilityIdentifier("voice.agent-dock.next-page")
        }
        .buttonStyle(.plain)
        .frame(width: 82, height: VoiceAgentDockLayout.avatarSize, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Parked agent pages")
    }

    private func dockButton(_ item: VoiceAgentDockItem) -> some View {
        let isActive = item.status == .running || item.status == .starting
        let opacity: Double = isActive ? 1.0 : 0.42

        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                expansion.togglePin(item.id)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                TitermAgentAvatar(
                    name: item.agentName,
                    size: 42,
                    activity: item.status.avatarActivity,
                    showsBackdrop: true)
                    .padding(2)
                    .opacity(opacity)
                    .overlay(
                        Circle().stroke(
                            statusColor(item.status).opacity(0.9 * opacity),
                            lineWidth: 1.5))
                    .shadow(color: statusColor(item.status).opacity(0.45 * opacity), radius: 10)
                Circle()
                    .fill(statusColor(item.status))
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(.black.opacity(0.8), lineWidth: 1))
                    .opacity(opacity)
            }
            .frame(
                width: VoiceAgentDockLayout.avatarSize,
                height: VoiceAgentDockLayout.avatarSize)
        }
        .buttonStyle(.plain)
        .help("\(item.agentName): \(item.task)")
        .accessibilityLabel("\(item.agentName) agent")
        .accessibilityValue(item.status.label)
        .accessibilityHint(item.task)
        .accessibilityIdentifier("voice.agent-dock.agent.\(item.id.uuidString)")
    }

    private func setHover(_ hovering: Bool, for itemID: UUID) {
        if hovering {
            withAnimation(.easeOut(duration: 0.16)) {
                expansion.beginHover(itemID)
            }
            return
        }
        let generation = expansion.beginHoverExit()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeOut(duration: 0.16)) {
                expansion.completeHoverExit(itemID, generation: generation)
            }
        }
    }

    private func card(_ item: VoiceAgentDockItem) -> some View {
        let accent = statusColor(item.status)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.agentName.uppercased())
                    .font(.infinitty(size: 10, weight: .heavy))
                    .tracking(1.4)
                    .foregroundStyle(accent.opacity(0.95))
                    .lineLimit(1)

                Text(item.status.label)
                    .font(.infinitty(size: 9, weight: .heavy))
                    .foregroundStyle(accent.opacity(0.95))
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(accent.opacity(0.18), in: Capsule())
                    .overlay(Capsule().stroke(accent.opacity(0.34), lineWidth: 0.8))

                Spacer(minLength: 12)

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        expansion = VoiceAgentDockExpansionState()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .heavy))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(VoiceAgentDockGlassButtonStyle())
                .accessibilityLabel("Close \(item.agentName) agent card")
                .accessibilityIdentifier(
                    "voice.agent-dock.close-card.\(item.id.uuidString)")
            }
            .frame(height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text("Stage: \(item.task)")
                    .font(.infinitty(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("Update: \(item.detail?.nilIfEmpty ?? item.status.label)")
                    .font(.infinitty(size: 11, weight: .regular))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(height: 36, alignment: .topLeading)

            progressContent(item, accent: accent)
                .frame(height: 58)

            messageRow(item, accent: accent)
                .frame(height: 30)

            HStack(spacing: 8) {
                Button { try? store.togglePresentation(item.id) } label: {
                    if store.canHide(item.id) && store.isVisible(item.id) {
                        Label(item.source.parkActionTitle, systemImage: "eye.slash")
                    } else {
                        Label(
                            item.source.openActionTitle,
                            systemImage: item.source == .infinittyChat
                                ? "message" : "arrow.up.right.square")
                    }
                }
                .buttonStyle(VoiceAgentDockPillButtonStyle())
                .accessibilityLabel(
                    store.canHide(item.id) && store.isVisible(item.id)
                        ? "Park \(item.agentName) agent \(item.source.accessibilityTarget)"
                        : "Open \(item.agentName) agent \(item.source.accessibilityTarget)")
                .accessibilityIdentifier(
                    "voice.agent-dock.open.\(item.id.uuidString)")

                Spacer(minLength: 12)

                if item.status == .starting || item.status == .running {
                    Button { try? store.stop(item.id) } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(VoiceAgentDockPillButtonStyle(destructive: true))
                    .help("Stop")
                    .accessibilityLabel("Stop \(item.agentName) agent")
                    .accessibilityIdentifier(
                        "voice.agent-dock.stop.\(item.id.uuidString)")
                } else {
                    Button { store.dismiss(item.id) } label: {
                        Image(systemName: "archivebox")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(VoiceAgentDockPillButtonStyle())
                    .help("Archive")
                    .accessibilityLabel("Dismiss \(item.agentName) agent")
                    .accessibilityHint("Removes this finished agent from the parked agent dock")
                    .accessibilityIdentifier(
                        "voice.agent-dock.dismiss.\(item.id.uuidString)")
                }
            }
            .frame(height: 30)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(
            width: VoiceAgentDockLayout.cardWidth,
            height: VoiceAgentDockLayout.cardHeight,
            alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 17 / 255, green: 24 / 255, blue: 39 / 255).opacity(0.98))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LinearGradient(
                            colors: [accent.opacity(0.18), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(accent.opacity(0.20), lineWidth: 1.2)
        }
        .shadow(color: accent.opacity(0.16), radius: 20, y: 8)
        .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.agentName) parked agent")
    }

    @ViewBuilder
    private func progressContent(_ item: VoiceAgentDockItem, accent: Color) -> some View {
        if let output = item.recentOutput?.nilIfEmpty {
            ScrollView {
                Text(output)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .mask(LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.08),
                    .init(color: .black, location: 0.92),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom))
        } else if item.status == .starting || item.status == .running {
            VoiceAgentThinkingDots(tint: accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Agent is working")
        } else if item.status == .done {
            Text("Done.")
                .font(.infinitty(size: 14, weight: .semibold))
                .foregroundStyle(accent)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("Stopped.")
                .font(.infinitty(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func messageRow(_ item: VoiceAgentDockItem, accent: Color) -> some View {
        if store.canSend(to: item.id) {
            if let error = sendErrors[item.id] {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(error).lineLimit(1)
                }
                .font(.infinitty(size: 11, weight: .medium))
                .foregroundStyle(Color(red: 1, green: 180 / 255, blue: 186 / 255))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Could not message agent: \(error)")
            } else {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: draftBinding(for: item.id),
                        prompt: Text("Message agent").foregroundStyle(.white.opacity(0.42)))
                        .textFieldStyle(.plain)
                        .font(.infinitty(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .tint(accent)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(.black.opacity(0.38), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 1))
                        .onSubmit { send(item) }
                        .accessibilityLabel("Message \(item.agentName) agent")
                        .accessibilityIdentifier(
                            "voice.agent-dock.message.\(item.id.uuidString)")

                    Button { send(item) } label: {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .buttonStyle(VoiceAgentDockPillButtonStyle(tint: accent))
                    .disabled((drafts[item.id] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send message to \(item.agentName) agent")
                    .accessibilityIdentifier(
                        "voice.agent-dock.send.\(item.id.uuidString)")
                }
            }
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    private func send(_ item: VoiceAgentDockItem) {
        let message = (drafts[item.id] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        do {
            try store.send(message, to: item.id)
            drafts[item.id] = ""
            sendErrors.removeValue(forKey: item.id)
        } catch {
            sendErrors[item.id] = error.localizedDescription
        }
    }

    private func draftBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: { drafts[id] ?? "" },
            set: { drafts[id] = $0 })
    }

    private func statusColor(_ status: VoiceAgentDockStatus) -> Color {
        switch status {
        // Amber: queued / pending / idle / waiting for input.
        case .starting, .waiting:
            return Color(red: 251 / 255, green: 168 / 255, blue: 42 / 255)
        // Blue: actively working right now.
        case .running:
            return Color(red: 59 / 255, green: 130 / 255, blue: 246 / 255)
        // Green: ready / finished cleanly.
        case .done:
            return Color(red: 52 / 255, green: 211 / 255, blue: 153 / 255)
        // Red: errored or stopped.
        case .failed, .stopped:
            return Color(red: 1, green: 99 / 255, blue: 105 / 255)
        }
    }
}

private struct VoiceAgentThinkingDots: View {
    let tint: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.36)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate / 0.36) % 3
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                        .scaleEffect(index == phase ? 1 : 0.72)
                        .opacity(index == phase ? 1 : 0.42)
                }
            }
            .animation(.easeInOut(duration: 0.24), value: phase)
        }
        .accessibilityHidden(true)
    }
}

private struct VoiceAgentDockPillButtonStyle: ButtonStyle {
    var tint: Color = .white
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.infinitty(size: 11, weight: .semibold))
            .foregroundStyle(destructive
                ? Color(red: 1, green: 180 / 255, blue: 186 / 255)
                : .white.opacity(0.92))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                destructive
                    ? Color(red: 127 / 255, green: 29 / 255, blue: 29 / 255)
                        .opacity(configuration.isPressed ? 0.38 : 0.22)
                    : tint.opacity(configuration.isPressed ? 0.18 : 0.10),
                in: Capsule())
            .overlay(Capsule().stroke(
                destructive
                    ? Color(red: 1, green: 99 / 255, blue: 105 / 255).opacity(0.28)
                    : .white.opacity(0.14),
                lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

private extension Font {
    static func infinitty(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom(BundledTypography.interfaceFontFamily, size: size).weight(weight)
    }
}

private struct VoiceAgentDockGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 1 : 0.82))
            .background(.white.opacity(configuration.isPressed ? 0.18 : 0.08), in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
    }
}

private final class VoiceAgentDockPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class VoiceAgentDockWindowManager {
    static let shared = VoiceAgentDockWindowManager()
    private var panel: VoiceAgentDockPanel?
    private weak var store: VoiceAgentDockStore?
    private let size = VoiceAgentDockLayout.panelSize
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var expandedID: UUID?

    func install(store: VoiceAgentDockStore) {
        self.store = store
        store.onItemsChanged = { [weak self] in self?.refresh() }
        installMouseMonitoring()
        refresh()
    }

    func refresh() {
        guard let store else { return }
        guard !store.items.isEmpty else {
            panel?.ignoresMouseEvents = true
            panel?.orderOut(nil)
            return
        }
        let panel = panel ?? makePanel(store: store)
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
    }

    func iconCenter(for itemID: UUID) -> CGPoint? {
        guard let store, let panel,
              let reversedIndex = store.visibleItems(panelHeight: panel.frame.height)
                .firstIndex(where: { $0.id == itemID })
        else { return nil }
        return VoiceAgentDockLayout.iconCenter(
            in: panel.frame,
            reversedIndex: reversedIndex)
    }

    private func makePanel(store: VoiceAgentDockStore) -> VoiceAgentDockPanel {
        let panel = VoiceAgentDockPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let hosting = NSHostingView(rootView: VoiceAgentDockRootView(
            store: store,
            onExpansionChanged: { [weak self] expandedID in
                self?.expandedID = expandedID
                self?.updateInteractivity(at: NSEvent.mouseLocation)
            }))
        if #available(macOS 13.0, *) { hosting.sizingOptions = [] }
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrame(
            NSRect(
                origin: VoiceAgentDockLayout.panelOrigin(in: frame),
                size: VoiceAgentDockLayout.panelSize(in: frame)),
            display: panel.isVisible)
    }

    private func installMouseMonitoring() {
        guard localMouseMonitor == nil, globalMouseMonitor == nil else { return }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) {
            [weak self] event in
            self?.updateInteractivity(at: NSEvent.mouseLocation)
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) {
            [weak self] _ in
            self?.updateInteractivity(at: NSEvent.mouseLocation)
        }
    }

    private func updateInteractivity(at point: CGPoint) {
        guard let panel, panel.isVisible else { return }
        let iconCenters = store?.items.compactMap { iconCenter(for: $0.id) } ?? []
        let pageControlsRect: CGRect?
        if let store, store.pageCount(panelHeight: panel.frame.height) > 1 {
            pageControlsRect = VoiceAgentDockLayout.pageControlsHitRect(
                in: panel.frame,
                reversedIndex: store.visibleItems(panelHeight: panel.frame.height).count)
        } else {
            pageControlsRect = nil
        }
        let expandedCardRect: CGRect?
        if let expandedID, let center = iconCenter(for: expandedID),
           let reversedIndex = store?.visibleItems(panelHeight: panel.frame.height)
            .firstIndex(where: { $0.id == expandedID }) {
            expandedCardRect = VoiceAgentDockLayout.expandedHitRect(
                in: panel.frame,
                iconCenter: center,
                reversedIndex: reversedIndex)
        } else {
            expandedCardRect = nil
        }
        panel.ignoresMouseEvents = VoiceAgentDockLayout.shouldIgnoreMouseEvents(
            at: point,
            iconCenters: iconCenters,
            pageControlsRect: pageControlsRect,
            expandedCardRect: expandedCardRect)
    }
}
