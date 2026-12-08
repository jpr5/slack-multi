# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/mcp_server"

# Fake, token-shaped values. They are built at runtime so no file holds one literally.
FAKE_TOKEN = ["xoxp", "FAKE", "0000"].join("-")

class TokenResolverSafetyTest < Minitest::Test
    Status = Struct.new(:success?, :exitstatus)

    def test_failing_command_output_never_reaches_the_error
        runner = ->(*_argv) { ["#{FAKE_TOKEN}\n", "debug: token=#{FAKE_TOKEN}\n", Status.new(false, 4)] }
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new(runner: runner).fetch("command" => ["get-token"]) }
        refute_match(/#{FAKE_TOKEN}/, e.message)
        refute_match(/debug/, e.message)
        assert_match(/get-token.*exit 4/, e.message)
    end

    def test_real_command_that_prints_the_token_to_stderr_and_fails
        cmd = "printf 'debug: token=%s\\n' #{FAKE_TOKEN} >&2; exit 3"
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new.fetch("command" => cmd) }
        refute_match(/#{FAKE_TOKEN}/, e.message)
        assert_match(/exit 3/, e.message)
    end

    def test_signal_killed_command_names_the_signal
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new.fetch("command" => "kill -TERM $$") }
        assert_match(/signal TERM/, e.message)
    end

    def test_token_shaped_program_name_is_not_echoed
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new.fetch("command" => [FAKE_TOKEN]) }
        refute_match(/#{FAKE_TOKEN}/, e.message)
        assert_match(/\(redacted\) not found or not executable/, e.message)
    end

    def test_env_name_that_is_a_token_is_refused_without_echo
        r = SlackMulti::TokenResolver.new(env: { FAKE_TOKEN => "x" })
        e = assert_raises(SlackMulti::TokenError) { r.fetch("env" => FAKE_TOKEN) }
        refute_match(/#{FAKE_TOKEN}/, e.message)
        assert_match(/not a valid/, e.message)
        e = assert_raises(SlackMulti::TokenError) { r.fetch("env" => "SLACK_UNSET_VAR") }
        assert_match(/SLACK_UNSET_VAR is not set/, e.message)
    end

    def test_command_times_out_and_kills_its_process_group
        Dir.mktmpdir do |d|
            pidfile = File.join(d, "pid")
            cmd = "sleep 30 & echo $! > #{pidfile}; wait"
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new(timeout: 0.5).fetch("command" => cmd) }
            elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            assert_match(/timed out after 0.5s/, e.message)
            assert_operator elapsed, :<, 5
            grandchild = File.read(pidfile).to_i
            assert_operator grandchild, :>, 0
            # The killed grandchild is reaped by init, not by us, so it can linger
            # as a zombie for a moment. Wait up to 1 s for it to disappear.
            gone_by = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
            alive = true
            while alive && Process.clock_gettime(Process::CLOCK_MONOTONIC) < gone_by
                begin
                    Process.kill(0, grandchild)
                    sleep 0.02
                rescue Errno::ESRCH
                    alive = false
                end
            end
            refute alive, "the background sleep in the command's process group was killed"
        end
    end

    def test_resolved_tokens_are_cached_and_concurrent_callers_resolve_once
        calls = Queue.new
        runner = ->(*argv) { calls << argv; sleep 0.05; ["tok-#{argv.last}\n", "", Status.new(true, 0)] }
        r = SlackMulti::TokenResolver.new(runner: runner)
        threads = 10.times.map { |i| Thread.new { r.fetch("command" => ["get", (i.even? ? "a" : "b")]) } }
        assert_equal %w[tok-a tok-b], threads.map(&:value).uniq.sort
        assert_equal 2, calls.size, "one resolution per distinct source"
        r.fetch(command: ["get", "a"])
        assert_equal 2, calls.size, "symbol and string keys share a cache entry"
    end

    def test_failures_are_not_cached
        n = 0
        runner = ->(*_argv) { n += 1; n == 1 ? ["", "", Status.new(false, 1)] : ["tok\n", "", Status.new(true, 0)] }
        r = SlackMulti::TokenResolver.new(runner: runner)
        assert_raises(SlackMulti::TokenError) { r.fetch("command" => ["x"]) }
        assert_equal "tok", r.fetch("command" => ["x"])
        assert_equal 2, n
    end

    def test_inspect_and_to_s_hide_cached_tokens
        r = SlackMulti::TokenResolver.new(env: { "SLACK_A" => FAKE_TOKEN })
        assert_equal FAKE_TOKEN, r.fetch("env" => "SLACK_A")
        refute_match(/#{FAKE_TOKEN}/, r.inspect)
        refute_match(/#{FAKE_TOKEN}/, r.to_s)
    end
end

class ConfigSafetyTest < Minitest::Test
    def with_config(body, mode: 0o600)
        Dir.mktmpdir do |d|
            p = File.join(d, "workspaces.yml")
            File.write(p, body)
            File.chmod(mode, p)
            yield p
        end
    end

    def refused(body)
        with_config(body) do |p|
            e = assert_raises(SlackMulti::ConfigError) { SlackMulti.load_workspaces(p) }
            refute_match(/#{FAKE_TOKEN}/, e.message)
            assert_includes e.message, p
            return e
        end
    end

    def test_config_error_is_an_argument_error
        assert_operator SlackMulti::ConfigError, :<, ArgumentError
    end

    def test_token_value_anywhere_in_an_entry_is_refused
        [
            "token: { xoxp: #{FAKE_TOKEN} }",
            "token: { command: [echo, #{FAKE_TOKEN}] }",
            "token: { env: #{FAKE_TOKEN} }",
            "token: { op: #{FAKE_TOKEN} }",
            "token: { env: A }\n    team_id: #{FAKE_TOKEN}",
            "token: { env: A }\n    blocked_channels: [#{FAKE_TOKEN}]",
            "token: { env: A, #{FAKE_TOKEN}: 1 }",
        ].each do |tok|
            e = refused("workspaces:\n  - name: a\n    #{tok}\n")
            assert_match(/looks like a Slack token/, e.message, tok)
        end
        e = refused("workspaces:\n  - name: #{FAKE_TOKEN}\n    token: { env: A }\n")
        assert_match(/looks like a Slack token/, e.message)
    end

    def test_token_string_as_the_token_source_is_refused
        e = refused("workspaces:\n  - name: a\n    token: #{FAKE_TOKEN}\n")
        assert_match(/looks like a Slack token/, e.message)
    end

    def test_token_source_needs_exactly_one_known_key
        assert_match(/unknown token source key 'value'/, refused("workspaces:\n  - name: a\n    token: { value: xyz }\n").message)
        assert_match(/unknown token source key 'file'/, refused("workspaces:\n  - name: a\n    token: { file: /x }\n").message)
        assert_match(/exactly one of env, command or op/, refused("workspaces:\n  - name: a\n    token: { env: A, command: [x] }\n").message)
        assert_match(/exactly one of env, command or op/, refused("workspaces:\n  - name: a\n    token: {}\n").message)
        assert_match(/account.*only with op/, refused("workspaces:\n  - name: a\n    token: { env: A, account: b }\n").message)
    end

    def test_token_source_value_types_are_checked
        assert_match(/env/, refused("workspaces:\n  - name: a\n    token: { env: [A] }\n").message)
        assert_match(/env/, refused("workspaces:\n  - name: a\n    token: { env: not-a-var }\n").message)
        assert_match(/command/, refused("workspaces:\n  - name: a\n    token: { command: 5 }\n").message)
        assert_match(/command/, refused("workspaces:\n  - name: a\n    token: { command: [] }\n").message)
        assert_match(/command/, refused("workspaces:\n  - name: a\n    token: { command: [a, [b]] }\n").message)
        assert_match(/op/, refused("workspaces:\n  - name: a\n    token: { op: 1 }\n").message)
        assert_match(/account/, refused("workspaces:\n  - name: a\n    token: { op: \"op://v/i/f\", account: [b] }\n").message)
    end

    def test_malformed_shapes_are_config_errors
        assert_match(/mapping/, refused("- a\n- b\n").message)
        assert_match(/'workspaces' list/, refused("workspaces: just-a-string\n").message)
        assert_match(/'workspaces' list/, refused("other: 1\n").message)
        assert_match(/workspace 1 is not a mapping/, refused("workspaces:\n  - just-a-string\n").message)
        assert_match(/workspace 1 is missing 'name'/, refused("workspaces:\n  - token: { env: A }\n").message)
        assert_match(/workspace a needs a 'token' source/, refused("workspaces:\n  - name: a\n").message)
        assert_match(/YAML/, refused("workspaces: [\n  - name: a\n").message)
        assert_match(/OpenStruct/, refused("workspaces:\n  - name: a\n    token: !ruby/object:OpenStruct { env: A }\n").message)
    end

    def test_missing_config_file_is_a_config_error
        e = assert_raises(SlackMulti::ConfigError) { SlackMulti.load_workspaces("/nonexistent/slack-multi/w.yml") }
        assert_match(%r{/nonexistent/slack-multi/w.yml: config file not found}, e.message)
    end

    def test_group_or_world_writable_config_warns_but_loads
        with_config("workspaces:\n  - name: a\n    token: { env: A }\n", mode: 0o666) do |p|
            ws = nil
            assert_output(nil, /#{Regexp.escape(p)} is group- or world-writable/) { ws = SlackMulti.load_workspaces(p) }
            assert_equal "a", ws.first.name
        end
        with_config("workspaces:\n  - name: a\n    token: { env: A }\n") do |p|
            assert_output(nil, "") { SlackMulti.load_workspaces(p) }
        end
    end

    def test_config_path_treats_empty_or_relative_xdg_as_unset
        home = File.expand_path("~")
        assert_equal "#{home}/.config/slack-multi/workspaces.yml", SlackMulti.config_path({ "XDG_CONFIG_HOME" => "" })
        assert_equal "#{home}/.config/slack-multi/workspaces.yml", SlackMulti.config_path({ "XDG_CONFIG_HOME" => "rel" })
        assert_equal "#{home}/.config/slack-multi/workspaces.yml", SlackMulti.config_path({})
        assert_equal "/x/slack-multi/workspaces.yml", SlackMulti.config_path({ "XDG_CONFIG_HOME" => "/x" })
        assert_equal "/c.yml", SlackMulti.config_path({ "SLACK_MULTI_CONFIG" => "/c.yml", "XDG_CONFIG_HOME" => "/x" })
        assert_equal "/x/slack-multi/workspaces.yml", SlackMulti.config_path({ "SLACK_MULTI_CONFIG" => "", "XDG_CONFIG_HOME" => "/x" })
    end
end

class BinConfigErrorTest < Minitest::Test
    BIN = File.expand_path("../bin/slack-multi-mcp", __dir__)

    def run_bin(env)
        Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: "")
    end

    def test_bad_config_prints_one_line_and_exits_1
        Dir.mktmpdir do |d|
            bad = File.join(d, "bad.yml")
            File.write(bad, "workspaces: [\n")
            File.chmod(0o600, bad) # else a umask 002 run adds the group-writable warning line
            default = File.join(d, ".config", "slack-multi", "workspaces.yml")
            FileUtils.mkdir_p(File.dirname(default))
            FileUtils.cp(bad, default)
            # A missing file does not stop the server: see no_config_test.rb.
            [
                { "SLACK_MULTI_CONFIG" => bad },
                { "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => d },
            ].each do |env|
                out, err, status = run_bin(env)
                assert_equal 1, status.exitstatus, err
                assert_equal "", out
                assert_equal 1, err.lines.size, err
                assert_match(/\Aslack-multi: /, err)
                refute_match(/\.rb:\d+/, err)
                refute_match(%r{\Aslack-multi: /slack-multi/}, err)
            end
        end
    end
end

# A Slack stand-in that accepts only the tokens in `valid`; any other token gets `error`.
class RotatingSlack
    attr_reader :calls

    def initialize(valid, error: "token_revoked")
        @valid = valid
        @error = error
        @calls = []
    end

    def client(token)
        slack = self
        Object.new.tap do |c|
            c.define_singleton_method(:call) do |method, _params = {}|
                slack.calls << [token, method]
                raise SlackMulti::SlackError, "#{method}: #{slack.error_for(token)}" unless slack.valid?(token)
                { "ok" => true, "team" => "T", "channel" => "C1", "ts" => "1.0", "permalink" => "https://x/p1" }
            end
        end
    end

    def valid?(token) = @valid.include?(token)
    def error_for(_token) = @error
    def rotate!(valid) = @valid.replace(valid)
end

class AuthRetryTest < Minitest::Test
    def hub(env, slack)
        ws = SlackMulti::Workspace.new(name: "a", token: { "env" => "SLACK_A" }, blocked_channels: [])
        SlackMulti::Hub.new(workspaces: [ws], token_resolver: SlackMulti::TokenResolver.new(env: env),
                            client_factory: ->(t) { slack.client(t) })
    end

    %w[invalid_auth token_revoked token_expired].each do |code|
        define_method("test_rotated_token_is_picked_up_after_#{code}") do
            env = { "SLACK_A" => "tok-old" }
            slack = RotatingSlack.new(["tok-old"], error: code)
            h = hub(env, slack)
            assert h.list_workspaces[:workspaces].first[:ok]
            env["SLACK_A"] = "tok-new"
            slack.rotate!(["tok-new"])
            r = h.list_workspaces[:workspaces].first
            assert r[:ok], r[:error]
            assert_equal [%w[tok-old auth.test], %w[tok-old auth.test], %w[tok-new auth.test]], slack.calls
            h.list_workspaces
            assert_equal %w[tok-new auth.test], slack.calls.last, "the new token is cached"
            assert_equal 4, slack.calls.size
        end
    end

    def test_unchanged_token_is_not_retried
        env = { "SLACK_A" => "tok-old" }
        slack = RotatingSlack.new([])
        r = hub(env, slack).list_workspaces[:workspaces].first
        refute r[:ok]
        assert_match(/token_revoked/, r[:error])
        assert_equal 1, slack.calls.size
    end

    # The source gives a new (also rejected) token on every read, so only the
    # one-retry bound stops the hub: a loop would keep reading and retrying.
    def test_retry_happens_once
        reads = 0
        env = Object.new
        env.define_singleton_method(:[]) { |_name| "tok-#{reads += 1}" }
        slack = RotatingSlack.new([])
        r = hub(env, slack).list_workspaces[:workspaces].first
        refute r[:ok]
        assert_equal [%w[tok-1 auth.test], %w[tok-2 auth.test]], slack.calls
        assert_equal 2, reads
    end

    def test_other_slack_errors_keep_the_cached_token
        env = { "SLACK_A" => "tok-old" }
        slack = RotatingSlack.new(["tok-old"])
        h = hub(env, slack)
        h.list_workspaces
        slack.rotate!([])
        slack.define_singleton_method(:error_for) { |_t| "channel_not_found" }
        env["SLACK_A"] = "tok-new"
        refute h.list_workspaces[:workspaces].first[:ok]
        assert_equal %w[tok-old auth.test], slack.calls.last
        assert_equal 2, slack.calls.size
    end

    def test_send_message_is_retried_after_a_rejected_post
        env = { "SLACK_A" => "tok-old" }
        slack = RotatingSlack.new(["tok-old"])
        h = hub(env, slack)
        h.list_workspaces
        env["SLACK_A"] = "tok-new"
        slack.rotate!(["tok-new"])
        r = h.send_message(workspace: "a", channel: "C1", text: "hi")
        assert_equal "https://x/p1", r[:permalink]
        posts = slack.calls.select { |c| c[1] == "chat.postMessage" }
        assert_equal [%w[tok-old chat.postMessage], %w[tok-new chat.postMessage]], posts
    end
end

class SlackClientRedactionTest < Minitest::Test
    def test_inspect_and_to_s_hide_the_token
        c = SlackMulti::SlackClient.new(FAKE_TOKEN)
        refute_match(/#{FAKE_TOKEN}/, c.inspect)
        refute_match(/#{FAKE_TOKEN}/, c.to_s)
        refute_match(/#{FAKE_TOKEN}/, [c].inspect)
        assert_match(/SlackClient/, c.inspect)
    end
end
