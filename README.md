# slack-multi

A small local MCP server (stdio) that reads **all of your Slack workspaces at once**.
One `search` call fans out to every workspace you configure and tags each result with
the workspace it came from.

It acts as you. It uses your own user token in each workspace, so it sees what you can
see, and a message it posts appears under your name. It can post a message, add a
reaction, and open a DM or group DM in one workspace at a time. It has no tools that
edit, delete, or schedule anything in Slack.

## Quick start

1. Install the Docker image, or Ruby 3.1 or newer and a clone of this repository
   ([Install](#install)).
2. In each workspace, create a Slack app from the manifest and copy its user token
   ([Create the Slack app](#create-the-slack-app-once-per-workspace)).
3. Store each token in the macOS Keychain, 1Password, or an environment variable.
4. Write `~/.config/slack-multi/workspaces.yml` that points at those tokens
   ([Configure](#configure)).
5. Register the server with your MCP client ([Register with Claude Code](#register-with-claude-code)).
6. Ask your client to call `list_workspaces`. Each workspace must show `ok: true`.

## Install

Two ways to run the server: the Docker image, or Ruby and a clone of this repository.

### Docker

The image is `ghcr.io/jpr5/slack-multi` (amd64 and arm64), tagged with each release
version and `latest`. It holds no config and no token. Mount your config directory
(see [Configure](#configure)) and pass each token as an environment variable:

```sh
docker run -i --rm \
    -v "$HOME/.config/slack-multi:/home/app/.config/slack-multi:ro" \
    -e SLACK_TOKEN_WORK \
    ghcr.io/jpr5/slack-multi:latest
```

In the container, use only `env:` token sources. A `command:` or `op:` source runs
inside the container, which has no macOS Keychain and no 1Password CLI. Add one `-e`
for each variable your config names.

Register it with Claude Code:

```sh
claude mcp add --scope user slack-multi -- docker run -i --rm \
    -v "$HOME/.config/slack-multi:/home/app/.config/slack-multi:ro" \
    -e SLACK_TOKEN_WORK \
    ghcr.io/jpr5/slack-multi:latest
```

Or in a project `.mcp.json`:

```json
{
  "mcpServers": {
    "slack-multi": {
      "command": "docker",
      "args": [
        "run", "-i", "--rm",
        "-v", "/Users/you/.config/slack-multi:/home/app/.config/slack-multi:ro",
        "-e", "SLACK_TOKEN_WORK",
        "ghcr.io/jpr5/slack-multi:latest"
      ]
    }
  }
}
```

`-e SLACK_TOKEN_WORK` passes the variable from the environment that starts Docker.
Without a config file the server still starts, answers `initialize` and
`tools/list`, and returns an error for each tool call.

### Ruby

Install Ruby 3.1 or newer, clone this repository, and register
`bin/slack-multi-mcp` (see [Register with Claude Code](#register-with-claude-code)).

## Why

A Slack sign-in (and an OAuth token) covers one workspace. The only exception is an
Enterprise Grid org, where one token can span the org's workspaces. If you belong to
several ordinary workspaces (work, a side project, a community), every Slack
connector you add reaches one of them, and you have to search each one separately.

slack-multi holds one user token per workspace and runs each call against all of them
in parallel. If one workspace fails (missing or revoked token, Slack error, network
error, rate limit), that workspace returns an error entry in the result; the others
still answer. A call fails as a whole only when every workspace it ran in failed.

## Tools

| Tool | What it does | Slack method |
|------|--------------|--------------|
| `search(query, count?, sort?, sort_dir?, workspaces?)` | Search every workspace (or a subset). Slack search modifiers pass through unchanged: `in:`, `from:`, `before:`/`after:YYYY-MM-DD`, `has:`, `is:thread`, `"phrase"`, `-word`. Results are tagged with `workspace` and merged: by time (`sort: timestamp`, the default, newest first unless `sort_dir: asc`), or with `sort: score` by relevance, taking each workspace's best match, then each one's second best, and so on (scores do not compare across workspaces). `count` is per workspace. | `search.messages` |
| `read_channel(workspace, channel, oldest?, latest?, limit?)` | Messages in one channel or DM. | `conversations.history` |
| `read_thread(workspace, channel, ts, oldest?, limit?)` | A thread's parent and replies. | `conversations.replies` |
| `get_reactions(workspace, channel, ts)` | Reactions on one message. | `reactions.get` |
| `send_message(workspace, channel, text, thread_ts?)` | Post a message as you. With `thread_ts` it replies in that thread and never broadcasts the reply to the channel. Returns `channel`, `ts`, and `permalink`. If the post succeeds but the permalink lookup fails, the result is still `ok: true` and carries `permalink_error` instead of `permalink`: the message was posted, so do not send it again. | `chat.postMessage`, `chat.getPermalink` |
| `add_reaction(workspace, channel, ts, emoji)` | Add a reaction as you. `emoji` is the name without colons, for example `white_check_mark`. | `reactions.add` |
| `open_conversation(workspace, users)` | Open the DM with one user, or the group DM with 2 to 8 users, as you. If it already exists, Slack returns the existing one. Returns `channel` (the conversation ID, to pass to `send_message` or `read_channel`), `kind` (`dm` or `group_dm`) and `users`. Without the scope it needs (`im:write` for a DM, `mpim:write` for a group DM), the error names that scope. It refuses a DM or group DM that `blocked_channels` lists: before it opens anything, it asks Slack what each blocked ID is, reads the members of each blocked DM or group DM (`im:read`, `mpim:read`), and refuses when the users given, plus you, are exactly those members. Blocked channels are ignored. If it cannot read a blocked ID, it refuses every DM (or every group DM) in that workspace, and the error names the scope Slack says is needed. | `conversations.open` (`conversations.info`, `conversations.members` and `auth.test` for the blocklist check) |
| `list_workspaces()` | Configured workspaces and whether each token works. | `auth.test` |

### Arguments

- `workspace` accepts the configured name, the team ID, or the domain (case and
  surrounding spaces are ignored). A value that matches more than one workspace is
  refused.
- `channel` accepts only a conversation ID: `C...` (channel), `G...` (private channel
  or group DM) or `D...` (DM), in upper case. Channel names such as `#general` or
  `general` and user IDs such as `U...` are refused, because Slack would resolve them
  itself and a blocked channel or DM could then be reached under another name. Get
  IDs from `search` results (`channel_id`) or from the channel's details in Slack;
  for a DM or group DM, `open_conversation` returns the ID.
- `users` (for `open_conversation`) must be a list of 1 to 8 user IDs, `U...` or
  `W...`, in upper case. One other person opens a DM, two to eight open a group DM
  (your own ID may be listed; Slack adds you anyway). Duplicates are removed after
  the count is checked. An empty list is an `invalid params` error. More than 8 IDs
  (duplicates count), or a value that is not a user ID (a name, `@handle` or channel
  ID), is a tool error.
  Nothing is sent to Slack in either case.
- `count` and `limit` take an integer, a string of digits (`"50"`), or a whole-number
  float (`50.0`). `null` or no value gives the default. Out-of-range values are
  clamped: `count` to 1-100 (default 20), `limit` to 1-200 (default 50 for
  `read_channel`, 100 for `read_thread`). Any other value is refused.
- Every other argument must have the type the tool declares. A string argument
  (`query`, `workspace`, `channel`, `text`, `emoji` and so on) must be a JSON string;
  a number, list or object is refused, never converted.
- `sort` must be exactly `timestamp` or `score`, and `sort_dir` exactly `desc` or
  `asc` (case counts).
- `ts` and `thread_ts` must be Slack message timestamps such as `"1712345678.000100"`.
  `oldest` and `latest` may also be whole seconds (`"0"`). A blank `thread_ts` is
  refused, so a thread reply can never become a top-level post.
- `workspaces` (for `search`) must be a non-empty list of strings. Leave it out to
  search every workspace.
- A required argument that is missing or `null` is refused. A `null` optional
  argument means "not given".
- An argument that the tool does not declare is refused, so a misspelled name is
  not silently dropped. For example, `send_message` refuses `reply_broadcast`.
- All of these refusals are JSON-RPC `invalid params` errors (code `-32602`), and
  nothing is sent to Slack. A value of the right type that the tool cannot use (an
  unknown or ambiguous workspace, a channel that is not a conversation ID or is
  blocked, a blank `query` or `text`) gives a tool result with `isError: true` and
  a text that starts with `error:`.

A search result looks like this (message text shortened):

```json
{
  "query": "launch after:2026-11-25",
  "workspaces": [
    { "workspace": "work", "ok": true, "returned": 20 },
    { "workspace": "side-project", "ok": true, "returned": 3 },
    { "workspace": "club", "ok": false, "error": "search.messages: token_revoked" }
  ],
  "matches": [
    { "workspace": "side-project", "channel_id": "C...", "channel_name": "general",
      "ts": "1796500000.000100", "username": "sam", "text": "...", "permalink": "https://..." }
  ]
}
```

`returned` is the number of matches returned from that workspace after blocked
channels are removed. A match that does not name its channel by conversation ID is
also removed, because it cannot be checked against `blocked_channels`. Slack's own
`total` is not passed on: it counts matches in blocked channels too. So `returned`
can be lower than `count` even when Slack has more matches.

## Requirements

- Ruby 3.1 or newer. The server uses only the standard library. The tests use
  `minitest` and `rake`, which ship with standard Ruby installs as bundled gems
  (`gem install minitest rake` if yours lacks them).
- One Slack app installed in each workspace (below).

## Create the Slack app (once per workspace)

Use the included manifest, [`slack-app-manifest.json`](slack-app-manifest.json). It asks
for these **user** scopes only:

| Scope | Used for |
|-------|----------|
| `search:read` | `search` |
| `channels:history` | public channels |
| `groups:history` | private channels |
| `im:history` | DMs |
| `mpim:history` | group DMs |
| `im:read` | `open_conversation`: who a blocked DM is with |
| `mpim:read` | `open_conversation`: who is in a blocked group DM |
| `reactions:read` | `get_reactions` |
| `chat:write` | `send_message` |
| `reactions:write` | `add_reaction` |
| `im:write` | `open_conversation` with one user (a DM) |
| `mpim:write` | `open_conversation` with 2 to 8 users (a group DM) |

The four write scopes are needed only for `send_message`, `add_reaction` and
`open_conversation`; `im:read` and `mpim:read` only for `open_conversation` when
`blocked_channels` lists a DM or group DM. If you installed the app before they were added, add them under
**OAuth & Permissions** (or update the manifest) and reinstall the app to get a token
that carries them. Without them those tools return `missing_scope` (for
`open_conversation`, the error names the scope to add); the read tools still work.

For each workspace:

1. Open <https://api.slack.com/apps> while signed in to that workspace.
2. Click **Create New App**, then **From a manifest** (it may be labeled **Paste a manifest**).
3. Pick the workspace, paste the manifest, then click **Next** and **Create**.
4. Click **Install to Workspace** and **Allow**.
5. Open **OAuth & Permissions** and copy the **User OAuth Token** (it starts with `xoxp-`).
6. Store the token somewhere safe: a password manager, the macOS Keychain, or an
   environment variable. Do not put it in the config file.

The redirect URL in the manifest is never used by this flow. Slack wants one to be
present. If a workspace admin must approve apps, step 4 sends them a request instead.

## Configure

Copy [`workspaces.example.yml`](workspaces.example.yml) to
`~/.config/slack-multi/workspaces.yml` (or `$XDG_CONFIG_HOME/slack-multi/workspaces.yml`,
or set `SLACK_MULTI_CONFIG` to another path). The file says where each token comes
from. It never holds a token value, and the loader refuses one.

An example with two workspaces:

```yaml
workspaces:
  - name: acme                 # the value you pass as `workspace`
    team_id: T00000000         # optional; also accepted as `workspace`
    domain: acme               # optional; acme.slack.com
    token:
      command: [security, find-generic-password, -s, slack-multi-acme, -w]

  - name: example-club
    token:
      env: SLACK_TOKEN_EXAMPLE_CLUB
    blocked_channels: [C00000000, D00000000]
```

To put a token in the macOS Keychain under the name used above:

```sh
security add-generic-password -a "$USER" -s slack-multi-acme -w
```

The command asks for the token, so it does not go into your shell history.

Token sources, one per workspace:

```yaml
token:
  env: SLACK_TOKEN_WORK                      # environment variable

token:
  command: [security, find-generic-password, -s, slack-work, -w]   # stdout is the token
  # A string runs through /bin/sh -c; a list runs without a shell.

token:
  op: "op://Vault/Item/credential"           # 1Password CLI: op read <ref>
  account: example.1password.com             # optional
```

Each workspace's `token` has exactly one of `env`, `command`, or `op`:

- `env` is an environment variable name (letters, digits and `_`).
- `command` is a non-empty string or a non-empty list of strings.
- `op` must start with `op://`, so a value such as `--help` cannot reach `op` as an
  option.
- `account` is allowed only with `op`. It must be a string with no spaces that does
  not start with `-`.

A token value anywhere in the file is refused: any key, value or comment that looks
like `xoxp-...`, `xoxb-...`, `xapp-...` and so on. The error does not show it. A file
with more than one YAML document (a second `---`) is refused too, because only the
first document would be read.

The resolved token must be one word. A source that prints more than one line, or a
value with spaces or control characters in it, is refused, and the value is not shown.

A token is fetched the first time a workspace is used and is then kept in memory
for the life of the server process, so a password manager asks once, not on every
call. If Slack rejects a token (`invalid_auth`, `not_authed`, `account_inactive`,
`token_revoked` or `token_expired`), the server drops it and fetches it again, at
most once per call. If the source now gives a different token (it was rotated), the
call runs again with it, so a rotated token is picked up without a restart. If the
source gives back the same token, the server remembers that token as rejected: for
the next 60 seconds a rejection of it is returned at once, without running the
source again (at most one password-manager prompt per minute, not one per call). If
the second fetch fails, the error names both causes, for example
`auth.test: token_revoked; re-reading the token failed: token command x failed (exit 1)`.
A failed fetch is not kept, so the next call tries again. A cached token is returned
at once, even while another workspace's token is being fetched.

A token `command` (and `op read`) is stopped, with any child processes, after 30
seconds. Errors name the command and its exit status only, never its output. The
server never logs a token or puts one in an error message.

`blocked_channels` lists conversation IDs (`C...`, `G...` or `D...`, upper case) that
no tool may touch. Each entry is checked when the config loads: a channel name, a user
ID, a lower-case value, or anything that is not a list (including the key with no
value) is an error, because an entry that matches nothing would block nothing.
Matching ignores surrounding spaces and case. An ID listed in any workspace is
blocked in every configured workspace: conversation IDs are global, and a Slack
Connect or shared channel keeps one ID in every workspace that has it. The read and
write tools refuse a blocked channel, and `search` drops its matches without saying
how many. After `send_message` posts, the server also checks the channel that Slack
reports: if it is blocked, the result is an error that says so (the message was
posted and must be deleted by hand).

Where the config file is found, first match wins:

1. `$SLACK_MULTI_CONFIG`
2. `$XDG_CONFIG_HOME/slack-multi/workspaces.yml`
3. `~/.config/slack-multi/workspaces.yml`

An empty variable counts as unset, and so does a relative `XDG_CONFIG_HOME`.

If there is no file at the default path (2 or 3), the server still starts, so a
client or an MCP directory can run `initialize` and `tools/list`. It prints
`slack-multi: <file>: config file not found ...; tool calls fail until it exists and
the server is restarted` to stderr. The `initialize` result carries `instructions`
that name the missing file and say how to create it, and every tool call returns the
error as a tool error, with a reminder to restart the server. The server reads the
config only when it starts, so restart it after you create the file.

A file named by `SLACK_MULTI_CONFIG` must exist. If it does not, the server prints
`slack-multi: <file>: config file not found (named by SLACK_MULTI_CONFIG)` and
refuses to start. A symlink to nothing, at either path, is a broken setup and not a
missing file: the server prints `config symlink points to a missing file` and
refuses to start.

The server refuses to start if the file is unreadable (for example, no read
permission, or a directory) or invalid:

- bad YAML, YAML tags, or more than one YAML document;
- a key that appears twice in the same mapping (YAML keeps only the last one, so a
  second `blocked_channels` would silently replace the first list);
- a YAML merge key (`<<`) anywhere in the file, and YAML anchors or aliases
  (`&a`, `*a`), since both can replace keys that are already set;
- a token value anywhere in the file (see above);
- a top level that is not a mapping with a `workspaces` list, or any other
  top-level key;
- an empty `workspaces` list;
- a workspace entry that is not a mapping, or whose `name` is not a string or an
  integer;
- a workspace with a missing `name` or `token`, or with a key other than `name`,
  `team_id`, `domain`, `token` and `blocked_channels` (so a misspelled
  `blocked_channel` is an error, not a list that blocks nothing), including a null
  key (`~:` or `null:`);
- a `team_id` or `domain` that is not a string or an integer;
- a bad token source (see the rules above);
- a bad `blocked_channels` entry, or a `blocked_channels` key with no value (write
  `[]` for an empty list);
- two workspaces that share a name, team ID or domain.

It prints `slack-multi: <file>: <problem>` to stderr and exits with status 1.

If the file is group- or world-writable, the server prints a warning line to stderr
(anyone who can edit it can change which command runs to fetch your tokens). The
warning comes before any error, and on its own does not stop the server. Run
`chmod 600` on the file.

## Behavior

- **Failures stay per workspace.** A workspace that fails returns
  `{ "workspace": ..., "ok": false, "error": ... }`; the others still answer.
  The tool result has `isError: true` when its one workspace (or every workspace)
  failed. An error never contains a token, a raw HTTP body, or command output.
  The `error` text has one of these forms:
  - `<method>: <code>`: Slack refused the call, for example
    `search.messages: token_revoked`. A Slack `error` value that is not a short
    snake_case code is reported as `unknown_error`.
  - `<method>: <code>; re-reading the token failed: <token source error>`: Slack
    rejected the token, and fetching it again failed too.
  - `<method>: rate_limited (retry after Ns)`: see Rate limits below.
  - `<method>: HTTP <status> non-JSON response` or
    `<method>: HTTP <status> unexpected response shape`.
  - A token source error: `env var NAME is not set`,
    `<label> failed (exit N)` (or `killed by signal ...`),
    `<label> timed out after 30s`, `<label>: <program> not found or not executable`,
    `<label>: could not run (<errno>)`, `token source returned an empty value`, or
    `token source returned more than one line or whitespace`. The label is
    `token command <program>` for a list `command`, `token command` for a string
    `command`, and `op read` for `op`.
  - `network error (<class>)`: the connection failed before the request was sent,
    or during a read call.
  - `<method>: outcome_unknown (<class>); the message may have been posted, check
    before retrying` (`send_message`), or the same with `the reaction may have been
    added` (`add_reaction`): the connection failed after the request may have been
    sent. `<class>` is `HTTP <status>` when the reply is not a Slack JSON object
    (not JSON, not an object, or no `ok` field, such as an HTTP 5xx page or
    `{"message":"Bad Gateway"}` from a gateway), because a gateway can answer after
    Slack has done the write. `<class>` is the Slack code when Slack says the
    server failed during the operation (`fatal_error`, `internal_error`,
    `service_unavailable`, `request_timeout`), because part of it may have been
    done. Check Slack before you try again, or you can make a duplicate.
  - `Slack posted the message to <channel>, which is blocked by config; delete it
    by hand`: see `blocked_channels` above.
  - `unexpected error (<class>)`: a bug. The class and the first lines of the
    backtrace go to stderr.

  `send_message` can also return `ok: true` with a `permalink_error` in one of these
  forms. The message was posted.
- **Rate limits.** If Slack answers `429` with a wait of 5 seconds or less, the server
  waits and retries once. A longer wait or a second `429` returns a
  `rate_limited (retry after Ns)` error for that workspace at once.
- **Timeouts.** Slack calls time out after 5 seconds to connect and 15 seconds to
  read. TLS certificate checks are always on.
- **Protocol.** Requests are newline-delimited JSON-RPC 2.0 on stdin. A request line
  longer than 1 MiB is skipped and gets an `invalid request` error. Invalid JSON,
  invalid UTF-8, or a malformed request gets a JSON-RPC error reply; the server
  keeps running. Notifications get no reply. A JSON-RPC batch (an array of
  requests, allowed by protocol version 2025-03-26) gets an array of replies, in
  order. Notifications in a batch add no entry, a batch of only notifications gets
  no reply, and an empty batch is an `invalid request` error. An unexpected internal
  error is reported to the client only as `internal error` (code `-32603`), and the
  class and location go to stderr; the message is not logged, as it can quote a token.

## Safety

- The server acts as you. Anything it posts shows your name, and it can read every
  channel and DM your token can read.
- Put channels and DMs that an assistant must never see in `blocked_channels`, by
  conversation ID. The read tools and write tools refuse them, and search drops their
  hits, in every workspace: an ID blocked in one workspace is blocked in all of them,
  because a shared channel keeps one ID across workspaces. Because every tool
  that takes a channel takes only conversation IDs, a blocked channel cannot be reached
  under its name or, for a DM, the other person's user ID. `open_conversation` takes
  user IDs, and Slack reopens a closed DM or group DM when it is opened. Its ID is
  known only after that, so the check is made first. For each blocked ID,
  `open_conversation` asks `conversations.info` what it is, with the token of each
  workspace that lists it. The ID prefix is not used: a new group DM can have a
  `C...` ID. Blocked channels, public or private, are ignored; a `missing_scope`
  that needs only `channels:read` or `groups:read` also means a channel. For a
  blocked DM (`im:read`) or group DM (`mpim:read`, `conversations.members`) of the
  kind asked for, it refuses when the users given, plus you, are exactly its
  members. These reads open nothing, and their results are kept per workspace
  until the server restarts. If a read fails in the workspace you open in, it
  refuses every DM (or every group DM) there, and for `missing_scope` the error
  names the scope Slack says is needed. A read that fails in another workspace is
  logged and skipped. In every refusal `conversations.open` is not called. The ID
  Slack returns is checked against the blocklist again after the open.
- `send_message` never sets `reply_broadcast`, and refuses it as an argument. A thread
  reply stays in the thread.
- There are no tools to edit, delete, or schedule messages.
- If you only want read access, remove `chat:write`, `reactions:write`, `im:write`
  and `mpim:write` from the manifest before you install the app. The write tools
  then return `missing_scope`.
- Tokens stay in your keychain, password manager, or environment, and are held only
  in the server's memory. The config file refuses a token value, and the server never
  logs a token.

## Register with Claude Code

```sh
claude mcp add --scope user slack-multi -- ruby /path/to/slack-multi/bin/slack-multi-mcp
```

Check it:

```sh
claude mcp get slack-multi
```

Start a new Claude Code session after you register it. The tools appear as
`mcp__slack-multi__search` and so on. Any other MCP client that can start a stdio
server works the same way.

## Tests

```sh
rake test
```

Without `rake`, this runs the same test files:

```sh
ruby -Ilib -Itest -e 'ARGV.each { |f| require File.expand_path(f) }' test/*_test.rb
```

The tests need `minitest` and `rake` (see [Requirements](#requirements)). They cover
the fan-out, workspace tagging, per-workspace errors, blocked channels, conversation-ID
checks, the write tools (no broadcast, permalink, reaction names, opening DMs and
group DMs), argument checks, rate limits, the token sources and token refresh, config
loading, and the MCP protocol handling.

## License

MIT. See [LICENSE](LICENSE).
