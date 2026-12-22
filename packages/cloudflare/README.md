# @teopeurt/flowkit-cloudflare

Private workspace package, not available from npm. It uses `@teopeurt/flowkit-core` for definition validation, snapshot hashing and event checks.

Pass the Workers `WorkflowEntrypoint` class, a validated durable definition, a versioned handler registry and its handlers to `createCloudflareWorkflowEntrypoint`. See the [approval example and capability matrix](../../docs/durable-execution.md). Authenticate callers before accepting events. Use the activity ID as the downstream idempotency key: a retry can repeat an external effect.

From the repository root, run `bun install --frozen-lockfile`, `bun run build`, then `bun test packages/cloudflare/test`. The suite uses Miniflare for local execution and controlled checkpoints for replay tests. It does not deploy to Cloudflare or establish hosted event ordering guarantees.
