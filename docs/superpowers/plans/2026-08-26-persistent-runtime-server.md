# Persistent Runtime Server Implementation Plan

> **For agentic workers:** execute this plan task-by-task. Keep every phase
> independently buildable and reversible. Do not migrate an existing or
> in-flight visual Chat automatically. Run the focused suites named by each task
> before moving forward.

**Related roadmap:** `docs/superpowers/plans/2026-07-31-agent-channels-implementation.md`, Phase 4.

**Goal:** Give Infinitty one renderer-free runtime service that is independent
of Chat panes and visual app processes. The visual app checks the service at
launch, starts it when absent, attaches Chat projections to it, and disconnects
without stopping it. Runtime-owned workspace Chats keep running after panes or
the visual app close and can be recovered safely after a runtime crash or
machine restart.

**Recommended architecture:** Promote the existing `HeadlessAppHost` and
`HeadlessChatRuntime` foundation into a dedicated `--runtime-server` mode. The
runtime owns durable Chat state and provider processes at a stable private Unix
socket. A typed client hides discovery, locking, process launch, protocol
negotiation, reconnect, persistence, and projection repair. Start with an
app-bootstrapped detached sidecar; keep launch policy behind a private protocol
so a per-user managed service can replace it without changing Chat or UI APIs.

**Tech stack:** Swift 5.9, macOS 14+, AppKit, Foundation, Unix-domain sockets,
`flock`, atomic JSON records, XCTest. `InfinittyKit` remains the shared module.

---

## 1. Product contract

### 1.1 Required behavior

- The runtime is one per logged-in user and Infinitty application-support root.
- The runtime does not create `NSApplication`, windows, renderers, Metal layers,
  display links, or an initial PTY.
- The visual app performs one non-blocking `ensureAvailable()` call during
  launch. Window and terminal launch must not wait indefinitely for it.
- If a compatible runtime is already healthy, the app reuses it.
- If no compatible runtime exists, the launcher starts exactly one.
- Closing a Chat pane detaches its projection. It does not cancel the active
  turn, release the provider conversation, or delete the Chat.
- Quitting the visual app detaches all projections and leaves the runtime and
  workspace Chat turns alive.
- **Stop Chat** cancels current work and retains the transcript.
- **Delete Chat** is the only operation that releases all provider lifecycles
  and removes durable Chat state.
- Reopening the visual app lists and reattaches existing runtime Chats.
- A runtime crash or machine restart restores Chat identity and transcript but
  never silently replays an uncertain provider turn.
- The first persistent scope is `.workspaceChat`. `.visibleTerminal` remains
  process-local until an explicit terminal capability lease is designed and
  implemented.

### 1.2 Survival levels

The implementation and product copy must distinguish these levels:

1. **Pane survival:** closing a pane does not stop the Chat.
2. **Visual-app survival:** quitting or crashing the visual app does not stop
   the runtime or workspace Chat work.
3. **Runtime-process recovery:** after runtime death, the next launcher restores
   durable Chat state and marks unfinished work interrupted.
4. **Unattended supervision:** the runtime restarts without a visual client and
   starts at login. This requires the managed-service launcher in Phase 7.

Phases 1–6 deliver levels 1–3, with restart after runtime death occurring on the
next Infinitty launch. Phase 7 delivers level 4.

### 1.3 Non-goals for the first release

- Preserving an OS provider process across runtime process death or reboot.
- Automatically replaying a queued, running, or approval-blocked turn after an
  unclean shutdown.
- Moving visible-terminal authorization into the background runtime.
- Sharing one live Chat between incompatible runtime protocol majors.
- Making `/tmp/infinitty-current.sock` point at the runtime.
- Moving Channel journal authority, terminal hosting, browser panes, or surface
  presentation into the runtime unless required by a later capability.
- Live-migrating legacy or in-flight `PetAssistant` instances.
- Persisting credentials, provider environment snapshots, access tokens, or
  approval secrets in Chat records.

---

## 2. Verified current-state map

The plan builds on these existing seams rather than creating a new provider
stack:

- `Sources/infinitty/main.swift` already branches before AppKit startup and can
  run `HeadlessAppHost` under `--headless`.
- `Sources/InfinittyKit/HeadlessAppHost.swift` already owns a renderer-free app
  control server, instance registry, Channel coordinator client, PTYs, and
  `HeadlessChatRuntime` objects. `start(..., launchInitialTerminal: false)` is
  already supported.
- `Sources/InfinittyKit/HeadlessChatRuntime.swift` already models threads,
  pending work, provider dispatch, cancellation, backend epochs, and bounded
  transcript bootstrap without AppKit.
- `Sources/InfinittyKit/AppControlServer.swift` already provides mode-0600 Unix
  sockets, kernel-reported peer PID context, event subscriptions, optional
  non-public discovery, and stale PID-socket cleanup.
- `Sources/InfinittyKit/AppInstanceRegistry.swift` already publishes private
  process descriptors with `id`, `pid`, `socketPath`, `protocolVersion`, and
  `mode`.
- `Sources/InfinittyKit/CollaborationCoordinator.swift` already demonstrates a
  stable socket, `flock`-protected ownership, durable replay, and takeover.
- `Sources/InfinittyKit/PetAssistant.swift` already exposes
  `AssistantChatControlState`, a `BackendRunner` seam, generation checks,
  conversation registration/release, backend epochs, and bounded bootstrap.
- `Sources/InfinittyKit/CodexAppServer.swift` already isolates keyed
  conversations with independent threads and gates inside one warm process.
- `Sources/InfinittyKit/ClaudeBridge.swift` and
  `Sources/InfinittyKit/ACPBridge.swift` already allocate and release keyed child
  bridges per conversation.
- `Tests/InfinittyKitTests/HeadlessAppHostTests.swift`,
  `HeadlessChatRuntimeTests.swift`, `AppInstanceRegistryTests.swift`,
  `AppControlServerTests.swift`, and `AgentBridgeTests.swift` already cover much
  of the substrate that must remain unchanged.

Current gaps:

- normal visual launch does not discover, ping, start, or attach to a runtime;
- headless identity defaults to a new UUID and its socket defaults to a
  PID-derived path;
- the headless Chat dictionary, IDs, threads, messages, pending queue, and
  provider recovery flags are memory-only;
- ordinary visual Chats remain owned by `PetAssistant` and are invalidated with
  their final UI owner;
- current event subscriptions do not guarantee atomic snapshot-plus-subscribe
  ordering for a remote Chat projection;
- same-user socket access is not sufficient authority to resolve a provider
  request as a trusted human approval;
- there is no app-launch sidecar health check, singleton runtime lock,
  `SMAppService`, LaunchAgent, or runtime upgrade/drain policy.

---

## 3. Architectural invariants

These are acceptance criteria, not implementation suggestions.

1. **One durable writer.** Exactly one runtime process may mutate the runtime
   Chat catalog for one support root. `AppInstanceRegistry` is discovery only;
   the runtime singleton lock is the authority gate.
