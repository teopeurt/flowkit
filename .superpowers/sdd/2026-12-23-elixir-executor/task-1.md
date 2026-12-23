# Task E1 receipt — Bootstrap and conformance harness

- Worktree: /home/appadmin/workspace/flowkit-elixir-plan (detached faa65ae). No commits, no staging.
- Toolchain: mise erlang build failed; installed distro Elixir 1.18.3 / OTP 27 via apt (erlang-dev, erlang-xmerl, erlang-parsetools). LANG=en_US.UTF-8 required for Elixir.
- App: apps/flowkit_lang (Mix, jason 1.4.5).
- Fixtures copied from flowkit-hardening test/conformance/fixtures (portable-approval, kernel-vectors, kernel-profiles, bindings) plus new canonical-vectors.json (canonical encoder oracle; hash vector sha256 computed with sha256sum).
- GREEN: `mix test` 4 tests, 0 failures. `mix format --check-formatted` clean.
- Key assertion: portable-approval canonical pin equals sha256:5927d565…4076, matching the TS/Rust pin.
- Deliberately altered kernel-profile hash expectation is proven different (negative control).
