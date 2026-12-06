# Changelog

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