2. **Separate identities.** Runtime, Chat, thread, turn, service epoch, visual
   instance, pane, and provider conversation IDs are different types. No view
   pointer, PID, numeric pane ID, or provider session ID is durable Chat
   identity.
3. **Preserve provider isolation.** Provider conversation identity is derived
   in one place from runtime Chat ID, thread ID, optional ensemble-agent ID,
   execution profile, and backend epoch.
4. **Detach is not stop.** Client disconnect, pane deinit, window close, app
   termination, and subscriber loss never call Chat release.
5. **Explicit destruction.** Stop and delete are explicit, idempotent domain
   commands. Delete tombstones durable state before releasing provider state.
6. **Persist before effect.** The runtime commits an accepted user message and
   turn receipt before provider dispatch.
7. **Never replay uncertainty.** After unclean shutdown, queued, running, and
   approval-blocked turns become visible interrupted results. A user must submit
   again explicitly.
8. **Late output cannot commit.** Chat revision, service epoch, turn ID, and
   backend generation reject stale provider callbacks after cancel, stop,
   delete, or restart.
9. **Snapshot before deltas.** Every projection receives one coherent snapshot
   and then strictly newer revisions. If a cursor is missing, expired, or from
   another service epoch, the client resnapshots.
10. **No current-link theft.** The runtime uses a dedicated stable endpoint and
    `publishesCurrentLink: false`. `/tmp/infinitty-current.sock` remains visual
    launch routing.
11. **Approvals fail closed.** With no trusted UI attachment, human approval
    stays pending only until its configured timeout, then denies/fails. The
    runtime never auto-approves.
12. **Workspace validation is server-side.** The runtime canonicalizes and
    validates workspace directories even if the client already did so. A
    missing workspace becomes a visible blocked state, never an implicit cwd
    fallback.
13. **No secrets at rest.** Chat persistence contains user-visible domain state
    and opaque non-secret receipts only.
14. **Upgrade compatibility is negotiated.** A new app does not kill an older
    runtime with active work merely because the build differs.

---

## 4. Target caller surface

The caller API is written first because it is the contract the implementation
must preserve.

```swift
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let runtime = RuntimeServiceClient.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                let status = try await runtime.ensureAvailable()
                runtimeAvailability = .ready(status)
                runtimeChats = try await runtime.listChats()
            } catch {
                runtimeAvailability = .unavailable(error.localizedDescription)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        runtime.disconnect()
        // No runtime stop and no Chat release.
    }
}
```

```swift
let created = try await runtime.createChat(
    RuntimeChatConfiguration(
        name: "Release reviewer",
        role: "review without editing unrelated files",
        workspace: WorkspaceDirectory(validating: checkoutURL),
        provider: .codex(model: selectedModel),
        executionProfile: .workspaceChat))

let projection = try await runtime.attach(to: created.id)

for await snapshot in projection.snapshots {
    chatPane.render(snapshot)
}

try await projection.submit(
    "Review the release diff and run focused tests.",
    effort: .high,
    fastMode: false)
```

```swift
projection.detach()                 // pane close or app quit
try await runtime.stopChat(chatID)  // explicit: cancel, retain transcript
try await runtime.deleteChat(chatID) // explicit: release and remove
```

The caller does not see socket paths, PIDs, lock files, launch strategy,
ServiceManagement status, wire frames, storage records, provider bridge types,
or provider-native session IDs.

---

## 5. Type and module sketch

### 5.1 Domain types

Create `Sources/InfinittyKit/Runtime/RuntimeDomain.swift`:

```swift
struct RuntimeID: Hashable, Codable, Sendable {
    let rawValue: UUID
}

struct RuntimeChatID: Hashable, Codable, Sendable {
    let rawValue: UUID
}

struct RuntimeThreadID: Hashable, Codable, Sendable {
    let rawValue: UUID
}

struct RuntimeTurnID: Hashable, Codable, Sendable {
    let rawValue: UUID
}

struct RuntimeRevision: Hashable, Codable, Comparable, Sendable {
    let rawValue: UInt64
}

struct RuntimeEventCursor: Hashable, Codable, Sendable {
    let serviceEpoch: UUID
    let sequence: UInt64
}

struct WorkspaceDirectory: Hashable, Codable, Sendable {
    let path: String
    init(validating url: URL) throws
}

enum RuntimeProviderSelection: Hashable, Codable, Sendable {
    case automatic
    case codex(model: String?)
    case claude(model: String?)
    case openCode(model: String?)
    case hermes(model: String?)
    case amp(model: String?)
    case apple
}

struct RuntimeChatConfiguration: Hashable, Codable, Sendable {
    let name: String
    let role: String
    let workspace: WorkspaceDirectory
    let provider: RuntimeProviderSelection
    let executionProfile: AgentExecutionProfile
}

enum RuntimeChatActivity: Hashable, Codable, Sendable {
    case idle
    case queued(turnID: RuntimeTurnID)
    case running(turnID: RuntimeTurnID)
    case awaitingApproval(turnID: RuntimeTurnID, approvalID: String)
    case stopped
    case interrupted(turnID: RuntimeTurnID?, reason: String)
    case blocked(reason: String)
}

struct RuntimeChatSummary: Hashable, Codable, Sendable {
    let id: RuntimeChatID
    let name: String
    let role: String
    let workspace: WorkspaceDirectory
    let provider: RuntimeProviderSelection
    let activity: RuntimeChatActivity
    let updatedAt: Date
}

struct RuntimeChatSnapshot: Equatable, Codable, Sendable {
    let revision: RuntimeRevision
    let summary: RuntimeChatSummary
    let activeThreadID: RuntimeThreadID
    let threads: [RuntimeThreadSnapshot]
    let pendingApprovals: [RuntimeApprovalSnapshot]
}
```

### 5.2 Public client boundary

Create `Sources/InfinittyKit/Runtime/RuntimeServiceClient.swift` and
`RuntimeChatProjection.swift`:

```swift
actor RuntimeServiceClient {
    static let shared = RuntimeServiceClient()

    func ensureAvailable() async throws -> RuntimeServiceStatus
    func listChats() async throws -> [RuntimeChatSummary]
    func createChat(
        _ configuration: RuntimeChatConfiguration
    ) async throws -> RuntimeChatSummary
    func attach(to id: RuntimeChatID) async throws -> RuntimeChatProjection
    func stopChat(_ id: RuntimeChatID) async throws
    func deleteChat(_ id: RuntimeChatID) async throws
    func disconnect()
}

final class RuntimeChatProjection: @unchecked Sendable {
    let id: RuntimeChatID
    let snapshots: AsyncStream<RuntimeChatSnapshot>

    func submit(
        _ text: String,
        effort: NativeReasoningEffort?,
        fastMode: Bool
    ) async throws
    func cancel() async throws
    func startNewThread() async throws
    func selectThread(_ id: RuntimeThreadID) async throws
    func rename(_ name: String) async throws
    func resolveApproval(
        id: String,
        decision: AssistantApprovalDecision
    ) async throws
    func detach()
}
```

### 5.3 Process-lifecycle boundary

