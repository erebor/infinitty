import Foundation

public struct InfinittyCommandArgumentGuide: Equatable, Sendable {
    public let name: String
    public let summary: String
    public let constraint: String
    public let schema: InfinittyJSONValue

    public init(
        name: String,
        summary: String,
        constraint: String,
        schema: InfinittyJSONValue
    ) {
        self.name = name
        self.summary = summary
        self.constraint = constraint
        self.schema = schema
    }
}

public struct InfinittyCommandOperationGuide: Equatable, Sendable {
    public let operation: String
    public let summary: String
    public let requiredArguments: [InfinittyCommandArgumentGuide]
    public let optionalArguments: [InfinittyCommandArgumentGuide]

    public init(
        operation: String,
        summary: String,
        requiredArguments: [InfinittyCommandArgumentGuide] = [],
        optionalArguments: [InfinittyCommandArgumentGuide] = []
    ) {
        self.operation = operation
        self.summary = summary
        self.requiredArguments = requiredArguments
        self.optionalArguments = optionalArguments
    }

    public var compactDescription: String {
        var parts = ["\(operation): \(summary)"]
        if !requiredArguments.isEmpty {
            parts.append("required " + requiredArguments.map {
                "\($0.name) [\($0.constraint)]"
            }.joined(separator: ", "))
        }
        if !optionalArguments.isEmpty {
            parts.append("optional " + optionalArguments.map {
                "\($0.name) [\($0.constraint)]"
            }.joined(separator: ", "))
        }
        if requiredArguments.isEmpty && optionalArguments.isEmpty {
            parts.append("arguments {}")
        }
        return parts.joined(separator: "; ") + "."
    }

    public var argumentsJSONSchema: InfinittyJSONValue {
        let arguments = requiredArguments + optionalArguments
        var properties: [String: InfinittyJSONValue] = [:]
        for argument in arguments { properties[argument.name] = argument.schema }
        var schema: [String: InfinittyJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !requiredArguments.isEmpty {
            schema["required"] = .array(
                requiredArguments.map { .string($0.name) })
        }
        return .object(schema)
    }
}

/// Canonical, compact operation documentation shared by MCP discovery, tests,
/// and bundled agent instructions. Adding an operation without adding its guide
/// is a programmer error checked both here and by the Core test suite.
public enum InfinittyCommandOperationGuideCatalog {
    public static let all: [InfinittyCommandOperationGuide] = makeGuides()

    private static let byOperation = Dictionary(
        uniqueKeysWithValues: all.map { ($0.operation, $0) })

    public static func guide(
        for operation: String
    ) -> InfinittyCommandOperationGuide? {
        byOperation[operation]
    }

    public static func guides(
        in domain: InfinittyCommandDomain
    ) -> [InfinittyCommandOperationGuide] {
        InfinittyCommandOperationCatalog.operations(in: domain).compactMap {
            byOperation[$0.name]
        }
    }

