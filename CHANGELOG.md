# Changelog

## 1.0.1 (Dec 14, 2026)

- Docker image and automatic releases. Each `v*` tag runs the tests, pushes
  `ghcr.io/jpr5/slack-multi:<version>` and `:latest` (amd64 and arm64), and
  publishes `server.json` to the official MCP Registry, with the image as an OCI
  package. The release stops if the tag, the server version and `server.json`
  disagree. CI runs the tests on Ruby 3.1 and 3.4 and checks that the image answers
  `initialize` and `tools/list`. README has a new Install section.
- New tool `open_conversation(workspace, users)`: opens the DM with one user, or the
  group DM with 2 to 8 users (`conversations.open`), and returns its conversation ID
  and kind (`dm` or `group_dm`). It needs the new user scopes `im:write` (DM) and
  `mpim:write` (group DM), now in `slack-app-manifest.json`; add them and reinstall
  the app to use it. Without them, the `missing_scope` error names the scope to add.
  `kind` comes from Slack's reply, so your own ID plus one other person gives a DM.
  Slack reopens a closed conversation when it is opened, so the blocklist is
  checked first. The hub asks `conversations.info` what each blocked ID is (not
  its prefix: a new group DM can have a `C...` ID), reads the members of each
  blocked DM or group DM, and refuses only when the users given, plus you, are
  exactly those members. Blocked channels, public or private, are ignored here. So
  a blocked DM with one person does not stop a DM with someone else. These reads
  need the new user scopes `im:read` and `mpim:read`, now in
  `slack-app-manifest.json`. If a read fails, every DM (or every group DM) in the
  workspace that lists the blocked ID is refused, and for `missing_scope` the
  error names the scope Slack says is needed. Your own user ID and these lookups
  are kept per workspace until the server restarts.
- With no config file at the default path, the server now starts instead of exiting
  with status 1. It answers `initialize` and `tools/list` as usual, so MCP
  directories (Glama and others) that start it without a config can list its tools.
  The `initialize` result carries `instructions` that name the missing file, say how
  to create it, and say to restart the server afterwards. Each tool call returns a
  tool error that names the missing file and says to restart the server after
  creating it; stderr gets a similar message at start. A file named by
  `SLACK_MULTI_CONFIG` must still exist: if it is missing, the server exits with
  status 1 as before, and the message says the path came from `SLACK_MULTI_CONFIG`.
  A symlink to a missing file, at either path, also exits with status 1
  (`config symlink points to a missing file`). A config file that exists but is
  unreadable or invalid also still stops the server with status 1.

## 1.0.0 (Dec 8, 2026)

First stable release. Published to MCP directories (the official MCP Registry,
Glama, mcp.so). No code change from 0.3.0 except the version the server reports.

## 0.3.0 (Hardening)

Breaking changes:

- Every `channel` argument takes only a conversation ID (`C...`, `G...` or `D...`,
  upper case). Channel names and user IDs are refused.
- `blocked_channels` entries must be conversation IDs. A name, user ID, lower-case
  value, or non-list (including `blocked_channels:` with no value) is now a config
  error.
- A channel in any workspace's `blocked_channels` is blocked through every
  workspace (Slack Connect and shared channels keep one ID).
- `search` reports `returned` per workspace (matches returned after blocked channels
  are removed). `total` and `blocked_dropped` are gone.
- `search` drops a match that does not name its channel by conversation ID, because
  it cannot be checked against `blocked_channels`.
- The config is checked more strictly at start. A bad config prints an error that
  names the file and exits with status 1. Refused:
  - a key, value or comment anywhere in the file that looks like a Slack token (the
    error does not show it);
  - a file with more than one YAML document (only the first would be read);
  - a key that appears twice in the same mapping (YAML keeps only the last one, so a
    second `blocked_channels` would silently replace the first list);
  - YAML tags;
  - an unknown key, at the top level or in a workspace entry, including a null key
    (`~:` or `null:`) (so a misspelled `blocked_channel` is an error);
  - a workspace entry that is not a mapping, or a `name` that is not a string or an
    integer;
  - an empty `workspaces` list;
  - a `team_id` or `domain` that is not a string or an integer;
  - a token spec without exactly one of `env`, `command` or `op`;
  - an `op` value that does not start with `op://`;
  - an `account` that is not a string, has spaces, starts with `-`, or is used
    without `op`;
  - two workspaces that share a name, team ID or domain.