Create `RuntimeEndpoint.swift` and `RuntimeProcessLauncher.swift`:

```swift
struct RuntimeEndpoint: Hashable, Sendable {
    let socketPath: String
    let lockPath: String
    let descriptorURL: URL

    static func userDefault(supportDirectory: URL) -> RuntimeEndpoint
}

protocol RuntimeProcessLaunching: Sendable {
    func ensureLaunched(endpoint: RuntimeEndpoint) async throws
}

struct DetachedRuntimeSidecarLauncher: RuntimeProcessLaunching {
    let executableURL: URL
    let supportDirectory: URL
    func ensureLaunched(endpoint: RuntimeEndpoint) async throws
}

// Phase 7, no caller API changes:
struct ManagedRuntimeServiceLauncher: RuntimeProcessLaunching {
    func ensureLaunched(endpoint: RuntimeEndpoint) async throws
}
```

### 5.4 Server ownership boundary

Create `RuntimeServiceHost.swift`, `RuntimeChatDirectory.swift`, and
`RuntimeChatSession.swift`:

```swift
final class RuntimeServiceHost: @unchecked Sendable {
    init(configuration: RuntimeServiceConfiguration) throws
    func start() throws
    func waitForTerminationSignal()
    func stop()
}

actor RuntimeChatDirectory {
    func restoreAll() async throws
    func list() -> [RuntimeChatSummary]
    func create(
        configuration: RuntimeChatConfiguration,
        requestID: UUID
    ) async throws -> RuntimeChatSummary
    func session(id: RuntimeChatID) throws -> RuntimeChatSession
    func delete(id: RuntimeChatID, requestID: UUID) async throws
}

actor RuntimeChatSession {
    func snapshot() -> RuntimeChatSnapshot
    func observe(after cursor: RuntimeEventCursor?)
        -> AsyncStream<RuntimeChatUpdate>
    func submit(_ command: SubmitRuntimeChatCommand) async throws
    func cancel(requestID: UUID) async throws
    func stop(requestID: UUID) async throws
    func resolveApproval(_ command: ResolveRuntimeApprovalCommand) async throws
    func repairAfterUncleanShutdown(serviceEpoch: UUID) async throws
}
```

### 5.5 Persistence boundary

Create `RuntimeChatStore.swift`:

```swift
protocol RuntimeChatStore: Sendable {
    func list() throws -> [RuntimeChatID]
    func load(_ id: RuntimeChatID) throws -> PersistedRuntimeChat
    func save(_ record: PersistedRuntimeChat) throws
    func delete(_ id: RuntimeChatID) throws
    func quarantine(_ id: RuntimeChatID, reason: String) throws
}

final class AtomicJSONRuntimeChatStore: RuntimeChatStore,
    @unchecked Sendable
{
    init(rootDirectory: URL)
}
```

Version one uses one bounded atomic record per Chat under:

```text
~/Library/Application Support/Infinitty/Runtime/
  runtime.json
  chats/
    <chat-uuid>/state.json
  quarantine/
```

Directories are mode `0700`; records are mode `0600`. Use a temporary file in
the same directory, `fsync` the file, atomic rename, then `fsync` the directory.
Do not introduce SQLite until mutation rate, query shape, or multi-record
transactions justify it. Keep the protocol so storage can change later.

### 5.6 Module map

```text
Sources/infinitty/main.swift
  --runtime-server entry before AppKit construction

Sources/InfinittyKit/Runtime/
  RuntimeDomain.swift
  RuntimeEndpoint.swift
  RuntimeProcessLauncher.swift
  RuntimeProtocol.swift
  RuntimeServiceClient.swift
  RuntimeChatProjection.swift
  RuntimeServiceHost.swift
  RuntimeChatDirectory.swift
  RuntimeChatSession.swift
  RuntimeChatStore.swift
  RuntimeEventHub.swift
  RuntimeApprovalGateway.swift

Existing modules adapted rather than duplicated:
  HeadlessAppHost.swift
  HeadlessChatRuntime.swift
  AppControlServer.swift
  AppInstanceRegistry.swift
  App.swift
  PetAssistant.swift
  CodexAppServer.swift
  ClaudeBridge.swift
  ACPBridge.swift
  AssistantApproval.swift
```

---

## 6. Delivery rules

- Start every task with `git status --short --branch`; preserve unrelated work.
- Add or change one ownership boundary at a time.
- Tests must prove RED before implementation where a behavior is new.
- Keep manual `infinitty --headless` behavior working throughout.
- Keep legacy visual Chats local until the runtime-backed path passes parity
  gates. Do not make runtime ownership the default early.
- Do not add a second hand-written Chat state machine. Extract the existing
  headless behavior into typed domain ownership and point adapters at it.
- Do not proxy a runtime socket to another app-control socket merely to avoid a
  typed client. Transport must decode into domain commands at the service
  boundary.
- Do not use `/tmp/infinitty-current.sock` for persistent runtime routing.
- Do not call provider work before the accepted turn receipt is durable.
- Do not claim reboot continuity from process persistence alone.
- Every phase ends with focused tests and `git diff --check`.
- Build and signed-app runtime verification are separate gates.

---

# Phase 0 — Baseline and contract tests

## Task 0.1: Capture current behavior without changing ownership

**Files:**

- Read: `Sources/infinitty/main.swift`
- Read: `Sources/InfinittyKit/HeadlessAppHost.swift`
- Read: `Sources/InfinittyKit/HeadlessChatRuntime.swift`
- Read: `Sources/InfinittyKit/AppControlServer.swift`
- Read: `Sources/InfinittyKit/AppInstanceRegistry.swift`
- Read: `Sources/InfinittyKit/PetAssistant.swift`
- Test: existing focused suites only

- [ ] Record the live working-tree state and any pre-existing focused failures.
- [ ] Run:

  ```bash
  swift test --filter AppControlServerTests
  swift test --filter AppInstanceRegistryTests
  swift test --filter HeadlessChatRuntimeTests
  swift test --filter HeadlessAppHostTests
  swift test --filter AgentBridgeTests
  ```

- [ ] Record which test, if any, is independently failing before runtime work.
- [ ] Verify manually that `infinitty --headless <workspace>` answers `ping`,
  publishes `mode: headless`, and exits cleanly on `SIGTERM`.
- [ ] Capture start-to-ping, idle RSS, idle CPU, and clean child/socket teardown
  as non-regression baselines.

**Acceptance:** No source change. The plan has an evidence note containing the
exact baseline commands, pass/fail totals, and measurements.

## Task 0.2: Add contract fixtures

**Files:**

- Create: `Tests/InfinittyKitTests/RuntimeContractTests.swift`

- [ ] Add fixtures that encode the required differences between detach, stop,
  delete, runtime crash, and visual-app termination.
- [ ] Add a fixture proving `.workspaceChat` is eligible for persistence and
  `.visibleTerminal` is not.
- [ ] Add a fixture proving runtime identity, Chat identity, thread identity,
  and turn identity cannot be interchanged.
- [ ] Add a fixture for interrupted unknown outcome: no automatic replay.

