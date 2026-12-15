#!/usr/bin/env ruby
# frozen_string_literal: true

# Starts the image with no config and checks that it answers initialize and
# tools/list over stdio. Usage: ruby script/docker-smoke.rb IMAGE [TOOL...]
# Exits 1 if the server does not answer, or a named tool is not listed.
require "json"
require "open3"
require "timeout"

image = ARGV.shift or abort("usage: #{$PROGRAM_NAME} IMAGE [TOOL...]")
want = ARGV.empty? ? %w[open_conversation] : ARGV

requests = [
    { jsonrpc: "2.0", id: 1, method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "docker-smoke", version: "0" } } },
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
]

out, err, status = Timeout.timeout(120) do
    Open3.capture3("docker", "run", "-i", "--rm", image, stdin_data: requests.map { |r| JSON.generate(r) }.join("\n") + "\n")
end
replies = out.lines.map { |l| JSON.parse(l) }.to_h { |r| [r["id"], r] }

init = replies[1]&.dig("result")
abort("no initialize result\nstdout: #{out}\nstderr: #{err}") unless init
puts "initialize: server #{init.dig("serverInfo", "name")} #{init.dig("serverInfo", "version")}, " \
     "protocol #{init["protocolVersion"]}"

tools = replies[2]&.dig("result", "tools")&.map { |t| t["name"] }
abort("no tools/list result\nstdout: #{out}\nstderr: #{err}") unless tools
puts "tools/list: #{tools.join(", ")}"
puts "exit status: #{status.exitstatus}"

missing = want - tools
abort("missing tools: #{missing.join(", ")}") unless missing.empty?
puts "ok: #{want.join(", ")} listed"
