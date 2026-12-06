# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "slack_multi/mcp_server"

# Search defaults for explicit nulls, and the outcome of a write whose reply cannot
# be read. Runs through the MCP server, a Hub and a real SlackClient with a stub
# transport (no network).
class R3bHubTest < Minitest::Test
    Res = Struct.new(:code, :body) do
        def [](_name) = nil
    end

    class StaticTokens
        def fetch(_spec) = "t"
    end

    def server(code, body, forms = [])
        ws = SlackMulti::Workspace.new(name: "a", token: { "env" => "X" }, blocked_channels: [])
        factory = lambda do |token|
            SlackMulti::SlackClient.new(token, transport: ->(_uri, form) { forms << form; Res.new(code, body) })
        end
        hub = SlackMulti::Hub.new(workspaces: [ws], token_resolver: StaticTokens.new,
                                  client_factory: factory, log: StringIO.new)
        SlackMulti::McpServer.new(hub, log: StringIO.new)
    end

    def tool(srv, name, args)
        line = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: args })
        reply = JSON.parse(JSON.generate(srv.respond(line)))
        JSON.parse(reply.dig("result", "content", 0, "text"))
    end

    def send_message(srv) = tool(srv, "send_message", { "workspace" => "a", "channel" => "C123", "text" => "hi" })

    def add_reaction(srv)
        tool(srv, "add_reaction", { "workspace" => "a", "channel" => "C123", "ts" => "1.1", "emoji" => "x" })
    end

    def test_null_sort_and_sort_dir_use_the_defaults
        forms = []
        srv = server("200", '{"ok":true,"messages":{"matches":[]}}', forms)
        tool(srv, "search", { "query" => "x", "sort" => nil, "sort_dir" => nil })
        assert_equal "timestamp", forms.last[:sort]
        assert_equal "desc", forms.last[:sort_dir]
    end

    def test_given_sort_and_sort_dir_pass_through
        forms = []
        srv = server("200", '{"ok":true,"messages":{"matches":[]}}', forms)
        tool(srv, "search", { "query" => "x", "sort" => "score", "sort_dir" => "asc" })
        assert_equal "score", forms.last[:sort]
        assert_equal "asc", forms.last[:sort_dir]
    end

    def test_html_5xx_reply_to_a_write_is_outcome_unknown
        srv = server("504", "<html>gateway timeout</html>")
        r = send_message(srv)
        refute r["ok"]
        assert_equal "chat.postMessage: outcome_unknown (HTTP 504); the message may have been posted, " \
                     "check before retrying", r["error"]
        r = add_reaction(srv)
        assert_equal "reactions.add: outcome_unknown (HTTP 504); the reaction may have been added, " \
                     "check before retrying", r["error"]
    end

    def test_non_object_json_reply_to_a_write_is_outcome_unknown
        srv = server("200", "[]")
        assert_match(/\Achat\.postMessage: outcome_unknown \(HTTP 200\);/, send_message(srv)["error"])
        assert_match(/\Areactions\.add: outcome_unknown \(HTTP 200\);/, add_reaction(srv)["error"])
    end

    def test_slack_error_code_on_a_write_stays_definite
        srv = server("200", '{"ok":false,"error":"channel_not_found"}')
        assert_equal "chat.postMessage: channel_not_found", send_message(srv)["error"]
        assert_equal "reactions.add: channel_not_found", add_reaction(srv)["error"]
    end

    def test_html_5xx_reply_to_a_read_keeps_its_message
        srv = server("504", "<html>gateway timeout</html>")
        r = tool(srv, "search", { "query" => "x" })
        assert_equal "search.messages: HTTP 504 non-JSON response", r.dig("workspaces", 0, "error")
    end
end