- Tool arguments are checked against the tool's input schema. A mismatch is a
  JSON-RPC `invalid params` error (`-32602`), and nothing is sent to Slack:
  - an argument the tool does not declare (for example `reply_broadcast`);
  - a missing or `null` required argument;
  - a string argument that is not a JSON string (before, an object `text` was
    posted as Ruby text, and a numeric `thread_ts` was rounded);
  - a `sort` or `sort_dir` outside its values (case counts);
  - a `ts` or `thread_ts` that is not a Slack timestamp, and an `oldest` or `latest`
    that is not one or a whole number of seconds (a blank `thread_ts` can no longer
    post at the top level);
  - a `workspaces` value that is not a non-empty list of strings (`[]` used to
    search nothing and return no error);
  - a `count` or `limit` that is not an integer, a digit string or a whole-number
    float.
- A write that fails after the request may have been sent (a read timeout, a reset
  connection) returns `<method>: outcome_unknown (<class>); ...`, which says the
  message may have been posted (or the reaction added) and to check before retrying,
  instead of `network error (<class>)`. A reply to a write that is not a Slack JSON
  object (not JSON, not an object, or no `ok` field, such as an HTTP 5xx page or
  `{"message":"Bad Gateway"}`) is also `outcome_unknown (HTTP <status>)`, not a
  plain error. So is a write that Slack answers with `fatal_error`,
  `internal_error`, `service_unavailable` or `request_timeout`
  (`outcome_unknown (<code>)`), because part of it may have been done.

Other changes:

- `search` with `sort: score` interleaves the ranked results of each workspace
  instead of sorting by time.
- `count` and `limit` also accept digit strings (`"50"`) and whole-number floats
  (`50.0`); `null` means the default. Out-of-range integers are clamped.
- `search` with `sort: null` or `sort_dir: null` uses the defaults (`timestamp`,
  `desc`), so it still returns the newest matches.
- `send_message` reports `permalink_error` (still `ok: true`) when the post worked but
  the permalink lookup failed, and reports an error if Slack posted to a blocked
  channel.
- A workspace key that matches more than one workspace is refused.
- Tokens are cached for the life of the process and fetched again once when Slack
  rejects them, so a rotated token is picked up without a restart. `not_authed` and
  `account_inactive` now count as a rejection too, with `invalid_auth`,
  `token_revoked` and `token_expired`.
- If the source gives back the same rejected token, later rejections of that token
  fail at once for 60 seconds, without running the token source again (no repeated
  password-manager prompts).
- If fetching the token again fails, the error names both causes:
  `<method>: <code>; re-reading the token failed: <token source error>`.
- `Hub#inspect` (and `pp`) no longer shows a token Slack rejected.
- A cached token is returned at once, even while another workspace's token is being
  fetched.
- Token commands time out after 30 seconds. Errors never include command output.
- A `command:` list with one element (a path with a space, or text with shell syntax)
  is run as one program, never through `/bin/sh`. Only the string form uses a shell.
- A token command that cannot be started or read reports
  `<label>: could not run (<errno>)` instead of a network error.
- A token source that returns more than one line, or a value with whitespace or
  control characters, is refused with
  `token source returned more than one line or whitespace`. The value is not shown.
- A Slack `error` value that is not a short snake_case code is reported as
  `unknown_error`, not echoed.
- An empty or relative `XDG_CONFIG_HOME` is ignored. A group- or world-writable
  config file prints a warning.
- A `429` is retried at most once, and only when Slack asks for a wait of 5 seconds
  or less; otherwise it is returned at once as `rate_limited`, so one rate-limited
  workspace cannot stall the server. Slack calls time out after 5 s (connect) and
  15 s (read).
- One workspace failing, for any reason, never fails the others.
- The MCP server answers malformed or oversized (over 1 MiB) requests with JSON-RPC
  errors instead of stopping.
- A request id that is not valid UTF-8 (such as a lone `\udc00` escape) is refused
  with `-32600` and a null id before anything reaches Slack; it no longer ends the
  server. A reply that cannot be encoded becomes an `internal error` reply, and any
  other failure to write one reply is logged; the server reads the next request.
- JSON-RPC batches (protocol 2025-03-26) are handled: an array of requests gets an
  array of replies. A batch of only notifications gets no reply, and an empty batch
  is an `invalid request` error.
- An internal error is returned to the client only as `internal error` (`-32603`).
  Its class and location go to stderr, never its message. An unexpected error inside one
  workspace is returned as `unexpected error (<class>)` and logged to stderr with its
  class and first backtrace lines.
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
