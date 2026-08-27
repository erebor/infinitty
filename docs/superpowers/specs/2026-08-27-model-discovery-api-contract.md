# Unified model discovery API contract

**Date:** 2026-08-27
**Status:** draft
**Scope:** Server-side contract for provider/model discovery, selection, and override semantics.

## Problem

Today model discovery is split across provider-specific paths:

- `ProviderDiscovery.availability()` answers which providers are present.
- `ACPBridge` already knows how to set a model for OpenCode and Hermes, but the
  selection protocol differs by provider.
- The UI model-picker spec can render models at runtime, but it still needs a
  single contract for server-side discovery and session-scoped selection.

That leaves two gaps:

1. There is no unified runtime endpoint that exposes provider availability,
   model inventory, and current selection in one shape.
2. There is no shared rule for what happens when a session is headless, gateway-
   backed, or missing a provider CLI.

## Grounding in the current code

- `Sources/InfinittyKit/ProviderDiscovery.swift` already exposes provider
  availability and the current configured provider selection.
- `Sources/InfinittyKit/ACPBridge.swift` already stores the live session model
  and can switch models with either `session/set_config_option` or
  `session/set_model` depending on provider.
- `docs/superpowers/specs/2026-07-29-model-picker-discovery-design.md` already
  defines the menu-level runtime discovery UI. This note defines the lower API
  contract that backs it.

## Contract

### `list-models`

Returns a single discovery snapshot for all registered providers.

```json
{
  "providers": [
    {
      "id": "claude",
      "name": "claude",
      "displayName": "Claude",
      "available": true,
      "isDefault": false
    }
  ],
  "models": [
    {
      "providerId": "claude",
      "modelId": "claude-sonnet-5",
      "displayName": "Claude Sonnet 5",
      "capabilities": ["reasoning", "coding"],
      "isDefault": true
    }
  ],
  "overrideCapabilities": {
    "gatewaySupports": ["model", "session"]
  },
  "sessionModel": {
    "provider": "claude",
    "modelId": "claude-sonnet-5"
  }
}
```

Rules:

- No parameters.
- Must not fail the whole call if one provider is unavailable.
- Must return partial discovery if some providers are missing or one provider
  times out.
- `available=false` means the provider is known but cannot be discovered or
  launched in the current environment.
- `isDefault` marks the active configured provider/model pair, not a global
  preference.
- `overrideCapabilities.gatewaySupports` is a hint only. It describes what the
  current gateway/session layer can safely override, not a guarantee that every
  provider model can be switched in place.

### `set-model <provider-id> <model-id> [sessionId]`

Sets the selected model for a provider, optionally scoped to one session.

Rules:

- If `sessionId` is present, selection is session-scoped.
- If `sessionId` is omitted, selection updates the current live app state.
- The command should use the provider-native selection path already present in
  `ACPBridge`:
  - OpenCode → `session/set_config_option`
  - Hermes → `session/set_model`
  - Codex → the existing Codex app-server model-selection path
- If the target provider or model cannot be resolved, return a structured error
  and leave the current selection unchanged.
- If the session is gateway-backed and the gateway does not support the
  requested override, return `ERR_MODEL_OVERRIDE_UNSUPPORTED`.

## Override semantics

### Headless sessions

Headless mode should never turn discovery into a hard failure.

- `list-models` returns whatever each provider can discover locally.
- Providers that cannot be probed return `available=false` and an explanatory
  detail string.
- Session selection remains possible for providers that are already known, but
  the call should surface an error if the provider backend cannot be reached.

### Gateway-backed sessions

Gateway sessions are allowed to override the selected model only when the
gateway bridge says the override is safe.

- The gateway may report a constrained capability set.
- If the requested model is outside that set, the API should reject the change
  with an explicit unsupported-override error.
- A successful override must be reflected in `sessionModel` on the next
  `list-models` call.

### Mixed-provider fallback

When a provider-specific CLI is missing but the model is still reachable through
another supported backend, discovery should still show the provider and mark it
unavailable rather than hiding it.

## Blocking items

- Confirm the canonical model registry shape for each provider source.
- Confirm the current Codex model-listing call and how its response should map
  into the unified schema.
- Confirm whether `overrideCapabilities` should live at the top level or under
  a per-provider entry in the final implementation.

## Test outline

### Unit tests

- `list-models` merges provider availability into one result.
- Partial provider failure still returns discovery for the remaining providers.
- `set-model` dispatches to the correct provider-specific selection mechanism.
- `set-model` returns `ERR_MODEL_OVERRIDE_UNSUPPORTED` for rejected gateway
  overrides.

### Integration tests

- OpenCode discovery returns the session model and current default.
- Hermes discovery returns the live model list and current selection.
- Headless discovery returns partial results instead of failing the whole call.
- Gateway session override updates `sessionModel` when supported and fails
  cleanly when unsupported.

### Regression tests

- Existing provider availability probing remains unchanged.
- Existing `ACPBridge` model selection paths still work for OpenCode and Hermes.
- The UI model picker can consume the unified response without custom parsing
  for each provider.

