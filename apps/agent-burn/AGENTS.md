# Agent Burn npm package

Keep `src/cli.js` as the launcher for `../../rust/crates/agent-burn`. Preserve npm metadata, the schema artifact, stable `--json` output, `summary` and `harness claude|codex`. Avoid library-style TypeScript exports.

Use `development` for packaging, `typescript` before JS/TS work, `testing` for fixtures and snapshots, and `agent-sources` for log formats and costing. Generate large fixtures via `scripts/generate-large-fixture.nu`.