**Expected RED:** runtime domain types do not exist.

---

# Phase 1 — Extract one typed Chat owner

## Task 1.1: Add runtime domain identities and snapshots

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeDomain.swift`
- Test: `Tests/InfinittyKitTests/RuntimeDomainTests.swift`

- [ ] Implement the types in Section 5.1 with bounded validation for names,
  roles, messages, workspace paths, and provider/model identifiers.
- [ ] Add `BackendConversationKey` as the only formatter for provider
  conversation IDs.
- [ ] Make raw string conversion internal and deterministic.
- [ ] Convert to and from `AssistantChatControlState` at one adapter boundary.
- [ ] Keep transport JSON and persistence schema out of public domain types.

**Acceptance tests:**

- IDs round-trip but different identity types cannot compare.
- Workspace validation rejects nonexistent/non-directory paths.
- Conversation keys differ across Chat, thread, ensemble agent, profile, and
  epoch.
- Snapshot bounds reject oversized fields before encoding.

Run:

```bash
swift test --filter RuntimeDomainTests
swift test --filter RuntimeContractTests
```

## Task 1.2: Extract `RuntimeChatDirectory` from `HeadlessAppHost`

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeChatDirectory.swift`
- Create: `Sources/InfinittyKit/Runtime/RuntimeChatSession.swift`
- Modify: `Sources/InfinittyKit/HeadlessAppHost.swift`
- Modify: `Sources/InfinittyKit/HeadlessChatRuntime.swift`
- Test: `Tests/InfinittyKitTests/RuntimeChatDirectoryTests.swift`
- Extend: `Tests/InfinittyKitTests/HeadlessAppHostTests.swift`

- [ ] Move Chat allocation, lookup, list, create, focus, close, and metadata
  mutation behind a typed `RuntimeChatDirectory`.
- [ ] Replace process-local `chat-1` allocation with UUID-backed runtime Chat
  IDs for runtime-owned Chats. Preserve legacy headless handles through an
  adapter if existing MCP/control compatibility requires them.
- [ ] Make `RuntimeChatSession` own mutable Chat state and the provider lifecycle
  for that Chat.
- [ ] Keep one serial writer per Chat. Do not add a global mutation queue beyond
  the directory index.
- [ ] Preserve current model/effort/cwd/profile signature rotation and bounded
  history bootstrap behavior.
- [ ] Leave provider bridge implementations unchanged in this phase.

**Acceptance:** Existing headless structured Chat tests pass through the typed
directory. No duplicate Chat router or second state model is introduced.

Run:

```bash
swift test --filter RuntimeChatDirectoryTests
swift test --filter HeadlessChatRuntimeTests
swift test --filter HeadlessAppHostTests
```

## Task 1.3: Keep visual and MCP control as adapters

**Files:**

- Modify: `Sources/InfinittyKit/HeadlessAppHost.swift`
- Modify: `Sources/InfinittyKit/App.swift`
- Modify: `Sources/infinitty-mcp/main.swift` only if protocol fields change
- Extend: `Tests/InfinittyKitTests/HeadlessAppHostTests.swift`
- Extend: `Tests/InfinittyKitTests/HeadlessChatRuntimeTests.swift`

- [ ] Decode existing versioned `chat` requests into typed commands.
- [ ] Encode typed replies back into the existing compatibility response.
- [ ] Preserve list, create, snapshot, focus, submit, cancel, new-thread,
  select-thread, workspace, provider, model, effort, rename, stop, and close
  semantics.
- [ ] Add explicit capability/version fields so clients can distinguish legacy
  visual Chat from runtime-owned Chat.
- [ ] Prove unknown fields and future versions fail with machine-readable
  errors rather than being ignored destructively.

**Acceptance:** The control protocol remains compatible, while all business
state transitions terminate at `RuntimeChatSession`.

---

# Phase 2 — Stable runtime residency

## Task 2.1: Define stable endpoint and singleton ownership

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeEndpoint.swift`
- Create: `Sources/InfinittyKit/Runtime/RuntimeSingletonLock.swift`
- Test: `Tests/InfinittyKitTests/RuntimeEndpointTests.swift`

- [ ] Derive runtime socket, lock, and descriptor paths from the canonical
  application-support root and protocol major.
- [ ] Keep the Unix socket path below `sockaddr_un.sun_path` capacity.
- [ ] Use a mode-0600 socket and mode-0600 descriptor inside mode-0700 storage.
- [ ] Acquire `flock(LOCK_EX | LOCK_NB)` before unlinking or binding.
- [ ] Double-check `hello` after acquiring the lock to handle simultaneous
  launchers safely.
- [ ] Treat a socket file or live PID without a successful handshake as
  insufficient proof of a compatible owner.
- [ ] Add a stable runtime ID stored atomically under the Runtime support root.

**Acceptance tests:**

- Twenty concurrent launch attempts converge on one owner.
- A stale socket is cleaned only after ownership is proven absent.
- Two different support roots or protocol majors do not collide.
- The runtime endpoint is never `/tmp/infinitty-current.sock`.

## Task 2.2: Add `--runtime-server`

**Files:**

- Modify: `Sources/infinitty/main.swift`
- Create: `Sources/InfinittyKit/Runtime/RuntimeServiceHost.swift`
- Modify: `Sources/InfinittyKit/HeadlessAppHost.swift`
- Modify: `Sources/InfinittyKit/AppInstanceRegistry.swift`
- Test: `Tests/InfinittyKitTests/RuntimeServiceHostTests.swift`

- [ ] Parse `--runtime-server` before the normal `--headless` branch and before
  AppKit construction.
- [ ] Resolve stable runtime configuration before any provider singleton is
  touched.
- [ ] Set/inject the runtime control socket explicitly; do not depend on the
  newest-instance symlink.
- [ ] Start with `launchInitialTerminal: false` and
  `publishesCurrentLink: false`.
- [ ] Register instance mode `runtime`, stable runtime ID, protocol version,
  build version, and boot/service epoch.
- [ ] Add `hello`, `health`, and `diagnostics` commands. `hello` returns only
  after the directory is restored and ready to accept commands.
- [ ] Keep signal shutdown idempotent and clean up only the runtime's own
  descriptor and socket.

**Acceptance:** A runtime process is renderer-free, owns no initial PTY, does
not steal current visual routing, and remains alive after its launching app
process exits.

## Task 2.3: Add the detached launcher and app launch check

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeProcessLauncher.swift`
- Create: `Sources/InfinittyKit/Runtime/RuntimeServiceClient.swift`
- Modify: `Sources/InfinittyKit/App.swift`
- Test: `Tests/InfinittyKitTests/RuntimeProcessLauncherTests.swift`

- [ ] Implement `RuntimeProcessLaunching` as a private protocol.
- [ ] Implement `DetachedRuntimeSidecarLauncher` using the current signed
  Infinitty executable and `--runtime-server`.
- [ ] Redirect runtime stdout/stderr to a bounded app-owned log rather than an
  inherited terminal pipe.
