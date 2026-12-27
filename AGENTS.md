# Agent Burn

Read the nearest package instructions in `apps/agent-burn/`, `docs/` or the Rust adapter tree. Use the relevant local skills first. Start with `development`. For runtime use `rust`, `agent-sources`, `testing` and `tdd`. For tooling see `typescript`, `nushell` and `skill-creator`. For investigation use `profile`, `ast-grep`, `reduce-similarities`, `rust-binary-size` or `cmux-debug`. Route docs through `docs`, PRs through `create-pr` and CI repairs through `fix-ci`.

- The CLI exposes only `summary` and `harness`. Keep retired commands and standalone wrappers out of code, tests and docs.
- Initialize the pinned Nix shell via `direnv allow`. Prefer its tools and add repeated needs in `flake.nix`. Edit skills in `.agents/skills`. The shell generates `.claude/skills`.
- Implement runtime in `rust/crates/agent-burn` with small modules, narrow visibility and fixture-backed parser tests. Keep bundled libraries in `devDependencies` unless requested otherwise. In TS use typed literals with `satisfies`, `logger.ts`, static imports and local `.ts` extensions.
- Use `just --list` for tasks. Run `just fmt` where relevant and `just typecheck` or `just test` for changes to behavior, types, packages or anything hooks and CI miss.
- Use US English on GitHub. Prefer small follow-up commits and squash merges. Avoid amending unless requested. Keep changes scoped. Create documentation only when requested.

## Cross-Cutting Flow

For changes that affect user-facing agents, commands, options, report modes,
configuration, JSON output, screenshots, or examples:

1. Implement the runtime/package/docs change in the owning location.
2. Use the `docs` skill to audit documentation impact.
3. Update the root `README.md`, `apps/agent-burn/README.md`, relevant `docs/content/docs/`
   pages, related cross-links, and docs navigation when the user-facing
   surface changed.
4. Skip documentation edits for internal-only refactors, test-only changes, or
   skill maintenance unless they change user-facing behavior.

## Development servers

- Use Portly (`portly ...`) for persistent development servers. Start with `portly status` and reuse healthy in-scope servers.
- For bounded previews, use `portly temp '<command>' --path <folder> --port <port> --timeout 30m`, then `portly wait <id>` for the result. Do not launch unmanaged background servers.
