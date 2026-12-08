# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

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

    def run_bin(env)
        input = REQUESTS.map { |r| JSON.generate(r) }.join("\n") + "\n"
        Open3.capture3(env, RbConfig.ruby, BIN, stdin_data: input)
    end

    def check_no_config(env, path)
        out, err, status = run_bin(env)
        assert_equal 0, status.exitstatus, err
        assert_equal "slack-multi: #{path}: config file not found " \
                     "(set SLACK_MULTI_CONFIG, or see workspaces.example.yml); " \
                     "tool calls fail until it exists\n", err
        replies = out.lines.map { |l| JSON.parse(l) }
        assert_equal [1, 2, 3, 4], replies.map { |r| r["id"] }

        assert_equal({ "name" => "slack-multi", "version" => "1.0.0" }, replies[0].dig("result", "serverInfo"))
        names = replies[1].dig("result", "tools").map { |t| t["name"] }
        assert_equal %w[search read_channel read_thread get_reactions send_message add_reaction list_workspaces], names

        replies[2..].each do |r|
            assert_nil r["error"], "a tool error, not a JSON-RPC error"
            assert_equal true, r.dig("result", "isError")
            assert_equal "error: #{path}: config file not found (set SLACK_MULTI_CONFIG, or see workspaces.example.yml)",
                         r.dig("result", "content", 0, "text")
        end
    end

    def test_default_path_missing
        Dir.mktmpdir do |home|
            env = { "SLACK_MULTI_CONFIG" => nil, "XDG_CONFIG_HOME" => "", "HOME" => home }
            check_no_config(env, File.join(home, ".config", "slack-multi", "workspaces.yml"))
        end
    end

    def check_explicit_missing(path)
        out, err, status = run_bin({ "SLACK_MULTI_CONFIG" => path })
        assert_equal 1, status.exitstatus, err
        assert_equal "", out
        assert_equal "slack-multi: #{path}: config file not found " \
                     "(set SLACK_MULTI_CONFIG, or see workspaces.example.yml)\n", err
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
            check_explicit_missing(link)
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
