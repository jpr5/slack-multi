# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/workspaces"

# Strict config validation: the whole file is scanned for token values, unknown
# keys are refused, and each field has one accepted type.
class StrictConfigTest < Minitest::Test
    FAKE = ["xoxp", "FAKE", "0000"].join("-")
    BIN = File.expand_path("../bin/slack-multi-mcp", __dir__)
    ENTRY = "workspaces:\n  - name: a\n    token: { env: A }\n"

    def with_config(body)
        Dir.mktmpdir do |d|
            p = File.join(d, "workspaces.yml")
            File.write(p, body)
            File.chmod(0o600, p)
            yield p
        end
    end

    def loads(body)
        with_config(body) { |p| SlackMulti.load_workspaces(p) }
    end

    def refused(body, pattern)
        with_config(body) do |p|
            e = assert_raises(SlackMulti::ConfigError, body) { SlackMulti.load_workspaces(p) }
            assert_match(pattern, e.message, body)
            refute_includes e.message, FAKE
            assert_equal 1, e.message.lines.size
            assert e.message.start_with?("#{p}: "), e.message
            return e
        end
    end

    def entry(extra = "", token: "{ env: A }")
        "workspaces:\n  - name: a\n    token: #{token}\n#{extra}"
    end

    def test_token_anywhere_in_the_file_is_refused
        refused("note: #{FAKE}\n#{ENTRY}", /looks like a Slack token/)
        refused("#{FAKE}: 1\n#{ENTRY}", /looks like a Slack token/)
        refused("#{ENTRY}extra:\n  deep: [x, { y: #{FAKE} }]\n", /looks like a Slack token/)
        refused("- #{FAKE}\n", /looks like a Slack token/)
    end

    def test_unknown_workspace_key_is_refused_by_name
        e = refused(entry("    blocked_channel: [C1]\n"), /workspace a: unknown key 'blocked_channel'/)
        assert_match(/name, team_id, domain, token, blocked_channels/, e.message)
        refused(entry("    #{"k" * 200}: 1\n"), /unknown key '#{"k" * 40}\.\.\.'/)
        refused(entry("    1: x\n"), /unknown key '1'/)
    end

    def test_unknown_top_level_key_is_refused_by_name
        refused("#{ENTRY}workspace_defaults: {}\n", /unknown top-level key 'workspace_defaults'/)
    end

    def test_empty_workspaces_list_is_refused
        refused("workspaces: []\n", /no workspaces configured/)
    end

    def test_team_id_and_domain_must_be_strings_or_numbers
        refused(entry("    domain: [x, y]\n"), /'domain' must be a string/)
        refused(entry("    domain: { x: 1 }\n"), /'domain' must be a string/)
        refused(entry("    team_id: true\n"), /'team_id' must be a string/)
        refused(entry("    team_id: 1.5\n"), /'team_id' must be a string/)
        ws = loads(entry("    team_id: 12345\n    domain: acme\n")).first
        assert_equal %w[12345 acme], [ws.team_id, ws.domain]
        ws = loads(entry("    team_id:\n")).first
        assert_nil ws.team_id
    end

    def test_op_reference_must_start_with_op_scheme
        refused(entry(token: '{ op: "--help" }'), /op must be an op:\/\/ reference/)
        refused(entry(token: '{ op: "vault/item/field" }'), /op must be an op:\/\/ reference/)
        refused(entry(token: '{ op: " op://v/i/f" }'), /op must be an op:\/\/ reference/)
        refused(entry(token: '{ op: "op://" }'), /op must be an op:\/\/ reference/)
        assert_equal "a", loads(entry(token: '{ op: "op://Vault/Item/field" }')).first.name
    end

    def test_account_must_not_look_like_an_option
        refused(entry(token: '{ op: "op://v/i/f", account: "--debug" }'), /account must be/)
        refused(entry(token: '{ op: "op://v/i/f", account: "a b" }'), /account must be/)
        refused(entry(token: '{ op: "op://v/i/f", account: "" }'), /account must be/)
        assert_equal "a", loads(entry(token: '{ op: "op://v/i/f", account: my.1password.com }')).first.name
    end

    def test_token_shaped_yaml_tag_is_not_echoed
        # The tag is %-escaped (%78 is "x"), so the raw scan does not see a token and
        # only the YAML error's own redaction keeps it out of the message.
        refused(entry(token: "!ruby/object:%78#{FAKE[1..]} { env: A }"), /YAML tags are not allowed \(.*not shown\)/)
    end

    def test_example_config_still_loads
        ws = SlackMulti.load_workspaces(File.expand_path("../workspaces.example.yml", __dir__))
        assert_equal %w[work side-project club], ws.map(&:name)
    end

    def test_bin_exits_1_with_one_line_for_strict_refusals
        [
            "note: #{FAKE}\n#{ENTRY}",
            entry("    blocked_channel: [C1]\n"),
            "workspaces: []\n",
            entry(token: '{ op: "--help" }'),
        ].each do |body|
            with_config(body) do |p|
                out, err, st = Open3.capture3({ "SLACK_MULTI_CONFIG" => p }, RbConfig.ruby, BIN, stdin_data: "")
                assert_equal 1, st.exitstatus, body
                assert_equal "", out
                assert_equal 1, err.lines.size, err
                assert_match(/\Aslack-multi: #{Regexp.escape(p)}: /, err)
                refute_includes err, FAKE
            end
        end
    end
end
