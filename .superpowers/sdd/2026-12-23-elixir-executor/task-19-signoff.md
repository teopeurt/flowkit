# Task E19 signoff receipt — consumer sign-off fixes (closeout E11–E18)

- Worktree /home/appadmin/workspace/flowkit-elixir-plan (pre-existing task-1..18 state untouched; no staging, no commits). Toolchain Elixir 1.18.3 / OTP 27, `LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` on every mix command. Disposable loopback PG16 (docker `--rm -d`, trust auth, tmpfs-default data): `flowkit-t19-pg-plain` 127.0.0.1:32890 (plain) and `flowkit-t19-pg-tls` 127.0.0.1:32891 (`ssl=on` with the unregenerated task-8 cert material at /tmp/flowkit-task8-certs, SAN `DNS:localhost`; TLS URL host `localhost`, verified: ca.crt → `Verify return code: 0`, other-ca.crt → `unable to get local issuer certificate`). `mix.lock` unchanged (`e420ceb6…`), no new dependencies.

## Changed files (GREEN hashes)

| File | sha256 | Change |
|---|---|---|
| `apps/flowkit_exec/lib/flowkit_exec/branch.ex` | `cc78acc2…` (was `5c4b03e5…`) | `fan_out` gains an optional `:overlay` opt (`(run) -> run`): applied to the run before validation and re-applied to every CAS retry's fresh re-read inside `fan_out_loop` — a conflict retry no longer discards the interpreter state |
| `apps/flowkit_exec/lib/flowkit_exec/recovery.ex` | `da9cfa69…` (was `3ffd45b0…`) | `launch_plan` folds the persistence upgrade, the post-plan kernel state (`embed_kernel_state`) and the `Running` status into the fan-out commit via `kernel_launch_overlay`; the redundant second `commit_kernel` after a successful fan-out is removed — the whole launch is one commit covered by fan-out's bounded conflict retry |
| `apps/flowkit_exec/lib/flowkit_exec/service/handler.ex` | `24118130…` (was `e9f9ddcc…`) | `@spec raise_rpc(Error.t() \| term()) :: no_return()` on the raise-only helper — honest return type, no broad ignore |
| `apps/flowkit_exec/test/durable_branch_parity_test.exs` | `6cf25e9a…` (RED state `e0001743…`; pre-task `7eb6040e…`) | two launch-atomicity regressions (below) |
| `apps/flowkit_exec/test/durable_parity_test.exs` | `b5d64a3d…` (was `dc815afc…`) | `Enum.filter |> Enum.count` → `Enum.count/2` (Credo) |
| `.github/workflows/elixir.yml` | `aa868cb9…` (was `a8336093…`) | exports `FLOWKIT_TEST_POSTGRES_TLS_URL/_CA/_OTHER_CA` alongside the plain URL for every app's test run; the Test step provisions the TLS fixtures on the runner (openssl CA/server/other-CA, disposable `postgres:16` with `ssl=on`, cert for `DNS:localhost`, stopped before the step exits). Pinned actions unchanged, no new actions, no hosted-run claim |

## RED (recorded before any implementation edit; pre-fix lib hashes `3ffd45b0…`/`5c4b03e5…`/`e9f9ddcc…`, baseline test/workflow hashes `7eb6040e…`/`dc815afc…`/`a8336093…`)

