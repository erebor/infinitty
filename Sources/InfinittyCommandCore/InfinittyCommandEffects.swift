import Foundation

public struct InfinittyCommandEffectMetadata: Codable, Equatable, Sendable {
    public var readOnly: Bool
    public var destructive: Bool
    public var idempotent: Bool
    public var openWorld: Bool
    public var capabilities: [String]
    public var requiresApproval: Bool

    public init(
        readOnly: Bool,
        destructive: Bool,
        idempotent: Bool,
        openWorld: Bool,
        capabilities: [String],
        requiresApproval: Bool = false
    ) {
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.openWorld = openWorld
        self.capabilities = Array(Set(capabilities)).sorted()
        self.requiresApproval = requiresApproval
    }

    public static func combined(_ values: [Self]) -> Self {
        guard !values.isEmpty else {
            return Self(
                readOnly: true, destructive: false, idempotent: true,
                openWorld: false, capabilities: [])
        }
        return Self(
            readOnly: values.allSatisfy(\.readOnly),
            destructive: values.contains(where: \.destructive),
            idempotent: values.allSatisfy(\.idempotent),
            openWorld: values.contains(where: \.openWorld),
            capabilities: values.flatMap(\.capabilities),
            requiresApproval: values.contains(where: \.requiresApproval))
    }

    public var mcpAnnotations: InfinittyMCPToolAnnotations {
        InfinittyMCPToolAnnotations(
            readOnlyHint: readOnly,
            destructiveHint: destructive,
            idempotentHint: idempotent,
            openWorldHint: openWorld)
    }
}

public struct InfinittyMCPToolAnnotations: Codable, Equatable, Sendable {
    public var readOnlyHint: Bool
    public var destructiveHint: Bool
    public var idempotentHint: Bool
    public var openWorldHint: Bool