    private static func makeGuides() -> [InfinittyCommandOperationGuide] {
        typealias A = InfinittyCommandArgumentGuide
        typealias G = InfinittyCommandOperationGuide

        func schema(
            _ type: String,
            _ summary: String,
            values: [String] = [],
            minimum: Double? = nil,
            maximum: Double? = nil,
            items: InfinittyJSONValue? = nil,
            properties: [String: InfinittyJSONValue]? = nil,
            required: [String] = []
        ) -> InfinittyJSONValue {
            var value: [String: InfinittyJSONValue] = [
                "type": .string(type),
                "description": .string(summary),
            ]
            if !values.isEmpty {
                value["enum"] = .array(values.map(InfinittyJSONValue.string))
            }
            if let minimum { value["minimum"] = .number(minimum) }
            if let maximum { value["maximum"] = .number(maximum) }
            if let items { value["items"] = items }
            if let properties {
                value["properties"] = .object(properties)
                value["additionalProperties"] = .bool(false)
            }
            if !required.isEmpty {
                value["required"] = .array(required.map(InfinittyJSONValue.string))
            }
            return .object(value)
        }

        func string(_ name: String, _ summary: String) -> A {
            A(name: name, summary: summary, constraint: "string",
              schema: schema("string", summary))
        }
        func boolean(_ name: String, _ summary: String) -> A {
            A(name: name, summary: summary, constraint: "boolean",
              schema: schema("boolean", summary))
        }
        func integer(
            _ name: String, _ summary: String,
            minimum: Double? = nil, maximum: Double? = nil
        ) -> A {
            let bounds = [minimum.map { "min \(String($0))" },
                          maximum.map { "max \(String($0))" }]
                .compactMap { $0 }.joined(separator: ", ")
            return A(
                name: name, summary: summary,
                constraint: bounds.isEmpty ? "integer" : "integer, \(bounds)",
                schema: schema(
                    "integer", summary, minimum: minimum, maximum: maximum))
        }
        func number(
            _ name: String, _ summary: String,
            minimum: Double? = nil, maximum: Double? = nil
        ) -> A {
            let bounds = [minimum.map { "min \(String($0))" },
                          maximum.map { "max \(String($0))" }]
                .compactMap { $0 }.joined(separator: ", ")
            return A(
                name: name, summary: summary,
                constraint: bounds.isEmpty ? "number" : "number, \(bounds)",
                schema: schema(
                    "number", summary, minimum: minimum, maximum: maximum))
        }
        func enumeration(
            _ name: String, _ summary: String, _ values: [String]
        ) -> A {
            A(
                name: name, summary: summary,
                constraint: "enum " + values.joined(separator: "|"),
                schema: schema("string", summary, values: values))
        }
        func object(
            _ name: String, _ summary: String,
            fields: [String: InfinittyJSONValue]? = nil,
            required: [String] = []
        ) -> A {
            let shape = fields.map { "object {" + $0.keys.sorted().joined(separator: ",") + "}" }
                ?? "object"
            return A(
                name: name, summary: summary, constraint: shape,
                schema: schema(
                    "object", summary, properties: fields, required: required))
        }
        func array(
            _ name: String, _ summary: String,
            itemSchema: InfinittyJSONValue = .object([:])
        ) -> A {
            A(
                name: name, summary: summary, constraint: "array",
                schema: schema("array", summary, items: itemSchema))
        }
        func g(
            _ operation: String, _ summary: String,
            _ required: [A] = [], _ optional: [A] = []
        ) -> G {
            G(
                operation: operation, summary: summary,
                requiredArguments: required, optionalArguments: optional)
        }

        let pane = string("paneId", "Stable pane handle from pane.list.")
        let window = string("windowId", "Stable window id from app.snapshot.")
        let tab = string("tabId", "Stable tab id from app.snapshot.")
        let browser = string("browserId", "Browser id returned by browser.open or browser.list.")
        let snapshot = string("snapshotId", "Fresh id returned by browser.snapshot.")
        let chat = string("chatId", "Shared Chat id returned by chat.create or chat.list.")
        let thread = string("threadId", "Thread id returned in the Chat snapshot.")
        let channel = string("channelId", "Channel id returned by channel.snapshot.")
        let surface = string("surfaceId", "Surface id returned by surface.present.")
        let direction = enumeration(
            "direction", "Placement relative to the anchor pane.",
            ["right", "left", "down", "up"])
        let actor = object(
            "actor", "Explicit mutation actor.",
            fields: [
                "id": schema("string", "Actor id."),
                "kind": schema("string", "Actor kind.", values: ["human", "agent", "system"]),
                "displayName": schema("string", "Display name."),
            ], required: ["id", "kind", "displayName"])
        let endpoint = object(
            "endpoint", "Channel endpoint descriptor from pane.list.",
            fields: [
                "id": schema("string", "Endpoint id."),
                "kind": schema("string", "Endpoint kind."),
                "label": schema("string", "Endpoint label."),
                "participantID": schema("string", "Optional participant id."),
                "instanceID": schema("string", "Optional app instance id."),
            ], required: ["id", "kind", "label"])
        let todos = array(
            "todos", "Complete replacement todo list.",
            itemSchema: schema(
                "object", "Todo item.", properties: [
                    "id": schema("string", "Stable todo id; generated when omitted."),
                    "content": schema("string", "Task text."),
                    "status": schema(
                        "string", "Todo status.",
                        values: ["pending", "in_progress", "completed"]),
                    "assignee": schema("string", "Optional agent or participant id."),
                ], required: ["content", "status"]))
        let todoStatus = enumeration(
            "status", "Desired todo status.",
            ["pending", "in_progress", "completed"])

        var guides: [G] = [
            g("app.snapshot", "Read the current app, window, tab, and pane snapshot."),
            g("capabilities.list", "List canonical operations and live capabilities."),
            g("pane.list", "List live panes and their stable handles."),
            g("terminal.capture", "Read the visible terminal text grid.", [pane]),
            g("terminal.history", "Read bounded terminal scrollback.", [pane], [
                integer("lines", "Number of trailing lines; default 100.", minimum: 1, maximum: 10_000),
            ]),
            g("terminal.last_output", "Read output from the last completed shell command.", [pane]),
            g("terminal.last_command", "Read the last shell command observed in the pane.", [pane]),
            g("terminal.exit_code", "Read the last completed shell command exit code.", [pane]),
            g("browser.list", "List every browser pane and current URL."),
            g("browser.snapshot", "Capture current interactive DOM references.", [browser], [
                integer("maxNodes", "Maximum returned interactive nodes; default 80.", minimum: 1, maximum: 250),
            ]),
            g("browser.screenshot", "Capture the visible browser pane as an artifact.", [browser]),
            g("chat.list", "List open shared Chat workrooms."),
            g("chat.snapshot", "Read one shared Chat, roster, threads, and active state.", [chat]),
            g("chat.todos_get", "Read the visible plan for the current or selected Chat thread.", [], [chat, thread]),
            g("channel.snapshot", "Read Channels, participants, roles, plans, and messages.", [], [channel]),
            g("channel.audit_query", "Read a bounded verified Channel audit page.", [], [
                string("cursor", "Opaque continuation cursor."), channel,
                string("actorId", "Filter by actor id."),
                array("eventKinds", "Event kind filters.", itemSchema: schema("string", "Event kind.")),
                string("from", "Inclusive ISO-8601 timestamp."),
                string("through", "Inclusive ISO-8601 timestamp."),
                integer("limit", "Maximum audit summaries.", minimum: 1, maximum: 200),
            ]),
            g("channel.audit_verify", "Verify an app-owned signed audit export.", [
                string("exportID", "Export id returned by channel.audit_export."),
            ]),
            g("workspace.snapshot", "Read Files, Changes, project, Git, and selection state."),
            g("workspace.todos_get", "Read the visible plan for a terminal pane.", [pane]),
            g("surface.list", "List open agent display surfaces."),

            g("window.create", "Create a terminal window.", [], [string("cwd", "Existing initial directory.")]),
            g("tab.create", "Create and select a terminal tab.", [], [window, string("cwd", "Existing initial directory.")]),
            g("pane.create", "Open or create a Terminal, Chat, Browser, Files, or Changes pane. 'Open/show Files panel' means kind files.", [], [
                enumeration("kind", "Pane kind; defaults to terminal.", ["terminal", "chat", "browser", "files", "changes"]),
                string("relativeTo", "Anchor pane handle."), direction,
                string("cwd", "Initial terminal directory."), string("url", "Initial browser URL."),
                string("name", "Chat display name."), string("role", "Chat role description."),
                enumeration("provider", "Chat provider.", ["auto", "claude", "codex", "opencode", "hermes", "amp", "apple"]),
                string("model", "Opaque provider model identifier."),
            ]),
            g("pane.split", "Split a terminal pane and create another terminal.", [pane], [direction]),
            g("window.focus", "Focus and reveal a window.", [window]),
            g("window.minimize", "Set a window's minimized state.", [window, boolean("minimized", "Desired minimized state.")]),
            g("window.geometry_set", "Set a window frame.", [window, object(
                "frame", "Frame in screen coordinates.", fields: [
                    "x": schema("number", "Left coordinate."),
                    "y": schema("number", "Bottom coordinate."),
                    "width": schema("number", "Positive width.", minimum: 1),
                    "height": schema("number", "Positive height.", minimum: 1),
                ], required: ["x", "y", "width", "height"])]),
            g("tab.select", "Select and focus a tab.", [tab]),
            g("tab.rename", "Rename a tab.", [tab, string("title", "Non-empty title.")]),
            g("tab.pin", "Pin a tab.", [tab]),
            g("tab.unpin", "Unpin a tab.", [tab]),
            g("pane.focus", "Focus and reveal a pane.", [pane]),
            g("pane.move", "Move a pane relative to another pane in the same tab.", [
                pane, string("relativeTo", "Target pane handle."),
            ], [enumeration("zone", "Drop zone; defaults to right.", ["left", "right", "top", "bottom", "center"])]),
            g("pane.rename", "Rename a terminal pane.", [pane, string("title", "Non-empty title.")]),
            g("pane.zoom_set", "Set a pane's zoomed state.", [pane, boolean("zoomed", "Desired zoom state.")]),
            g("pane.resize", "Set a pane's share of a two-pane split.", [pane, number(
                "ratio", "Requested pane ratio.", minimum: 0.1, maximum: 0.9)]),
            g("quick_terminal.visibility_set", "Show, hide, or toggle Quick Terminal.", [], [
                enumeration("visibility", "Desired visibility; defaults to toggle.", ["shown", "hidden", "toggle"]),
            ]),
            g("window.close", "Close a window after required approval.", [window]),
            g("tab.close", "Close a tab after required approval.", [tab]),
            g("pane.close", "Close a pane after required approval.", [pane]),

            g("terminal.send", "Type into a terminal, optionally without Return.", [
                pane, string("text", "Exact terminal input."),
            ], [boolean("submit", "Press Return after typing; default true.")]),
            g("terminal.run", "Run a finite shell command and return exact output and exit status.", [
                pane, string("command", "Shell command to run."),
            ]),
            g("terminal.reset", "Reset the terminal emulator.", [pane]),
            g("terminal.cancel", "Cancel queued/running managed terminal work.", [pane]),

            g("browser.open", "Open or focus a browser pane and optionally navigate.", [], [
                string("url", "URL to load."), integer("anchorPane", "Terminal pane hosting the browser."),
                browser, boolean("newPane", "Force creation of another browser pane."),
            ]),
            g("browser.navigate", "Navigate a browser to a URL.", [browser, string("url", "Destination URL.")]),
            g("browser.click", "Click a current DOM snapshot reference.", [
                browser, snapshot, string("ref", "Element ref from browser.snapshot."),
            ]),
            g("browser.type", "Replace or append text at a current DOM reference.", [
                browser, snapshot, string("ref", "Editable element ref."), string("text", "Text to enter."),
            ], [enumeration("mode", "Typing mode; defaults to replace.", ["replace", "append"])]),
            g("browser.press", "Dispatch a key to the page or a current element ref.", [
                browser, string("key", "Key name such as Enter or Escape."),
            ], [snapshot, string("ref", "Optional current element ref.")]),
            g("browser.scroll", "Scroll a browser by CSS pixels.", [browser], [
                number("deltaX", "Horizontal pixels; default 0."), number("deltaY", "Vertical pixels; default 500."),
            ]),

            g("chat.create", "Create a shared Chat workroom; Auto is the default always-enabled agent.", [], [
                string("name", "Chat display name."), string("role", "Chat role description."),
                enumeration("provider", "Initial default provider.", ["auto", "claude", "codex", "opencode", "hermes", "amp", "apple"]),
                string("model", "Opaque provider model id."), string("effort", "Provider reasoning effort."),
                string("workspace", "Existing workspace directory."),
            ]),
            g("chat.submit", "Submit text to the shared Chat; omission of an agent target uses its Auto default agent and enabled roster.", [chat, string("text", "Message text.")], [string("effort", "Reasoning effort override.")]),
            g("chat.new_thread", "Create and select a thread in a shared Chat.", [chat]),
            g("chat.focus", "Focus a shared Chat pane.", [chat]),
            g("chat.close", "Close a shared Chat pane.", [chat]),
            g("chat.cancel", "Cancel active work in the selected Chat thread.", [chat]),
            g("chat.select_thread", "Select an existing Chat thread.", [chat, thread]),
            g("chat.rename", "Rename a shared Chat.", [chat, string("name", "Non-empty Chat name.")]),
            g("chat.workspace_set", "Bind a Chat to an existing workspace directory.", [chat, string("workspace", "Existing directory path.")]),
            g("chat.model_set", "Set the Chat default provider model.", [chat, string("model", "Opaque model id or visible model title.")]),
            g("chat.effort_set", "Set the Chat default reasoning effort.", [chat, string("effort", "Provider-supported effort.")]),
            g("chat.todos_set", "Replace the visible plan for the current or selected Chat thread in one mutation.", [todos], [chat, thread]),
            g("chat.todo_update", "Update one or all visible Chat plan items in one mutation.", [todoStatus], [
                chat, thread,
                string("todoId", "Stable todo id."),
                string("content", "Exact todo text selector."),
                integer("index", "Zero-based todo index.", minimum: 0),
                boolean("all", "Apply the status to every todo."),
            ]),

            g("channel.context", "Read the caller pane's bound Channel context."),
            g("channel.register", "Register the caller pane as a Channel participant.", [], [
                string("displayName", "Participant display name."), string("role", "Responsibility role."),
                string("provider", "Provider id."), string("modelID", "Opaque model id."),
                string("sessionID", "Provider session id."),
                array("capabilities", "Participant capabilities.", itemSchema: schema("string", "Capability.")),
            ]),
            g("channel.unregister", "Unregister the caller pane from its Channel."),
            g("channel.link", "Link two pane endpoints into one Channel.", [
                object("source", "Source endpoint.", fields: (endpoint.schema.objectValue?["properties"]?.objectValue), required: ["id", "kind", "label"]),
                object("target", "Target endpoint.", fields: (endpoint.schema.objectValue?["properties"]?.objectValue), required: ["id", "kind", "label"]),
            ], [actor, channel, integer("expectedRevision", "Expected Channel revision.", minimum: 0), string("causationID", "Causation id.")]),
            g("channel.role_assign", "Assign a connected participant role.", [channel, string("participantId", "Participant id."), string("role", "Responsibility role." )]),
            g("channel.post", "Post to the caller's bound Channel.", [string("text", "Message text.")], [thread]),
            g("channel.propose", "Prepare an inert permission-first multi-agent room proposal.", [
                object("proposal", "Exact proposal accepted by the Channel controller.", fields: [
                    "id": schema("string", "Stable proposal id."),
                    "channelID": schema("string", "Target Channel id."),
                    "roomName": schema("string", "Proposed room name."),
                    "objective": schema("string", "Exact objective."),
                    "workspaceRoot": schema("string", "Absolute workspace path."),
                    "agents": schema("array", "Exact agent specifications.", items: schema("object", "Agent specification.")),
                    "workspaceStrategy": schema("string", "Workspace policy.", values: ["shared_checkout", "worktrees"]),
                    "presentation": schema("string", "Presentation mode.", values: ["visual", "headless"]),
                    "targetInstanceID": schema("string", "Exact target instance id."),
                    "requestedCapabilities": schema("array", "Requested capabilities.", items: schema("string", "Capability.")),
                    "expiresAt": schema("number", "Expiry as Unix milliseconds."),
                ], required: ["id", "channelID", "roomName", "objective", "workspaceRoot", "agents", "workspaceStrategy", "expiresAt"]),
            ], [actor, string("causationID", "Causation id.")]),
            g("channel.apply", "Approve a prepared Channel room proposal after explicit user consent.", [
                string("proposalID", "Prepared proposal id."),
                string("proposalDigest", "Exact digest returned by channel.propose."),
            ], [actor, integer("expectedRevision", "Expected Channel revision.", minimum: 0), string("causationID", "Causation id.")]),
            g("channel.audit_export", "Create an app-owned signed Channel audit export."),

            g("workspace.sidebar_visibility_set", "Show, hide, or toggle the Files sidebar.", [enumeration(
                "visibility", "Desired visibility.", ["shown", "hidden", "toggle"])]),
            g("workspace.page_select", "Select the Files or Changes page.", [enumeration("page", "Workspace page.", ["files", "changes"])]),
            g("workspace.folder_open", "Change the project folder inside an existing Files pane; this does not create a Files pane.", [string("path", "Existing directory path.")]),
            g("workspace.diff_mode_set", "Set the Changes diff layout.", [enumeration("mode", "Diff mode.", ["unified", "split"])]),
            g("workspace.todos_set", "Replace the visible plan for a terminal pane.", [pane, todos]),
            g("workspace.stage", "Stage a repository path.", [string("path", "Repository-relative path.")]),
            g("workspace.unstage", "Unstage a repository path.", [string("path", "Repository-relative path.")]),
            g("workspace.stage_all", "Stage all tracked and untracked changes."),
            g("workspace.commit", "Commit staged changes.", [string("message", "Commit message.")]),
            g("workspace.branch_checkout", "Check out an existing branch.", [string("branch", "Branch name.")]),
            g("workspace.file_create", "Create a workspace file without overwriting an existing file.", [
                string("path", "Workspace-relative file path."), string("content", "Initial file content."),
            ]),

            g("surface.present", "Present markdown, HTML, URL, or native UI beside a terminal or in a window.", [
                pane, enumeration("kind", "Surface content kind.", ["markdown", "html", "url", "ui"]),
            ], [enumeration("target", "Presentation target.", ["split", "window"]), direction,
                number("ratio", "Surface split fraction.", minimum: 0.15, maximum: 0.85),
                string("title", "Surface title."), string("content", "Markdown or HTML content."),
                string("url", "Absolute HTTP(S) URL."), object("spec", "Native UI specification.")]),
            g("surface.close", "Close a split or window surface.", [surface]),

            g("presence.cursor_set", "Show the blue virtual cursor inside a visible Infinitty pane.", [
                string("agent_id", "Stable calling-agent identity."),
            ], [pane, number("x", "Normalized horizontal coordinate.", minimum: 0, maximum: 1),
                number("y", "Normalized vertical coordinate.", minimum: 0, maximum: 1),
                string("note", "Short visible caption."), boolean("sticky", "Remain visible until removed.")]),
            g("presence.cursor_remove", "Remove one agent's blue virtual cursor.", [string("agent_id", "Stable calling-agent identity.")]),
            g("presence.annotation_add", "Draw a visible annotation overlay in Infinitty.", [
                pane,
                enumeration("shape", "Annotation shape.", ["circle", "rectangle", "line", "scribble"]),
                array(
                    "points", "Two or more normalized pane points, from top-left.",
                    itemSchema: schema(
                        "object", "Normalized pane point.", properties: [
                            "x": schema("number", "Horizontal coordinate.", minimum: 0, maximum: 1),
                            "y": schema("number", "Vertical coordinate.", minimum: 0, maximum: 1),
                        ], required: ["x", "y"])),
            ], [string("label", "Visible annotation caption.")]),
            g("presence.annotation_clear", "Clear visible annotations.", [], [pane, string("agent_id", "Limit clearing to one agent.")]),
            g("presence.activity_show", "Show a short caption in the live-activity notch.", [string("text", "Status caption.")]),
            g("presence.agent_park", "Park the calling agent at the left edge and bind Open to its actual source surface.", [
                string("agent", "Agent display name."),
                string("task", "Work the agent is performing."),
            ], [
                enumeration("status", "Initial progress state; defaults to running.", ["starting", "running", "waiting", "done", "failed", "stopped"]),
                string("detail", "Short current stage or update."),
                string("recentOutput", "Latest useful output shown in the progress card."),
            ]),
            g("presence.agent_update", "Update progress for an existing parked agent without changing its source binding.", [
                string("agentId", "Parked agent id returned by presence.agent_park."),
            ], [
                enumeration("status", "Current progress state.", ["starting", "running", "waiting", "done", "failed", "stopped"]),
                string("detail", "Short current stage or update."),
                string("recentOutput", "Latest useful output shown in the progress card."),
            ]),
            g("presence.agent_dismiss", "Remove a finished parked-agent card without closing its source surface.", [
                string("agentId", "Parked agent id returned by presence.agent_park."),
            ]),

            g("system.accessibility_audit", "Validate that every visible native Infinitty control has the shared accessible name and identifier used by Voice, Chat, VoiceOver, and UI automation."),
            g("system.settings_get", "Read canonical app settings.", [], [array("keys", "Optional setting-key filter.", itemSchema: schema("string", "Setting key."))]),
            g("system.pet_list", "List installed app pets."),
            g("system.settings_open", "Open the Settings window."),
            g("system.about_open", "Open the About window."),
            g("system.permission_open", "Open or request permission recovery UI.", [enumeration(
                "permission", "Permission kind.", ["screen_recording", "accessibility", "camera", "microphone", "full_disk_access"])]),
            g("system.permission_status", "Read the current permission state without prompting.", [enumeration(
                "permission", "Permission kind.", ["screen_recording", "accessibility", "camera", "microphone", "full_disk_access"])]),
            g("system.permission_request", "Request a permission through the supported macOS recovery flow.", [enumeration(
                "permission", "Permission kind.", ["screen_recording", "accessibility", "camera", "microphone", "full_disk_access"])]),
            g("system.settings_set", "Update canonical app settings.", [object("values", "Non-empty setting key/value map.")]),
            g("system.pet_select", "Select an installed pet, or none/off.", [string("name", "Pet name, none, or off.")]),
            g("system.pet_visibility_set", "Show or hide the selected pet.", [enumeration("visibility", "Pet visibility.", ["shown", "hidden"])]),
            g("system.pet_mode_set", "Place the pet at window or pane scope.", [enumeration("mode", "Pet placement mode.", ["window", "pane"])]),
            g("system.pet_scale_set", "Set pet display scale.", [number("scale", "Scale factor.", minimum: 0.1, maximum: 2)]),
            g("system.config_reload", "Reload app configuration from disk."),
            g("system.voice_set", "Start or stop voice mode.", [boolean("enabled", "Desired voice state.")]),
            g("system.updates_check", "Check for app updates."),
            g("system.app_quit", "Quit Infinitty after required approval."),
        ]

        let catalogNames = Set(InfinittyCommandOperationCatalog.all.map(\.name))
        let guideNames = Set(guides.map(\.operation))
        precondition(
            guides.count == guideNames.count,
            "Infinitty operation guides contain duplicate names")
        precondition(
            catalogNames == guideNames,
            "Infinitty operation guides do not match the operation catalog")
        guides.sort { $0.operation < $1.operation }
        return guides
    }
}

private extension InfinittyJSONValue {
    var objectValue: [String: InfinittyJSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }
}
