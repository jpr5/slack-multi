# frozen_string_literal: true

require_relative "hub_test" # FakeTokens, FakeClient

# open_conversation: opens (or finds) a DM with one user or a group DM with 2-8
# users through conversations.open, and returns its conversation ID.
class OpenConversationTest < Minitest::Test
    DM = { "ok" => true, "channel" => { "id" => "D0DM1", "is_im" => true } }.freeze
    GROUP = { "ok" => true, "channel" => { "id" => "G0GROUP1", "is_mpim" => true } }.freeze

    ME = { "ok" => true, "user_id" => "U0ME" }.freeze
    AUTH = ["tok", "auth.test", {}].freeze

    # Replies to the lookups for blocked conversations. conversations.info answers
    # per ID by default: a D... ID is a DM, any other ID a group DM.
    BLOCKED_IM = { "ok" => true, "channel" => { "id" => "DBLOCKED", "is_im" => true, "user" => "U0USER1" } }.freeze
    BLOCKED_MPIM_INFO = { "ok" => true, "channel" => { "id" => "GBLOCKED", "is_mpim" => true, "is_private" => true } }.freeze
    INFO = ->(p) { p[:channel].start_with?("D") ? BLOCKED_IM : BLOCKED_MPIM_INFO }
    BLOCKED_MPIM = { "ok" => true, "members" => %w[U0ME U0USER1 U0USER2], "response_metadata" => { "next_cursor" => "" } }.freeze

    def hub(open: DM, blocked: [], info: INFO, members: BLOCKED_MPIM)
        @calls = []
        calls = @calls
        responses = { %w[tok auth.test] => ME, %w[tok conversations.open] => open,
                      %w[tok conversations.info] => info, %w[tok conversations.members] => members }
        SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "a", token: { "env" => "A" }, blocked_channels: blocked)],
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
        assert_equal [AUTH, ["tok", "conversations.open", { users: "U0USER1" }]], @calls
    end

    def test_opens_a_group_dm_with_several_users_comma_joined
        r = hub(open: GROUP).open_conversation(workspace: "a", users: users(3))
        assert_equal({ workspace: "a", ok: true, channel: "G0GROUP1", kind: "group_dm", users: users(3) }, r)
        assert_equal [AUTH, ["tok", "conversations.open", { users: "U0USER1,U0USER2,U0USER3" }]], @calls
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

    # Review fixes: kind follows Slack's reply, not the input count.

    def test_kind_follows_the_reply_when_the_caller_is_listed
        r = hub(open: DM).open_conversation(workspace: "a", users: %w[U0ME U0USER1])
        assert_equal true, r[:ok]
        assert_equal "dm", r[:kind]
        assert_equal "D0DM1", r[:channel]
    end

    def test_kind_falls_back_to_the_id_prefix
        r = hub(open: { "ok" => true, "channel" => { "id" => "G0GROUP1" } }).open_conversation(workspace: "a", users: users(2))
        assert_equal "group_dm", r[:kind]
        r = hub(open: { "ok" => true, "channel" => { "id" => "D0DM1" } }).open_conversation(workspace: "a", users: users(2))
        assert_equal "dm", r[:kind]
    end

    def test_missing_scope_names_im_write_when_the_caller_and_one_other_are_listed
        r = hub(open: { error: "missing_scope" }).open_conversation(workspace: "a", users: %w[U0USER1 U0ME])
        assert_equal false, r[:ok]
        assert_match(/opening a DM needs the im:write user scope/, r[:error])
    end

    # Review fixes: a blocked conversation is refused before conversations.open.

    # A blocked DM or group DM is refused only when the users asked for, with the
    # caller added, are exactly its members. Its members are read before
    # conversations.open, so a blocked conversation is never opened.

    def opened? = @calls.any? { |c| c[1] == "conversations.open" }

    def test_a_blocked_dm_with_the_same_user_is_refused_and_never_opened
        r = hub(blocked: ["DBLOCKED"]).open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal false, r[:ok]
        assert_match(/is the blocked DM DBLOCKED \(in a\)/, r[:error])
        refute r.key?(:channel)
        refute opened?
        assert_includes @calls, ["tok", "conversations.info", { channel: "DBLOCKED" }]
    end

    def test_a_blocked_dm_with_one_user_does_not_stop_a_dm_with_another
        r = hub(blocked: ["DBLOCKED"]).open_conversation(workspace: "a", users: ["U0USER2"])
        assert_equal true, r[:ok]
        assert_equal "D0DM1", r[:channel]
    end

    def test_a_blocked_group_dm_with_the_same_users_is_refused_and_never_opened
        r = hub(open: GROUP, blocked: ["GBLOCKED"]).open_conversation(workspace: "a", users: %w[U0USER2 U0USER1 U0ME])
        assert_equal false, r[:ok]
        assert_match(/is the blocked group DM GBLOCKED \(in a\)/, r[:error])
        refute opened?
        assert(@calls.any? { |c| c[1] == "conversations.members" && c[2][:channel] == "GBLOCKED" })
    end

    def test_a_blocked_group_dm_does_not_stop_a_group_dm_with_other_users
        r = hub(open: GROUP, blocked: ["GBLOCKED"]).open_conversation(workspace: "a", users: %w[U0USER1 U0USER3])
        assert_equal true, r[:ok]
        assert_equal "G0GROUP1", r[:channel]
        r = hub(open: GROUP, blocked: ["GBLOCKED"]).open_conversation(workspace: "a", users: users(3))
        assert_equal true, r[:ok]
    end

    def test_a_blocked_dm_does_not_stop_a_group_dm
        r = hub(open: GROUP, blocked: ["DBLOCKED"]).open_conversation(workspace: "a", users: users(2))
        assert_equal true, r[:ok]
        assert_equal "G0GROUP1", r[:channel]
        refute(@calls.any? { |c| c[1] == "conversations.info" })
    end

    def test_a_failed_dm_lookup_falls_back_to_refusing_every_dm_and_names_the_needed_scope
        r = hub(blocked: ["DBLOCKED"], info: { error: "missing_scope", needed: "im:read" })
            .open_conversation(workspace: "a", users: ["U0USER2"])
        assert_equal false, r[:ok]
        assert_match(/could not read the blocked conversation DBLOCKED \(in a\): conversations\.info: missing_scope/, r[:error])
        assert_match(/Slack says reading it needs the im:read user scope: add it to the app and reinstall the app/, r[:error])
        assert_match(/refuses every DM in a/, r[:error])
        refute opened?
    end

    def test_a_failed_group_dm_lookup_falls_back_to_refusing_every_group_dm_and_names_the_needed_scope
        r = hub(open: GROUP, blocked: ["GBLOCKED"], members: { error: "missing_scope", needed: "mpim:read" })
            .open_conversation(workspace: "a", users: %w[U0USER7 U0USER8])
        assert_equal false, r[:ok]
        assert_match(/could not read the blocked conversation GBLOCKED \(in a\): conversations\.members: missing_scope/, r[:error])
        assert_match(/Slack says reading it needs the mpim:read user scope/, r[:error])
        refute_match(/groups:read/, r[:error])
        assert_match(/refuses every group DM in a/, r[:error])
        refute opened?
    end

    def test_the_error_names_the_scope_slack_reports_not_a_fixed_one
        r = hub(open: GROUP, blocked: ["C0CS3QSH4LX"], info: { error: "missing_scope", needed: "mpim:read,groups:read" })
            .open_conversation(workspace: "a", users: users(2))
        assert_equal false, r[:ok]
        assert_match(/needs the mpim:read,groups:read user scope/, r[:error])
        refute opened?
    end

    def test_a_failed_lookup_that_is_not_missing_scope_names_no_scope
        r = hub(open: GROUP, blocked: ["GBLOCKED"], info: { error: "channel_not_found" })
            .open_conversation(workspace: "a", users: users(2))
        assert_equal false, r[:ok]
        assert_match(/could not read the blocked conversation GBLOCKED \(in a\): conversations\.info: channel_not_found\./, r[:error])
        refute_match(/scope/, r[:error])
        refute opened?
    end

    def test_a_malformed_dm_lookup_reply_falls_back_to_strict
        r = hub(blocked: ["DBLOCKED"], info: { "ok" => true, "channel" => { "id" => "DBLOCKED" } })
            .open_conversation(workspace: "a", users: ["U0USER2"])
        assert_equal false, r[:ok]
        assert_match(/refuses every DM/, r[:error])
        refute opened?
    end

    def test_caller_id_and_member_lookups_are_cached_per_process
        h = hub(blocked: ["DBLOCKED"])
        2.times { assert_equal true, h.open_conversation(workspace: "a", users: ["U0USER2"])[:ok] }
        assert_equal 1, @calls.count { |c| c[1] == "auth.test" }
        assert_equal 1, @calls.count { |c| c[1] == "conversations.info" }
        assert_equal 2, @calls.count { |c| c[1] == "conversations.open" }
    end

    # Review fixes: the kind of a blocked conversation comes from conversations.info,
    # not its ID prefix. A new group DM can have a C... ID.

    def test_a_blocked_group_dm_with_a_c_id_is_refused_and_never_opened
        r = hub(open: GROUP, blocked: ["C0CS3QSH4LX"]).open_conversation(workspace: "a", users: %w[U0USER2 U0USER1])
        assert_equal false, r[:ok]
        assert_match(/is the blocked group DM C0CS3QSH4LX \(in a\)/, r[:error])
        refute r.key?(:channel)
        refute opened?
        assert_includes @calls, ["tok", "conversations.info", { channel: "C0CS3QSH4LX" }]
    end

    def test_a_blocked_private_channel_does_not_stop_a_group_dm
        priv = { "ok" => true, "channel" => { "id" => "GPRIV", "is_group" => true, "is_private" => true, "is_mpim" => false } }
        r = hub(open: GROUP, blocked: ["GPRIV"], info: priv).open_conversation(workspace: "a", users: %w[U0USER1 U0USER2])
        assert_equal true, r[:ok]
        assert_equal "G0GROUP1", r[:channel]
        refute(@calls.any? { |c| c[1] == "conversations.members" })
    end

    def test_a_blocked_channel_that_needs_a_channel_scope_to_read_is_ignored
        info = ->(p) { { error: "missing_scope", needed: p[:channel].start_with?("G") ? "groups:read" : "channels:read" } }
        r = hub(open: GROUP, blocked: %w[GPRIV C0PUB], info: info).open_conversation(workspace: "a", users: users(2))
        assert_equal true, r[:ok]
        assert_equal "G0GROUP1", r[:channel]
        refute(@calls.any? { |c| c[1] == "conversations.members" })
    end

    def test_a_blocked_conversation_of_unknown_kind_refuses_every_group_dm
        r = hub(open: GROUP, blocked: ["C0X"], info: { "ok" => true, "channel" => { "id" => "C0X" } })
            .open_conversation(workspace: "a", users: users(2))
        assert_equal false, r[:ok]
        assert_match(/could not read the blocked conversation C0X \(in a\)/, r[:error])
        assert_match(/refuses every group DM in a/, r[:error])
        refute opened?
    end

    def test_channel_kind_lookups_are_cached_per_process
        priv = { "ok" => true, "channel" => { "id" => "GPRIV", "is_group" => true, "is_private" => true, "is_mpim" => false } }
        h = hub(open: GROUP, blocked: ["GPRIV"], info: priv)
        2.times { assert_equal true, h.open_conversation(workspace: "a", users: users(2))[:ok] }
        assert_equal 1, @calls.count { |c| c[1] == "conversations.info" }
    end

    # Review fixes: a lookup that fails in one workspace refuses opens only in that
    # workspace. Workspace b blocks conversations and has no token.

    def two_workspaces(open:, b_blocked:)
        @calls = []
        calls = @calls
        responses = { %w[tok auth.test] => ME, %w[tok conversations.open] => open }
        SlackMulti::Hub.new(
            workspaces: [SlackMulti::Workspace.new(name: "a", token: { "env" => "A" }, blocked_channels: []),
                         SlackMulti::Workspace.new(name: "b", token: { "env" => "B" }, blocked_channels: b_blocked)],
            token_resolver: FakeTokens.new({ "A" => "tok" }),
            client_factory: ->(t) { FakeClient.new(t, responses, calls) },
            log: StringIO.new
        )
    end

    def test_a_failed_lookup_in_another_workspace_does_not_stop_opens_in_this_one
        h = two_workspaces(open: DM, b_blocked: %w[DBLOCKED GBLOCKED])
        assert_equal true, h.open_conversation(workspace: "a", users: ["U0USER1"])[:ok]
        h = two_workspaces(open: GROUP, b_blocked: %w[DBLOCKED GBLOCKED])
        assert_equal true, h.open_conversation(workspace: "a", users: users(2))[:ok]
    end

    # The ID Slack returns is checked against the blocklist again after the open.

    def test_a_blocked_conversation_that_slack_opens_is_refused_after_the_open
        opened = { "ok" => true, "channel" => { "id" => "C0BLOCKED", "is_mpim" => true } }
        r = two_workspaces(open: opened, b_blocked: ["C0BLOCKED"]).open_conversation(workspace: "a", users: users(2))
        assert_equal({ workspace: "a", ok: false, error: "the conversation Slack opened is blocked by config" }, r)
        assert opened?
    end

    # Review fix: SlackClient keeps the scope Slack names in a missing_scope reply.

    Res = Struct.new(:code, :body)

    def client_error(body)
        client = SlackMulti::SlackClient.new("tok", transport: ->(_uri, _form) { Res.new("200", JSON.generate(body)) })
        assert_raises(SlackMulti::SlackError) { client.call("conversations.info", channel: "C1") }
    end

    def test_slack_client_reports_the_needed_scope_of_a_missing_scope_error
        e = client_error({ "ok" => false, "error" => "missing_scope", "needed" => "groups:read" })
        assert_instance_of SlackMulti::MissingScope, e
        assert_equal "conversations.info: missing_scope", e.message
        assert_equal "groups:read", e.needed
    end

    def test_slack_client_drops_a_needed_value_that_is_not_a_scope_list
        ["<b>x</b>", { "a" => 1 }, "x" * 300].each do |bad|
            e = client_error({ "ok" => false, "error" => "missing_scope", "needed" => bad })
            assert_instance_of SlackMulti::MissingScope, e
            assert_nil e.needed
        end
        e = client_error({ "ok" => false, "error" => "channel_not_found", "needed" => "groups:read" })
        refute_kind_of SlackMulti::MissingScope, e
    end

    # Review fix: the 1-8 limit applies to the list as given, before duplicates go.

    def test_nine_ids_with_a_duplicate_are_refused_before_slack
        h = hub
        e = assert_raises(SlackMulti::UsageError) { h.open_conversation(workspace: "a", users: users(8) + ["U0USER1"]) }
        assert_match(/users must list 1 to 8 user IDs \(got 9\)/, e.message)
        assert_empty @calls
    end

    def test_duplicates_are_removed
        r = hub.open_conversation(workspace: "a", users: %w[U0USER1 U0USER1])
        assert_equal ["U0USER1"], r[:users]
        assert_equal "dm", r[:kind]
    end

    # Review fixes: a malformed reply is "no conversation ID", not a crash.

    def test_a_channel_that_is_not_an_object_is_no_conversation_id
        r = hub(open: { "ok" => true, "channel" => "D0DM1" }).open_conversation(workspace: "a", users: ["U0USER1"])
        assert_equal({ workspace: "a", ok: false, error: "conversations.open: Slack returned no conversation ID" }, r)
    end

    def test_a_returned_id_that_is_not_a_conversation_id_is_refused
        ["U0USER1", "d0dm1", "#general", ""].each do |bad|
            r = hub(open: { "ok" => true, "channel" => { "id" => bad } }).open_conversation(workspace: "a", users: ["U0USER1"])
            assert_equal({ workspace: "a", ok: false, error: "conversations.open: Slack returned no conversation ID" }, r, bad)
        end
    end
end
