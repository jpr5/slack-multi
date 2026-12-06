# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/hub"

# A channel blocked in one workspace is blocked through every workspace. Slack
# conversation IDs are global: a Slack Connect or shared channel keeps one ID in
# every workspace that has it. A real Hub, TokenResolver and SlackClient with a
# stub transport (no network).
class R5cHubTest < Minitest::Test
    Res = Struct.new(:code, :body) do
        def [](_name) = nil
    end

    BLOCKED = "C123"

    REPLIES = {
        "/api/conversations.history" => %({"ok":true,"messages":[{"ts":"1.1","text":"secret"}]}),
        "/api/conversations.replies" => %({"ok":true,"messages":[{"ts":"1.1","text":"secret"}]}),
        "/api/reactions.get" => %({"ok":true,"message":{"reactions":[{"name":"x","count":1}]}}),
        "/api/reactions.add" => %({"ok":true}),
        "/api/chat.getPermalink" => %({"ok":true,"permalink":"https://x.slack.com/p"}),
        "/api/search.messages" => %({"ok":true,"messages":{"matches":[) +
            %({"ts":"2.0","text":"secret","channel":{"id":"#{BLOCKED}","name":"shared"}},) +
            %({"ts":"1.0","text":"fine","channel":{"id":"C999","name":"open"}}]}}),
    }.freeze

    def setup
        @calls = []
        # Fake tokens, built at run time.
        tokens = { "R5C_A" => ["xoxp", "alpha", "fake"].join("-"), "R5C_B" => ["xoxp", "beta", "fake"].join("-") }
        alpha = SlackMulti::Workspace.new(name: "alpha", token: { "env" => "R5C_A" }, blocked_channels: [" c123 "])
        beta = SlackMulti::Workspace.new(name: "beta", token: { "env" => "R5C_B" }, blocked_channels: [])
        calls = @calls
        factory = lambda do |_t|
            SlackMulti::SlackClient.new(_t, transport: lambda do |uri, form|
                calls << [uri.path, form]
                body = if uri.path == "/api/chat.postMessage"
                    %({"ok":true,"channel":"#{form["channel"] || form[:channel]}","ts":"3.0"})
                else
                    REPLIES.fetch(uri.path)
                end
                Res.new("200", body)
            end)
        end
        @hub = SlackMulti::Hub.new(workspaces: [alpha, beta],
                                   token_resolver: SlackMulti::TokenResolver.new(env: tokens),
                                   client_factory: factory, log: StringIO.new)
    end

    MSG = "channel C123 in alpha is blocked by config"

    def assert_refused(&blk)
        err = assert_raises(SlackMulti::UsageError, &blk)
        assert_equal MSG, err.message
        assert_empty @calls, "Slack was called for a blocked channel"
    end

    %w[alpha beta].each do |ws|
        define_method("test_read_channel_refuses_blocked_id_via_#{ws}") do
            assert_refused { @hub.read_channel(workspace: ws, channel: BLOCKED) }
        end

        define_method("test_read_thread_refuses_blocked_id_via_#{ws}") do
            assert_refused { @hub.read_thread(workspace: ws, channel: BLOCKED, ts: "1.1") }
        end

        define_method("test_get_reactions_refuses_blocked_id_via_#{ws}") do
            assert_refused { @hub.get_reactions(workspace: ws, channel: BLOCKED, ts: "1.1") }
        end

        define_method("test_send_message_refuses_blocked_id_via_#{ws}") do
            assert_refused { @hub.send_message(workspace: ws, channel: BLOCKED, text: "x") }
        end

        define_method("test_add_reaction_refuses_blocked_id_via_#{ws}") do
            assert_refused { @hub.add_reaction(workspace: ws, channel: BLOCKED, ts: "1.1", emoji: "x") }
        end
    end

    def test_search_drops_blocked_id_in_every_workspace
        out = @hub.search(query: "s")
        assert_equal [{ workspace: "alpha", returned: 1 }, { workspace: "beta", returned: 1 }],
                     out[:workspaces].map { |w| w.slice(:workspace, :returned) }
        assert_equal %w[C999 C999], out[:matches].map { |m| m[:channel_id] }
    end

    def test_post_landing_check_uses_every_workspace_blocklist
        # Slack reports the message landed in a channel that alpha blocks.
        @hub.define_singleton_method(:guard!) { |_ws, ch| ch.to_s.strip }
        @hub.singleton_class.send(:private, :guard!)
        out = @hub.send_message(workspace: "beta", channel: BLOCKED, text: "x")
        assert_equal false, out[:ok]
        assert_equal "Slack posted the message to C123, which is blocked by config; delete it by hand", out[:error]
        assert_equal ["/api/chat.postMessage"], @calls.map(&:first)
    end

    def test_unblocked_channel_still_works_via_both
        %w[alpha beta].each do |ws|
            assert_equal "C999", @hub.read_channel(workspace: ws, channel: "C999")[:channel]
        end
    end
end
