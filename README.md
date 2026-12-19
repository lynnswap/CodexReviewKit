# CodexReviewKit

CodexReviewMonitor runs Codex reviews on your Mac. Start a review from Codex or
Claude Code through MCP and read its findings in the app. You'll need macOS 26
or newer and the Codex CLI.

## Quick start

1. Download the signed and notarized DMG from the
   [latest release](https://github.com/lynnswap/CodexReviewKit/releases/latest).
   Open the DMG, drag `CodexReviewMonitor.app` to Applications, and launch it.
2. Sign in with ChatGPT, or choose **Sign in another way** to use an API key.
   ReviewMonitor uses `~/.codex_review` as its default Codex home.
3. Configure a client that supports MCP `2026-07-28`. Generate a separate
   review key for each registration. Anyone with the same key can read and
   cancel its live jobs. Keep the key private.

   **Codex CLI**

   Run `uuidgen` and replace `<UUID>` below with its output. Merge these
   settings into `~/.codex/config.toml`. If you already registered the URL,
   update the existing entry. Codex CLI 0.178.0 needs the feature flag.

   ```toml
   [features]
   mcp_2026_07_28 = true

   [mcp_servers.codex_review]
   url = "http://localhost:9417/mcp"
   http_headers = { Authorization = "Bearer <UUID>" }
   startup_timeout_sec = 1200.0
   tool_timeout_sec = 1200.0
   ```

   **Claude Code**

   If you registered the old URL, remove the existing entry with
   `claude mcp remove codex_review` first.

   ```bash
   claude mcp add --transport http codex_review http://localhost:9417/mcp \
     --header "Authorization: Bearer $(uuidgen)"
   ```

4. Restart the client, keep ReviewMonitor running, and ask for a review.
   If a connection drops, use `review_list` with the same registration to
   find the job and `review_await` to continue waiting. If the app restarted
   and the job reports `previousProcessExit`, start a new review.

## Update Codex

ReviewMonitor checks for updates at launch and every eight hours. To check
manually, open **Settings → Updates → Check for Updates**.

Choose **Update** in the sidebar. If reviews are running, choose **Update After
Reviews** to finish them first or **Stop Reviews and Update** to cancel them.
New requests stay queued and resume when Codex restarts. If it fails to
restart, choose **Retry** to resume without reinstalling.

If you update Codex outside the app, ReviewMonitor checks for a replacement
executable before the next review. It lets active reviews finish before
switching to the new executable. If that executable fails to start, you
can retry or install a newer version when one is available. If an external
installer is still replacing the launcher, choose **Retry** once it finishes
to resume the queued reviews.

Automatic installation supports the stable Homebrew cask and standalone
installations selected through their stable launcher. For other installations,
follow the manual update instructions in the app.

## Build from source

Run this command from the repository root to create a local DMG in `dist/`.
[Build requirements](Docs/releases.md#local-builds)

```bash
python3 scripts/build_review_monitor.py
```

## Documentation

- [Architecture](Docs/architecture.md)
- [MCP reference](Docs/mcp.md)
- [Release and build guide](Docs/releases.md)
