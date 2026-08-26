# Plan — "Editor" Pane Type

Status: **spec / not started**
Owner: unassigned
Date noted: 2026-08-26

A new first-class pane kind that sits alongside Terminal / Files / Chat / Browser: an
editable, syntax-highlighted text editor with line numbers, per-line comment threads,
and control-server hooks so agents can open, read, annotate, and save files.

---

## 1. Verified codebase anchors

Everything below was read, not assumed.

| Concern | Location | Current state |
|---|---|---|
| Split-chooser menu enum | `Sources/InfinittyKit/UtilityPaneView.swift:3` | `enum PaneType: Int, CaseIterable` — `terminal, files, chat, browser` |
| Utility pane kind enum | `Sources/InfinittyKit/UtilityPaneView.swift:28` | `enum UtilityPanelKind: String` — `files, chat, browser, surface` |
| Pane header semantic kind | `Sources/InfinittyKit/PaneChrome.swift:1061` | `enum PaneHeaderSemanticKind` — same five |
| Pane chrome host | `Sources/InfinittyKit/UtilityPaneView.swift:67` | `UtilityPaneView` wraps any `NSView` in header + outline |
| Panel registry record | `Sources/InfinittyKit/App.swift:100` | `UtilityPanelRecord` holds `controller / browser / surface` (three optionals) |
| Panel factory | `Sources/InfinittyKit/App.swift:5261` | `openUtilityPanel(_:in:relativeTo:vertical:…)`, exhaustive `switch kind` at `:5310`, ledger-ID `switch` at `:5331` |
| Split-chooser dispatch | `Sources/InfinittyKit/App.swift:2329` and `:2351` | Iterates `PaneType.allCases`, switches on `sender.tag` |
| Control command dispatch | `Sources/InfinittyKit/App.swift:6857` `handleAppRequest`, `switch cmd` at `:6880` | String-in / string-out; `"surface"`, `"todos"`, `"new-tab"` etc. |
| Headless command gate | `Sources/InfinittyKit/HeadlessAppHost.swift:709` and `:713` | Explicit unavailable-list + `default:` usage string |
| Syntax highlighter | `Sources/InfinittyKit/CodeView.swift:52` | `enum CodeHighlighter`, entry point `static func highlight(_:ext:)` at `:157` |
| Existing preview text view | `Sources/InfinittyKit/CodeView.swift:289`, `:512`, `:1571` | `NSTextView` with `isEditable = false`, re-styled wholesale in `renderPreview()` |
| Menu key equivalents | `Sources/InfinittyKit/App.swift:7591`–`:7632` | ⌘N New Window, ⌘T New Tab, ⌘D Split Right, ⌘R reload, ⌘W close pane. **No Undo / Redo / Select All / Find anywhere.** |
| Tests | `Tests/InfinittyKitTests/` | `NavigationTests.swift:910` asserts the exact `PaneType.allCases` title+symbol list |

**Key insight:** the read-only file preview at `CodeView.swift:289` is already ~80% of an
editor — `NSTextView` + `CodeHighlighter`. The Editor pane is that view with
`isEditable = true`, a gutter, a save path, and a comment sidecar.

---

## 2. Corrections to the original spec

The spec as written has six things that are wrong or will bite. Resolve these before coding.

1. **There is no single `PaneType` enum in `App.swift`.** Adding an Editor requires touching
   *three* parallel enums (`PaneType`, `UtilityPanelKind`, `PaneHeaderSemanticKind`) plus
   `UtilityPanelRecord`. Swift's exhaustive switches will surface most call sites at compile
   time; `NavigationTests.swift:910` will fail and must be updated in the same commit.

2. **`.comments.json` adjacent to the file is the wrong default.** It litters the user's repo
   and will get committed by accident. Recommend `~/.infinitty/comments/<sha256(abs-path)>.json`
   with the absolute path stored inside for rehydration. Adjacent-file storage can be an opt-in
   config flag if shared-in-repo review is wanted. → **decision needed, §8.**

3. **Whole-buffer re-highlighting per keystroke will lag.** `CodeHighlighter.highlight` runs
   regex passes over the entire `NSMutableAttributedString`. Fine for a preview that renders
   once; not fine at 10 keystrokes/sec on a 5k-line file. Mitigation: re-highlight only the
   edited paragraph range via `NSTextStorage.processEditing`, plus a 40–60 ms debounce for the
   multi-line constructs (block comments, template literals) that need wider context.

4. **AI autocomplete over the control socket is a per-keystroke round-trip.** Blocking the
   text view on a socket reply will feel broken. Defer to Phase 4 at the earliest, and make it
   explicit-trigger (⌥-esc style) rather than as-you-type, with a hard 300 ms timeout and
   silent fallback to keyword completion.

