# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/workspaces"

# A key repeated in one YAML mapping is refused (YAML keeps only the last one, so a
# second blocked_channels would silently empty the blocklist), and a token spelled
# with YAML escapes is refused by the parsed-document check.
class DuplicateKeyConfigTest < Minitest::Test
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

    def refused(body, pattern, secret = FAKE)
        with_config(body) do |p|
            e = assert_raises(SlackMulti::ConfigError, body) { SlackMulti.load_workspaces(p) }
            assert_match(pattern, e.message, body)
            refute_includes e.message.downcase, secret.downcase
            refute_match SlackMulti::TOKEN_PATTERN, e.message
            assert_equal 1, e.message.lines.size
            assert e.message.start_with?("#{p}: "), e.message
            e
        end
    end

    def test_duplicate_blocked_channels_is_refused
        e = refused("#{ENTRY}    blocked_channels: [CSECRET1]\n    blocked_channels: []\n",
                    /duplicate key 'blocked_channels'/, "CSECRET1")
        refute_includes e.message, "[]"
    end

    def test_duplicate_top_level_workspaces_is_refused
        body = "#{ENTRY}    blocked_channels: [CSECRET1]\nworkspaces:\n  - name: a\n    token: { env: A }\n"
        refused(body, /duplicate key 'workspaces'/, "CSECRET1")
    end

    def test_duplicate_key_in_a_token_spec_is_refused
        refused("workspaces:\n  - name: a\n    token: { env: SECRET_A, env: SECRET_B }\n",
                /duplicate key 'env'/, "SECRET_")
    end

    def test_duplicate_name_key_is_refused
        refused("workspaces:\n  - name: alpha\n    name: beta\n    token: { env: A }\n", /duplicate key 'name'/, "alpha")
    end

    def test_duplicate_escaped_token_key_is_refused_as_a_token
        key = "\\x78oxp-FAKE-0000"
        refused("workspaces:\n  - name: a\n    token: { env: A }\n    \"#{key}\": 1\n    \"#{key}\": 2\n",
                /looks like a Slack token/)
    end

    def test_token_spelled_with_unicode_escape_is_refused
        refused("workspaces:\n  - name: a\n    token: { command: \"echo \\u0078oxp-1\" }\n",
                /looks like a Slack token/, "xoxp-1")
    end

    def test_same_key_in_different_mappings_still_loads
        body = "workspaces:\n  - name: a\n    token: { env: A }\n    blocked_channels: [C1]\n" \
               "  - name: b\n    token: { env: B }\n    blocked_channels: [C2]\n"
        got = loads(body)
        assert_equal [["a", ["C1"]], ["b", ["C2"]]], got.map { |w| [w.name, w.blocked_channels] }
    end
end
