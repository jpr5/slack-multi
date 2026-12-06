# frozen_string_literal: true

require "open3"

module SlackMulti
    class TokenError < StandardError; end

    # Resolves a workspace's user token at call time from its `token:` spec.
    # Supported specs (exactly one key):
    #   env:     NAME                 read ENV[NAME]
    #   command: [argv...] or "str"   run it; stdout is the token (string form runs via sh -c)
    #   op:      op://vault/item/fld  run `op read <ref>` (optional `account:` adds --account)
    # Token values are never logged or put in error messages.
    class TokenResolver
        def initialize(env: ENV, runner: ->(*argv) { Open3.capture3(*argv) })
            @env = env
            @runner = runner
        end

        def fetch(spec)
            spec = (spec || {}).transform_keys(&:to_s)
            token =
                if spec.key?("env")
                    @env[spec["env"].to_s].to_s.tap { |v| raise TokenError, "env var #{spec["env"]} is not set" if v.empty? }
                elsif spec.key?("command")
                    cmd = spec["command"]
                    argv = cmd.is_a?(Array) ? cmd.map(&:to_s) : ["/bin/sh", "-c", cmd.to_s]
                    run(argv, "token command")
                elsif spec.key?("op")
                    argv = ["op", "read", spec["op"].to_s]
                    argv += ["--account", spec["account"].to_s] if spec["account"]
                    run(argv, "op read")
                else
                    raise TokenError, "no token source configured (want env, command or op)"
                end
            token = token.strip
            raise TokenError, "token source returned an empty value" if token.empty?
            token
        end

        private

        def run(argv, label)
            out, err, status = @runner.call(*argv)
            return out if status.success?
            raise TokenError, "#{label} failed (exit #{status.exitstatus}): #{err.to_s.lines.last.to_s.strip[0, 200]}"
        rescue Errno::ENOENT
            raise TokenError, "#{label}: #{argv.first} not found"
        end
    end
end