- [ ] Ensure the child is not terminated by `AppDelegate` deinit or visual app
  termination.
- [ ] Implement bounded `ping`/`hello` retry with jitter and an explicit
  unavailable result.
- [ ] Make `ensureAvailable()` idempotent inside the client and across processes.
- [ ] Call `ensureAvailable()` asynchronously during visual app launch. Failure
  must not block opening the first window or terminal.
- [ ] Do not stop the runtime from `applicationWillTerminate`.

**Acceptance tests:**

- Two visual launchers start one runtime.
- Visual app exit leaves runtime PID and socket live.
- Runtime launch failure is visible and does not make the app unusable.
- `infinitty <folder>` still targets a visual instance.
- Old/incompatible runtime returns upgrade-required without destructive restart.

Run:

```bash
swift test --filter RuntimeEndpointTests
swift test --filter RuntimeServiceHostTests
swift test --filter RuntimeProcessLauncherTests
swift test --filter AppControlServerTests
swift test --filter AppInstanceRegistryTests
```

---

# Phase 3 — Durable Chat state and crash recovery

## Task 3.1: Implement atomic per-Chat records

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeChatStore.swift`
- Test: `Tests/InfinittyKitTests/RuntimeChatStoreTests.swift`

- [ ] Define a versioned `PersistedRuntimeChat` containing only domain state:
  metadata, configuration, threads, bounded messages, active thread, revision,
  pending/active turn receipt, backend epochs/bootstrap flags, stopped state,
  proposal linkage if any, and last clean service epoch.
- [ ] Store one Chat per directory to isolate corruption and bound rewrite cost.
- [ ] Enforce maximum record bytes before decoding and maximum message/thread/
  queue counts after decoding.
- [ ] Implement durable atomic save: same-directory temp file, permissions,
  write, `fsync`, rename, directory `fsync`.
- [ ] Quarantine corrupt, oversized, or newer-unknown-schema records
  individually. One bad Chat must not prevent runtime readiness.
- [ ] Keep a last-known-good backup only if tests prove its recovery semantics;
  otherwise prefer explicit quarantine over ambiguous fallback.
- [ ] Never persist credentials, auth headers, environment variables, raw
  approval secrets, processes, closures, continuations, or socket handles.

**Acceptance tests:**

- Round-trip all supported domain states.
- Kill/throw between each write stage and recover either old or new complete
  state, never partial JSON.
- One corrupt Chat is quarantined while healthy Chats load.
- A future schema fails read-only and is not rewritten.
- Permissions are `0700`/`0600`.

## Task 3.2: Persist transitions before provider effects

**Files:**

- Modify: `Sources/InfinittyKit/Runtime/RuntimeChatSession.swift`
- Modify: `Sources/InfinittyKit/HeadlessChatRuntime.swift`
- Test: `Tests/InfinittyKitTests/RuntimeChatRecoveryTests.swift`

- [ ] Give every client mutation an idempotency/request UUID.
- [ ] Give every provider turn a durable `RuntimeTurnID`.
- [ ] On submit, validate and atomically commit the user message plus accepted
  turn receipt before dispatching the provider.
- [ ] Record queued, running, awaiting-approval, completed, failed, cancelled,
  stopped, and interrupted transitions under one Chat revision lane.
- [ ] Commit final assistant/system output and turn terminal state atomically.
- [ ] Cache bounded idempotency receipts so reconnect/retry returns the original
  result instead of invoking the provider twice.
- [ ] Reject callbacks whose turn ID, service epoch, Chat revision expectation,
  or backend generation is stale.

**Acceptance tests:**

- Duplicate submit request IDs invoke the provider once.
- Cancel followed by late provider output does not append a response.
- Delete followed by late output does not recreate a record.
- Provider completion is either durably visible or reported unknown/interrupted;
  it cannot be silently lost and then replayed.

## Task 3.3: Repair unclean runtime shutdown

**Files:**

- Modify: `Sources/InfinittyKit/Runtime/RuntimeChatDirectory.swift`
- Modify: `Sources/InfinittyKit/Runtime/RuntimeChatSession.swift`
- Test: `Tests/InfinittyKitTests/RuntimeChatRecoveryTests.swift`

- [ ] On startup, assign a new service epoch before restoring Chats.
- [ ] Convert persisted queued, running, and awaiting-approval receipts into one
  explicit interrupted System result.
- [ ] Clear live approval state; never infer a human decision.
- [ ] Increment affected backend epochs and set `needsBackendBootstrap = true`.
- [ ] On the next explicit user submit, include bounded visible transcript once,
  then clear bootstrap-needed only after the new lifecycle is registered.
- [ ] Revalidate workspace path. If missing/inaccessible, restore the Chat as
  blocked and keep its transcript readable.
- [ ] Resume a provider-native/cloud receipt only when an existing adapter has a
  tested exact-resume contract; otherwise use transcript bootstrap.

**Acceptance:** Restarting the runtime preserves Chat identity and transcript,
shows uncertain work as interrupted, and never reruns it automatically.

Run:

```bash
swift test --filter RuntimeChatStoreTests
swift test --filter RuntimeChatRecoveryTests
swift test --filter HeadlessChatRuntimeTests
```

---

# Phase 4 — Typed client, events, and visual projection

## Task 4.1: Add private runtime protocol and typed client

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeProtocol.swift`
- Complete: `Sources/InfinittyKit/Runtime/RuntimeServiceClient.swift`
- Test: `Tests/InfinittyKitTests/RuntimeProtocolTests.swift`
- Test: `Tests/InfinittyKitTests/RuntimeServiceClientTests.swift`

- [ ] Define private Codable request/reply/event envelopes with protocol major,
  request ID, deadline, runtime ID, service epoch, and typed payload.
- [ ] Decode and validate at the socket boundary, then pass domain commands to
  `RuntimeChatDirectory`.
- [ ] Return machine-readable errors: unavailable, incompatible, invalid,
  unauthorized, not-found, conflict, stale-revision, blocked-workspace,
  storage-full, interrupted, and approval-expired.
- [ ] Keep legacy app-control framing as a compatibility adapter only; new visual
  callers use `RuntimeServiceClient`.
- [ ] Add bounded request and response sizes and deadlines.
- [ ] Ensure disconnect and reconnect do not mutate Chat lifecycle.

## Task 4.2: Guarantee snapshot-plus-revision ordering

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeEventHub.swift`
- Modify: `Sources/InfinittyKit/Runtime/RuntimeChatSession.swift`
- Modify: `Sources/InfinittyKit/AppControlServer.swift` only if a lower-level
  ordered subscription primitive is required
- Test: `Tests/InfinittyKitTests/RuntimeEventHubTests.swift`

- [ ] Register the observer and produce its bootstrap snapshot within the same
  Chat actor turn, so no committed revision can fall between them.
- [ ] Attach service epoch and monotonic sequence to every update.
- [ ] Send full snapshots for durable state. Streaming token deltas may remain
  coalescible presentation telemetry.
- [ ] Bound subscriber queues. Slow clients must be disconnected/resnapshotted,
  not allowed to grow memory without limit.
- [ ] If cursor epoch differs, cursor is expired, or a revision gap is detected,
  resnapshot automatically.
- [ ] Add concurrent mutation/subscribe tests that prove no gap and no duplicate
  durable revision.

## Task 4.3: Add read-only runtime Chat projection

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeChatProjection.swift`
- Modify: `Sources/InfinittyKit/App.swift`
- Modify: `Sources/InfinittyKit/PetAssistant.swift`
- Modify: `Sources/InfinittyKit/ShadcnTitermAssistantPanel.swift` only through
  an existing presentation model seam
