# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "slack_multi/mcp_server"

# server.json (MCP Registry), the Dockerfile label and the version the server
# reports must agree, or the registry refuses the publish or lists the wrong image.
class ReleaseMetadataTest < Minitest::Test
    ROOT = File.expand_path("..", __dir__)
    NAME = "io.github.jpr5/slack-multi"

    def server_json = JSON.parse(File.read(File.join(ROOT, "server.json")))

    def test_server_json_version_is_the_server_version
        assert_equal SlackMulti::VERSION, server_json["version"]
    end

    def test_server_json_lists_the_ghcr_image_at_the_server_version
        pkgs = server_json["packages"]
        assert_equal 1, pkgs.size
        assert_equal "oci", pkgs[0]["registryType"]
        assert_equal "ghcr.io/jpr5/slack-multi:#{SlackMulti::VERSION}", pkgs[0]["identifier"]
        assert_equal({ "type" => "stdio" }, pkgs[0]["transport"])
    end

    def test_server_json_name_matches_the_dockerfile_label
        assert_equal NAME, server_json["name"]
        dockerfile = File.read(File.join(ROOT, "Dockerfile"))
        assert_includes dockerfile, %(io.modelcontextprotocol.server.name="#{NAME}")
    end
end
