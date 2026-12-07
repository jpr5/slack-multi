# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "pp"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/hub"

# Write outcome on Slack server errors and gateway JSON replies, and no token in
# Hub#inspect after Slack rejects one. A real Hub, TokenResolver and SlackClient
# with a stub transport (no network).
class R4aHubTest < Minitest::Test
    Res = Struct.new(:code, :body) do
        def [](_name) = nil
    end

    def hub(code, body, token: "t", calls: [])
        ws = SlackMulti::Workspace.new(name: "a", token: { "env" => "R4A_TOK" }, blocked_channels: [])
        factory = lambda do |t|
            SlackMulti::SlackClient.new(t, transport: ->(uri, _f) { calls << uri.path; Res.new(code, body) })
        end
        SlackMulti::Hub.new(workspaces: [ws], token_resolver: SlackMulti::TokenResolver.new(env: { "R4A_TOK" => token }),
                            client_factory: factory, log: StringIO.new)
    end

    def send_message(h) = h.send_message(workspace: "a", channel: "C123", text: "hi")[:error]
    def add_reaction(h) = h.add_reaction(workspace: "a", channel: "C123", ts: "1.2", emoji: "x")[:error]

    MAYBE = [%w[200 fatal_error], %w[200 internal_error], %w[503 service_unavailable], %w[200 request_timeout]].freeze

    def test_server_failure_codes_on_a_write_are_outcome_unknown
        MAYBE.each do |code, err|
            h = hub(code, %({"ok":false,"error":"#{err}"}))
            assert_equal "chat.postMessage: outcome_unknown (#{err}); the message may have been posted, " \
                         "check before retrying", send_message(h)
            assert_equal "reactions.add: outcome_unknown (#{err}); the reaction may have been added, " \
                         "check before retrying", add_reaction(h)
        end
    end

    def test_server_failure_code_on_a_read_stays_as_is
        h = hub("200", '{"ok":false,"error":"fatal_error"}')
        assert_equal "search.messages: fatal_error", h.search(query: "q")[:workspaces].first[:error]
        assert_equal "conversations.history: fatal_error", h.read_channel(workspace: "a", channel: "C123")[:error]
    end

    def test_definite_codes_on_a_write_stay_definite
        h = hub("200", '{"ok":false,"error":"channel_not_found"}')
        assert_equal "chat.postMessage: channel_not_found", send_message(h)
        assert_equal "reactions.add: channel_not_found", add_reaction(h)
    end

    def test_auth_error_on_a_write_is_still_retried_and_reported_plainly
        calls = []
        h = hub("200", '{"ok":false,"error":"invalid_auth"}', calls: calls)
        assert_equal "chat.postMessage: invalid_auth", send_message(h)
        # The source gave the same token back, so the write is not sent twice.
        assert_equal ["/api/chat.postMessage"], calls
    end

    def test_json_object_without_ok_on_a_write_is_outcome_unknown
        [["502", '{"message":"Bad Gateway"}'], ["200", "{}"], ["200", '{"ok":"yes"}']].each do |code, body|
            h = hub(code, body)
            assert_match(/\Achat\.postMessage: outcome_unknown \(HTTP #{code}\); the message may have been posted/,
                         send_message(h))
            assert_match(/\Areactions\.add: outcome_unknown \(HTTP #{code}\); the reaction may have been added/,
                         add_reaction(h))
        end
    end

    def test_json_object_without_ok_on_a_read_is_an_unexpected_shape
        h = hub("502", '{"message":"Bad Gateway"}')
        assert_equal "search.messages: HTTP 502 unexpected response shape", h.search(query: "q")[:workspaces].first[:error]
    end

    def test_ok_reply_is_unaffected
        h = hub("200", '{"ok":true,"channel":"C123","ts":"9.9","permalink":"https://x/p"}')
        r = h.send_message(workspace: "a", channel: "C123", text: "hi")
        assert_equal({ workspace: "a", ok: true, channel: "C123", ts: "9.9", permalink: "https://x/p" }, r)
    end

    def test_rejected_token_is_not_shown_by_inspect
        tok = "xo" + "xp-" + "fake-r4a-sentinel"
        h = hub("200", '{"ok":false,"error":"invalid_auth"}', token: tok)
        assert_equal "auth.test: invalid_auth", h.list_workspaces[:workspaces].first[:error]
        refute_includes h.inspect, tok
        refute_includes h.to_s, tok
        refute_includes h.pretty_inspect, tok
        refute_includes h.instance_variable_get(:@rejected).inspect, tok
    end
end
