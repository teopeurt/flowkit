# Task E2 receipt — Strict definition decoding

- Worktree: /home/appadmin/workspace/flowkit-elixir-plan (no commits, no staging). Rust reference read at /home/appadmin/workspace/flowkit-hardening/crates/flowkit-core/src/lib.rs (read-only, untouched).
- Toolchain: distro Elixir 1.18.3 / OTP 27; `export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` before every mix command.

## Changed files

- `apps/flowkit_lang/lib/flowkit_lang/profile.ex` (new): `FlowkitLang.Profile` — profile-aware strict decoder ported 1:1 from `flowkit_core::decode_profile_definition`. Entry `decode/1` (tagged `%{"profile" => "reduced"|"full", "definition" => map}` → `{:ok, %{profile, definition, canonical, hash, pin}} | {:error, %{ok: false, kind, code, path, message}}`), plus `decode_json/1` and legacy `decode_state/1` / `decode_command/1` (FlowState/FlowCommand parity: unknown fields dropped, null/absent collapse, payload preserved verbatim).
- `apps/flowkit_lang/test/profile_test.exs` (new): 14 tests — full kernel-profiles.json replay (accepted + rejected), omitted-vs-null distinct hashes, envelope/precedence errors, explicit precedence counterexamples, legacy wire envelopes (incl. payloadCanonical/payloadHash), no-atom-conversion check, validated-structure shape checks.
- No other files touched; E1 files (`canonical.ex`, `fixtures.ex`, `fixtures_test.exs`, `mix.lock`) unchanged. mix.lock still jason-only.

## RED (before implementation)

- Command: `cd apps/flowkit_lang && mix test` (with LANG exported).
- Failure: `18 tests, 13 failures` — every decoder test failed with `UndefinedFunctionError: function FlowkitLang.Profile.decode/1 (and decode_state/1, decode_command/1) is undefined (module not available)`.
- Test file hash at RED: `sha256:test/profile_test.exs = c6ef13a7950cca66fb6ba1ffcf183ac5ca50fe0fa8b4d30aa637fc7d199caf42` (two purely mechanical test-body corrections — map-access typo and a single-notification binding expectation — were fixed before the implementation existed; fixture expectations were never weakened).

## GREEN (after implementation)

- Command: `cd apps/flowkit_lang && mix test` → `18 tests, 0 failures` (E1's 4 tests still pass; approval pin `sha256:5927d565…4076` unchanged). EXIT=0.
- `mix format --check-formatted` → clean.
- Final hashes: `profile.ex = ef6364925175cc4dd9b36e01356e861feac01ca255270f5aa38ed66c462bcb6a`, `profile_test.exs = 3203c3870ab4441d4d8669f229280f306f4a812c76c37c03ebe0314f58a60a3f`.

## Parent verification (2026-12-23)

- Parent reran `mix test` → 18 tests, 0 failures; `mix format --check-formatted` clean.
- Both hashes independently confirmed.
- The mutation-verifier warning about `test/profile_profile_test.exs` concerns a nonexistent path (a no-op failed patch); the real test file is `test/profile_test.exs` and is present.
- Independent review pending.

## Key behaviors verified (fixtures are the oracle, all 24 kernel-profiles cases)

- All 6 accepted vectors produce canonical bytes and hash byte-identical to `expect.canonical`/`expect.hash` (reduced and full), and all 18 rejected vectors match their expected `kind`/`code`/`path` (fixture count corrected by independent review), including raw-JSON cases: max-safe 9007199254740991 accepted, 9007199254740992/...993 rejected `INVALID_DEFINITION` at `version`, integral decimal `1.0` normalized to integer `1` before hashing.
- All 16 rejected vectors classified exactly as Rust: `malformed/UNKNOWN_FIELD` vs `malformed/INVALID_DEFINITION` vs `unsupported/UNSUPPORTED_PROFILE_FIELD`, with dotted paths.
- Classification order matches Rust: `scan_unknown_fields` → `validate_flow_definition` (full syntax/semantics, both profiles) → `scan_unsupported_reduced` only then.
- Deterministic precedence (serde_json BTreeMap order ported as lexicographic key sort), proven beyond the fixtures: parent-level unknown beats nested unknown (`stages.draft.aaaParentUnknown` over the action's `zzzNestedUnknown`); any unknown field beats a coexisting type-invalid sibling (`stages.draft.aaaUnknown` over `final: "not-a-boolean"`, which alone yields `INVALID_DEFINITION` at `stages.draft.final`); root-level unknown beats stage-level unknown (`unexpectedRoot`).
- Omitted vs explicit-null hash distinctly (full-omitted-optional `a3251f85…` ≠ full-explicit-null `844d6242…`).
- No input string is ever converted to an atom: dynamic keys (stage/action/role/track names, unknown-field names with unicode/symbols) stay binaries; atoms only via fixed whitelist matches (`:human`, `:auto`, `:system`, …).
- Legacy envelopes: `wireEnvelopes.state` decodes with `legacyMarker` dropped; `wireEnvelopes.command` keeps the JSON payload verbatim and its canonical form/hash equal `payloadCanonical`/`payloadHash` (`f0b0551f…`).

## Gaps / notes

- `decode_state`/`decode_command` error codes (`INVALID_STATE`/`INVALID_COMMAND`) are an internal choice; Rust surfaces serde errors there and no fixture pins them (only valid envelopes exist in `wireEnvelopes`).
- Error payloads include `message` and `ok: false` beyond the required `code`/`path`/`kind`; success adds `profile` and both `pin` and `hash` (same value) for Rust parity.
- Independent review of the nested-unknown-vs-invalid-sibling counterexample is embedded as explicit tests (three precedence cases above), satisfying the plan's review item; parent rerun/next-task gate belongs to the orchestrator.
