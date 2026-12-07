# frozen_string_literal: true

require_relative "hub_test" # FakeTokens, FakeClient

# Tool argument contract (declared types, enums, required args, thread_ts) and
# JSON-RPC protocol handling (batches, internal errors) in McpServer.
class ArgsProtocolTest < Minitest::Test
    RESPONSES = {
        %w[tok search.messages] => { "ok" => true, "messages" => { "total" => 0, "matches" => [] } },
        %w[tok conversations.history] => { "ok" => true, "messages" => [] },
        %w[tok chat.postMessage] => { "ok" => true, "channel" => "C1", "ts" => "8.0" },
        %w[tok chat.getPermalink] => { "ok" => true, "permalink" => "https://a.slack.com/archives/C1/p80" },
        %w[tok auth.test] => { "ok" => true, "team" => "t" },
    }.freeze

    def hub(responses: RESPONSES)
        @calls = []
        calls = @calls
        SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "a", token: { "env" => "A" }, blocked_channels: ["CBLOCKED"]),
                         SlackMulti::Workspace.new(name: "b", token: { "env" => "B" }, blocked_channels: [])],
            token_resolver: FakeTokens.new({ "A" => "tok", "B" => "tok" }),
            client_factory: ->(t) { FakeClient.new(t, responses, calls) },
        )
    end

    # Feeds raw lines to a server and returns every parsed reply line.
    def serve(*lines, hub: self.hub, log: StringIO.new)
        raw = lines.map { |l| l.is_a?(String) ? l : JSON.generate(l) }
        out = StringIO.new
        SlackMulti::McpServer.new(hub, input: StringIO.new(raw.join("\n") + "\n"), output: out, log: log).run
        out.string.lines.map { |l| JSON.parse(l) }
    end

    def call(id, name, args) = { jsonrpc: "2.0", id: id, method: "tools/call", params: { name: name, arguments: args } }

    def ping(id) = { jsonrpc: "2.0", id: id, method: "ping" }

    def error_code(reply) = reply.dig("error", "code")

    def posts = @calls.select { |c| c[1] == "chat.postMessage" }

    def test_string_arguments_must_be_strings
        send = { workspace: "a", channel: "C1", text: "t" }
        replies = serve(call(1, "send_message", send.merge(text: { "a" => 1 })),
                        call(2, "send_message", send.merge(text: 5)),
                        call(3, "send_message", send.merge(workspace: ["a"])),
                        call(4, "send_message", send.merge(channel: true)),
                        call(5, "search", { query: %w[x y] }),
                        call(6, "read_channel", { workspace: "a", channel: "C1", oldest: 1.5 }),
                        call(7, "add_reaction", { workspace: "a", channel: "C1", ts: "1.0", emoji: { "n" => "x" } }))
        assert_equal [-32602] * 7, replies.map { |r| error_code(r) }
        assert_match(/text must be a string/, replies[0]["error"]["message"])
        assert_match(/workspace must be a string/, replies[2]["error"]["message"])
        assert_empty @calls
    end

    def test_numeric_thread_ts_is_refused_not_rounded
        replies = serve(call(1, "send_message", { workspace: "a", channel: "C1", text: "t", thread_ts: 1712345678.000100 }))
        assert_equal(-32602, error_code(replies[0]))
        assert_match(/thread_ts/, replies[0]["error"]["message"])
        assert_empty posts
    end

    def test_blank_or_malformed_thread_ts_is_refused_never_posted_top_level
        bad = ["", "   ", "abc", "1712345678", " 1.0", "1.0\n"]
        replies = serve(*bad.each_with_index.map { |v, i| call(i, "send_message", { workspace: "a", channel: "C1", text: "t", thread_ts: v }) })
        assert_equal [-32602] * bad.size, replies.map { |r| error_code(r) }
        assert_empty posts
    end

    def test_well_formed_and_null_thread_ts_still_post
        serve(call(1, "send_message", { workspace: "a", channel: "C1", text: "t", thread_ts: "1712345678.000100" }),
              call(2, "send_message", { workspace: "a", channel: "C1", text: "t", thread_ts: nil }))
        assert_equal ["1712345678.000100", nil], posts.map { |c| c[2][:thread_ts] }
    end

    def test_ts_arguments_must_look_like_slack_timestamps
        replies = serve(call(1, "read_thread", { workspace: "a", channel: "C1", ts: "" }),
                        call(2, "add_reaction", { workspace: "a", channel: "C1", ts: "x", emoji: "eyes" }),
                        call(3, "read_channel", { workspace: "a", channel: "C1", oldest: "yesterday" }),
                        call(4, "read_channel", { workspace: "a", channel: "C1", oldest: "0", latest: "1712345678.000100" }))
        assert_equal [-32602, -32602, -32602], replies[0, 3].map { |r| error_code(r) }
        refute replies[3]["result"]["isError"]
        assert_equal [%w[0 1712345678.000100]], @calls.map { |c| c[2].values_at(:oldest, :latest) }
    end

    def test_enum_arguments_are_enforced_without_case_folding
        replies = serve(call(1, "search", { query: "x", sort: "Score" }),
                        call(2, "search", { query: "x", sort_dir: "up" }),
                        call(3, "search", { query: "x", sort: 1 }),
                        call(4, "search", { query: "x", sort: "score", sort_dir: "asc", workspaces: ["a"] }))
        assert_equal [-32602, -32602, -32602], replies[0, 3].map { |r| error_code(r) }
        assert_match(/sort must be one of: timestamp, score/, replies[0]["error"]["message"])
        refute replies[3]["result"]["isError"]
        assert_equal [%w[score asc]], @calls.map { |c| c[2].values_at(:sort, :sort_dir) }
    end

    def test_workspaces_must_be_a_non_empty_array_of_strings
        replies = serve(call(1, "search", { query: "x", workspaces: [] }),
                        call(2, "search", { query: "x", workspaces: "a" }),
                        call(3, "search", { query: "x", workspaces: ["a", 5] }),
                        call(4, "search", { query: "x", workspaces: nil }))
        assert_equal [-32602, -32602, -32602], replies[0, 3].map { |r| error_code(r) }
        assert_match(/workspaces/, replies[0]["error"]["message"])
        refute replies[3]["result"]["isError"], "null workspaces means every workspace"
        assert_equal 2, @calls.size
    end

    def test_missing_required_argument_is_invalid_params_naming_it
        replies = serve(call(1, "read_channel", { channel: "C1" }),
                        call(2, "send_message", { workspace: "a", channel: "C1", text: nil }),
                        call(3, "search", {}))
        assert_equal [-32602] * 3, replies.map { |r| error_code(r) }
        assert_match(/workspace is required/, replies[0]["error"]["message"])
        assert_match(/text is required/, replies[1]["error"]["message"])
        assert_match(/query is required/, replies[2]["error"]["message"])
        assert_empty @calls
    end

    def test_internal_argument_error_is_generic_to_client_and_logged_by_class_only
        boom = Object.new
        def boom.list_workspaces = raise(ArgumentError, "bad state reading /secret/path/internal.rb")
        log = StringIO.new
        replies = serve(call(1, "list_workspaces", {}), ping(2), hub: boom, log: log)
        assert_equal(-32603, error_code(replies[0]))
        assert_equal 1, replies[0]["id"]
        refute_match(/secret|ArgumentError/, JSON.generate(replies[0]))
        assert_match(/internal error: ArgumentError \(/, log.string)
        refute_match(%r{bad state|/secret/path/internal\.rb}, log.string)
        assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, replies[1])
    end

    def test_usage_errors_are_still_tool_errors
        replies = serve(call(1, "read_channel", { workspace: "zzz", channel: "C1" }))
        assert replies[0]["result"]["isError"]
        assert_match(/unknown workspace/, replies[0]["result"]["content"][0]["text"])
    end

    def test_single_workspace_ok_false_is_is_error
        redirected = RESPONSES.merge(%w[tok chat.postMessage] => { "ok" => true, "channel" => "CBLOCKED", "ts" => "9.0" })
        replies = serve(call(1, "send_message", { workspace: "a", channel: "C1", text: "t" }), hub: hub(responses: redirected))
        assert_equal true, replies[0]["result"]["isError"]
        body = JSON.parse(replies[0]["result"]["content"][0]["text"])
        assert_equal false, body["ok"]
        assert_match(/blocked by config/, body["error"])
    end

    def test_batch_gets_an_array_reply_without_entries_for_notifications
        batch = [ping(1), { jsonrpc: "2.0", method: "notifications/initialized" }, call(2, "list_workspaces", {}), 5]
        replies = serve(JSON.generate(batch), ping(3))
        assert_equal 2, replies.size
        assert_kind_of Array, replies[0]
        assert_equal [1, 2, nil], replies[0].map { |r| r["id"] }
        assert_equal({}, replies[0][0]["result"])
        refute replies[0][1]["result"]["isError"]
        assert_equal(-32600, error_code(replies[0][2]))
        assert_equal 3, replies[1]["id"]
    end

    def test_batch_of_only_notifications_gets_no_reply_and_empty_batch_is_invalid
        replies = serve(JSON.generate([{ jsonrpc: "2.0", method: "notifications/initialized" }]), "[]", ping(9))
        assert_equal 2, replies.size
        assert_equal(-32600, error_code(replies[0]))
        assert_nil replies[0]["id"]
        assert_equal 9, replies[1]["id"]
    end
end
