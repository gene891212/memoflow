# AGENTS.md

## Repository role
- A GPL-3.0 community fork of MemoFlow, maintained by gene891212 and based on the last public upstream version. Upstream no longer maintains this repository, so there is nothing to keep in sync with.
- Keep the GPL-3.0 license and the original copyright notices.

## Development
- App root is `memos_flutter_app`; run Flutter commands there. CI uses Flutter `3.41.9` (stable).
- Setup: `flutter pub get`. Build scripts: `pwsh .\tool\build_apk.ps1` (Android), `pwsh .\tool\build_windows.ps1` (Windows).
- CI runs `flutter analyze`, `flutter test test/architecture`, and `flutter test test/data/api`. Run `flutter analyze` and `flutter test` before a push or PR.

## Hard rules
- Never commit secrets: keystores, `key.properties`, signing certificates, provisioning profiles, API keys, or `.env` files.
- API changes (`lib/data/api`, `test/data/api`, request/response models, version compatibility) need explicit user approval first.
- Stage explicit paths only (no `git add .` / `-A`), and check `git diff --cached` before committing.
- Do not push, open a PR, or touch `main` without explicit user confirmation.

## Architecture
- Keep layers pointing downward: no `state -> features`, `application -> features`, or `core -> state|application|features` dependencies. Do not bury shared domain logic in widgets.
- When touching messy areas, leave them no worse; prefer small seam extractions over broad rewrites.
- `test/architecture` guardrails enforce these boundaries and read the phase from `openspec/config.yaml`, so keep that file.
- When a guardrail test fails, fix the code instead. Do not widen allowlists or delete guardrails without asking.

## Working style
- When requirements or API behavior are unclear, ask instead of guessing.
- `openspec/` is optional; use it only when asked or when a design is worth writing down.
- When PowerShell writes Chinese text, use Unicode escapes to avoid encoding damage.
- Commit style: `feat: ...`, `fix: ...`, `chore: ...`. Releases use `v*` tags.

<!-- CODEGRAPH_START -->
## CodeGraph

This repository has a local CodeGraph index. Use it for symbol relationships, call paths, and change impact:

- **MCP tool** (when available): `codegraph_explore` returns relevant source and relationships.
- **Shell**: run `codegraph explore "<symbol names or question>"` from the repository root.
- Dart/Riverpod and `part`-file relationships can be incomplete. Confirm important edges in source; an empty callers result does not prove a symbol is unused.
- Generated Dart files and `memos_flutter_app/third_party/` are excluded. Keep existing architecture checks and API approval rules.
- Telemetry must stay disabled. The project MCP configuration also sets `CODEGRAPH_TELEMETRY=0`.

If `.codegraph/` is missing, run `codegraph init --yes` from the repository root. Use `codegraph sync` after offline edits when querying through the CLI.
<!-- CODEGRAPH_END -->
