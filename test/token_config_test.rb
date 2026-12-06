# frozen_string_literal: true

require "minitest/autorun"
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
            alive = begin
                Process.kill(0, grandchild)
                true
            rescue Errno::ESRCH
                false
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
