# cmuxlite agent notes

Run `python3 scripts/verify-local.py` before committing (enforces Swift 6.0 compat, lints, and fork hygiene).
- Never quit, kill, relaunch, or replace `/Applications/cmux.app` (`com.cmuxterm.app`).
- Use tagged dev builds (`./scripts/reload.sh --tag <tag> --no-global-cli-links`), never bare `xcodebuild`. Drive them via `CMUX_TAG=<tag> scripts/cmux-debug-cli.sh`.
- `cmuxlite` uses `muxinzhe/cmux` only (current release: `0.1.5`).