- Test: `Tests/InfinittyKitTests/RuntimeChatProjectionTests.swift`

- [ ] Add a projection/view-model input that can render
  `RuntimeChatSnapshot` without owning provider or transcript state.
- [ ] List runtime Chats in a gated development surface.
- [ ] Open a read-only Chat pane attached to an existing runtime Chat.
- [ ] Make pane/window/app teardown detach the projection only.
- [ ] Prove relaunching the app renders the same Chat ID, transcript, revision,
  provider, workspace, and activity.
- [ ] Keep legacy local Chat creation and execution unchanged in this phase.

**Acceptance:** A runtime Chat can be created through control/MCP, viewed in the
native UI, survive app quit, and reappear after relaunch without a second source
of truth.

Run:

```bash
swift test --filter RuntimeProtocolTests
swift test --filter RuntimeServiceClientTests
swift test --filter RuntimeEventHubTests
swift test --filter RuntimeChatProjectionTests
```

---

# Phase 5 — Remote commands, approvals, and tool routing

## Task 5.1: Move Chat mutations through the projection

**Files:**

- Complete: `Sources/InfinittyKit/Runtime/RuntimeChatProjection.swift`
- Modify: `Sources/InfinittyKit/PetAssistant.swift`
- Modify: `Sources/InfinittyKit/App.swift`
- Test: `Tests/InfinittyKitTests/RuntimeChatProjectionTests.swift`

- [ ] Route submit, cancel, new-thread, select-thread, rename, provider/model,
  effort, fast mode, workspace, stop, and delete through typed runtime commands.
- [ ] Use expected Chat revision for conflicting metadata mutations.
- [ ] Retain per-lane ensemble ordering and attribution if ensembles are enabled
  for the runtime-backed capability level.
- [ ] Do not let local `PetAssistant` also mutate a runtime-owned Chat.
- [ ] Preserve visible request state across projection reconnect.
- [ ] Make Stop and Delete explicit UI actions with distinct confirmation copy.

## Task 5.2: Project provider approvals securely

**Files:**

- Create: `Sources/InfinittyKit/Runtime/RuntimeApprovalGateway.swift`
- Modify: `Sources/InfinittyKit/AssistantApproval.swift`
- Modify: `Sources/InfinittyKit/Runtime/RuntimeServiceHost.swift`
- Modify: `Sources/InfinittyKit/Runtime/RuntimeChatProjection.swift`
- Test: `Tests/InfinittyKitTests/RuntimeApprovalGatewayTests.swift`

- [ ] Keep `AssistantApprovalBroker` in the process that owns the provider turn.
- [ ] Include bounded pending approval summaries in the Chat snapshot.
- [ ] Resolve approval through a distinct contextual runtime command.
- [ ] Verify kernel peer UID and a production code-signing requirement for human
  approval authority. Do not rely only on payload claims, socket mode, or
  executable path equality.
- [ ] Inject a peer verifier for tests; do not add a production environment
  bypass.
- [ ] Scope every approval to runtime, Chat, thread, turn, provider, and request.
- [ ] With no trusted UI, retain only until the configured approval timeout,
  then fail closed and append a visible failure result.
- [ ] Reconnect must show a still-pending approval exactly once.

**Acceptance tests:**

- An untrusted same-user process cannot mint a human approval.
- Request-ID collisions across Chats/providers cannot cross-resolve.
- App quit during approval does not approve or lose the pending state.
- Approval expiry is visible and provider timeout accounting remains correct.

## Task 5.3: Keep runtime MCP and tools correctly scoped

**Files:**

- Modify only as required:
  `Sources/InfinittyKit/CodexAppServer.swift`,
  `ClaudeBridge.swift`, `ACPBridge.swift`, `AmpBridge.swift`,
  `MCPConfiguration.swift`
- Extend: `Tests/InfinittyKitTests/AgentBridgeTests.swift`

- [ ] Ensure provider children launched by the runtime point to the runtime's
  stable app-control socket, never the newest visual socket.
- [ ] Preserve conversation scope in MCP, tool, telemetry, and approval events.
- [ ] Keep the existing shared Codex process by default; keyed contexts already
  provide logical isolation. Do not create one Codex process per Chat without
  evidence that process-global routing violates isolation.
- [ ] Keep workspace-native tools available under `.workspaceChat` policy.
- [ ] Fail UI-only or unavailable tool calls explicitly while detached.
- [ ] Keep `.visibleTerminal` local; do not infer terminal authority from a
  stale pane/socket descriptor.
- [ ] Add adversarial tests with two Chats using the same provider/model but
  different workspaces and approvals.

Run:

```bash
swift test --filter RuntimeChatProjectionTests
swift test --filter RuntimeApprovalGatewayTests
swift test --filter AgentBridgeTests
swift test --filter AssistantApprovalTests
swift test --filter AssistantApprovalTimeoutTests
```

---

# Phase 6 — Visual ownership migration

## Task 6.1: Add opt-in runtime-backed workspace Chats

**Files:**

- Modify: `Sources/InfinittyKit/App.swift`
- Modify: `Sources/InfinittyKit/PetAssistant.swift`
- Modify: `Sources/InfinittyKit/Settings.swift` if a user-facing toggle is
  required
- Extend: `Tests/InfinittyKitTests/PetAssistantTests.swift`
- Extend: `Tests/InfinittyKitTests/NavigationTests.swift`

- [ ] Add a capability/feature gate for runtime-backed workspace Chat creation.
- [ ] New gated Chats call `RuntimeServiceClient.createChat` and render a
  `RuntimeChatProjection`.
- [ ] Existing local Chats remain local until closed or explicitly imported.
- [ ] Never switch an in-flight Chat owner.
- [ ] Do not silently fall back from runtime-backed to local ownership after a
  runtime failure; show unavailable/reconnect state.
- [ ] Preserve model, effort, fast mode, tools, approvals, Channel membership,
  task/todo state, telemetry, and ensemble attribution according to an explicit
  capability parity matrix.

## Task 6.2: Define detach, stop, delete, and retention UX

**Files:**

- Modify relevant Chat menu/panel files only after locating current ownership
  actions
- Test: `Tests/InfinittyKitTests/RuntimeChatLifecycleUITests.swift`

- [ ] Pane close text and behavior mean detach.
- [ ] Stop Chat cancels active/queued work, rotates backend epoch as needed, and
  retains transcript.
- [ ] Restart Chat begins a new explicit backend lifecycle from bounded visible
  history.
