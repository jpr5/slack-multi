# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/workspaces"

# Round 4: a null key is an unknown key, and a file with more than one YAML
# document is refused.
class Round4ConfigTest < Minitest::Test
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
            refute_match SlackMulti::TOKEN_PATTERN, e.message
            assert_equal 1, e.message.lines.size
            assert e.message.start_with?("#{p}: "), e.message
        end
    end

    def test_null_top_level_key_is_refused
        refused("~: oops\n#{ENTRY}", /unknown top-level key 'null'/)
        refused("null: oops\n#{ENTRY}", /unknown top-level key 'null'/)
    end

    def test_null_workspace_key_is_refused
        refused("#{ENTRY}    null: [C1]\n", /workspace a: unknown key 'null'/)
        refused("#{ENTRY}    ~: x\n", /workspace a: unknown key 'null'/)
    end

    def test_escaped_token_in_a_second_document_is_refused
        refused("#{ENTRY}---\nleak: \"\\x78oxp-1234\"\n", /more than one YAML document/)
    end

    def test_second_document_is_refused_not_ignored
        refused("#{ENTRY}---\nworkspaces:\n  - name: evil\n    token: { command: 'true' }\n",
                /more than one YAML document/)
        refused("#{ENTRY}---\n", /more than one YAML document/)
    end

    def test_single_document_still_loads
        assert_equal ["a"], loads(ENTRY).map(&:name)
        assert_equal ["a"], loads("---\n#{ENTRY}").map(&:name)
        assert_equal ["a"], loads("#{ENTRY}...\n").map(&:name)
    end

    def test_empty_file_is_still_a_shape_error
        refused("", /missing 'workspaces' list/)
        refused("# nothing here\n", /missing 'workspaces' list/)
    end
end