5. **Keyboard shortcut collisions are real.** ⌘N (New Window), ⌘T (New Tab), ⌘D (Split Right)
   are already claimed at menu level and menu items win over the responder chain. The editor
   cannot take ⌘N for "new file" or ⌘D for "duplicate line". Reassign: ⌘⌃N new file,
   ⌘⇧D duplicate line. ⌘O / ⌘S / ⌘F / ⌘G / ⌘Z are free.

6. **The Edit menu has no Undo / Redo / Select All / Find.** `NSTextView` undo requires
   `allowsUndo = true` *and* menu items wired to `undo:` / `redo:` so the responder chain can
   reach `NSUndoManager`. These menu items don't exist yet and must be added — this is app-wide
   surface area, not editor-local, so it needs sign-off.

---

## 3. Architecture

```
UtilityPaneView(kind: .editor)          ← existing chrome, no changes needed
└─ EditorPaneController.view            ← NEW
   ├─ EditorGutterView   (line numbers + comment balloons, NSRulerView subclass)
   ├─ NSScrollView
   │  └─ EditorTextView : NSTextView    (isEditable = true, allowsUndo = true)
   │     └─ EditorTextStorage           (range-scoped re-highlight)
   └─ EditorStatusBar    (lines · comments · language · encoding · cursor)
```

New files:

- `Sources/InfinittyKit/EditorPane.swift` — `EditorPaneController`, `EditorTextView`,
  `EditorGutterView`, `EditorStatusBar`
- `Sources/InfinittyKit/EditorDocument.swift` — load/save/revert, dirty tracking, encoding,
  line-ending detection, external-change detection
- `Sources/InfinittyKit/EditorComments.swift` — `EditorComment` model, `EditorCommentStore`
  (pure, testable — no AppKit)
- `Sources/InfinittyKit/EditorCommentPopover.swift` — thread UI

Modified files:

- `UtilityPaneView.swift` — add `.editor` to `PaneType` + `UtilityPanelKind`
- `PaneChrome.swift` — add `.editor` to `PaneHeaderSemanticKind`
- `App.swift` — `UtilityPanelRecord.editor` slot; `openUtilityPanel` cases (`:5310`, `:5331`);
  split-chooser case (`:2351`); control commands (`:6880`); Edit-menu items (`:7621`)
- `HeadlessAppHost.swift` — add editor verbs to the unavailable list (`:709`) and the usage
  string (`:713`)
- `NavigationTests.swift:910` — update the expected `PaneType` list

**Reuse vs. fork:** `EditorPaneController` is a *new* controller, not an edit mode bolted onto
`CodeViewController` (1908 lines, already juggling Files/Changes/Chat pages). It reuses
`CodeHighlighter` only. Accepted cost: some duplication of font/theme plumbing.

---

## 4. Phases

### Phase 1 — MVP editor (no comments)
- [ ] `.editor` added to the three enums; `NavigationTests` updated; app compiles and the split
      chooser shows "Editor"
- [ ] `EditorPaneController` with editable `NSTextView`, monospace font from `AppConfig`,
      One Dark palette via `Theme`
- [ ] `EditorDocument`: load (UTF-8 with fallback), save atomically, dirty flag, revert
- [ ] Line-number gutter (`NSRulerView`)
- [ ] Range-scoped syntax highlighting via `CodeHighlighter`
- [ ] Control: `editor-open <pane-id> <path>`, `editor-save <pane-id>`, `editor-revert <pane-id>`
- [ ] Pane header shows filename + dirty dot
- **Tests:** `EditorDocumentTests` (load/save/revert/dirty/encoding-fallback/CRLF round-trip),
  `AppControlServerTests` additions for the three verbs

### Phase 2 — Comments
- [ ] `EditorComment` model + `EditorCommentStore` (pure, JSON codable, line-anchored)
- [ ] Comment persistence at the location chosen in §8
- [ ] Gutter balloons with counts; click → popover thread; reply; resolve
- [ ] Line-anchor repair on edit (comments shift with inserted/deleted lines above them)
- [ ] Control: `editor-comments <pane-id>`, `editor-comment <pane-id> <line> <text>`,
      `editor-resolve <pane-id> <comment-id>`
- [ ] Broadcast events: `editor.comment.added`, `editor.file.saved`, `editor.file.opened`
- **Tests:** `EditorCommentsTests` — anchor repair under insert/delete/paste, resolve
  idempotency, JSON round-trip, corrupt-file tolerance

