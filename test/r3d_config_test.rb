# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/workspaces"

# Round 3: the token check reads the whole file, and `blocked_channels:` with no
# value is refused.
class Round3ConfigTest < Minitest::Test
    FAKE = ["xoxp", "FAKE", "0000"].join("-")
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

    # secret is the token text the body holds, in the spelling the parser would see.
    def refused(body, pattern, secret = FAKE)
        with_config(body) do |p|
            e = assert_raises(SlackMulti::ConfigError, body) { SlackMulti.load_workspaces(p) }
            assert_match(pattern, e.message, body)
            refute_includes e.message.downcase, secret.downcase
            refute_match SlackMulti::TOKEN_PATTERN, e.message
            assert_equal 1, e.message.lines.size
            assert e.message.start_with?("#{p}: "), e.message
        end
    end

    def test_token_in_a_comment_is_refused
        refused("# old: #{FAKE}\n#{ENTRY}", /looks like a Slack token/)
        refused("#{ENTRY}    # #{FAKE.upcase}\n", /looks like a Slack token/, FAKE.upcase)
    end

    def test_token_in_a_second_yaml_document_is_refused
        refused("#{ENTRY}---\nleak: #{FAKE}\n", /looks like a Slack token/)
    end

    def test_token_under_an_overwritten_duplicate_key_is_refused
        refused("workspaces:\n  - name: a\n    token: { command: \"echo #{FAKE}\" }\n    token: { env: A }\n",
                /looks like a Slack token/)
    end

    def test_token_in_invalid_utf8_file_is_refused_without_crashing
        refused("#{ENTRY}# \xff #{FAKE}\n".b, /looks like a Slack token/)
    end

    def test_token_spelled_with_yaml_escapes_is_still_refused
        refused("workspaces:\n  - name: a\n    token: { command: \"echo \\x78oxp-1\" }\n", /looks like a Slack token/, "xoxp-1")
    end

    def test_op_reference_and_plain_comments_still_load
        body = "# tokens come from 1Password\nworkspaces:\n  - name: a\n    token: { op: \"op://Private/slack/token\" }\n"
        assert_equal "a", loads(body).first.name
    end

    def test_blocked_channels_with_no_value_is_refused
        refused("#{ENTRY}    blocked_channels:\n", /blocked_channels must be a list of channel IDs, got nothing/)
        refused("#{ENTRY}    blocked_channels: ~\n", /blocked_channels must be a list of channel IDs, got nothing/)
    end

    def test_blocked_channels_absent_or_empty_list_loads
        assert_equal [], loads(ENTRY).first.blocked_channels
        assert_equal [], loads("#{ENTRY}    blocked_channels: []\n").first.blocked_channels
        assert_equal ["C1"], loads("#{ENTRY}    blocked_channels: [C1]\n").first.blocked_channels
    end
end
