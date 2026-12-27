# Agent source adapters

Read `README.md` first. Keep source-specific paths, parsing, token and model mappings, metadata and pricing in `adapter/<agent>/`. Migrate imports directly. Only public exports and packaging entry points belong at the root.

- Stop detection at the first usable file. Share file walks, JSONL and SQLite loaders, logging, pricing lifecycle, dates, rendering and aggregation.
- Cover discovery, parsing, totals and compatibility with Rust fixtures. Keep real-log smoke tests opt-in. Update JSON assertions and table snapshots.
- Follow the root docs rule. Unless scoped out, update README examples, agent guide, cross-links and navigation together. Use `cmux-debug` for terminal UI. Benchmark against main or the previous tag and record JSON parity for the comparison window.