- **RED-1 (launch atomicity)** — new regression at `durable_branch_parity_test.exs:129` ("a concurrent run advance between the interpreter read and the fan-out commits the plan and the kernel state in one commit"): a concurrent writer (real `Runtime.commit_run` revision bump, injected at the `kernel.plan` handler, which runs inside the launch window between the pump's read and the fan-out commit) forces a commit conflict during fan-out. Pre-fix: `mix test test/durable_branch_parity_test.exs:129` → **1 failure, exit 2** — `{:error, %FlowkitStore.Error{kind: :unsupported_capability, feature: "branch-execution", path: "persistence.execution.branchExecution", reason: "Branch execution requires a native v2 run with branch execution enabled."}}`: the conflict retry re-read `fresh` and discarded the overlay, so the retry validated a run whose persistence was still nil and failed with the branch-execution capability error (never reaching the plan commit).
- **RED-1b (second-commit claim race, documented honestly)** — regression at `durable_branch_parity_test.exs:216` (racer task claims and settles the first branch as soon as the plan is visible, 25 iterations): **green pre-fix (0/25) and also green at a 120-iteration probe**. The old second `commit_kernel`'s conflict window is sub-millisecond (one canonical fingerprint + one store commit) while the racer needs ~3 store round-trips after seeing the plan, so the race is not reliably reachable from the black box. The race is closed structurally: the second commit no longer exists (the launch is one commit inside fan-out's bounded retry), and every post-plan run-advancing writer (`Branch.complete`, `consume_cancelled`, the join decision in `commit_join/rejoin`) already retries CAS conflicts by re-reading. The regression stays as the property guard (kernel state, exactly-once join, no duplicate rows under a concurrent claim racing the launch).
- **RED-2 (Dialyzer)** — `cd apps/flowkit_exec && mix dialyzer` → exit status 2 (`Halting VM with exit status 2`), `Total errors: 1`: `lib/flowkit_exec/service/handler.ex:266:8:no_return — Function raise_rpc/1 has no local return.`
- **RED-3 (TLS CI gate)** — `cd apps/flowkit_store && mix test test/store_test.exs --only tls` with the workflow's env (only `FLOWKIT_TEST_POSTGRES_URL` exported, TLS vars unset) → **exit 2, 37 tests, 7 failures** (all 7 `@tag :tls` tests), each with the deliberate fail-closed flunk `missing TLS fixture FLOWKIT_TEST_POSTGRES_TLS_URL/_CA/_OTHER_CA (nil): … a missing fixture blocks this gate instead of implying proof`. Inspection of `.github/workflows/elixir.yml` confirmed only `FLOWKIT_TEST_POSTGRES_URL` was exported (matches the pending item recorded in the task-17 receipt).
- **RED-4 (Credo)** — `cd apps/flowkit_exec && mix credo` → **exit 8**: `↗ Enum.count/2 is more efficient than Enum.filter/2 |> Enum.count/1 — test/durable_parity_test.exs:328:17` (1 finding, no others).

## GREEN

- **Regressions (finding 1)**: `mix test test/durable_branch_parity_test.exs:129 test/durable_branch_parity_test.exs:216` → **2 tests, 0 failures**. The conflict regression asserts: launch succeeds with no capability error; the committed run carries the plan (1 `branch_plans` row, 2 `branch_tasks` rows, 0 joins) AND the post-plan kernel state in the same snapshot (phase `orchestration`, orchestration job phase `tasks` — no stale `:plan` — every planned task recorded running); exactly one `BRANCH_PLAN_RECORDED` history entry (no duplicate plan/tasks from the retry); then the run completes through the join with parity (`assert_kernel_parity`) and exactly one join row. The claim-race regression (25 iterations, racer claim+settle racing the launch) asserts every iteration completes with the parent's kernel state intact, exactly one plan/task-per-branch/join row per run, `["t1","t2"]` recorded once, and parity.
- **Full suites** (`mix test --warnings-as-errors`): flowkit_lang **18 tests, 0 failures**; flowkit_store **47 tests, 0 failures** (all 7 TLS tests pass with real fixtures; the `ssl not available` negative control logs as designed); flowkit_exec **110 tests, 0 failures, 4 excluded** (was 108 + the 2 new regressions; interop still excluded by tag).
- **Credo**: `mix credo` exit 0 in all three apps (flowkit_exec: "found no issues" — the RED finding is fixed by `Enum.count/2`; no remaining findings, nothing to document as pre-existing).
- **Dialyzer**: `Total errors: 0` in all three apps (flowkit_exec "done (passed successfully)" — the `raise_rpc/1` no_return is resolved by the honest `no_return()` spec, no ignore added).
- **Format**: `mix format --check-formatted` clean in all three apps.
- **CI recipe proven locally**: the exact provisioning block of the workflow was executed against a scratch dir — generated certs, `docker run` TLS `postgres:16` (127.0.0.1:32892), then the full `flowkit_store` suite passed (37 tests, 0 failures) with the recipe-generated `ca.crt`/`other-ca.crt`. The workflow keeps only the three pre-pinned actions; TLS fixtures are provisioned in-step on the runner (no hosted-run claim; the interop note is unchanged).

