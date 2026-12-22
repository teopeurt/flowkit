# Flowkit Reference Guide

Flowkit is split into seven reusable packages and one independent consumer demo:

```text
core -> definitions
core -> temporal
core -> tasks
notify
auth
       \-> flowkit-demo (consumer-owned adapters and domain)
```

Read the [package contracts](./package-contracts.md) for public API boundaries,
[definitions in YAML](./definitions-yaml.md) for the definition authoring format,
the [CLI quickstart](./cli-quickstart.md) for a walkthrough, the
[definitions deep dive](./definitions-deep-dive.md) for engine internals, gates,
and [testing and operations](./testing-and-operations.md)
for the disposable stack. The [durable execution guide](./durable-execution.md) contains the
capability matrix, exact API examples, CI gates, migration/recovery rules, and limits. The
[Native Rust durable runtime guide](./durable-execution-rust.md) covers the Rust crates, storage
backends, worker loops and runnable examples.

## Durable execution status

Native PostgreSQL and SQLite gates and local Cloudflare Miniflare coverage exist for the phase-7
integration. The Cloudflare package remains private and unreleased: local emulator evidence is not
hosted-provider verification. The original [runtime contract](./superpowers/specs/2026-12-22-durable-execution.md)
and [execution plan](./superpowers/plans/2026-12-22-durable-execution.md) remain design records.
