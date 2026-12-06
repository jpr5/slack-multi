# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/mcp_server"

# Resolves a token spec { "env" => key } from a fixed map; a missing key behaves like
# an unset or failing token source.
class FakeTokens
    def initialize(map) = @map = map

    def fetch(spec)
        @map.fetch(spec["env"]) { raise SlackMulti::TokenError, "env var #{spec["env"]} is not set" }
    end
end

class FakeClient
    def initialize(token, responses, calls)
        @token = token
        @responses = responses
        @calls = calls
    end

    def call(method, params = {})
        @calls << [@token, method, params]
        resp = @responses.fetch([@token, method])
        raise SlackMulti::SlackError, "#{method}: #{resp[:error]}" if resp[:error]
        resp
    end
end

class HubTest < Minitest::Test
    def ws(name, blocked = [])
        SlackMulti::Workspace.new(name: name, team_id: "T#{name.upcase}", domain: name,
                                  token: { "env" => "TOKEN_#{name.upcase}" }, blocked_channels: blocked)
    end

    def match(ch, ts, text)
        { "channel" => { "id" => ch, "name" => "n#{ch}" }, "ts" => ts, "text" => text, "user" => "U1",
          "permalink" => "https://x.slack.com/archives/#{ch}/p1?thread_ts=#{ts}" }
    end

    def build(tokens:, responses:)
        @calls = []
        calls = @calls
        SlackMulti::Hub.new(workspaces: [ws("alpha"), ws("beta", ["DBLOCKED"]), ws("gamma")],
                            token_resolver: FakeTokens.new(tokens),
                            client_factory: ->(t) { FakeClient.new(t, responses, calls) })
    end

    def search_resp(*matches) = { "ok" => true, "messages" => { "total" => matches.size, "matches" => matches } }

    ALL = { "TOKEN_ALPHA" => "t-a", "TOKEN_BETA" => "t-b", "TOKEN_GAMMA" => "t-g" }.freeze

    def test_search_fans_out_to_every_workspace_and_tags_each_match
        hub = build(tokens: ALL, responses: {
            ["t-a", "search.messages"] => search_resp(match("C1", "100.1", "a")),
            ["t-b", "search.messages"] => search_resp(match("C2", "300.1", "b")),
            ["t-g", "search.messages"] => search_resp(match("C3", "200.1", "c")),
        })
        r = hub.search(query: "hello after:2026-11-25 from:@someone")
        assert_equal %w[alpha beta gamma], r[:workspaces].map { |w| w[:workspace] }
        assert(r[:workspaces].all? { |w| w[:ok] })
        assert_equal [%w[beta C2], %w[gamma C3], %w[alpha C1]], r[:matches].map { |m| [m[:workspace], m[:channel_id]] }
        searched = @calls.select { |c| c[1] == "search.messages" }
        assert_equal %w[t-a t-b t-g], searched.map(&:first).sort
        assert(searched.all? { |c| c[2][:query] == "hello after:2026-11-25 from:@someone" }, "modifiers pass through unchanged")
        assert_equal "300.1", r[:matches].first[:thread_ts]
    end

    def test_search_can_target_a_subset_of_workspaces
        hub = build(tokens: ALL, responses: { ["t-g", "search.messages"] => search_resp(match("C3", "1.0", "c")) })
        r = hub.search(query: "x", workspaces: ["TGAMMA"])
        assert_equal ["gamma"], r[:workspaces].map { |w| w[:workspace] }
        assert_equal ["t-g"], @calls.map(&:first)
    end

    def test_missing_or_revoked_token_is_a_per_workspace_error_not_a_failed_call
        hub = build(tokens: { "TOKEN_ALPHA" => "t-a", "TOKEN_BETA" => "t-b" }, responses: {
            ["t-a", "search.messages"] => search_resp(match("C1", "1.0", "a")),
            ["t-b", "search.messages"] => { error: "token_revoked" },
        })
        r = hub.search(query: "x")
        by = r[:workspaces].to_h { |w| [w[:workspace], w] }
        assert by["alpha"][:ok]
        refute by["beta"][:ok]
        assert_match(/token_revoked/, by["beta"][:error])
        refute by["gamma"][:ok]
        assert_match(/not set/, by["gamma"][:error])
        assert_equal ["alpha"], r[:matches].map { |m| m[:workspace] }
    end

    def test_blocked_channel_is_dropped_from_search_and_refused_for_reads
        hub = build(tokens: ALL, responses: {
            ["t-a", "search.messages"] => search_resp,
            ["t-b", "search.messages"] => search_resp(match("DBLOCKED", "5.0", "private"), match("C9", "4.0", "ok")),
            ["t-g", "search.messages"] => search_resp,
        })
        r = hub.search(query: "x")
        assert_equal ["C9"], r[:matches].map { |m| m[:channel_id] }
        beta = r[:workspaces].find { |w| w[:workspace] == "beta" }
        refute beta.key?(:total), "Slack's total counts blocked hits, so it is not returned"
        refute beta.key?(:blocked_dropped), "the number of blocked hits is not returned"
        assert_equal 1, beta[:returned]
        assert_raises(SlackMulti::UsageError) { hub.read_channel(workspace: "beta", channel: "DBLOCKED") }
        assert_raises(SlackMulti::UsageError) { hub.read_thread(workspace: "beta", channel: "DBLOCKED", ts: "5.0") }
        assert_raises(SlackMulti::UsageError) { hub.get_reactions(workspace: "beta", channel: "DBLOCKED", ts: "5.0") }
        refute(@calls.any? { |c| c[1] != "search.messages" }, "no read call reached Slack for a blocked channel")
    end

    def test_read_tools_tag_workspace_and_pass_oldest
        hub = build(tokens: ALL, responses: {
            ["t-g", "conversations.history"] => { "ok" => true, "messages" => [{ "ts" => "9.0", "user" => "U2", "text" => "hi" }] },
            ["t-g", "conversations.replies"] => { "ok" => true, "messages" => [{ "ts" => "9.0", "text" => "p" }, { "ts" => "9.5", "text" => "r" }] },
            ["t-g", "reactions.get"] => { "ok" => true, "message" => { "reactions" => [{ "name" => "eyes", "count" => 1, "users" => ["U1"] }] } },
        })
        h = hub.read_channel(workspace: "TGAMMA", channel: "C5", oldest: "1.0")
        assert h[:ok]
        assert_equal "gamma", h[:workspace]
        assert_equal "gamma", h[:messages].first[:workspace]
        assert_equal "1.0", @calls.last[2][:oldest]
        t = hub.read_thread(workspace: "gamma", channel: "C5", ts: "9.0", oldest: "9.1")
        assert_equal 2, t[:messages].size
        assert_equal "9.1", @calls.last[2][:oldest]
        g = hub.get_reactions(workspace: "gamma", channel: "C5", ts: "9.0")
        assert_equal "eyes", g[:reactions].first[:name]
    end

    def test_read_with_missing_token_returns_error_entry
        hub = build(tokens: {}, responses: {})
        r = hub.read_channel(workspace: "alpha", channel: "C1")
        refute r[:ok]
        assert_equal "alpha", r[:workspace]
    end

    def test_send_message_posts_without_broadcast_and_returns_permalink
        hub = build(tokens: ALL, responses: {
            ["t-a", "chat.postMessage"] => { "ok" => true, "channel" => "C5", "ts" => "7.0" },
            ["t-a", "chat.getPermalink"] => { "ok" => true, "permalink" => "https://alpha.slack.com/archives/C5/p70" },
        })
        r = hub.send_message(workspace: "alpha", channel: "C5", text: "hi", thread_ts: "6.0")
        assert r[:ok]
        assert_equal "alpha", r[:workspace]
        assert_equal %w[C5 7.0 6.0], [r[:channel], r[:ts], r[:thread_ts]]
        assert_equal "https://alpha.slack.com/archives/C5/p70", r[:permalink]
        post = @calls.find { |c| c[1] == "chat.postMessage" }[2]
        assert_equal({ channel: "C5", text: "hi", thread_ts: "6.0" }, post)
        refute post.key?(:reply_broadcast)
        assert_equal({ channel: "C5", message_ts: "7.0" }, @calls.last[2])
    end

    def test_send_message_reports_permalink_failure_without_failing_the_post
        hub = build(tokens: ALL, responses: {
            ["t-a", "chat.postMessage"] => { "ok" => true, "channel" => "C5", "ts" => "7.0" },
            ["t-a", "chat.getPermalink"] => { error: "ratelimited" },
        })
        r = hub.send_message(workspace: "alpha", channel: "C5", text: "hi")
        assert r[:ok]
        assert_equal "7.0", r[:ts]
        refute r.key?(:thread_ts)
        assert_match(/ratelimited/, r[:permalink_error])
    end

    def test_send_message_slack_error_is_an_error_entry
        hub = build(tokens: ALL, responses: { ["t-a", "chat.postMessage"] => { error: "missing_scope" } })
        r = hub.send_message(workspace: "alpha", channel: "C5", text: "hi")
        refute r[:ok]
        assert_match(/chat.postMessage: missing_scope/, r[:error])
    end

    def test_add_reaction_strips_colons
        hub = build(tokens: ALL, responses: { ["t-g", "reactions.add"] => { "ok" => true } })
        r = hub.add_reaction(workspace: "gamma", channel: "C5", ts: "9.0", emoji: ":white_check_mark:")
        assert r[:ok]
        assert_equal "white_check_mark", r[:emoji]
        assert_equal({ channel: "C5", timestamp: "9.0", name: "white_check_mark" }, @calls.last[2])
    end

    def test_write_tools_refuse_blocked_channels_and_bad_input
        hub = build(tokens: ALL, responses: {})
        assert_raises(SlackMulti::UsageError) { hub.send_message(workspace: "beta", channel: "DBLOCKED", text: "x") }
        assert_raises(SlackMulti::UsageError) { hub.add_reaction(workspace: "beta", channel: "DBLOCKED", ts: "1.0", emoji: "eyes") }
        assert_raises(SlackMulti::UsageError) { hub.send_message(workspace: "alpha", channel: "C1", text: "  ") }
        assert_raises(SlackMulti::UsageError) { hub.add_reaction(workspace: "alpha", channel: "C1", ts: "1.0", emoji: "::") }
        assert_empty @calls, "nothing reached Slack"
    end

    NOT_IDS = ["#general", "general", "U0DMUSER1", "W0ENTUSER1", "dblocked", " dblocked ", "c5", "C5 x", "C-5"].freeze

    def test_every_channel_tool_refuses_names_user_ids_and_case_variants
        hub = build(tokens: ALL, responses: {})
        NOT_IDS.each do |ch|
            [
                -> { hub.send_message(workspace: "beta", channel: ch, text: "x") },
                -> { hub.add_reaction(workspace: "beta", channel: ch, ts: "1.0", emoji: "eyes") },
                -> { hub.read_channel(workspace: "beta", channel: ch) },
                -> { hub.read_thread(workspace: "beta", channel: ch, ts: "1.0") },
                -> { hub.get_reactions(workspace: "beta", channel: ch, ts: "1.0") },
            ].each do |call|
                e = assert_raises(SlackMulti::UsageError, "#{ch.inspect} must be refused") { call.call }
                assert_match(/conversation ID/, e.message)
            end
        end
        assert_empty @calls, "nothing reached Slack"
    end

    def test_whitespace_around_a_blocked_id_is_still_blocked
        hub = build(tokens: ALL, responses: {})
        e = assert_raises(SlackMulti::UsageError) { hub.send_message(workspace: "beta", channel: " DBLOCKED\n", text: "x") }
        assert_match(/blocked/, e.message)
        assert_empty @calls
    end

    def test_allowed_id_is_stripped_before_it_is_sent
        hub = build(tokens: ALL, responses: {
            ["t-a", "chat.postMessage"] => { "ok" => true, "channel" => "C5", "ts" => "7.0" },
            ["t-a", "chat.getPermalink"] => { "ok" => true, "permalink" => "p" },
        })
        assert hub.send_message(workspace: "alpha", channel: " C5 ", text: "hi")[:ok]
        assert_equal "C5", @calls.first[2][:channel]
    end

    def test_post_that_slack_resolved_to_a_blocked_channel_is_reported
        hub = build(tokens: ALL, responses: {
            ["t-b", "chat.postMessage"] => { "ok" => true, "channel" => "DBLOCKED", "ts" => "7.0" },
        })
        r = hub.send_message(workspace: "beta", channel: "C5", text: "hi")
        refute r[:ok]
        assert_match(/blocked/, r[:error])
        assert_equal %w[DBLOCKED 7.0], [r[:channel], r[:ts]]
        assert_equal ["chat.postMessage"], @calls.map { |c| c[1] }, "no permalink lookup in a blocked channel"
    end

    def test_blocked_check_ignores_case_and_whitespace
        w = SlackMulti::Workspace.new(name: "x", blocked_channels: [" dblocked "])
        assert w.blocked?("DBLOCKED")
        assert w.blocked?(" dBlocked\t")
        refute w.blocked?("C1")
    end

    def test_ambiguous_workspace_key_is_refused
        calls = []
        hub = SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "work", domain: "acme", token: { "env" => "A" }),
                         SlackMulti::Workspace.new(name: "acme", token: { "env" => "B" })],
            token_resolver: FakeTokens.new("A" => "t-a", "B" => "t-b"),
            client_factory: ->(t) { FakeClient.new(t, {}, calls) },
        )
        e = assert_raises(SlackMulti::UsageError) { hub.send_message(workspace: "acme", channel: "C5", text: "x") }
        assert_match(/ambiguous/, e.message)
        assert_empty calls
    end

    def test_numeric_team_id_and_domain_do_not_break_lookup
        hub = SlackMulti::Hub.new(workspaces: [SlackMulti::Workspace.new(name: "n", team_id: 12_345, domain: 678, token: {})])
        assert_equal "n", hub.find_workspace("12345").name
        assert_equal "n", hub.find_workspace("678").name
        assert_equal "n", hub.find_workspace(" N ").name
    end

    def test_unknown_workspace_is_a_usage_error
        hub = build(tokens: {}, responses: {})
        assert_raises(SlackMulti::UsageError) { hub.read_channel(workspace: "nope", channel: "C1") }
    end
