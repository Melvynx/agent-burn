# Agent Burn website

Read `README.md` and the root development guidance first. Keep landing styles in `src/styles/landing.css`, MDX in `content/docs/`, and assets in `public/`. The build copies the config schema from the CLI. Keep the Lumail-style Linear shell.

- Document only current commands (`summary`, `harness claude`, `harness codex`). Keep retired reports and wrapper binaries out.
- Put the main screenshot after H1, use root-relative paths and descriptive alt text. Link related guides and JSON docs.
- Check with `just docs::dev`, `just docs::build` and `just docs::typecheck`. Cloudflare Workers hosts https://agent-burn.melvynx.dev. `.github/workflows/deploy-website.yaml` deploys it on a push to `main` that changes `docs/`.
