# frozen_string_literal: true

require_relative "hub_test" # FakeTokens, FakeClient

# McpServer robustness: a request id that JSON cannot encode never ends the loop,
# and an internal error is logged by class and location only, never its message.
class R3aServerTest < Minitest::Test
    PING2 = '{"jsonrpc":"2.0","id":2,"method":"ping"}'
    FAKE_TOKEN = ["xo", "xp-", "555-fake"].join

    def serve(*lines, hub: SlackMulti::Hub.new(workspaces: [], log: StringIO.new), log: StringIO.new)
        out = StringIO.new
        SlackMulti::McpServer.new(hub, input: StringIO.new(lines.join("\n") + "\n"), output: out, log: log).run
        out.string.lines.map { |l| JSON.parse(l) }
    end

    def assert_bad_id_then_ping(line)
        replies = serve(line, PING2)
        assert_equal 2, replies.size, "both lines answered"
        first = replies[0].is_a?(Array) ? replies[0].first : replies[0]
        assert_nil first["id"]
        assert_equal(-32600, first.dig("error", "code"))
        assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, replies[1])
    end

    def test_infinite_id_is_invalid_request_and_the_server_keeps_running
        assert_bad_id_then_ping('{"jsonrpc":"2.0","id":1e400,"method":"ping"}')
    end

    def test_negative_infinite_id_is_invalid_request_and_the_server_keeps_running
        assert_bad_id_then_ping('{"jsonrpc":"2.0","id":-1e400,"method":"ping"}')
    end

    def test_infinite_id_inside_a_batch_spoils_only_its_entry
        assert_bad_id_then_ping('[{"jsonrpc":"2.0","id":1e400,"method":"ping"}]')
    end

    def test_infinite_id_with_a_bad_method_is_invalid_request
        assert_bad_id_then_ping('{"jsonrpc":"2.0","id":1e999,"method":5}')
    end

    def test_finite_float_and_string_ids_are_still_accepted
        replies = serve('{"jsonrpc":"2.0","id":1.5,"method":"ping"}', '{"jsonrpc":"2.0","id":"x","method":"ping"}')
        assert_equal [1.5, "x"], replies.map { |r| r["id"] }
        assert_equal [{}, {}], replies.map { |r| r["result"] }
    end

    def test_a_reply_that_cannot_be_encoded_still_gets_an_error_line
        srv = SlackMulti::McpServer.new(nil, output: out = StringIO.new, log: StringIO.new)
        srv.send(:write, { jsonrpc: "2.0", id: Float::INFINITY, result: {} })
        srv.send(:write, { jsonrpc: "2.0", id: 1, result: { bad: Float::NAN } })
        replies = out.string.lines.map { |l| JSON.parse(l) }
        assert_equal [nil, 1], replies.map { |r| r["id"] }
        assert_equal [-32603, -32603], replies.map { |r| r.dig("error", "code") }
    end

    def test_internal_error_log_has_class_and_location_but_not_the_message
        boom = Object.new
        token = FAKE_TOKEN
        boom.define_singleton_method(:list_workspaces) { raise NoMethodError, "detail #{token}" }
        log = StringIO.new
        replies = serve('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_workspaces"}}', hub: boom, log: log)
        assert_equal(-32603, replies[0].dig("error", "code"))
        assert_match(/internal error: NoMethodError \(.*r3a_server_test\.rb/, log.string)
        refute_includes log.string, FAKE_TOKEN
        refute_includes log.string, "detail"
    end
end