## Gaps / notes

- The launch-window second-commit race (RED-1b) is argued structurally plus guarded by the race regression, not proven red by a recorded failure: the window is not deterministically reachable black-box (120-iteration probe stayed green pre-fix). The deterministic red for the finding is the conflict-retry overlay discard (RED-1).
- CI itself was not executed (no hosted runs in scope); the workflow's provisioning block was proven by the local replica above.
- `mix.lock` untouched; no CHANGELOG entry (out of the declared file scope).

## Task E20 (stale-kernel-base guard) — appended 2026-12-23

Guard against concurrent kernel-state writers across the E13 launch window: the fan-out CAS retry re-applies the launch overlay, so without a guard the stale pre-plan interpreter state replaced a kernel state advanced by a concurrent `Runtime.update`/tick writer (dropping the accepted command or transition and recomputing intent counts from stale events).

- Worktree unchanged (no staging, no commits; task-1..19 state untouched). Same toolchain (Elixir 1.18.3 / OTP 27, `LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8` on every mix command). Disposable loopback PG16 pair via docker `--rm -d` under `timeout` (self-cleaning): `flowkit-t20-pg-plain` 127.0.0.1:32894 (trust auth) and `flowkit-t20-pg-tls` 127.0.0.1:32895 (`ssl=on`, unregenerated task-8 cert material at /tmp/flowkit-task8-certs, SAN `DNS:localhost`; TLS URL host `localhost`, verified `openssl s_client -CAfile ca.crt` → `Verify return code: 0`, copying the certs in-container + `chown postgres` per the CI recipe). `mix.lock` untouched.

### Changed files (GREEN hashes)

| File | sha256 | Change |
|---|---|---|
| `apps/flowkit_exec/lib/flowkit_exec/branch.ex` | `9e18b0b0…` (was `cc78acc2…`) | `fan_out_loop` applies the overlay inside the `with` chain (`{:ok, run} <- launch_overlay(opts, run)`); an overlay may now refuse an apply with `{:error, error}`, which propagates without fan-out's revision-conflict retry (that clause still catches only `kind: :conflict`); `launch_overlay` normalizes `run \| {:error, error}`; `:overlay` doc updated |
| `apps/flowkit_exec/lib/flowkit_exec/recovery.ex` | `dca1757a…` (was `da9cfa69…`) | `kernel_launch_overlay(runtime, engine, run)` pins the planned base kernel state (the committed snapshot the interpreter advanced from); on every apply, a fresh run whose committed `projections.kernelState` no longer equals that base returns `{:error, %Error{kind: :stale_kernel_base}}` instead of overwriting; `launch_plan` catches it and re-parks from fresh — branches live or terminal → `{:ok, fresh}` (supersession owns it legally), else one `kernel_step` from fresh (pending commands apply; the park re-runs the plan activity), bounded by `@max_launch_restarts` (4) and fail-closed with the typed diagnostic past the bound; `kernel_step`/`park_kernel`/`launch_plan` thread `launch_restarts` |
| `apps/flowkit_exec/test/durable_branch_parity_test.exs` | `244f9dc1…` (was `6cf25e9a…`) | two regressions (below) |

`flowkit_exec/lib/flowkit_exec/flow_definition.ex` (`6bbab1ce…`) was temporarily instrumented during diagnosis and reverted to its exact prior content; no other files changed.

### RED (recorded before any implementation edit; pre-fix lib hashes exactly `da9cfa69…` / `cc78acc2…`)