end

class TokenResolverTest < Minitest::Test
    Status = Struct.new(:success?, :exitstatus)

    def test_env_source
        r = SlackMulti::TokenResolver.new(env: { "SLACK_A" => " tok \n" })
        assert_equal "tok", r.fetch("env" => "SLACK_A")
        assert_raises(SlackMulti::TokenError) { r.fetch("env" => "MISSING") }
    end

    def test_command_source_array_and_string
        seen = []
        runner = ->(*argv) { seen << argv; ["tok\n", "", Status.new(true, 0)] }
        r = SlackMulti::TokenResolver.new(runner: runner)
        assert_equal "tok", r.fetch("command" => ["get-token", "--for", "x"])
        assert_equal "tok", r.fetch("command" => "get-token x")
        assert_equal [["get-token", "--for", "x"], ["/bin/sh", "-c", "get-token x"]], seen
    end

    def test_command_failure_is_token_error_without_value
        runner = ->(*_argv) { ["", "boom: not warmed\n", Status.new(false, 4)] }
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new(runner: runner).fetch("command" => ["x"]) }
        assert_match(/exit 4.*not warmed/, e.message)
    end

    def test_op_source_builds_op_read
        seen = []
        runner = ->(*argv) { seen << argv; ["tok", "", Status.new(true, 0)] }
        SlackMulti::TokenResolver.new(runner: runner).fetch("op" => "op://Vault/Item/field", "account" => "acct.example")
        assert_equal [["op", "read", "op://Vault/Item/field", "--account", "acct.example"]], seen
    end

    def test_real_command_runs
        assert_equal "abc", SlackMulti::TokenResolver.new.fetch("command" => ["printf", "abc"])
    end
