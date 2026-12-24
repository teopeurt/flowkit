# Task E17 receipt — data/control pool split and TLS policy in the Elixir store

- Worktree /home/appadmin/workspace/flowkit-elixir-plan (detached, pre-existing task-1..16 state untouched; no staging/commits). Toolchain Elixir 1.18.3 / OTP 27, `LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` on every mix command. Two disposable loopback PG16 containers (docker `--rm -d`, trust auth, tmpfs data, under a 28d `timeout` wrapper): `flowkit-e17-pg-plain` (127.0.0.1:32859, ssl off — answers `N` to SSLRequest) and `flowkit-e17-pg-tls` (127.0.0.1:32860, `ssl=on` with the task-8 cert material at /tmp/flowkit-task8-certs — server cert SAN `DNS:localhost` only, copied+`chmod 600` inside the container by the entrypoint command because a host mount keeps host-owned key permissions). Cert material reused unregenerated (present, verified: SAN + issuer + validity). **mix.lock unchanged**: `354e5f42…`, no new dependencies.

## Changed files (GREEN hashes)

| File | sha256 | Change |
|---|---|---|
| `apps/flowkit_store/lib/flowkit_store/repo.ex` | `8660b754…` | adds `FlowkitStore.ControlRepo` (bounded control pool) and `FlowkitStore.Transport` (explicit policy struct, `policy/1,2`, `connection_opts/2`, `redact_url/1`) |
| `apps/flowkit_store/lib/flowkit_store/postgres.ex` | `977ffa52…` | routes `renew_task`, `recover_expired`, `cleanup`, `rollback_to_legacy` through the control repo; `run_tx(repo, fun)`; driver messages redacted via `Transport.redact_url/1` in `map_db` |
| `apps/flowkit_store/config/config.exs` | `44c6fc06…` | declares the explicit default transport policy (`:plaintext`, loopback) |
| `apps/flowkit_store/config/test.exs` | `bde7af3a…` | data repo (12 conns, explicit `ssl: false`) + control repo (2 conns, same URL, `ssl: false`) + `:transport, policy: :plaintext` |
| `apps/flowkit_store/test/test_helper.exs` | `a90d764b…` | starts the configured control repo (harness-only scope extension, required to route control ops in the store suite) |
| `apps/flowkit_store/test/store_test.exs` | `0c9e76f6…` | E17 regressions: pool-split saturation, single-pool fallback, 9 TLS/policy/redaction tests + helpers |
| `apps/flowkit_exec/test/demo/approval_demo.exs` | `c381ff8a…` | demo configures+starts the control repo (`pool_size: 2`) so the split is exercised end-to-end |