- **Initial recording** — regression "a kernel update committed inside the plan activity is never overwritten by the launch overlay" + control added at test hash `cbceca41…`; `mix test test/durable_branch_parity_test.exs --only launch_update` → **1 failure (regression), exit 2**: `{:error, %FlowkitStore.Error{kind: :invalid_definition, message: "a branch plan is already active for this run"}}` from `Runtime.start_kernel` — the conflict retry re-read `fresh` (the update's own launch had committed the epoch-1 plan), the stale overlay re-embedded the pre-update interpreter state, and validation tripped on the active plan.
- **Re-verified with the shipped test** — lib reverted byte-exact to `da9cfa69…`/`cc78acc2…`, test hash `fc0679a8…` (the shipped test before `mix format` reflowed two capture lines; shipped `244f9dc1…`): same failure, control green (1 failure / 11 tests).

### GREEN

- **Regression**: the plan activity issues a real `Runtime.update` (`op "plan-revisit"`, origin `"human"`, action `revisit`) from inside the launch window. The update's own pump accepts the command (rev 1), applies the re-entry (epoch 1), and its own launch fans out the epoch-1 plan (rev 6) — the plan activity legitimately runs twice (`Recorder.calls == [0, 1]`); the replayed invocation returns the plan without re-issuing the accepted update. The outer launch's first fan-out CAS conflicts; on the retry the guard refuses (fresh epoch 1 ≠ planned base epoch 0), the launch aborts with `:stale_kernel_base` and re-parks from fresh (branches live → `{:ok, fresh}`). Assertions: `start_kernel` returns `{:ok, …}` with `entryEpoch == 1`, the `plan-revisit` transition event present at start and after completion (`never silently overwritten`), exactly one `branch_plans` row with `entry_epoch == 1` (the aborted epoch-0 launch persisted nothing), the epoch-1 step result completed, 1 plan / 2 branch_tasks / 1 join rows, branch tasks `["t1","t2"]` once, run `Completed`.
- **Control**: no concurrent update — the launch commits the planned kernel state normally: plan row `entry_epoch == 0`, run completes, `assert_kernel_parity` against the TypeScript fixture.
- **Non-kernel advances keep the revision-conflict retry**: the existing "a concurrent run advance … in one commit" regression (a `Runtime.commit_run` revision bump that leaves `kernelState` unchanged) stays green — the guard only trips on a kernel-state change, and the whole `durable_branch_parity_test.exs` file passes (11 tests, 0 failures).
- **Full suites** (`mix test --warnings-as-errors`): flowkit_lang **18 tests, 0 failures**; flowkit_store **47 tests, 0 failures** (all 7 TLS tests pass with the real fixtures); flowkit_exec **112 tests, 0 failures, 4 excluded** (110 + the 2 new regressions; `:interop` still excluded by tag).
- **Format**: `mix format --check-formatted` exit 0 in all three apps. **Credo**: exit 0 in all three apps (one finding during development — parenthesized `if` condition in the overlay — fixed; final state clean). **Dialyzer**: exit 0 in all three apps.

### Gaps / notes

- The relaunch's *advance* arm (fresh mid-entry with no branches and not terminal) is not deterministically reachable black-box in a single-process test: the concurrent writer's own pump always completes before the loser's retry reads fresh, leaving the plan live, so the regression exercises the branches-shortcut arm; the advance arm is bounded fail-closed (`@max_launch_restarts`), same honesty pattern as the E19 RED-1b note.
- `:stale_kernel_base` is an executor-side diagnostic kind, documented at its constructor as local to the E13 kernel bridge (the store taxonomy mirrors the Rust `RuntimeError` variants); `service/handler.ex` maps unknown kinds to `:internal` — the kind only escapes to callers past the restart bound.
- The regression's plan activity is at-least-once by design; its re-run must not re-issue the update (re-issuing would recurse the re-entrant pump — the test documents this in the handler).
- CI itself was not executed (no hosted runs in scope); `mix.lock` untouched; no CHANGELOG entry (outside the declared file scope).

### Container cleanup

`flowkit-t20-pg-plain` (127.0.0.1:32894) and `flowkit-t20-pg-tls` (127.0.0.1:32895) stopped via in-container `pg_ctl -m fast stop`; both were `--rm` under `timeout`, so nothing remains (`docker ps -a --filter name=flowkit-t20` empty). No git staging/commits; task-8 cert material reused unregenerated.

## Container cleanup

`flowkit-t19-pg-plain` (id `6933087b…`, 127.0.0.1:32890) and `flowkit-t19-pg-tls` (id `baeba06b…`, 127.0.0.1:32891) stopped via in-container `pg_ctl -m fast stop` (fallback: `docker rm -f`); the probe container `flowkit-t19-pg-ci-tls` was already removed. Nothing else provisioned; no git staging/commits; task-8 cert material at /tmp/flowkit-task8-certs reused unregenerated.