- [ ] Delete Chat requires confirmation, tombstones/removes durable state, and
  releases every keyed provider conversation.
- [ ] Define retention and idle-provider policy. Prefer evicting idle provider
  children while retaining durable Chat state over deleting Chats implicitly.
- [ ] Display runtime unavailable, blocked workspace, interrupted work, pending
  approval, stopped, and upgrade-required states.

## Task 6.3: Consolidate duplicate Chat ownership

**Files:**

- Modify: `Sources/InfinittyKit/PetAssistant.swift`
- Modify: `Sources/InfinittyKit/HeadlessChatRuntime.swift`
- Modify: runtime modules created above
- Extend focused Chat and headless tests

- [ ] Once runtime parity passes, extract shared pure request/state logic used by
  local legacy Chat and `RuntimeChatSession`.
- [ ] Keep AppKit presentation, panels, menu construction, and local terminal
  attachment in visual modules.
- [ ] Keep provider execution and durable transcript ownership in the runtime
  for runtime-backed Chats.
- [ ] Remove duplicated ownership only after callers migrate and focused parity
  tests pass.
- [ ] Preserve the legacy local path until rollback confidence is sufficient.

**Acceptance:** New workspace Chats can be runtime-owned by default behind the
gate; pane/app lifetime no longer owns them; legacy and visible-terminal Chats
remain safe.

---

# Phase 7 — Optional unattended managed service

Move this phase into the initial release milestone if the product promise is
“restart while Infinitty is closed” or “available immediately after login.” If
the promise is only visual-app survival plus recovery on next app launch, this
phase can follow after runtime-backed Chat ownership is proven.

## Task 7.1: Add managed launcher without changing callers

**Files:**

- Add the appropriate bundled background-service executable/plist structure
- Create: `Sources/InfinittyKit/Runtime/ManagedRuntimeServiceLauncher.swift`
- Modify: `Package.swift`
- Modify: `scripts/make-app.sh`
- Modify signing/release scripts as required
- Test: `Tests/InfinittyKitTests/ManagedRuntimeServiceLauncherTests.swift`

- [ ] Implement `ManagedRuntimeServiceLauncher` behind
  `RuntimeProcessLaunching`.
- [ ] Keep the runtime helper user-scoped; do not introduce a root daemon.
- [ ] Report not-registered, requires-approval, enabled-but-starting, healthy,
  incompatible, and failed states distinctly.
- [ ] Never spawn a detached fallback while an enabled managed service is merely
  slow; that can create two writers.
- [ ] Package and sign the helper before signing the outer app.
- [ ] Prove minimal-PATH provider discovery, credentials, TCC behavior, and
  child-process launching in an installed signed build.
- [ ] Verify login start and automatic restart after `SIGKILL` with no visual
  app running.

## Task 7.2: Add upgrade drain and version skew policy

**Files:**

- Modify runtime handshake/client/host modules
- Modify updater/release integration as required
- Test: `Tests/InfinittyKitTests/RuntimeUpgradeTests.swift`

- [ ] Handshake advertises protocol min/max, schema version, build version,
  runtime ID, service epoch, and active-turn count.
- [ ] Compatible old/new pairs continue without restart.
- [ ] Incompatible clients show restart-required and do not mutate state.
- [ ] Add an idle drain/restart command authenticated as native UI authority.
- [ ] Do not silently terminate a runtime with active turns or approvals.
- [ ] Define what happens when an old helper executable remains running during
  app replacement and how registration is refreshed safely.
- [ ] Preserve durable records through helper replacement and schema migration.

**Acceptance:** Supervision changes process startup only. Chat IDs, storage,
client API, projection semantics, and recovery behavior do not change.

---

# Phase 8 — Chaos, performance, release, and rollout

## Task 8.1: Lifecycle and chaos matrix

**Files:**

- Create: `Tests/InfinittyKitTests/RuntimeLifecycleIntegrationTests.swift`
- Add release-shaped probe scripts under `scripts/` if needed

- [ ] Launch two visual clients simultaneously; prove one runtime owner.
- [ ] Quit the visual app during provider startup, streaming, tool execution,
  approval wait, and final commit; prove runtime ownership remains correct.
- [ ] Kill the runtime before provider dispatch, during provider execution,
  after provider response but before commit, and after commit but before client
  delivery.
- [ ] Prove every unknown outcome is visible and never automatically replayed.
- [ ] Kill one Claude/ACP child; prove only its keyed Chat lifecycle rotates.
- [ ] Kill shared Codex app-server; prove all affected Codex Chats recover
  independently without cross-thread output.
- [ ] Corrupt, truncate, oversize, and future-version one Chat record; prove the
  runtime starts and quarantines only that Chat.
- [ ] Remove a workspace while detached; prove blocked state and readable
  transcript.
- [ ] Exercise sleep/wake, logout/login when managed, app update, and stale
  socket/descriptor cleanup.

## Task 8.2: Security verification

- [ ] Attempt submit/cancel/delete/approval commands from an untrusted same-user
  process.
- [ ] Attempt Chat/thread/turn ID substitution and stale revision replay.
- [ ] Attempt cross-Chat provider/model/workspace/tool/approval collisions.
- [ ] Verify record and socket permissions.
- [ ] Search Runtime persistence for credential or environment leakage.
- [ ] Verify no runtime path resolves outside its support root through symlinks
  or traversal.
- [ ] Verify approval authority uses kernel peer identity plus signing policy.
- [ ] Verify detached UI-only tools fail closed.

## Task 8.3: Performance and resource gates

- [ ] Measure cold start to `hello` with 0, 10, 100, and the supported maximum
  stored Chats.
- [ ] Measure idle runtime RSS/CPU with no provider children.
- [ ] Measure retained idle provider cost by provider and enforce eviction
  policy.
- [ ] Bound per-Chat record, transcript, pending requests, subscriber queue,
  streaming buffer, and total runtime memory.
- [ ] Prove a slow/dead subscriber cannot stall Chat mutation or provider output.
- [ ] Prove one corrupt/large Chat cannot dominate startup latency.
- [ ] Compare release-mode start-to-ping and idle measurements to Phase 0.

## Task 8.4: Signed app and packaging verification

- [ ] Build the release executable and app bundle.
- [ ] Verify the runtime mode/helper is included in the same shipped artifacts as
  the app where required.
- [ ] Verify nested signing, hardened runtime, entitlements, notarization, and
  stapling.
- [ ] Launch the installed app, create a real runtime Chat, quit the app during a
  turn, verify completion, relaunch, and reattach.
- [ ] Verify runtime cleanup/uninstall behavior and that no permanent orphan is
  left after explicit service disable/uninstall.
- [ ] Verify the runtime never becomes `/tmp/infinitty-current.sock`.

## Task 8.5: Rollout sequence

1. Ship stable empty runtime residency behind a developer flag.
2. Enable durable headless/MCP-created runtime Chats for internal testing.
3. Ship read-only visual attachment.
4. Enable remote mutation and trusted approval projection.
5. Enable opt-in runtime-backed workspace Chat creation.
6. Run signed-build soak and crash matrix.
7. Make runtime-backed workspace Chat the default only after parity gates pass.
8. Retain an explicit rollback to legacy local Chat for at least one release,
   without attempting to live-convert runtime-owned Chats.
