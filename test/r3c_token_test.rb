# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/token_source"

# A `command:` list is exec'd directly, never through a shell, even with one element.
# These run real processes; no token or network is involved.
class TokenCommandNoShellTest < Minitest::Test
    def resolver = SlackMulti::TokenResolver.new(timeout: 5)

    def test_one_element_list_with_a_space_in_the_path_runs_that_program
        Dir.mktmpdir do |d|
            dir = File.join(d, "my dir")
            Dir.mkdir(dir)
            tok = File.join(dir, "tok")
            File.write(tok, "#!/bin/sh\nprintf abc\n")
            File.chmod(0o755, tok)
            assert_equal "abc", resolver.fetch("command" => [tok])
        end
    end

    def test_one_element_list_with_shell_syntax_is_not_run_by_a_shell
        Dir.mktmpdir do |d|
            marker = File.join(d, "shell-ran")
            e = assert_raises(SlackMulti::TokenError) do
                resolver.fetch("command" => ["printf abc; touch #{marker}"])
            end
            assert_match(/not found or not executable\z/, e.message)
            refute File.exist?(marker), "the list element was run by a shell"
        end
    end

    def test_one_element_list_is_not_shell_expanded
        e = assert_raises(SlackMulti::TokenError) { resolver.fetch("command" => ["echo one-$USER-x"]) }
        assert_match(/not found or not executable\z/, e.message)
    end

    def test_multi_element_list_still_runs_with_its_arguments
        assert_equal "a;b", resolver.fetch("command" => ["printf", "%s", "a;b"])
    end

    def test_string_form_still_runs_through_sh
        assert_equal "ab", resolver.fetch("command" => "printf a; printf b")
    end
end