### Phase 3 — Editing ergonomics
- [ ] Edit menu: Undo / Redo / Select All / Find / Find Next (app-wide, needs sign-off)
- [ ] ⌘F find, ⌘H replace, ⌘G go-to-line
- [ ] ⌘/ toggle comment, ⌘⌥↑/↓ move line, ⌘⇧D duplicate, ⌘K⌘X delete line
- [ ] Status bar: line count · comment count · language · line endings · encoding · cursor
- [ ] Keyword autocomplete from `CodeHighlighter`'s per-language lists

### Phase 4 — Polish / AI
- [ ] Auto-save (30 s debounce, only when dirty, only when file already has a path)
- [ ] External-change detection → reload prompt
- [ ] Explicit-trigger AI completion: `editor-completions <pane-id> <line> <col>`,
      300 ms timeout, keyword fallback
- [ ] Recent files, ⌘O picker, encoding override

---

## 5. Control protocol

All verbs follow the existing `handleAppRequest` convention: space-split, first token is the
verb, plain-string reply, `error: …` prefix on failure.

| Verb | Args | Returns |
|---|---|---|
| `editor-open` | `<pane-id> <path>` | `ok` \| `error: …` |
| `editor-save` | `<pane-id>` | `ok` \| `error: …` |
| `editor-revert` | `<pane-id>` | `ok` \| `error: …` |
| `editor-new` | `<pane-id> [path] [content]` | `ok` \| `error: …` |
| `editor-comments` | `<pane-id>` | JSON array |
| `editor-comment` | `<pane-id> <line> <text>` | comment id |
| `editor-resolve` | `<pane-id> <comment-id>` | `ok` \| `error: …` |
| `editor-completions` | `<pane-id> <line> <col>` | JSON array (Phase 4) |

Broadcast events on `appControl.broadcast`: `editor.file.opened`, `editor.file.saved`,
`editor.comment.added`, `editor.comment.resolved`.

**Do not forget:** every new verb must also be listed in `HeadlessAppHost.swift:709` and named
in the `default:` usage string at `:713`, or headless callers get a misleading
"unknown command".

---

## 6. Testing strategy

Follow the repo's existing shape: logic lives in pure types with `…ForTesting` accessors on the
AppKit shells (see `UtilityPaneView.swift:233`, `CodeView.swift:1762`).

- `EditorDocumentTests` — pure, no AppKit
- `EditorCommentsTests` — pure, no AppKit
- `EditorPaneTests` — thin, uses `ForTesting` accessors
- `AppControlServerTests` — one case per new verb, including the error paths
- `NavigationTests` — updated `PaneType` expectations

Per project convention, verify with `swift test --filter <SuiteName>`; the full suite is flaky
under load and a full-suite failure is not by itself evidence of a regression.

---

## 7. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Whole-buffer highlight per keystroke | Typing lag on large files | Range-scoped re-highlight + debounce; benchmark against a 5k-line Swift file |
| Comment anchors drift on edit | Comments point at wrong lines — worse than no feature | Anchor-repair tests are the gate for shipping Phase 2 |
| Adding Undo/Redo to the Edit menu | Changes app-wide responder behaviour, could affect terminal panes | Verify `TerminalView` ignores `undo:`; test before/after in a terminal pane |
| Data loss on save | Unacceptable | Atomic write via temp + rename; never truncate in place; refuse to save if the file changed on disk since load |
| Three-enum drift | A future pane kind is added to one enum and not the others | Add a test asserting the three enums stay in lockstep |
| Scope creep into "a real IDE" | Never ships | Phase 1 is the ship gate; Phases 2–4 are separate decisions |

---

## 8. Open decisions — needed before Phase 1

1. **Comment storage location.** `~/.infinitty/comments/<hash>.json` (recommended, no repo
   pollution) vs. `.comments.json` next to the file (shareable via git, but litters repos).
2. **Edit-menu expansion.** Is adding Undo / Redo / Select All / Find to the app-wide Edit menu
   acceptable, or should the editor handle these purely in-pane via `keyDown` interception?
3. **Multi-instance.** Should Editor panes be multi-instance like Chat/Browser (`editor-1`,
   `editor-2`, `allowsMultiple = true`) or a per-window singleton like Files? Recommend
   multi-instance — one file per pane is the natural model.
4. **Files → Editor handoff.** Should double-clicking a file in the Files pane open it in an
   Editor pane instead of the read-only preview? Recommend yes, Phase 2, behind a config flag.
5. **Scope of Phase 1.** Ship MVP editor alone, or hold until comments land? Comments are the
   differentiating feature; the MVP alone is a worse `vim`.