9. Enable the managed launcher only after consent, update, TCC, and release
   behavior are proven.

---

## 7. Observability requirements

Add structured, bounded diagnostics for:

- runtime ID, PID, protocol/build/schema versions, service epoch, and uptime;
- launcher state and last launch/handshake failure;
- Chat counts by activity, attached projection count, and provider child count;
- per-Chat revision, active turn ID, provider, backend epoch, and last transition
  time without logging prompt/response content;
- store commit duration, quarantine count, and storage quota state;
- event subscriber depth, disconnects, cursor resets, and snapshot fallbacks;
- approval pending/expired/resolved counts without request secrets;
- provider spawn/exit/restart and unknown-outcome transitions;
- clean versus unclean runtime shutdown.

The runtime diagnostic command must be read-only, bounded, and safe to include in
support output. It must not expose credentials, full prompts, full transcripts,
environment variables, raw approval payloads, or access tokens.

---

## 8. Failure-mode policy

| Failure | Required behavior |
|---|---|
| Runtime unavailable at visual launch | App opens normally; persistent Chat UI shows unavailable/retry. |
| Two launchers race | Singleton lock admits one writer; all clients converge on its handshake. |
| Stale socket/descriptor | Remove only after failed handshake plus proven absent owner. |
| Visual app exits | Projections detach; workspace turns continue. |
| Runtime exits cleanly | Stop accepting work, commit terminal states where possible, release children, leave durable Chats. |
| Runtime is killed mid-turn | Restore turn as interrupted; rotate backend epoch; never replay. |
| Provider child exits | Affect only scoped conversation(s); show failure; bootstrap next explicit turn. |
| Shared Codex server exits | Rotate affected Codex contexts; never mix or duplicate output. |
| Workspace disappears | Restore Chat blocked and readable; never change cwd silently. |
| Store write fails before dispatch | Reject submit; provider is not invoked. |
| Store write fails after provider effect | Surface unknown outcome; do not replay automatically. |
| Subscriber falls behind | Disconnect/resnapshot; never grow unbounded memory. |
| No trusted UI for approval | Wait until policy timeout, then fail closed visibly. |
| App/runtime versions incompatible | Read-only diagnostics plus restart-required; no mutation or forced kill. |
| One record is corrupt | Quarantine it and start remaining Chats. |
| Storage quota reached | Reject new mutation before provider dispatch; existing Chats remain readable. |

---

## 9. Release acceptance

The feature is complete only when all of the following are proven in a signed,
installed build:

1. The app checks a stable private runtime endpoint at launch and starts exactly
   one compatible runtime when absent.
2. The runtime is renderer-free, launches no initial PTY, and never publishes
   the current visual-instance symlink.
3. Two simultaneous app instances discover and control the same runtime without
   becoming concurrent Chat writers.
4. Two Chats using the same provider/model but different workspaces remain
   isolated across transcript, thread/session ID, cwd, tool events, approvals,
   cancellation, and release.
5. Closing a Chat pane and quitting the visual app leave a workspace turn alive.
6. Relaunching the app lists and attaches the same durable Chat and receives a
   coherent snapshot before newer revisions.
7. Stop retains transcript; delete releases provider state and removes durable
   Chat state; repeating either operation is safe.
8. Runtime crash/reboot preserves identity and transcript, marks unfinished work
   interrupted, and never repeats it without explicit user submission.
9. Late provider output cannot mutate a cancelled, stopped, deleted, or
   previous-epoch Chat.
10. Human approval resolution is authenticated, scoped, reconnect-safe, and
    fail-closed when no trusted UI exists.
11. Missing workspace, corrupt record, quota exhaustion, provider loss, cursor
    gap, runtime incompatibility, and launch failure are explicit and recoverable.
12. Legacy `infinitty --headless`, visual local Chat, visible-terminal Chat,
    terminal control, MCP, and Channel behavior remain valid during rollout.
13. Start-to-health, idle CPU/RSS, storage, subscriber, transcript, and provider
    child budgets pass release thresholds.
14. App signing, nested helper signing if used, hardened runtime, notarization,
    stapling, update, disable, and uninstall checks pass.
15. If unattended supervision is promised, the runtime restarts after `SIGKILL`
    and at login without a visual app, with no duplicate writer or state replay.

---

## 10. Dependency order and parallelism

```text
Phase 0 baseline
    |
Phase 1 typed Chat owner
    |
Phase 2 stable runtime residency
    |
Phase 3 durable state/recovery
    |
Phase 4 client/events/read-only projection
    |
Phase 5 mutations/approvals/tool scope
    |
Phase 6 visual ownership migration
    +----------------------+
    |                      |
Phase 7 managed service   Phase 8 early chaos/perf probes
    |                      |
    +----------+-----------+
               |
        final signed acceptance
```

Safe parallel work after Phase 2:

- storage implementation and protocol codec can proceed independently once
  domain types are fixed;
- event hub and read-only UI projection can proceed independently after the
  snapshot contract is fixed;
- managed launcher packaging can proceed independently after the process
  launcher protocol and runtime handshake are fixed;
- security/approval tests can be prepared while Chat persistence is built, but
  approval implementation waits for the typed runtime command boundary.

Do not parallelize:

- two agents editing `PetAssistant.swift` ownership paths;
- Chat record schema and Chat transition semantics before the domain contract is
  frozen;
- detached and managed launchers changing caller-visible behavior;
- visual mutation migration before runtime persistence and projection ordering
  are proven.

---

## 11. Estimated effort

For one engineer already familiar with the current Swift code:

| Slice | Estimate |
|---|---:|
| Baseline, typed identities, Chat-directory extraction | 3–5 days |
| Stable `--runtime-server`, endpoint, lock, launcher, app check | 2–4 days |
| Atomic Chat persistence and unclean-shutdown recovery | 3–5 days |
| Typed client, ordered events, read-only visual attachment | 3–5 days |
| Remote mutations, approvals, provider/tool parity | 4–7 days |
| Visual ownership migration, lifecycle UX, consolidation | 3–5 days |
| Managed service, update policy, signed release probes | 3–6 days |
| Chaos, performance, soak, and final release hardening | 3–5 days |

Expected total for visual-app survival and durable reattachment: approximately
3 focused engineering weeks. Add roughly one further week if unattended
supervision, login startup, full signed-helper lifecycle, and terminal capability
leases are required in the first release.

The estimates assume the current provider bridges and headless Chat control
contract remain the implementation base. Rewriting those subsystems would make
the estimate invalid.

---

## 12. First implementation step

Start with Phase 0 and Phase 1. Do not begin by packaging a background service.
The first code milestone is a typed, in-memory `RuntimeChatDirectory` used by
the existing manual headless host while all current headless tests continue to
pass. That proves one Chat ownership model before process supervision,
persistence, and visual attachment are layered onto it.
