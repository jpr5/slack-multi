# frozen_string_literal: true

require_relative "hub_test" # FakeTokens, FakeClient

# open_conversation: opens (or finds) a DM with one user or a group DM with 2-8
# users through conversations.open, and returns its conversation ID.
class OpenConversationTest < Minitest::Test
    DM = { "ok" => true, "channel" => { "id" => "D0DM1", "is_im" => true } }.freeze
    GROUP = { "ok" => true, "channel" => { "id" => "G0GROUP1", "is_mpim" => true } }.freeze

    def hub(open: DM)
        @calls = []
        calls = @calls
        responses = { %w[tok conversations.open] => open }
        SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "a", token: { "env" => "A" }, blocked_channels: ["DBLOCKED"])],
            token_resolver: FakeTokens.new({ "A" => "tok" }),
            client_factory: ->(t) { FakeClient.new(t, responses, calls) },
            log: StringIO.new
        )
    end

    def serve(hub, *requests)
        out = StringIO.new
        input = StringIO.new(requests.map { |r| JSON.generate(r) }.join("\n") + "\n")
        SlackMulti::McpServer.new(hub, input: input, output: out, log: StringIO.new).run
        out.string.lines.map { |l| JSON.parse(l) }
    end

    def call(id, args) = { jsonrpc: "2.0", id: id, method: "tools/call", params: { name: "open_conversation", arguments: args } }

    def users(n) = (1..n).map { |i| "U0USER#{i}" }

    def test_opens_a_dm_with_one_user
        r = hub.open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal({ workspace: "a", ok: true, channel: "D0DM1", kind: "dm", users: ["U0USER1"] }, r)
        assert_equal [["tok", "conversations.open", { users: "U0USER1" }]], @calls
    end

    def test_opens_a_group_dm_with_several_users_comma_joined
        r = hub(open: GROUP).open_conversation(workspace: "a", users: users(3))
        assert_equal({ workspace: "a", ok: true, channel: "G0GROUP1", kind: "group_dm", users: users(3) }, r)
        assert_equal [["tok", "conversations.open", { users: "U0USER1,U0USER2,U0USER3" }]], @calls
    end

    def test_eight_users_is_allowed
        r = hub(open: GROUP).open_conversation(workspace: "a", users: users(8))
        assert_equal "group_dm", r[:kind]
    end

    def test_zero_users_is_refused_before_slack
        h = hub
        e = assert_raises(SlackMulti::UsageError) { h.open_conversation(workspace: "a", users: []) }
        assert_match(/users must list 1 to 8 user IDs/, e.message)
        assert_empty @calls
    end

    def test_more_than_eight_users_is_refused_before_slack
        h = hub
        e = assert_raises(SlackMulti::UsageError) { h.open_conversation(workspace: "a", users: users(9)) }
        assert_match(/users must list 1 to 8 user IDs \(got 9\)/, e.message)
        assert_empty @calls
    end

    def test_a_value_that_is_not_a_user_id_is_refused_before_slack
        h = hub
        ["C0CHAN1", "u0lower", "@sam", ""].each do |bad|
            e = assert_raises(SlackMulti::UsageError) { h.open_conversation(workspace: "a", users: [bad]) }
            assert_match(/is not a user ID/, e.message)
        end
        assert_empty @calls
    end

    def test_missing_scope_for_a_dm_names_im_write
        r = hub(open: { error: "missing_scope" }).open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal false, r[:ok]
        assert_match(/\Aconversations\.open: missing_scope; opening a DM needs the im:write user scope/, r[:error])
        assert_match(/reinstall the app/, r[:error])
    end

    def test_missing_scope_for_a_group_dm_names_mpim_write
        r = hub(open: { error: "missing_scope" }).open_conversation(workspace: "a", users: users(2))
        assert_equal false, r[:ok]
        assert_match(/\Aconversations\.open: missing_scope; opening a group DM needs the mpim:write user scope/, r[:error])
    end

    def test_other_slack_errors_pass_through_unchanged
        r = hub(open: { error: "user_not_found" }).open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal({ workspace: "a", ok: false, error: "conversations.open: user_not_found" }, r)
    end

    def test_a_blocked_conversation_is_not_returned
        r = hub(open: { "ok" => true, "channel" => { "id" => "DBLOCKED" } }).open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal false, r[:ok]
        assert_match(/is blocked by config/, r[:error])
        refute r.key?(:channel)
    end

    def test_tool_is_listed_and_returns_the_channel
        replies = serve(hub, { jsonrpc: "2.0", id: 1, method: "tools/list" }, call(2, { workspace: "a", users: ["U0USER1"] }))
        tool = replies[0].dig("result", "tools").find { |t| t["name"] == "open_conversation" }
        refute_nil tool
        assert_equal %w[workspace users], tool.dig("inputSchema", "required")
        assert_equal false, replies[1].dig("result", "isError")
        body = JSON.parse(replies[1].dig("result", "content", 0, "text"))
        assert_equal({ "workspace" => "a", "ok" => true, "channel" => "D0DM1", "kind" => "dm", "users" => ["U0USER1"] }, body)
    end

    def test_tool_refuses_an_empty_users_list_as_invalid_params
        replies = serve(hub, call(1, { workspace: "a", users: [] }), call(2, { workspace: "a", users: "U0USER1" }))
        replies.each { |r| assert_equal(-32602, r.dig("error", "code")) }
        assert_empty @calls
    end

    def test_tool_reports_more_than_eight_users_as_a_tool_error
        replies = serve(hub, call(1, { workspace: "a", users: users(9) }))
        assert_equal true, replies[0].dig("result", "isError")
        assert_match(/\Aerror: users must list 1 to 8 user IDs/, replies[0].dig("result", "content", 0, "text"))
        assert_empty @calls
    end

    def test_tool_reports_missing_scope_as_a_tool_error
        replies = serve(hub(open: { error: "missing_scope" }), call(1, { workspace: "a", users: users(2) }))
        assert_equal true, replies[0].dig("result", "isError")
        assert_match(/mpim:write/, replies[0].dig("result", "content", 0, "text"))
    end
end