end

class ConfigTest < Minitest::Test
    def test_loads_yaml_and_rejects_inline_values
        Dir.mktmpdir do |d|
            p = File.join(d, "w.yml")
            File.write(p, "workspaces:\n  - name: a\n    token: { env: X }\n    blocked_channels: [D1]\n")
            ws = SlackMulti.load_workspaces(p)
            assert_equal "a", ws.first.name
            assert ws.first.blocked?("D1")
            File.write(p, "workspaces:\n  - name: a\n    token: { value: xyz }\n")
            assert_raises(ArgumentError) { SlackMulti.load_workspaces(p) }
        end
    end

    def load_yaml(body)
        Dir.mktmpdir do |d|
            p = File.join(d, "w.yml")
            File.write(p, body)
            SlackMulti.load_workspaces(p)
        end
    end

    def ws_yaml(extra) = "workspaces:\n  - name: a\n    token: { env: X }\n#{extra}"

    def test_blocked_channels_are_normalised
        ws = load_yaml(ws_yaml("    blocked_channels: [' D1 ', C0ABC]\n"))
        assert_equal %w[D1 C0ABC], ws.first.blocked_channels
    end

    def test_invalid_blocked_channels_fail_loudly
        [
            "    blocked_channels: D1\n",
            "    blocked_channels: { D1: true }\n",
            "    blocked_channels: [12345]\n",
            "    blocked_channels: [general]\n",
            "    blocked_channels: ['#general']\n",
            "    blocked_channels: [U0DMUSER1]\n",
            "    blocked_channels: [d1]\n",
            "    blocked_channels: ['']\n",
        ].each do |bad|
            e = assert_raises(ArgumentError, bad) { load_yaml(ws_yaml(bad)) }
            assert_match(/blocked_channels/, e.message, bad)
        end
    end

    def test_numeric_team_id_and_domain_become_strings
        ws = load_yaml(ws_yaml("    team_id: 12345\n    domain: 678\n"))
        assert_equal %w[12345 678], [ws.first.team_id, ws.first.domain]
    end

    def test_colliding_workspace_keys_fail_loudly
        body = "workspaces:\n  - name: work\n    domain: acme\n    token: { env: X }\n" \
               "  - name: ACME\n    token: { env: Y }\n"
        e = assert_raises(ArgumentError) { load_yaml(body) }
        assert_match(/acme/i, e.message)
    end

    def test_example_config_parses
        ws = SlackMulti.load_workspaces(File.expand_path("../workspaces.example.yml", __dir__))
        assert_operator ws.size, :>=, 2
    end
