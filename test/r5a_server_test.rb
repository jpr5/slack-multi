# frozen_string_literal: true

require_relative "hub_test" # FakeTokens, FakeClient

# A request id that is not valid UTF-8 (json parses the lone surrogate escape
# "\udc00" to the bytes ED B0 80) is refused before dispatch, and no reply that
# cannot be encoded ends the server.
class R5aServerTest < Minitest::Test
    PING2 = '{"jsonrpc":"2.0","id":2,"method":"ping"}'
    BAD_ID = '"\udc00"'
    FAKE_TOKEN = ["xo", "xp-", "555-fake"].join

    def setup
        @calls = []
    end

    def hub
        calls = @calls
        responses = {
            [FAKE_TOKEN, "chat.postMessage"] => { "ok" => true, "channel" => "COPEN1", "ts" => "1712345678.000100" },
            [FAKE_TOKEN, "chat.getPermalink"] => { "ok" => true, "permalink" => "https://alpha.slack.com/archives/COPEN1/p1" }
        }
        SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "alpha", team_id: "TALPHA", token: { "env" => "A" }, blocked_channels: [])],
            token_resolver: FakeTokens.new("A" => FAKE_TOKEN),
            client_factory: ->(t) { FakeClient.new(t, responses, calls) },
            log: StringIO.new
        )
    end

    def serve(*lines, log: StringIO.new)
        out = StringIO.new
        SlackMulti::McpServer.new(hub, input: StringIO.new(lines.join("\n") + "\n"), output: out, log: log).run
        out.string.lines.map { |l| JSON.parse(l) }
    end

    def assert_invalid_id(reply)
        assert_nil reply["id"]
        assert_equal(-32600, reply.dig("error", "code"))
        assert_match(/id must be/, reply.dig("error", "message"))
    end

    def test_bad_id_on_send_message_is_refused_before_slack_and_the_server_keeps_running
        line = %({"jsonrpc":"2.0","id":#{BAD_ID},"method":"tools/call","params":{"name":"send_message",) +
               %("arguments":{"workspace":"alpha","channel":"COPEN1","text":"must not be posted"}}})
        replies = serve(line, PING2)
        assert_equal 2, replies.size, "both lines answered"
        assert_invalid_id(replies[0])
        assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, replies[1])
        assert_empty @calls, "nothing reaches Slack"
    end

    def test_bad_id_on_ping_is_refused_and_the_server_keeps_running
        replies = serve(%({"jsonrpc":"2.0","id":#{BAD_ID},"method":"ping"}), PING2)
        assert_equal 2, replies.size
        assert_invalid_id(replies[0])
        assert_equal 2, replies[1]["id"]
    end

    def test_bad_id_in_a_batch_spoils_only_its_entry
        batch = %([{"jsonrpc":"2.0","id":"ok1","method":"ping"},{"jsonrpc":"1.0","id":#{BAD_ID},"method":"ping"}])
        replies = serve(batch, PING2)
        assert_equal 2, replies.size
        assert_kind_of Array, replies[0]
        assert_equal({ "jsonrpc" => "2.0", "id" => "ok1", "result" => {} }, replies[0][0])
        assert_invalid_id(replies[0][1])
        assert_equal 2, replies[1]["id"]
    end

    def test_an_error_reply_still_echoes_a_valid_id
        replies = serve('{"jsonrpc":"1.0","id":"abc","method":"ping"}')
        assert_equal "abc", replies[0]["id"]
        assert_equal(-32600, replies[0].dig("error", "code"))
    end

    def test_a_reply_whose_id_cannot_be_encoded_still_gets_an_error_line
        srv = SlackMulti::McpServer.new(nil, output: out = StringIO.new, log: StringIO.new)
        bad = "\xED\xB0\x80".dup.force_encoding(Encoding::UTF_8)
        srv.send(:write, { jsonrpc: "2.0", id: bad, error: { code: -32600, message: "x" } })
        srv.send(:write, [{ jsonrpc: "2.0", id: "ok", result: {} }, { jsonrpc: "2.0", id: bad, result: {} }])
        replies = out.string.lines.map { |l| JSON.parse(l) }
        assert_equal(-32603, replies[0].dig("error", "code"))
        assert_nil replies[0]["id"]
        assert_equal "ok", replies[1][0]["id"]
        assert_nil replies[1][1]["id"]
        assert_equal(-32603, replies[1][1].dig("error", "code"))
    end

    def test_a_failing_write_is_logged_and_the_loop_continues
        out = StringIO.new
        writes = 0
        out.define_singleton_method(:write) do |s|
            writes += 1
            raise Encoding::CompatibilityError, "boom #{FAKE_TOKEN}" if writes == 1
            super(s)
        end
        log = StringIO.new
        input = StringIO.new('{"jsonrpc":"2.0","id":1,"method":"ping"}' + "\n" + PING2 + "\n")
        SlackMulti::McpServer.new(nil, input: input, output: out, log: log).run
        assert_equal [2], out.string.lines.map { |l| JSON.parse(l)["id"] }
        assert_match(/Encoding::CompatibilityError/, log.string)
        refute_includes log.string, FAKE_TOKEN
    end
end
