# Security Policy

## Reporting a Vulnerability

Because **Zarp** is a terminal emulator that parses untrusted VT/OSC/Kitty escape sequences and spawns local shells, we take security issues seriously — especially:

- Escape-sequence injection or arbitrary command execution via crafted terminal output (OSC, DCS, Kitty Graphics, clipboard, or shell integration scripts).
- Memory safety issues, buffer overflows, or crashes triggered by malformed PTY streams or image payloads.
- Path traversal or unsafe writes in workspace/history persistence (`workspace.json`, `history.tsv`).
- An update that Zarp installs without the signature of the release key (`src/updater.zig`, `src/self_install.zig`).

**Please do not open a public GitHub issue for security vulnerabilities.**

Instead, report them privately via:
- **Email:** `contacto@guijosa.dev` (subject: `[Zarp Security] ...`)
- **GitHub Security Advisories:** if enabled on the repository's **Security → Advisories** tab.

Please include reproduction steps, affected OS/version, and (if possible) a minimal test payload. We aim to acknowledge reports within 48 hours and coordinate a fix before public disclosure.
