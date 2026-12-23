# flowkit_exec

The Elixir FlowKit-Executor runtime: claims, leases, worker pools, supervision,
durable branches and the full FlowDefinition interpreter.

See `docs/elixir-executor.md` in the FlowKit repository.

Note: `flowkit_lang` and `flowkit_store` are path dependencies here, so
`mix hex.build` for this app is only possible once they are published as Hex
packages (or swapped to Hex deps).
