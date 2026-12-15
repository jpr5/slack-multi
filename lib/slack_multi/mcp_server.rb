# frozen_string_literal: true

require "json"
require_relative "hub"

module SlackMulti
    # The version the server reports in initialize (serverInfo.version).
    VERSION = "1.0.0"

    # Hand-rolled MCP server over stdio (newline-delimited JSON-RPC 2.0).
    # The only tools that write to Slack are send_message, add_reaction and
    # open_conversation.
    class McpServer
        PROTOCOL_VERSION = "2025-06-18"
        SUPPORTED_PROTOCOL_VERSIONS = [PROTOCOL_VERSION, "2025-03-26", "2024-11-05"].freeze
        MAX_LINE = 1024 * 1024 # bytes per request line
        # A Slack message timestamp, e.g. "1712345678.000100". ts and thread_ts must be one.
        MESSAGE_TS = /\A\d+\.\d+\z/
        # The oldest/latest bounds also accept whole seconds, e.g. "0".
        BOUND_TS = /\A\d+(?:\.\d+)?\z/
        TS_FORMATS = { ts: MESSAGE_TS, thread_ts: MESSAGE_TS, oldest: BOUND_TS, latest: BOUND_TS }.freeze
        WS_PROP = { type: "string", description: "Workspace name, team id, or domain (see list_workspaces)" }.freeze

        TOOLS = [
            {
                name: "search",
                description: "Search messages across ALL configured Slack workspaces at once. " \
                             "Slack search modifiers pass through unchanged (in:, from:, before:, after:YYYY-MM-DD, has:, is:thread, \"phrase\", -word). " \
                             "Every match is tagged with its workspace; per-workspace status (ok/error/returned) is returned alongside.",
                inputSchema: {
                    type: "object",
                    properties: {
                        query: { type: "string", description: "Slack search query with modifiers" },
                        count: { type: "integer", description: "Max results per workspace (1-100, default 20)" },
                        sort: { type: "string", enum: %w[timestamp score], description: "Default timestamp" },
                        sort_dir: { type: "string", enum: %w[desc asc], description: "Default desc" },
                        workspaces: { type: "array", items: { type: "string" }, minItems: 1, description: "Optional subset of workspaces" },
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
                name: "open_conversation",
                description: "Open (or find) a DM with one user, or a group DM with 2-8 users, as you, in one workspace " \
                             "(conversations.open). Returns the conversation ID (channel) and kind (dm or group_dm); " \
                             "pass channel to send_message or read_channel.",
                inputSchema: {
                    type: "object",
                    properties: {
                        workspace: WS_PROP,
                        users: { type: "array", items: { type: "string" }, minItems: 1, maxItems: 8,
                                 description: "1-8 user IDs, e.g. UXXXXXXXXXX (1 opens a DM, 2-8 a group DM)" },
                    },
                    required: %w[workspace users],
                },
            },
            {
                name: "list_workspaces",
                description: "List configured workspaces and whether each token works (auth.test).",
                inputSchema: { type: "object", properties: {} },
            },
        ].freeze

        TOOL_PROPS = TOOLS.to_h { |t| [t[:name], t[:inputSchema][:properties]] }.freeze
        TOOL_REQUIRED = TOOLS.to_h { |t| [t[:name], t[:inputSchema][:required] || []] }.freeze

        # A request that gets a JSON-RPC error reply with this code.
        class RpcError < StandardError
            attr_reader :code

            def initialize(code, message)
                super(message)
                @code = code
            end
        end

        # instructions: optional text for the initialize result (the MCP field that
        # tells the client how to use the server). nil leaves the field out.
        def initialize(hub, instructions: nil, input: $stdin, output: $stdout, log: $stderr, max_line: MAX_LINE)
            @hub = hub
            @instructions = instructions
            @in = input
            @out = output
            @log = log
            @max_line = max_line
        end

        # Reads one request per line. No request, however malformed, ends the loop:
        # each gets a JSON-RPC error reply (notifications get none). A line longer
        # than max_line bytes is skipped without being buffered whole.
        def run
            @out.sync = true
            @in.binmode if @in.respond_to?(:binmode)
            while (line = @in.gets("\n", @max_line + 1))
                if !line.end_with?("\n") && line.bytesize > @max_line
                    line = @in.gets("\n", @max_line + 1) until line.nil? || line.end_with?("\n")
                    write(error_reply(nil, -32600, "request too large (max #{@max_line} bytes)"))
                    next
                end
                reply = respond(line)
                write_safely(reply) if reply
            end
        end

        def respond(line)
            line = line.dup.force_encoding(Encoding::UTF_8)
            return error_reply(nil, -32700, "parse error: invalid UTF-8") unless line.valid_encoding?
            return nil if line.strip.empty?
            begin
                msg = JSON.parse(line)
            rescue JSON::ParserError
                return error_reply(nil, -32700, "parse error")
            end
            msg.is_a?(Array) ? handle_batch(msg) : handle(msg)
        rescue StandardError => e
            log_internal(e)
            error_reply(nil, -32603, "internal error")
        end

        # A JSON-RPC batch (allowed by protocol 2025-03-26): each element is handled
        # as its own request, in order. The reply is an array of the replies;
        # notifications add nothing, and a batch of only notifications gets no reply.
        def handle_batch(msgs)
            return error_reply(nil, -32600, "invalid request: empty batch") if msgs.empty?
            replies = msgs.filter_map { |m| handle(m) }
            replies.empty? ? nil : replies
        end

        def handle(msg)
            return error_reply(nil, -32600, "invalid request: expected a JSON object") unless msg.is_a?(Hash)
            return nil unless msg.key?("id") # notification: none are acted on and none get a reply
            id = msg["id"]
            return error_reply(nil, -32600, "invalid request: id must be a string, number or null") unless valid_id?(id)
            { jsonrpc: "2.0", id: id, result: dispatch(msg) }
        rescue RpcError => e
            error_reply(id, e.code, e.message)
        rescue StandardError => e
            log_internal(e)
            error_reply(id, -32603, "internal error")
        end

        def call_tool(params)
            args = check_arguments(params["name"], params["arguments"] || {})
            data =
                case params["name"]
                when "search" then @hub.search(**args.slice(:query, :count, :sort, :sort_dir, :workspaces))
                when "read_channel" then @hub.read_channel(**args.slice(:workspace, :channel, :oldest, :latest, :limit))
                when "read_thread" then @hub.read_thread(**args.slice(:workspace, :channel, :ts, :oldest, :limit))
                when "get_reactions" then @hub.get_reactions(**args.slice(:workspace, :channel, :ts))
                when "send_message" then @hub.send_message(**args.slice(:workspace, :channel, :text, :thread_ts))
                when "add_reaction" then @hub.add_reaction(**args.slice(:workspace, :channel, :ts, :emoji))
                when "open_conversation" then @hub.open_conversation(**args.slice(:workspace, :users))
                when "list_workspaces" then @hub.list_workspaces
                else raise UsageError, "unknown tool #{params["name"].to_s[0, 64]}"
                end
            failed = data.is_a?(Hash) && (data[:ok] == false || all_failed?(data[:workspaces]))
            { content: [{ type: "text", text: JSON.generate(data) }], isError: failed }
        rescue UsageError => e
            # Only UsageError messages are written for the client. Any other error
            # (an ArgumentError included) is a bug: it reaches handle, which logs it
            # and replies with a generic internal error.
            { content: [{ type: "text", text: "error: #{e.message}" }], isError: true }
        end

        private

        def dispatch(msg)
            raise RpcError.new(-32600, "invalid request: jsonrpc must be \"2.0\"") unless msg["jsonrpc"] == "2.0"
            method = msg["method"]
            raise RpcError.new(-32600, "invalid request: method must be a string") unless method.is_a?(String)
            params = msg["params"] || {}
            raise RpcError.new(-32602, "invalid params: params must be an object") unless params.is_a?(Hash)
            case method
            when "initialize"
                requested = params["protocolVersion"]
                result = { protocolVersion: SUPPORTED_PROTOCOL_VERSIONS.include?(requested) ? requested : PROTOCOL_VERSION,
                           capabilities: { tools: {} },
                           serverInfo: { name: "slack-multi", version: VERSION } }
                result[:instructions] = @instructions if @instructions
                result
            when "ping" then {}
            when "tools/list" then { tools: TOOLS }
            when "tools/call" then call_tool(params)
            else raise RpcError.new(-32601, "method not found: #{method[0, 100]}")
            end
        end

        # Checks arguments against the tool's input schema; any mismatch is invalid params
        # (-32602) and nothing reaches Slack. Refused: an argument the tool does not
        # declare (a misspelled name would otherwise be dropped without notice), a
        # required argument that is missing or null, a value of the wrong type, a
        # value outside a declared enum (case counts), an empty workspaces list, and
        # a ts, thread_ts, oldest or latest that is not a Slack timestamp (so a blank
        # thread_ts can never turn a thread reply into a top-level post). Null for an
        # optional argument means "not given". For integers, a whole-number float
        # such as 20.0, or a string of digits such as "50", counts as an integer.
        def check_arguments(name, args)
            raise RpcError.new(-32602, "invalid params: arguments must be an object") unless args.is_a?(Hash)
            props = TOOL_PROPS[name]
            return args.transform_keys(&:to_sym) unless props
            unknown = args.keys - props.keys.map(&:to_s)
            unless unknown.empty?
                raise RpcError.new(-32602, "invalid params: unknown argument(s) for #{name}: #{unknown.first(5).map { |k| k[0, 64] }.join(", ")}")
            end
            TOOL_REQUIRED[name].each do |req|
                raise RpcError.new(-32602, "invalid params: #{req} is required") if args[req].nil?
            end
            args.to_h do |k, v|
                key = k.to_sym
                [key, v.nil? ? nil : typed_arg(key, props[key], v)]
            end
        end

        def typed_arg(key, prop, value)
            case prop[:type]
            when "integer" then integer_arg(key, value)
            when "string" then string_arg(key, prop, value)
            when "array"
                unless value.is_a?(Array) && !value.empty? && value.all?(String)
                    raise RpcError.new(-32602, "invalid params: #{key} must be a non-empty array of strings")
                end
                value
            else value
            end
        end

        def string_arg(key, prop, value)
            raise RpcError.new(-32602, "invalid params: #{key} must be a string") unless value.is_a?(String)
            if prop[:enum] && !prop[:enum].include?(value)
                raise RpcError.new(-32602, "invalid params: #{key} must be one of: #{prop[:enum].join(", ")}")
            end
            if TS_FORMATS[key] && !value.match?(TS_FORMATS[key])
                raise RpcError.new(-32602, "invalid params: #{key} must be a Slack timestamp such as \"1712345678.000100\"")
            end
            value
        end

        def integer_arg(key, value)
            return value if value.is_a?(Integer)
            return value.to_i if value.is_a?(Float) && value.finite? && value == value.floor
            return value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)
            raise RpcError.new(-32602, "invalid params: #{key} must be an integer")
        end

        def all_failed?(per_workspace)
            per_workspace.is_a?(Array) && !per_workspace.empty? && per_workspace.all? { |w| w[:ok] == false }
        end

        def error_reply(id, code, message)
            { jsonrpc: "2.0", id: id, error: { code: code, message: message } }
        end

        # An id must be something JSON can encode back: a valid UTF-8 string, an
        # integer, a finite number, or null. 1e400 parses as Infinity, and the escape
        # "\udc00" (a lone surrogate) parses to bytes that are not valid UTF-8; JSON
        # cannot encode either.
        def valid_id?(id)
            id.nil? || (id.is_a?(String) && id.valid_encoding?) || id.is_a?(Integer) || (id.is_a?(Float) && id.finite?)
        end

        # The client gets only "internal error". The log gets the class and the first
        # backtrace lines, not the message, which can quote a token or a response
        # body (the same policy as Hub#log_internal).
        def log_internal(err)
            @log.puts("slack-multi: internal error: #{err.class} (#{Array(err.backtrace).first(3).join(" <- ")})")
        end

        # The last guard of the loop: a reply that fails to write is logged (class and
        # location only) and dropped, and the next request is read. A closed output
        # (a broken pipe) still ends the server.
        def write_safely(obj)
            write(obj)
        rescue IOError, SystemCallError
            raise
        rescue StandardError => e
            log_internal(e)
        end

        # A batch reply (an Array) is encoded one reply at a time, so one reply that
        # cannot be encoded spoils only its own entry.
        def write(obj)
            line = obj.is_a?(Array) ? "[#{obj.map { |o| encode(o) }.join(",")}]" : encode(obj)
            @out.write(line + "\n")
        end

        # A reply that cannot be encoded becomes an internal error that keeps the
        # reply's id. If that id cannot be encoded either, the error has a null id,
        # which always encodes.
        def encode(reply)
            JSON.generate(reply)
        rescue JSON::GeneratorError, EncodingError => e
            log_internal(e)
            id = reply.is_a?(Hash) ? reply[:id] : nil
            begin
                JSON.generate(error_reply(valid_id?(id) ? id : nil, -32603, "internal error"))
            rescue JSON::GeneratorError, EncodingError
                JSON.generate(error_reply(nil, -32603, "internal error"))
            end
        end
    end
end
