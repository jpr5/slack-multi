# frozen_string_literal: true

module SlackMulti
    class TokenError < StandardError; end

    # Anything that looks like a Slack token (xoxp-, xoxb-, xapp-, ...). Such a value
    # must never appear in a config file, an error message, or a log line.
    TOKEN_PATTERN = /xox[a-z]-|xapp-/i
    ENV_NAME_PATTERN = /\A[A-Z_][A-Z0-9_]*\z/i
    TOKEN_SOURCES = %w[env command op].freeze

    # Resolves a workspace's user token from its `token:` spec.
    # Supported specs (exactly one key):
    #   env:     NAME                 read ENV[NAME]
    #   command: [argv...] or "str"   run it; stdout is the token (string form runs via sh -c)
    #   op:      op://vault/item/fld  run `op read <ref>` (optional `account:` adds --account)
    # A resolved token is cached for the life of the process, so each source runs once
    # (one 1Password prompt, not one per call). Failures are not cached. The hub calls
    # forget when Slack rejects a token, so a rotated token is picked up without a restart.
    # Commands are killed (with their whole process group) after `timeout` seconds.
    # Token values and command output are never logged or put in error messages.
    class TokenResolver
        DEFAULT_TIMEOUT = 30

        class CommandTimeout < StandardError; end

        def initialize(env: ENV, runner: nil, timeout: DEFAULT_TIMEOUT)
            @env = env
            @timeout = timeout
            @runner = runner || method(:run_with_timeout)
            @cache = {}
            @cache_lock = Mutex.new
            @resolve_lock = Mutex.new
        end

        # A cached token is returned at once, even while another source is being
        # resolved. Resolution itself is serialized on purpose: concurrent fan-out
        # resolves each source once, and a password manager sees one request at a time.
        def fetch(spec)
            spec = (spec || {}).transform_keys(&:to_s)
            cached = @cache_lock.synchronize { @cache[spec] }
            return cached if cached
            @resolve_lock.synchronize do
                cached = @cache_lock.synchronize { @cache[spec] }
                return cached if cached
                token = resolve(spec)
                @cache_lock.synchronize { @cache[spec] = token }
            end
        end

        # Drops a cached token so the next fetch resolves it again. Only drops it if it
        # is still the given token, so a token another thread just refreshed stays.
        def forget(spec, token)
            spec = (spec || {}).transform_keys(&:to_s)
            @cache_lock.synchronize do
                @cache.delete(spec) if @cache[spec] == token
            end
        end

        def inspect
            "#<#{self.class.name} cached=#{@cache.size}>"
        end
        alias to_s inspect

        private

        def resolve(spec)
            token =
                if spec.key?("env")
                    from_env(spec["env"].to_s)
                elsif spec.key?("command")
                    cmd = spec["command"]
                    argv = cmd.is_a?(Array) ? cmd.map(&:to_s) : ["/bin/sh", "-c", cmd.to_s]
                    run(argv, cmd.is_a?(Array) ? "token command #{safe_name(argv.first)}" : "token command")
                elsif spec.key?("op")
                    argv = ["op", "read", spec["op"].to_s]
                    argv += ["--account", spec["account"].to_s] if spec["account"]
                    run(argv, "op read")
                else
                    raise TokenError, "no token source configured (want env, command or op)"
                end
            token = token.strip
            raise TokenError, "token source returned an empty value" if token.empty?
            # A token is one word. Anything else is not echoed: it could be a token
            # followed by debug output, and an HTTP header cannot hold a newline anyway.
            raise TokenError, "token source returned more than one line or whitespace" if token.match?(/[[:space:]]|[[:cntrl:]]/)
            token.freeze
        end

        def from_env(name)
            raise TokenError, "env token source: the value is not a valid environment variable name" unless name.match?(ENV_NAME_PATTERN)
            @env[name].to_s.tap { |v| raise TokenError, "env var #{name} is not set" if v.strip.empty? }
        end

        # Only the command's name and exit status go into an error, never its output.
        def run(argv, label)
            out, _err, status = @runner.call(*argv)
            return out if status.success?
            raise TokenError, "#{label} failed (#{describe(status)})"
        rescue CommandTimeout
            raise TokenError, "#{label} timed out after #{@timeout}s"
        rescue Errno::ENOENT, Errno::EACCES
            raise TokenError, "#{label}: #{safe_name(argv.first)} not found or not executable"
        rescue SystemCallError, IOError => e
            # The command could not be started or read (EMFILE, ENOEXEC, E2BIG, ...).
            # This is a token-source failure, not a network one; only the class is named.
            raise TokenError, "#{label}: could not run (#{e.class.name.split("::").last})"
        end

        def describe(status)
            if status.exitstatus
                "exit #{status.exitstatus}"
            elsif status.respond_to?(:termsig) && status.termsig
                "killed by signal #{Signal.signame(status.termsig) || status.termsig}"
            else
                "unknown exit status"
            end
        end

        def safe_name(name)
            name.to_s.match?(TOKEN_PATTERN) ? "(redacted)" : File.basename(name.to_s)
        end

        def run_with_timeout(*argv)
            out_r, out_w = IO.pipe
            err_r, err_w = IO.pipe
            # [cmd, argv0] form: even a one-element list is exec'd directly, never via a shell.
            pid = Process.spawn([argv[0], argv[0]], *argv[1..], in: File::NULL, out: out_w, err: err_w, pgroup: true)
            out_w.close
            err_w.close
            readers = [out_r, err_r].map { |io| Thread.new { io.read } }
            deadline = now + @timeout
            readers.each { |t| raise CommandTimeout unless t.join([deadline - now, 0].max) }
            status = wait_until(pid, deadline) or raise CommandTimeout
            pid = nil
            [readers[0].value, readers[1].value, status]
        ensure
            kill_group(pid) if pid
            readers&.each(&:kill)
            [out_r, out_w, err_r, err_w].each { |io| io&.close unless io&.closed? }
        end

        def wait_until(pid, deadline)
            loop do
                _, status = Process.wait2(pid, Process::WNOHANG)
                return status if status
                return nil if now >= deadline
                sleep 0.02
            end
        end

        def kill_group(pid)
            Process.kill("KILL", -pid)
        rescue Errno::ESRCH, Errno::EPERM
            nil
        ensure
            begin
                Process.wait(pid)
            rescue Errno::ECHILD
                nil
            end
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
end
