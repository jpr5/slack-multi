# frozen_string_literal: true

require "minitest/autorun"
require "net/http"
require "stringio"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/mcp_server"

# Hub auth retry, error reporting and the search blocklist, run through a real
# TokenResolver (with a counting runner) and a real SlackClient (with a stub transport).
class R2bHubRetryTest < Minitest::Test
    Status = Struct.new(:success?, :exitstatus)
    Res = Struct.new(:code, :body) do
        def [](_name) = nil
    end

    # A token command whose output is given per run by `outputs` (a String is the
    # token, :fail exits 1). Counts runs.
    class CountingRunner
        attr_reader :runs

        def initialize(outputs)
            @outputs = outputs
            @runs = 0
        end

        def call(*_argv)
            out = @outputs[[@runs, @outputs.size - 1].min]
            @runs += 1
            out == :fail ? ["", "", Status.new(false, 1)] : ["#{out}\n", "", Status.new(true, 0)]
        end
    end

    class Clock
        attr_accessor :now

        def initialize = @now = 1000.0
        def call = @now
    end

    def setup
        @calls = []
        @log = StringIO.new
        @clock = Clock.new
    end

    # `respond` maps (token, method) to a body Hash, or raises.
    def hub(runner, blocked: [], &respond)
        ws = SlackMulti::Workspace.new(name: "a", token: { "command" => ["tok"] }, blocked_channels: blocked)
        calls = @calls
        factory = lambda do |token|
            transport = lambda do |uri, _form|
                method = uri.path.delete_prefix("/api/")
                calls << [token, method]
                Res.new("200", JSON.generate(respond.call(token, method)))
            end
            SlackMulti::SlackClient.new(token, transport: transport)
        end
        SlackMulti::Hub.new(workspaces: [ws], token_resolver: SlackMulti::TokenResolver.new(runner: runner),
                            client_factory: factory, log: @log, clock: @clock)
    end

    def revoked = ->(_t, _m) { { ok: false, error: "token_revoked" } }

    def test_unchanged_revoked_token_is_not_re_read_on_every_call
        runner = CountingRunner.new(["tok-a"])
        h = hub(runner, &revoked)
        3.times do
            r = h.list_workspaces[:workspaces].first
            refute r[:ok]
            assert_equal "auth.test: token_revoked", r[:error]
        end
        assert_equal 2, runner.runs, "one initial read and one re-read, not one re-read per call"
        assert_equal 3, @calls.size
    end

    def test_revoked_token_is_re_read_again_after_the_backoff
        runner = CountingRunner.new(["tok-a", "tok-a", "tok-b"])
        h = hub(runner) { |t, _m| t == "tok-b" ? { ok: true, team: "T" } : { ok: false, error: "token_revoked" } }
        refute h.list_workspaces[:workspaces].first[:ok]
        @clock.now += 30
        refute h.list_workspaces[:workspaces].first[:ok]
        assert_equal 2, runner.runs
        @clock.now += SlackMulti::Hub::REREAD_BACKOFF
        r = h.list_workspaces[:workspaces].first
        assert r[:ok], r[:error]
        assert_equal 3, runner.runs
    end

    def test_failed_re_read_reports_the_original_slack_error_too
        runner = CountingRunner.new(["tok-a", :fail])
        r = hub(runner, &revoked).list_workspaces[:workspaces].first
        refute r[:ok]
        assert_match(/\Aauth\.test: token_revoked; re-reading the token failed: token command tok failed \(exit 1\)\z/, r[:error])
    end

    %w[not_authed account_inactive].each do |code|
        define_method("test_#{code}_re_reads_the_token") do
            runner = CountingRunner.new(["tok-a", "tok-b"])
            r = hub(runner) { |t, _m| t == "tok-b" ? { ok: true, team: "T" } : { ok: false, error: code } }
                .list_workspaces[:workspaces].first
            assert r[:ok], r[:error]
            assert_equal [%w[tok-a auth.test], %w[tok-b auth.test]], @calls
        end
    end

    def test_unexpected_error_is_logged_with_class_and_backtrace
        runner = CountingRunner.new(["tok-a"])
        r = hub(runner) { |_t, _m| { ok: true, messages: [1] } }.read_channel(workspace: "a", channel: "C1")
        assert_equal "unexpected error (TypeError)", r[:error]
        lines = @log.string.lines
        assert_equal 1, lines.size, @log.string
        assert_match(/\Aslack-multi: internal error: TypeError \(.*hub\.rb:\d+:in .+\)\n\z/, lines.first)
    end

    # The message of an unexpected error can quote a response body, so it is not logged.
    def test_unexpected_error_message_is_not_logged
        r = hub(CountingRunner.new(["tok-a"])) { |_t, _m| raise JSON::ParserError, "unexpected token at '<html>secret'" }
            .read_channel(workspace: "a", channel: "C1")
        assert_equal "unexpected error (JSON::ParserError)", r[:error]
        assert_match(/internal error: JSON::ParserError/, @log.string)
        refute_includes @log.string, "secret"
    end

    def raising(error)
        ->(_t, m) { %w[chat.postMessage reactions.add].include?(m) ? raise(error) : { ok: true } }
    end

    [Net::ReadTimeout, Errno::ECONNRESET, EOFError].each do |klass|
        define_method("test_send_message_#{klass.name.gsub("::", "_")}_reports_outcome_unknown") do
            r = hub(CountingRunner.new(["tok-a"]), &raising(klass)).send_message(workspace: "a", channel: "C1", text: "hi")
            refute r[:ok]
            assert_equal "chat.postMessage: outcome_unknown (#{klass}); the message may have been posted, " \
                         "check before retrying", r[:error]
        end
    end

    def test_add_reaction_timeout_reports_outcome_unknown
        r = hub(CountingRunner.new(["tok-a"]), &raising(Net::ReadTimeout))
            .add_reaction(workspace: "a", channel: "C1", ts: "1.0", emoji: "tada")
        assert_equal "reactions.add: outcome_unknown (Net::ReadTimeout); the reaction may have been added, " \
                     "check before retrying", r[:error]
    end

    def test_write_that_never_connected_is_a_plain_network_error
        [Net::OpenTimeout, Errno::ECONNREFUSED, SocketError].each do |klass|
            r = hub(CountingRunner.new(["tok-a"]), &raising(klass)).send_message(workspace: "a", channel: "C1", text: "hi")
            assert_equal "network error (#{klass})", r[:error]
        end
    end

    def test_read_timeout_on_a_read_stays_a_network_error
        r = hub(CountingRunner.new(["tok-a"])) { |_t, _m| raise Net::ReadTimeout }.read_channel(workspace: "a", channel: "C1")
        assert_equal "network error (Net::ReadTimeout)", r[:error]
    end

    def test_search_drops_matches_without_a_conversation_id
        matches = [
            { text: "no channel", ts: "5.0" },
            { text: "channel not a map", ts: "4.0", channel: "C1" },
            { text: "id not a string", ts: "3.0", channel: { id: 7 } },
            { text: "id not an ID", ts: "2.5", channel: { id: "general" } },
            { text: "blocked", ts: "2.0", channel: { id: "CBLOCKED1" } },
            "not a match",
            { text: "ok", ts: "1.0", channel: { id: "COK1" } },
        ]
        r = hub(CountingRunner.new(["tok-a"]), blocked: ["CBLOCKED1"]) { |_t, _m| { ok: true, messages: { matches: matches } } }
            .search(query: "x")
        assert_equal [{ workspace: "a", ok: true, returned: 1 }], r[:workspaces]
        assert_equal ["ok"], r[:matches].map { |m| m[:text] }
    end
end
