# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/workspaces"

# A YAML merge key (`<<`) is refused. The parser applies it while loading, so it
# could replace blocked_channels (or the whole workspaces list) without the
# duplicate-key or unknown-key checks ever seeing a repeat.
class MergeKeyConfigTest < Minitest::Test
    ENTRY = "workspaces:\n  - name: a\n    token: { env: A }\n    blocked_channels: [CSECRET1]\n"

    def refused(body)
        Dir.mktmpdir do |d|
            p = File.join(d, "workspaces.yml")
            File.write(p, body)
            File.chmod(0o600, p)
            e = assert_raises(SlackMulti::ConfigError, body) { SlackMulti.load_workspaces(p) }
            assert_match(/merge key '<<' is not allowed/, e.message, body)
            refute_includes e.message, "CSECRET1"
            assert_equal 1, e.message.lines.size
            assert e.message.start_with?("#{p}: "), e.message
        end
    end

    def test_merge_mapping_in_a_workspace_is_refused
        refused("#{ENTRY}    <<: { blocked_channels: [] }\n")
    end

    def test_merge_sequence_in_a_workspace_is_refused
        refused("#{ENTRY}    <<: [ { blocked_channels: [] } ]\n")
    end

    def test_merge_at_the_top_level_is_refused
        refused("#{ENTRY}<<: { workspaces: [ { name: a, token: { env: A } } ] }\n")
    end

    def test_quoted_merge_key_is_refused
        refused("#{ENTRY}    \"<<\": { blocked_channels: [] }\n")
    end

    def test_explicit_merge_key_is_refused
        refused("#{ENTRY}    ? <<\n    : { blocked_channels: [] }\n")
    end

    def test_merge_key_in_a_token_spec_is_refused
        refused("workspaces:\n  - name: a\n    token: { env: A, <<: { env: B } }\n")
    end

    # Anchors and aliases are already refused by the parser, so an aliased merge
    # source (`<<: *base`) never loads either.
    def test_aliased_merge_source_is_refused
        body = "base: &b { blocked_channels: [] }\n#{ENTRY}    <<: *b\n"
        Dir.mktmpdir do |d|
            p = File.join(d, "workspaces.yml")
            File.write(p, body)
            File.chmod(0o600, p)
            assert_raises(SlackMulti::ConfigError) { SlackMulti.load_workspaces(p) }
        end
    end
end
