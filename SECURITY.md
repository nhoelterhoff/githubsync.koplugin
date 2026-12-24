# Security Policy

## Reporting a vulnerability

If you discover a security vulnerability in `githubsync.koplugin`, please report it responsibly rather than opening a public issue:

- Use [GitHub Private Vulnerability Reporting](https://github.com/nhoelterhoff/githubsync.koplugin/security/advisories/new) on this repository.
- Include steps to reproduce, the affected version, and any relevant logs (with tokens redacted).

We will acknowledge your report and work on a fix before public disclosure.

## Token hygiene and least privilege

`githubsync.koplugin` communicates directly with the GitHub API using a Personal Access Token (PAT) stored in `githubsync_config.lua`. To minimize risk:

1. **Use a fine-grained PAT** rather than a classic token.
2. **Scope repository access** to *only* your single KOReader sync repository.
3. **Grant only the minimum permission**: **Contents: Read and write** (no Actions, Administration, or account-level permissions).
4. **Set an expiration date** and rotate the token periodically.

## Keeping `githubsync_config.lua` private

- Never commit `githubsync_config.lua` to git (it is listed in `.gitignore` and excluded by `scripts/package.sh`).
- Store `githubsync_config.lua` in KOReader's `settings/` folder so it stays separate from plugin files.
- The built-in self-updater never overwrites, reads, or deletes `githubsync_config.lua`, and validates every downloaded `.lua` file with `loadfile()` before swapping it into place.