    public init(
        readOnlyHint: Bool,
        destructiveHint: Bool,
        idempotentHint: Bool,
        openWorldHint: Bool
    ) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct InfinittyCommandOperation: Codable, Equatable, Sendable {
    public var name: String
    public var domain: InfinittyCommandDomain
    public var effects: InfinittyCommandEffectMetadata

    public init(
        name: String,
        domain: InfinittyCommandDomain,
        effects: InfinittyCommandEffectMetadata
    ) {
        self.name = name
        self.domain = domain
        self.effects = effects
    }
}

public enum InfinittyCommandOperationCatalog {
    public static let all: [InfinittyCommandOperation] = {
        var values: [InfinittyCommandOperation] = []
        func add(
            _ domain: InfinittyCommandDomain,
            _ names: [String],
            readOnly: Bool = false,
            destructive: Bool = false,
            idempotent: Bool = false,
            openWorld: Bool = false,
            capability: String,
            approval: Bool = false
        ) {
            let effects = InfinittyCommandEffectMetadata(
                readOnly: readOnly, destructive: destructive,
                idempotent: idempotent, openWorld: openWorld,
                capabilities: [capability], requiresApproval: approval)
            values.append(contentsOf: names.map {
                InfinittyCommandOperation(name: $0, domain: domain, effects: effects)
            })
        }

        add(.inspect, [
            "app.snapshot", "capabilities.list", "pane.list", "terminal.capture",
            "terminal.history", "terminal.last_output", "terminal.last_command",
            "terminal.exit_code", "browser.list",
            "browser.snapshot", "browser.screenshot", "chat.list", "chat.snapshot",
            "channel.snapshot", "channel.audit_query", "channel.audit_verify",
            "workspace.snapshot", "workspace.todos_get", "surface.list",
        ], readOnly: true, idempotent: true, capability: "app.observe")

        add(.chat, ["chat.todos_get"], readOnly: true, idempotent: true,
            capability: "chat.observe")

        add(.layout, ["window.create", "tab.create", "pane.create", "pane.split"],
            capability: "ui.manage")
        add(.layout, [
            "window.focus", "window.minimize", "window.geometry_set",
            "tab.select", "tab.rename", "tab.pin", "tab.unpin",
            "pane.focus", "pane.move", "pane.rename", "pane.zoom_set",
            "pane.resize", "quick_terminal.visibility_set",
        ], idempotent: true, capability: "ui.manage")
        add(.layout, ["window.close", "tab.close", "pane.close"], destructive: true,
            idempotent: true, capability: "ui.manage", approval: true)

        add(.terminal, ["terminal.send", "terminal.run", "terminal.reset"],
            destructive: true, openWorld: true, capability: "terminal.execute", approval: true)
        add(.terminal, ["terminal.cancel"], destructive: true, idempotent: true,
            openWorld: true, capability: "terminal.execute")

        add(.browser, [
            "browser.open", "browser.navigate", "browser.click", "browser.type",
            "browser.press", "browser.scroll",
        ], destructive: true, openWorld: true, capability: "browser.act", approval: true)

        add(.chat, ["chat.create", "chat.submit", "chat.new_thread"],
            destructive: true, openWorld: true, capability: "chat.manage")
        add(.chat, [
            "chat.focus", "chat.close", "chat.cancel", "chat.select_thread", "chat.rename",
            "chat.workspace_set", "chat.model_set", "chat.effort_set",
        ], destructive: true, idempotent: true, openWorld: true, capability: "chat.manage")
        add(.chat, ["chat.todos_set", "chat.todo_update"], idempotent: true,
            capability: "chat.manage")

        add(.channel, ["channel.context"], readOnly: true, idempotent: true,
            capability: "channel.observe")
        add(.channel, ["channel.register", "channel.unregister", "channel.link", "channel.role_assign"],
            destructive: true, idempotent: true, openWorld: true,
            capability: "channel.manage")
        add(.channel, ["channel.post", "channel.propose", "channel.apply", "channel.audit_export"],
            destructive: true, openWorld: true, capability: "channel.manage")

        add(.workspace, [
            "workspace.sidebar_visibility_set", "workspace.page_select",
            "workspace.folder_open", "workspace.diff_mode_set",
            "workspace.todos_set",
        ], idempotent: true, capability: "workspace.manage")
        add(.workspace, [
            "workspace.stage", "workspace.unstage", "workspace.stage_all",
            "workspace.commit", "workspace.branch_checkout", "workspace.file_create",
        ], destructive: true, openWorld: true, capability: "workspace.write", approval: true)

        add(.surface, ["surface.present"], capability: "surface.present")
        add(.surface, ["surface.close"], destructive: true,
            idempotent: true, capability: "surface.present")

        add(.presence, [
            "presence.cursor_set", "presence.cursor_remove", "presence.annotation_add",
            "presence.annotation_clear",
        ], idempotent: true, capability: "presence.manage")
        add(.presence, ["presence.activity_show", "presence.agent_park"],
            capability: "presence.manage")
        add(.presence, ["presence.agent_update", "presence.agent_dismiss"],
            idempotent: true, capability: "presence.manage")

        add(.system, [
            "system.accessibility_audit", "system.settings_get", "system.pet_list",
            "system.permission_status",
        ],
            readOnly: true, idempotent: true,
            capability: "system.observe")
        add(.system, [
            "system.settings_open", "system.about_open", "system.permission_open",
            "system.permission_request",
            "system.pet_select", "system.pet_visibility_set", "system.pet_mode_set",
            "system.pet_scale_set",
        ],
            idempotent: true, capability: "system.manage")
        add(.system, ["system.settings_set"], destructive: true,
            idempotent: true, capability: "system.manage", approval: true)
        add(.system, ["system.config_reload", "system.voice_set"],
            capability: "system.manage")
        add(.system, ["system.updates_check"], readOnly: true, idempotent: true,
            openWorld: true, capability: "system.update")
        add(.system, ["system.app_quit"], destructive: true, idempotent: true,
            capability: "system.quit", approval: true)

        return values.sorted { $0.name < $1.name }
    }()

    private static let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })

    public static func operation(named name: String) -> InfinittyCommandOperation? {
        byName[name]
    }

    public static func operations(in domain: InfinittyCommandDomain) -> [InfinittyCommandOperation] {
        guard domain != .batch else { return all }
        return all.filter { $0.domain == domain }
    }

    public static func effects(for domain: InfinittyCommandDomain) -> InfinittyCommandEffectMetadata {
        if domain == .batch {
            return InfinittyCommandEffectMetadata(
                readOnly: false, destructive: true, idempotent: false,
                openWorld: true, capabilities: all.flatMap(\.effects.capabilities),
                requiresApproval: true)
        }
        return .combined(operations(in: domain).map(\.effects))
    }

    public static func effects(
        for request: InfinittyCommandRequest
    ) -> InfinittyCommandEffectMetadata? {
        let effects = request.actions.compactMap { operation(named: $0.op)?.effects }
        guard effects.count == request.actions.count else { return nil }
        return .combined(effects)
    }
}
