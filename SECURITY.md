# Security

Warp Command Runner speaks MCP over stdio by default. Optional remote mode (`--http`) binds loopback (`127.0.0.1`) only, uses OAuth 2.1 with a single-use Mac pairing code, and refuses keystroke-routing tools unless explicitly enabled.

## Token and data handling

- Never commit `~/.warp-command-runner/oauth-store.json`, tunnel credentials, or `.env` files.
- Never bind `--http` to `0.0.0.0`. Expose remote access only through an authenticated HTTPS tunnel you control.
- Diagnostics are written to `stderr` only so the `stdout` MCP wire stays clean.

## Reporting a vulnerability

Use GitHub's private advisory form:

https://github.com/M-Pineapple/warp-command-runner/security/advisories/new

Do not open a public issue for a vulnerability.
