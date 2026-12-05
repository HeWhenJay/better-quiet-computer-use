## Summary

<!-- Describe what this PR changes and why. -->

## Target Platform

- [ ] macOS (`quiet-mac` / `quiet-display` / `quiet-browser` / `gemini-desktop`)
- [ ] Windows 10/11 (`quiet-win` / `quiet-display` / `quiet-browser` / `quiet-cursor`)
- [ ] Cross-platform (`mcp/` / `skills/` / `rules/` / Docs)

## Zero-Intrusion & Safety Checklist

- [ ] Does **not** steal foreground focus, raise background windows, or inject global HID input (`CGEventPost` / `SendInput` / `SetForegroundWindow` / `activate` / `AXRaise`).
- [ ] All subprocesses, IPC calls, and UI queries have explicit hard timeouts (NO-HANG).
- [ ] Verified clean build on target OS (`./scripts/build.sh` on macOS and/or `.\scripts\build.ps1 -Target all` on Windows) and `node --check` on modified `.mjs` files.
- [ ] Verified no local usernames, absolute machine paths, tokens, or secrets are included.
- [ ] Unix scripts & shared files (`.sh`, `.mjs`, `.swift`, `.m`, `.md`, `.json`, `.cs`) use `LF` line endings.
