# frozen_string_literal: true

require "minitest/autorun"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/hub"

class TokenSourceErrorTypingTest < Minitest::Test
    Status = Struct.new(:success?, :exitstatus)

    def ws(token)
        SlackMulti::Workspace.new(name: "a", team_id: "TA", domain: "a", token: token, blocked_channels: [])
    end

    def test_spawn_failures_are_token_errors_not_network_errors
        [Errno::EMFILE, Errno::ENOEXEC, Errno::E2BIG, IOError].each do |klass|
            runner = ->(*_argv) { raise klass }
            e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new(runner: runner).fetch("command" => ["get-token"]) }
            assert_equal "token command get-token: could not run (#{klass.name.split("::").last})", e.message
        end
    end

    def test_spawn_failure_reaches_the_hub_as_a_token_source_error
        runner = ->(*_argv) { raise Errno::EMFILE }
        hub = SlackMulti::Hub.new(workspaces: [ws("op" => "op://v/i/f")],
                                  token_resolver: SlackMulti::TokenResolver.new(runner: runner),
                                  client_factory: ->(_t) { flunk "no client without a token" })
        res = hub.read_channel(workspace: "a", channel: "C1")
        assert_equal false, res[:ok]
        assert_equal "op read: could not run (EMFILE)", res[:error]
    end

    def test_not_found_message_is_unchanged
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new.fetch("command" => ["/nonexistent/get-token"]) }
        assert_equal "token command get-token: get-token not found or not executable", e.message
    end

    def test_multi_line_or_whitespace_tokens_are_refused_without_echo
        ["a\nb\n", "tokpart1 tokpart2", "tok\tx", "tok\rx", "tok\x01x"].each do |out|
            runner = ->(*_argv) { [out, "", Status.new(true, 0)] }
            e = assert_raises(SlackMulti::TokenError, out.inspect) { SlackMulti::TokenResolver.new(runner: runner).fetch("command" => ["x"]) }
            assert_equal "token source returned more than one line or whitespace", e.message
        end
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new(env: { "T" => "x y" }).fetch("env" => "T") }
        assert_equal "token source returned more than one line or whitespace", e.message
    end

    def test_real_command_printing_two_lines_is_refused
        e = assert_raises(SlackMulti::TokenError) { SlackMulti::TokenResolver.new.fetch("command" => "printf 'a\\nb\\n'") }
        assert_equal "token source returned more than one line or whitespace", e.message
    end

    def test_surrounding_whitespace_is_still_stripped
        runner = ->(*_argv) { ["  tok-1\n", "", Status.new(true, 0)] }
        assert_equal "tok-1", SlackMulti::TokenResolver.new(runner: runner).fetch("command" => ["x"])
    end

    def test_cached_token_does_not_wait_behind_a_slow_resolve
        release = Queue.new
        started = Queue.new
        runner = lambda do |*argv|
            if argv.last == "slow"
                started << true
                release.pop
            end
            ["tok-#{argv.last}\n", "", Status.new(true, 0)]
        end
        r = SlackMulti::TokenResolver.new(runner: runner)
        assert_equal "tok-fast", r.fetch("command" => ["get", "fast"])
        slow = Thread.new { r.fetch("command" => ["get", "slow"]) }
        started.pop
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_equal "tok-fast", r.fetch("command" => ["get", "fast"])
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 0.5
        release << true
        assert_equal "tok-slow", slow.value
    end

    def test_uncached_resolution_stays_serialized
        running = 0
        peak = 0
        m = Mutex.new
        runner = lambda do |*argv|
            m.synchronize { running += 1; peak = [peak, running].max }
            sleep 0.05
            m.synchronize { running -= 1 }
            ["tok-#{argv.last}\n", "", Status.new(true, 0)]
        end
        r = SlackMulti::TokenResolver.new(runner: runner)
        threads = 6.times.map { |i| Thread.new { r.fetch("command" => ["get", i.to_s]) } }
        assert_equal 6.times.map { |i| "tok-#{i}" }, threads.map(&:value)
        assert_equal 1, peak, "one source resolves at a time"
    end
end

class SlackClientErrorCodeTest < Minitest::Test
    Res = Struct.new(:code, :body) do
        def [](_k) = nil
    end

    def error_for(body)
        c = SlackMulti::SlackClient.new("t", transport: ->(_u, _f) { Res.new("200", body) })
        assert_raises(SlackMulti::SlackError) { c.call("conversations.history", channel: "C1") }.message
    end

    def test_slack_error_codes_pass_through
        assert_equal "conversations.history: channel_not_found", error_for('{"ok":false,"error":"channel_not_found"}')
        assert_equal "conversations.history: unknown_error", error_for('{"ok":false}')
    end

    def test_non_code_error_values_are_not_echoed
        ['{"ok":false,"error":{"m":"obj"}}', '{"ok":false,"error":["a"]}', '{"ok":false,"error":42}',
         %({"ok":false,"error":"#{"x" * 65}"}), '{"ok":false,"error":"Bad thing: see <html>"}',
         '{"ok":false,"error":"bad\ncode"}'].each do |body|
            assert_equal "conversations.history: unknown_error", error_for(body), body
        end
    end
end
