# frozen_string_literal: true

require "json"
require_relative "hub"

module SlackMulti
    # Hand-rolled MCP server over stdio (newline-delimited JSON-RPC 2.0).
    # The only tools that write to Slack are send_message and add_reaction.
    class McpServer
        PROTOCOL_VERSION = "2025-06-18"
        WS_PROP = { type: "string", description: "Workspace name, team id, or domain (see list_workspaces)" }.freeze

        TOOLS = [
            {
                name: "search",
                description: "Search messages across ALL configured Slack workspaces at once. " \
                             "Slack search modifiers pass through unchanged (in:, from:, before:, after:YYYY-MM-DD, has:, is:thread, \"phrase\", -word). " \
                             "Every match is tagged with its workspace; per-workspace status (ok/error/total) is returned alongside.",
                inputSchema: {
                    type: "object",
                    properties: {
                        query: { type: "string", description: "Slack search query with modifiers" },
                        count: { type: "integer", description: "Max results per workspace (1-100, default 20)" },
                        sort: { type: "string", enum: %w[timestamp score], description: "Default timestamp" },
                        sort_dir: { type: "string", enum: %w[desc asc], description: "Default desc" },
                        workspaces: { type: "array", items: { type: "string" }, description: "Optional subset of workspaces" },
                    },
                    required: ["query"],
                },
            },
            {
                name: "read_channel",
                description: "Read messages from one channel/DM in one workspace (conversations.history). oldest/latest are Slack ts strings.",
                inputSchema: {
                    type: "object",
                    properties: {
                        workspace: WS_PROP,
                        channel: { type: "string", description: "Channel id, e.g. CXXXXXXXXXX" },
                        oldest: { type: "string", description: "Only messages after this ts" },
                        latest: { type: "string", description: "Only messages before this ts" },
                        limit: { type: "integer", description: "1-200, default 50" },
                    },
                    required: %w[workspace channel],
                },
            },
            {
                name: "read_thread",
                description: "Read a thread (parent + replies) in one workspace (conversations.replies).",
                inputSchema: {
                    type: "object",
                    properties: {
                        workspace: WS_PROP,
                        channel: { type: "string" },
                        ts: { type: "string", description: "Parent message ts" },
                        oldest: { type: "string", description: "Only replies after this ts" },
                        limit: { type: "integer", description: "1-200, default 100" },
                    },
                    required: %w[workspace channel ts],
                },
            },
            {
                name: "get_reactions",
                description: "Get reactions on one message (reactions.get).",
                inputSchema: {
                    type: "object",
                    properties: { workspace: WS_PROP, channel: { type: "string" }, ts: { type: "string" } },
                    required: %w[workspace channel ts],
                },
            },
            {
                name: "send_message",
                description: "Post a message as you (the token's user) to one channel/DM in one workspace (chat.postMessage). " \
                             "Pass thread_ts to reply in a thread; the reply is never broadcast to the channel. " \
                             "Returns channel, ts and permalink.",
                inputSchema: {
                    type: "object",
                    properties: {
                        workspace: WS_PROP,
                        channel: { type: "string", description: "Channel or DM id, e.g. CXXXXXXXXXX" },
                        text: { type: "string", description: "Message text (Slack mrkdwn)" },
                        thread_ts: { type: "string", description: "Parent message ts, to reply in its thread" },
                    },
                    required: %w[workspace channel text],
                },
            },
            {
                name: "add_reaction",
                description: "Add an emoji reaction as you to one message (reactions.add).",
                inputSchema: {
                    type: "object",
                    properties: {
                        workspace: WS_PROP,
                        channel: { type: "string" },
                        ts: { type: "string", description: "Message ts" },
                        emoji: { type: "string", description: "Emoji name without colons, e.g. white_check_mark" },
                    },
                    required: %w[workspace channel ts emoji],
                },
            },
            {
                name: "list_workspaces",
                description: "List configured workspaces and whether each token works (auth.test).",
                inputSchema: { type: "object", properties: {} },
            },
        ].freeze

        def initialize(hub, input: $stdin, output: $stdout, log: $stderr)
            @hub = hub
            @in = input
            @out = output
            @log = log
        end

        def run
            @out.sync = true
            @in.each_line do |line|
                next if line.strip.empty?
                begin
                    msg = JSON.parse(line)
                rescue JSON::ParserError
                    write(jsonrpc: "2.0", id: nil, error: { code: -32700, message: "parse error" })
                    next
                end
                reply = handle(msg)
                write(reply) if reply
            end
        end

        def handle(msg)
            id = msg["id"]
            return nil if id.nil? # notification
            result =
                case msg["method"]
                when "initialize"
                    { protocolVersion: msg.dig("params", "protocolVersion") || PROTOCOL_VERSION,
                      capabilities: { tools: {} },
                      serverInfo: { name: "slack-multi", version: "0.1.0" } }
                when "ping" then {}
                when "tools/list" then { tools: TOOLS }
                when "tools/call" then call_tool(msg["params"] || {})
                else
                    return { jsonrpc: "2.0", id: id, error: { code: -32601, message: "method not found: #{msg["method"]}" } }
                end
            { jsonrpc: "2.0", id: id, result: result }
        end

        def call_tool(params)
            args = (params["arguments"] || {}).transform_keys(&:to_sym)
            data =
                case params["name"]
                when "search" then @hub.search(**args.slice(:query, :count, :sort, :sort_dir, :workspaces))
                when "read_channel" then @hub.read_channel(**args.slice(:workspace, :channel, :oldest, :latest, :limit))
                when "read_thread" then @hub.read_thread(**args.slice(:workspace, :channel, :ts, :oldest, :limit))
                when "get_reactions" then @hub.get_reactions(**args.slice(:workspace, :channel, :ts))
                when "send_message" then @hub.send_message(**args.slice(:workspace, :channel, :text, :thread_ts))
                when "add_reaction" then @hub.add_reaction(**args.slice(:workspace, :channel, :ts, :emoji))
                when "list_workspaces" then @hub.list_workspaces
                else raise UsageError, "unknown tool #{params["name"]}"
                end
            failed = data.is_a?(Hash) && data[:ok] == false
            { content: [{ type: "text", text: JSON.generate(data) }], isError: failed }
        rescue UsageError, ArgumentError => e
            { content: [{ type: "text", text: "error: #{e.message}" }], isError: true }
        end

        private

        def write(obj)
            @out.write(JSON.generate(obj) + "\n")
        end
    end
end
