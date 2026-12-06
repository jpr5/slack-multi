# Changelog

## 0.3.0 (Hardening)

Breaking changes:

- Every `channel` argument takes only a conversation ID (`C...`, `G...` or `D...`,
  upper case). Channel names and user IDs are refused.
- `blocked_channels` entries must be conversation IDs. A name, user ID, lower-case
  value, or non-list is now a config error.
- `search` reports `returned` per workspace (matches returned after blocked channels
  are removed). `total` and `blocked_dropped` are gone.
- The config is checked more strictly at start: exactly one token source per
  workspace, no token values anywhere, no YAML tags, and no two workspaces that share
  a name, team ID or domain. A bad config prints one line and exits with status 1.
- Arguments a tool does not declare (for example `reply_broadcast`) are refused, and
  so are `count`/`limit` values that are not integers.

Other changes:

- `search` with `sort: score` interleaves the ranked results of each workspace
  instead of sorting by time.
- `count` and `limit` accept digit strings and whole-number floats; `null` means the
  default.
- `send_message` reports `permalink_error` (still `ok: true`) when the post worked but
  the permalink lookup failed, and reports an error if Slack posted to a blocked
  channel.
- A workspace key that matches more than one workspace is refused.
- Tokens are cached for the life of the process and fetched again once when Slack
  rejects them, so a rotated token is picked up without a restart.
- Token commands time out after 30 seconds. Errors never include command output.
- An empty or relative `XDG_CONFIG_HOME` is ignored. A group- or world-writable
  config file prints a warning.
- A `429` is retried at most once, and only when Slack asks for a wait of 5 seconds
  or less; otherwise it is returned at once as `rate_limited`, so one rate-limited
  workspace cannot stall the server. Slack calls time out after 5 s (connect) and
  15 s (read).
- One workspace failing, for any reason, never fails the others.
- The MCP server answers malformed or oversized (over 1 MiB) requests with JSON-RPC
  errors instead of stopping.
- The manifest no longer asks for `users:read`, and the app is named `slack-multi`.
- The server reports version 0.3.0.

## 0.2.0

- Add `send_message`: post a message or a thread reply as you. A thread reply is
  never broadcast to the channel. Returns the message permalink.
- Add `add_reaction`: add an emoji reaction as you.
- The manifest now asks for `chat:write` and `reactions:write`. Reinstall the app
  in each workspace to get a token with these scopes.

## 0.1.0

- First release: a local stdio MCP server that reads many Slack workspaces at once.
- `search` runs in every workspace in parallel and merges the results by time, each
  tagged with its workspace.
- `read_channel`, `read_thread`, `get_reactions`, and `list_workspaces`.
- Tokens come from an environment variable, a command, or 1Password. The config
  file refuses a token value.
- `blocked_channels` hides channels and DMs from every tool.