Baseline hashes recorded before any edit: store_test.exs `63fef19d…`, repo.ex `0c596e48…`, postgres.ex `84c67be7…`, config/test.exs `72804b3a…`, config/config.exs `ccb42696…` (identical to exec's), approval_demo.exs `b70b3939…`.

## RED (recorded before any implementation edit)

- **RED-1 (pool split)** — after adding the saturation regression (the file's later RED states hash `152ff52d…` and `b2e62d8c…`; the saturation-only state itself was not separately hashed):
  `cd apps/flowkit_store && FLOWKIT_TEST_POSTGRES_URL=…:32859/postgres mix test test/store_test.exs --warnings-as-errors`
  → `26 tests, 1 failure`: **`assert {:ok, renewed} = FlowkitStore.renew_task(store, task, 1_005, 60_000)` failed with `{:error, %FlowkitStore.Error{kind: :contention}}`** after a bounded ~15s queue wait — the single shared pool starves renewals once all data connections are parked (`connection not available because deadline reached while in queue`). Saturation is a fact, not a probe race: each hold signals `{checked_out, i}` from inside its open transaction before the assertions run.
- **RED-2 (TLS policy)** — with the 9 TLS tests added (`store_test.exs` hash `b2e62d8c…`), same command → `35 tests, 10 failures`: 9 TLS tests fail with `** (UndefinedFunctionError) function FlowkitStore.Transport.policy/1 (or policy/2, connection_opts/2, redact_url/1) is undefined (module FlowkitStore.Transport is not available)`, plus RED-1. No transport policy existed.
- **Missing-fixture gate** — same suite without `FLOWKIT_TEST_POSTGRES_TLS_URL` exported → `missing TLS fixture FLOWKIT_TEST_POSTGRES_TLS_URL (nil): disposable TLS PostgreSQL 16 endpoint…; a missing fixture blocks this gate instead of implying proof` → **1 failure (not a skip)**. Same `require_fixture` guard covers CA and other-CA paths.

## Implementation notes

- **Split routing follows configuration** (`FlowkitStore.Postgres.control_pool?/0`, config-presence based): `renew_task` (control transaction incl. its `FOR UPDATE` reads/writes), `recover_expired`, `cleanup` and `rollback_to_legacy` run on `FlowkitStore.ControlRepo` (pool_size 2) when `:flowkit_store, FlowkitStore.ControlRepo` is configured; otherwise they share `FlowkitStore.Repo` — the single-pool behavior stays available for hosts/tests that do not configure the split (this is exactly what the whole `flowkit_exec` suite runs on). Claim paths call `recover_expired` first (control) and then claim on the data pool, as before.
- **TLS policy mapping** mirrors the Rust `TransportPolicy` (`crates/flowkit-postgres/src/lib.rs`, read-only): `:plaintext` → `ssl: false` and refused for non-loopback endpoints through the policy API; `:require` → `ssl: [cacertfile:/cacerts:, verify: :verify_peer]`, never downgrades; `:prefer` probes the PostgreSQL `SSLRequest` (raw `gen_tcp` + code 80877103) and downgrades to plaintext **only** on the server's `N` refusal (documented protocol behavior — Postgrex itself has no sslmode=prefer); CA/hostname verification failures never downgrade. Postgrex 0.23.1 defaults supply the https hostname-check match fun; verified empirically that OTP ssl verifies against the host by default.
- **Redaction**: `Transport.redact_url/1` masks `scheme://user:password@` → `scheme://user:***@` (idempotent, no-URL input unchanged); `postgres.ex map_db` passes driver messages through it.
- **Deterministic driver negatives**: one-shot `DBConnection.Connection.start_link(Postgrex.Protocol, …, backoff_type: :stop)` (a failed connect crashes the connection process with the real typed error; monitored, `trap_exit`). The pool itself retries in the background, which made pool-based probes hang — this probe surfaces `ssl not available`, `Unknown CA`, `hostname_check_failed` and `tcp connect … connection refused` directly.

## GREEN

- E17 tests on the disposable endpoints: **36/36 store_test.exs pass**, including:
  - saturation: all 12 data connections parked → `renew_task` succeeds promptly (lease 61_000 → 61_005 asserted persisted) while a data checkout (`read_run`) waits bounded and fails typed `{:error, %Error{kind: :contention}}` (< 30s);
  - fallback: unconfiguring the split routes control work through the shared pool (store round-trip + `recover_expired`/`cleanup` succeed);
  - TLS: trusted `:require` connects through the real repo + `FlowkitStore.connect` (migrations over TLS) and `pg_stat_ssl` reports `ssl = true`; `:prefer` negotiates TLS (`true`) and falls back to plaintext on the plain endpoint (`false`); `:require` on the plain endpoint fails with `ssl not available` while the policy itself still returns authenticated TLS opts (no downgrade); untrusted CA rejected under both `:require` and `:prefer` (`Unknown CA`); hostname mismatch (IP `127.0.0.1` vs `DNS:localhost` cert) rejected under both (`hostname_check_failed`); plaintext refused for `203.0.113.5` through the policy API with the URL redacted (`***`, no secret); roots validation (missing/empty/invalid PEM rejected); redaction unit + real failed-connect checks.
- Full suites on `flowkit-e17-pg-plain` (127.0.0.1:32859): flowkit_lang **18 tests, 0 failures**; flowkit_store **46 tests, 0 failures** (35 pre-E17 + 11 new); flowkit_exec **97 tests, 0 failures, 4 excluded** (2×2 interop) — identical to the E16 baseline plus the new E17 tests.
- `mix format --check-formatted` clean in all three apps (store_test.exs re-formatted once). `mix credo`: flowkit_lang "found no issues", flowkit_store "found no issues" (the one new `length/1` warning was fixed to a `[|_]` pattern match), flowkit_exec 1 **pre-existing** finding (`durable_parity_test.exs:328` `Enum.filter |> Enum.count`, documented since E12/E14; none of the E17-touched files are flagged).
- Demo: `mix run test/demo/approval_demo.exs` against the plain endpoint → full approval run to `Completed` with exactly one publication, control pool started (`== OK`).
- Dialyzer not run (not part of this task's verify list; CI-only in prior tasks).

## Cleanup
- Both disposable containers stopped and removed at the end: `docker exec … su postgres -c "pg_ctl -D … -m fast stop"` (exit → `--rm` removes); container IDs recorded at start were `3e07dce3…` (plain) and `75403ab6…` (TLS). Nothing else provisioned; no git staging/commits; Rust reference worktree untouched.

## Review minor 1 fix (probe socket leak on the failure path)

- **Inspection (RED by path)**: pre-fix `tls_offered?/1` (`repo.ex` hash `8660b754…`) closed the probe socket only in the `with` success branch; a `send` failure or `recv` timeout fell into the `else _ ->` clause and returned with the socket open — one leaked descriptor per unanswered-endpoint probe.
- **RED regression** (practical, deterministic): a silent TCP endpoint (local listener whose acceptor never answers) makes the probe's `recv` time out. While the probe's owner process is parked and still owns the socket, the peer observes `recv → {:error, :timeout}` — the leak. RED state: store_test.exs `40d9db46…`, repo.ex `8660b754…`; test failed `assert {:error, :closed} = :gen_tcp.recv(accepted, 0, 2_000)` with `right: {:error, :timeout}` (after draining the buffered SSLRequest, which arrives regardless of closure).
- **Fix**: `tls_offered?/1` now wraps send/recv in `try … after :gen_tcp.close(sock) end` (connect failure never owned a socket); `repo.ex` GREEN hash `81436157…`.
- **GREEN**: the focused test passes (peer sees the buffered SSLRequest then `{:error, :closed}` while the owner is parked); full flowkit_store suite **47 tests, 0 failures** on the disposable endpoints (plain 127.0.0.1:32863, TLS 127.0.0.1:32864, `flowkit-e17b-pg-*`), `mix format --check-formatted` clean, `mix credo` no issues. store_test.exs hash unchanged from RED (`40d9db46…` — the regression is kept). Containers stopped and removed via `pg_ctl fast stop` after the run; no git mutations.

## Gaps / retained scope notes

- **Migrations/drop_schema still use the shared data repo**: `FlowkitStore.connect/3` and `drop_schema/1` live in `flowkit_store.ex`, which is outside this task's file scope (`{repo.ex,postgres.ex}`, configs, store_test.exs, approval_demo, mix.lock, receipt). The control-pool feature is otherwise complete; moving migration traffic to the control pool is a two-line follow-up in `flowkit_store.ex`.
- `:prefer` downgrade is implemented at the policy level (protocol probe), not inside Postgrex: a long-running connection does not re-negotiate mid-life. Same-lifetime semantics as the Rust reference (one policy per pool).
- The TLS success test exercises the store via the restarted data repo (`FlowkitStore.connect` + migrations + round-trip over TLS); branch claims/`claim_branch`'s control-pool step is covered indirectly via `recover_expired`/`renew_task`/`rollback_to_legacy` tests on the split.
- `.github/workflows/elixir.yml` does not yet export the TLS fixture envs (`FLOWKIT_TEST_POSTGRES_TLS_URL/_CA/_OTHER_CA`); until it does, CI would fail the TLS gate with the explicit missing-fixture flunk rather than silently skipping it.
