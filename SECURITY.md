# Security Policy

## Reporting a vulnerability

If you discover a security vulnerability in `githubsync.koplugin`, please report it responsibly rather than opening a public issue:

- Use [GitHub Private Vulnerability Reporting](https://github.com/nhoelterhoff/githubsync.koplugin/security/advisories/new) on this repository.
- Include steps to reproduce, the affected version, and any relevant logs (with tokens redacted).

We will acknowledge your report and work on a fix before public disclosure.

## Authentication, token hygiene, and least privilege

`githubsync.koplugin` communicates directly with the GitHub API from the e-reader. It supports two authentication methods:

### 1. GitHub App Device Flow (recommended)

- **No `client_secret` on the device:** Uses standard RFC 8628 GitHub App Device Flow (`Sign in with GitHub`) with a scannable QR code and short-lived user verification code.
- **Least-privilege single-repo installation:** When installing the [`koreader-github-sync`](https://github.com/apps/koreader-github-sync) GitHub App, choose **Only select repositories** and select *only* your single KOReader reading repository. The app requests **Contents: Read and write**, read-only repository metadata, and **Repository creation**, which **Create a new library** uses. The plugin only creates private repositories, and only when you tap **Create my library**. The app has no Actions or Administration access.
- **Automatic token refresh:** expiring access tokens are refreshed silently in the background (proactively within 5 minutes of expiry and reactively on HTTP 401). Rotated access and refresh tokens are written to a temporary file first and then swapped into `githubsync_auth.json` inside the plugin folder.
- **Easy revocation:** Use **Tools → GitHub Sync → Settings → Account & repository → Sign out** to delete `githubsync_auth.json` locally. Signing out does not revoke anything on GitHub: to do that, revoke your authorization at [github.com/settings/apps/authorizations](https://github.com/settings/apps/authorizations) and uninstall the app at [github.com/settings/installations](https://github.com/settings/installations).

### 2. Manual Personal Access Token (optional)

If you prefer a manual token stored in `githubsync_config.lua` (which always takes precedence over Device Flow):

1. **Use a fine-grained PAT** rather than a classic token.
2. **Scope repository access** to *only* your single KOReader sync repository.
3. **Grant only the minimum permission**: **Contents: Read and write** (no Actions, Administration, or account-level permissions).
4. **Set an expiration date** and rotate the token periodically.

## Keeping credentials private

- Never commit `githubsync_config.lua` or `githubsync_auth.json` to git (both are listed in `.gitignore` and excluded by `scripts/package.sh`).
- Store `githubsync_config.lua` in KOReader's `settings/` folder so it stays separate from plugin files.
- The built-in self-updater never overwrites, reads, or deletes `githubsync_config.lua` or `githubsync_auth.json`, and validates every downloaded `.lua` file with `loadfile()` before swapping files into place.
- HTTPS certificates are verified against KOReader's CA bundle, including the host name, and redirects from HTTPS to HTTP are refused. Versions up to 0.4.0 did not verify certificates: update, and if you synced over a network you do not trust, sign out and revoke the token.
- `tls_verify = false` in the config turns verification off. It is only meant for recovery, because anyone on the network can then read your token and replace plugin updates.
- The guide books and agent instructions for a new library are downloaded from the public `nhoelterhoff/pagefold` repository without your token.
- The plugin removes the `Authorization` header when an HTTP redirect points to a different host.
