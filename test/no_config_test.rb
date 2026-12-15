# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "slack_multi/mcp_server"

# With no config file the server still starts, so a client (or a directory that
# inspects MCP servers) can run initialize and tools/list. Each tool call returns
# a tool error that names the missing file.
class NoConfigTest < Minitest::Test
    BIN = File.expand_path("../bin/slack-multi-mcp", __dir__)
    REQUESTS = [
        { jsonrpc: "2.0", id: 1, method: "initialize",
          params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "0" } } },
        { jsonrpc: "2.0", method: "notifications/initialized" },
        { jsonrpc: "2.0", id: 2, method: "tools/list" },
        { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "list_workspaces", arguments: {} } },
        { jsonrpc: "2.0", id: 4, method: "tools/call",
          params: { name: "send_message", arguments: { workspace: "w", channel: "C1", text: "x" } } },
    ].freeze

    def tool_error(path)
        "error: #{path}: config file not found (set SLACK_MULTI_CONFIG, or see workspaces.example.yml); " \
            "restart the server after creating it (it reads the config only when it starts)"
    end

    def run_bin(env)
        input = REQUESTS.map { |r| JSON.generate(r) }.join("\n") + "\n"
        Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: input)
    end

    def check_no_config(env, path)
        out, err, status = run_bin(env)
        assert_equal 0, status.exitstatus, err
        assert_equal "slack-multi: #{path}: config file not found " \
                     "(set SLACK_MULTI_CONFIG, or see workspaces.example.yml); " \
                     "tool calls fail until it exists and the server is restarted\n", err
        replies = out.lines.map { |l| JSON.parse(l) }
        assert_equal [1, 2, 3, 4], replies.map { |r| r["id"] }

        assert_equal({ "name" => "slack-multi", "version" => SlackMulti::VERSION }, replies[0].dig("result", "serverInfo"))
        names = replies[1].dig("result", "tools").map { |t| t["name"] }
        assert_equal %w[search read_channel read_thread get_reactions send_message add_reaction open_conversation list_workspaces], names

        replies[2..].each do |r|
            assert_nil r["error"], "a tool error, not a JSON-RPC error"
            assert_equal true, r.dig("result", "isError")
            assert_equal tool_error(path),
                         r.dig("result", "content", 0, "text")
        end
    end

    def test_default_path_missing
        Dir.mktmpdir do |home|
            env = { "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => home }
            check_no_config(env, File.join(home, ".config", "slack-multi", "workspaces.yml"))
        end
    end

    def initialize_reply(env)
        out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: JSON.generate(REQUESTS[0]) + "\n")
        assert_equal 0, status.exitstatus, err
        [JSON.parse(out.lines.first)["result"], err]
    end

    # Running unconfigured is reported at connect time too, in the initialize
    # result's instructions (which clients may show to the user or the model).
    def test_unconfigured_initialize_has_instructions
        Dir.mktmpdir do |home|
            path = File.join(home, ".config", "slack-multi", "workspaces.yml")
            result, = initialize_reply({ "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => home })
            text = result["instructions"]
            assert_kind_of String, text
            assert_includes text, path
            assert_includes text, "workspaces.example.yml"
            assert_includes text, "SLACK_MULTI_CONFIG"
            assert_match(/restart/, text)
        end
    end

    # With a valid config the binary uses the real Hub: initialize has no
    # instructions, nothing goes to stderr, and a tool call reaches the workspace
    # (every tool calls Slack, so the token source here is an unset variable: the
    # call fails inside the workspace, before any network request).
    def test_valid_config_uses_real_hub
        Dir.mktmpdir do |d|
            cfg = File.join(d, "workspaces.yml")
            File.write(cfg, "workspaces:\n  - name: w\n    token:\n      env: SLACK_MULTI_TEST_UNSET_TOKEN\n")
            File.chmod(0o600, cfg)
            env = { "SLACK_MULTI_CONFIG" => cfg, "SLACK_MULTI_TEST_UNSET_TOKEN" => nil }
            result, err = initialize_reply(env)
            assert_equal "", err
            refute result.key?("instructions"), "configured: no instructions"

            out, err, status = run_bin(env)
            assert_equal 0, status.exitstatus, err
            reply = out.lines.map { |l| JSON.parse(l) }.find { |r| r["id"] == 3 }
            data = JSON.parse(reply.dig("result", "content", 0, "text"))
            assert_equal "w", data.dig("workspaces", 0, "workspace")
            assert_equal false, data.dig("workspaces", 0, "ok")
            refute_match(/config file not found/, data.dig("workspaces", 0, "error"))
        end
    end

    # A valid value for each required argument any tool declares. A tool with a
    # required argument not listed here fails the test, so the list stays complete.
    VALID_ARGS = {
        "query" => "x", "workspace" => "w", "channel" => "C0123ABCD", "ts" => "1712345678.000100",
        "text" => "x", "emoji" => "white_check_mark", "users" => ["U0123ABCD"],
    }.freeze

    # Every tool that tools/list returns, called with valid arguments, gets the
    # config error as a tool error (never a JSON-RPC or internal error).
    def test_every_listed_tool_returns_config_error
        Dir.mktmpdir do |home|
            env = { "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => home }
            path = File.join(home, ".config", "slack-multi", "workspaces.yml")
            list = JSON.generate({ jsonrpc: "2.0", id: 1, method: "tools/list" }) + "\n"
            out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: list)
            assert_equal 0, status.exitstatus, err
            tools = JSON.parse(out)["result"]["tools"]
            refute_empty tools

            calls = tools.each_with_index.map do |t, i|
                required = t.dig("inputSchema", "required") || []
                missing = required - VALID_ARGS.keys
                assert_empty missing, "#{t["name"]}: add a valid value for #{missing.inspect} to VALID_ARGS"
                args = VALID_ARGS.slice(*required)
                JSON.generate({ jsonrpc: "2.0", id: i + 1, method: "tools/call", params: { name: t["name"], arguments: args } })
            end
            out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: calls.join("\n") + "\n")
            assert_equal 0, status.exitstatus, err
            replies = out.lines.map { |l| JSON.parse(l) }
            assert_equal tools.size, replies.size
            replies.zip(tools).each do |r, t|
                assert_nil r["error"], "#{t["name"]}: a tool error, not a JSON-RPC error"
                assert_equal true, r.dig("result", "isError"), t["name"]
                assert_equal tool_error(path),
                             r.dig("result", "content", 0, "text"), t["name"]
            end
        end
    end

    # The unconfigured hub has no list of tool names to keep in step with the
    # server: any tool method, including one added later, raises the config error.
    def test_unconfigured_hub_refuses_any_tool_method
        hub = SlackMulti::UnconfiguredHub.new("no config")
        e = assert_raises(SlackMulti::UsageError) { hub.some_future_tool(workspace: "w") }
        assert_equal "no config", e.message
        assert hub.respond_to?(:some_future_tool)
        refute hub.respond_to?(:to_str), "never pretends to be a string"
        assert_raises(NoMethodError) { hub.to_str }
    end

    # The version in server.json (the MCP Registry entry) matches the version the
    # server reports.
    def test_server_json_version_matches
        server_json = JSON.parse(File.read(File.expand_path("../server.json", __dir__)))
        assert_equal SlackMulti::VERSION, server_json["version"]
    end

    def check_unreadable(path, env = { "SLACK_MULTI_CONFIG" => path })
        out, err, status = run_bin(env)
        assert_equal 1, status.exitstatus, err
        assert_equal "", out
        yield err
    end

    # A config file that exists but cannot be read stops the server before any reply.
    def test_unreadable_config_exits_1
        skip "root can read a mode 000 file" if Process.euid.zero?
        Dir.mktmpdir do |d|
            path = File.join(d, "workspaces.yml")
            File.write(path, "workspaces: []\n")
            File.chmod(0o000, path)
            check_unreadable(path) { |err| assert_equal "slack-multi: #{path}: cannot read config: EACCES\n", err }
        ensure
            File.chmod(0o600, path) if path && File.exist?(path)
        end
    end

    def test_directory_as_config_exits_1
        Dir.mktmpdir do |d|
            path = File.join(d, "workspaces.yml")
            Dir.mkdir(path, 0o700)
            check_unreadable(path) { |err| assert_equal "slack-multi: #{path}: cannot read config: EISDIR\n", err }
        end
    end

    # A HOME whose default config path is set up by the block. Something is at the
    # default path, so the server must not start unconfigured.
    def at_default_path
        Dir.mktmpdir do |home|
            path = File.join(home, ".config", "slack-multi", "workspaces.yml")
            FileUtils.mkdir_p(File.dirname(path))
            yield path, { "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => home }
        end
    end

    def test_default_path_directory_exits_1
        at_default_path do |path, env|
            Dir.mkdir(path, 0o700)
            check_unreadable(path, env) { |err| assert_equal "slack-multi: #{path}: cannot read config: EISDIR\n", err }
        end
    end

    # A dangling symlink at the default path is a broken setup, not a fresh install.
    def test_default_path_dangling_symlink_exits_1
        at_default_path do |path, env|
            File.symlink(File.join(File.dirname(path), "gone.yml"), path)
            check_unreadable(path, env) do |err|
                assert_equal "slack-multi: #{path}: config symlink points to a missing file\n", err
            end
        end
    end

    def check_explicit_missing(path)
        out, err, status = run_bin({ "SLACK_MULTI_CONFIG" => path })
        assert_equal 1, status.exitstatus, err
        assert_equal "", out
        assert_equal "slack-multi: #{path}: config file not found (named by SLACK_MULTI_CONFIG)\n", err
    end

    # Only the default path may be missing. A path set in SLACK_MULTI_CONFIG names a
    # file the user meant to use, so a missing one stops the server before any reply.
    def test_explicit_path_missing_exits_1
        Dir.mktmpdir { |d| check_explicit_missing(File.join(d, "missing.yml")) }
    end

    def test_explicit_path_dangling_symlink_exits_1
        Dir.mktmpdir do |d|
            link = File.join(d, "link.yml")
            File.symlink(File.join(d, "gone.yml"), link)
            check_unreadable(link) do |err|
                assert_equal "slack-multi: #{link}: config symlink points to a missing file\n", err
            end
        end
    end

    # Only a missing file starts the server. A file that is there but bad still
    # stops it before any reply.
    def test_bad_config_still_exits_1_before_initialize
        Dir.mktmpdir do |d|
            bad = File.join(d, "bad.yml")
            File.write(bad, "workspaces: [\n")
            File.chmod(0o600, bad)
            out, err, status = run_bin({ "SLACK_MULTI_CONFIG" => bad })
            assert_equal 1, status.exitstatus
            assert_equal "", out
            assert_match(/\Aslack-multi: #{Regexp.escape(bad)}: invalid YAML/, err)
        end
    end
end