end

class McpServerTest < Minitest::Test
    def test_tools_list_and_search_and_send_round_trip
        hub = SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "a", token: { "env" => "A" }, blocked_channels: [])],
            token_resolver: FakeTokens.new("A" => "tok"),
            client_factory: ->(t) {
                FakeClient.new(t, {
                    %w[tok search.messages] => { "ok" => true, "messages" => { "total" => 0, "matches" => [] } },
                    %w[tok chat.postMessage] => { "ok" => true, "channel" => "D1", "ts" => "8.0" },
                    %w[tok chat.getPermalink] => { "ok" => true, "permalink" => "https://a.slack.com/archives/D1/p80" },
                    %w[tok reactions.add] => { "ok" => true },
                }, [])
            },
        )
        input = StringIO.new([
            { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18" } },
            { jsonrpc: "2.0", method: "notifications/initialized" },
            { jsonrpc: "2.0", id: 2, method: "tools/list" },
            { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "search", arguments: { query: "q" } } },
            { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "read_channel", arguments: { workspace: "zzz", channel: "C1" } } },
            { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "send_message", arguments: { workspace: "a", channel: "D1", text: "t", reply_broadcast: true } } },
            { jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "add_reaction", arguments: { workspace: "a", channel: "D1", ts: "8.0", emoji: "eyes" } } },
        ].map { |m| JSON.generate(m) }.join("\n") + "\n")
        out = StringIO.new
        SlackMulti::McpServer.new(hub, input: input, output: out).run
        replies = out.string.lines.map { |l| JSON.parse(l) }
        assert_equal [1, 2, 3, 4, 5, 6], replies.map { |r| r["id"] }
        names = replies[1]["result"]["tools"].map { |t| t["name"] }
        assert_equal %w[search read_channel read_thread get_reactions send_message add_reaction list_workspaces], names
        refute(names.any? { |n| n =~ /update|delete|schedule/ })
        body = JSON.parse(replies[2]["result"]["content"][0]["text"])
        assert_equal "a", body["workspaces"][0]["workspace"]
        assert replies[3]["result"]["isError"]
        sent = JSON.parse(replies[4]["result"]["content"][0]["text"])
        refute replies[4]["result"]["isError"]
        assert_equal %w[D1 8.0 https://a.slack.com/archives/D1/p80], sent.values_at("channel", "ts", "permalink")
        reacted = JSON.parse(replies[5]["result"]["content"][0]["text"])
        assert_equal "eyes", reacted["emoji"]
    end
end

# A client whose replies come from a per-token script; an exception (class or
# instance) in the script is raised, the way a broken transport would raise it.
class ScriptedClient
    def initialize(token, script, calls)
        @token = token
        @script = script
        @calls = calls
    end

    def call(method, params = {})
        @calls << [@token, method, params]
        r = @script.fetch([@token, method])
        raise r if r.is_a?(Exception) || (r.is_a?(Class) && r <= Exception)
        r
    end
end

class FanOutTest < Minitest::Test
    TOKENS = { "A" => "tok-a", "B" => "tok-b" }.freeze

    def ws(name) = SlackMulti::Workspace.new(name: name, team_id: "T#{name.upcase}", token: { "env" => name.upcase }, blocked_channels: [])

    def hub(script)
        @calls = []
        calls = @calls
        SlackMulti::Hub.new(workspaces: [ws("a"), ws("b")], token_resolver: FakeTokens.new(TOKENS),
                            client_factory: ->(t) { ScriptedClient.new(t, script, calls) })
    end

    def m(ts, text) = { "channel" => { "id" => "C1" }, "ts" => ts, "text" => text }
    def resp(*ms) = { "ok" => true, "messages" => { "total" => ms.size, "matches" => ms } }

    def test_any_transport_failure_in_one_workspace_is_its_error_entry
        failures = [OpenSSL::SSL::SSLError.new("certificate verify failed"), Net::HTTPBadResponse.new("wrong status line"),
                    IOError.new("closed stream"), Errno::ECONNRESET.new, Net::ReadTimeout.new,
                    JSON::ParserError.new("unexpected token at '<html>tok-b'"), NoMethodError.new("undefined method 'dig'")]
        failures.each do |err|
            r = hub(%w[tok-a search.messages] => resp(m("1.0", "hi")), %w[tok-b search.messages] => err).search(query: "x")
            a, b = r[:workspaces]
            assert a[:ok], "#{err.class}: good workspace still answers"
            assert_equal ["hi"], r[:matches].map { |x| x[:text] }
            refute b[:ok], err.class.name
            assert_includes b[:error], err.class.name
            refute_includes b[:error], "tok-b", "no token or body in the error"
        end
    end

    def test_permalink_network_failure_after_a_post_still_reports_the_post
        [Errno::ECONNRESET, OpenSSL::SSL::SSLError, Net::ReadTimeout, RuntimeError].each do |err|
            r = hub(%w[tok-a chat.postMessage] => { "ok" => true, "channel" => "C5", "ts" => "7.0" },
                    %w[tok-a chat.getPermalink] => err).send_message(workspace: "a", channel: "C5", text: "hi")
            assert r[:ok], err.name
            assert_equal "7.0", r[:ts]
            refute r.key?(:permalink)
            assert_includes r[:permalink_error], err.name
        end
    end

    def test_sort_score_keeps_each_workspace_ranking
        script = { %w[tok-a search.messages] => resp(m("1.0", "a1"), m("9.0", "a2"), m("3.0", "a3")),
                   %w[tok-b search.messages] => resp(m("2.0", "b1"), m("8.0", "b2")) }
        r = hub(script).search(query: "x", sort: "score")
        assert_equal %w[a1 b1 a2 b2 a3], r[:matches].map { |x| x[:text] }
        assert_equal "score", @calls.first[2][:sort]
        r = hub(script).search(query: "x")
        assert_equal %w[9.0 8.0 3.0 2.0 1.0], r[:matches].map { |x| x[:ts] }
        r = hub(script).search(query: "x", sort_dir: "asc")
        assert_equal %w[1.0 2.0 3.0 8.0 9.0], r[:matches].map { |x| x[:ts] }
    end

    def test_repeated_workspace_in_the_subset_is_queried_once
        r = hub(%w[tok-a search.messages] => resp(m("1.0", "hi"))).search(query: "x", workspaces: %w[a A TA])
        assert_equal ["tok-a"], @calls.map(&:first)
        assert_equal ["a"], r[:workspaces].map { |w| w[:workspace] }
        assert_equal 1, r[:matches].size
    end

    def test_server_survives_a_tls_failure_in_one_workspace
        h = hub(%w[tok-a search.messages] => resp(m("1.0", "hi")),
                %w[tok-b search.messages] => OpenSSL::SSL::SSLError.new("certificate verify failed"))
        input = StringIO.new([
            { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search", arguments: { query: "q" } } },
            { jsonrpc: "2.0", id: 2, method: "ping" },
        ].map { |x| JSON.generate(x) }.join("\n") + "\n")
        out = StringIO.new
        SlackMulti::McpServer.new(h, input: input, output: out).run
        replies = out.string.lines.map { |l| JSON.parse(l) }
        assert_equal [1, 2], replies.map { |x| x["id"] }
        body = JSON.parse(replies[0]["result"]["content"][0]["text"])
        assert_equal [true, false], body["workspaces"].map { |w| w["ok"] }
    end
end

class SlackClientTest < Minitest::Test
    Res = Struct.new(:code, :body, :headers) do
        def [](k) = (headers || {})[k]
    end

    def client(*replies)
        @sent = []
        @slept = []
        sent = @sent
        SlackMulti::SlackClient.new("tok-z", transport: ->(uri, form) { sent << [uri.path, form]; replies.shift },
                                             sleeper: ->(s) { @slept << s })
    end

    def ok(body = { "ok" => true }) = Res.new("200", JSON.generate(body))

    def test_tls_verification_and_timeouts_are_set
        o = SlackMulti::SlackClient.new("t").http_options
        assert o[:use_ssl]
        assert_equal OpenSSL::SSL::VERIFY_PEER, o[:verify_mode]
        assert_operator o[:open_timeout], :<=, 10
        assert_operator o[:read_timeout], :<=, 30
    end

    def test_short_429_is_retried_once
        c = client(Res.new("429", "", { "Retry-After" => "2" }), ok("ok" => true, "x" => 1))
        assert_equal 1, c.call("auth.test")["x"]
        assert_equal [2], @slept
        assert_equal 2, @sent.size
    end

    def test_long_429_fails_fast_without_sleeping
        c = client(Res.new("429", "", { "Retry-After" => "30" }))
        e = assert_raises(SlackMulti::SlackError) { c.call("auth.test") }
        assert_match(/auth.test: rate_limited/, e.message)
        assert_empty @slept
        assert_equal 1, @sent.size
    end

    def test_repeated_429_gives_up_after_one_retry
        c = client(Res.new("429", "", { "Retry-After" => "1" }), Res.new("429", "", { "Retry-After" => "1" }), ok)
        assert_raises(SlackMulti::SlackError) { c.call("auth.test") }
        assert_equal [1], @slept
        assert_equal 2, @sent.size
    end

    def test_bad_bodies_raise_a_clean_slack_error
        ["<html>tok-z portal</html>", "[1,2]", "\"hello\"", "null", ""].each do |raw|
            e = assert_raises(SlackMulti::SlackError, raw) { client(Res.new("200", raw)).call("auth.test") }
            assert_match(/\Aauth.test: HTTP 200 /, e.message)
            refute_includes e.message, "tok-z"
        end
    end

    def test_slack_error_without_error_field
        e = assert_raises(SlackMulti::SlackError) { client(ok("ok" => false)).call("auth.test") }
        assert_equal "auth.test: unknown_error", e.message
    end
end
