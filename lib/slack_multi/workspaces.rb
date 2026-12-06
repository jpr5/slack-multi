# frozen_string_literal: true

require "yaml"
require_relative "token_source"

module SlackMulti
    # A config file that is missing, unreadable, or malformed. Its message is one
    # line, names the file, and never includes a token value.
    class ConfigError < ArgumentError; end

    Workspace = Struct.new(:name, :team_id, :domain, :token, :blocked_channels, keyword_init: true) do
        def blocked?(channel_id)
            (blocked_channels || []).include?(channel_id.to_s)
        end
    end

    # $SLACK_MULTI_CONFIG, else $XDG_CONFIG_HOME/slack-multi/workspaces.yml, else
    # ~/.config/slack-multi/workspaces.yml. Empty values count as unset, and so does a
    # relative XDG_CONFIG_HOME (the XDG spec says to ignore one).
    def self.config_path(env = ENV)
        explicit = env["SLACK_MULTI_CONFIG"].to_s
        return explicit unless explicit.empty?
        xdg = env["XDG_CONFIG_HOME"].to_s
        base = xdg.start_with?("/") ? xdg : File.expand_path("~/.config")
        File.join(base, "slack-multi", "workspaces.yml")
    end

    # The config file lives outside the repo. It names each workspace and says where
    # its token comes from; it never holds a token value, and the loader refuses one.
    def self.load_workspaces(path = config_path)
        data = read_config(path)
        raise ConfigError, "#{path}: the top level must be a mapping with a 'workspaces' list" unless data.is_a?(Hash)
        list = data["workspaces"]
        raise ConfigError, "#{path}: missing 'workspaces' list" unless list.is_a?(Array)
        list.each_with_index.map do |w, i|
            raise ConfigError, "#{path}: workspace #{i + 1} is not a mapping" unless w.is_a?(Hash)
            if token_like?(w)
                raise ConfigError, "#{path}: workspace #{i + 1}: a value looks like a Slack token; " \
                                   "the config says where a token comes from (env, command or op), never the token itself"
            end
            name = w["name"]
            raise ConfigError, "#{path}: workspace #{i + 1} is missing 'name'" if name.nil? || name.to_s.strip.empty?
            raise ConfigError, "#{path}: workspace #{i + 1}: 'name' must be a string" unless name.is_a?(String) || name.is_a?(Integer)
            token = w["token"]
            raise ConfigError, "#{path}: workspace #{name} needs a 'token' source (env, command or op)" unless token.is_a?(Hash)
            problem = token_source_problem(token)
            raise ConfigError, "#{path}: workspace #{name}: #{problem}" if problem
            Workspace.new(
                name: name.to_s,
                team_id: w["team_id"],
                domain: w["domain"],
                token: token,
                blocked_channels: Array(w["blocked_channels"]).map(&:to_s),
            )
        end
    end

    def self.read_config(path)
        warn_if_writable(path)
        YAML.safe_load_file(path) || {}
    rescue Errno::ENOENT
        raise ConfigError, "#{path}: config file not found (set SLACK_MULTI_CONFIG, or see workspaces.example.yml)"
    rescue SystemCallError => e
        raise ConfigError, "#{path}: cannot read config: #{e.class.name.split("::").last}"
    rescue Psych::DisallowedClass => e
        raise ConfigError, "#{path}: YAML tags are not allowed (#{e.message})"
    rescue Psych::Exception => e
        raise ConfigError, "#{path}: invalid YAML: #{e.message.sub(/\A\(.*?\): /, "")}"
    end
    private_class_method :read_config

    def self.warn_if_writable(path)
        mode = File.stat(path).mode
        return if (mode & 0o022).zero?
        warn "slack-multi: warning: #{path} is group- or world-writable (mode #{format("%o", mode & 0o777)}); " \
             "anyone who can edit it can change which command runs to fetch your tokens. Run: chmod 600 #{path}"
    end
    private_class_method :warn_if_writable

    def self.token_like?(value)
        case value
        when Hash then value.any? { |k, v| token_like?(k) || token_like?(v) }
        when Array then value.any? { |v| token_like?(v) }
        else value.to_s.match?(TOKEN_PATTERN)
        end
    end
    private_class_method :token_like?

    # Returns a problem description, or nil when the spec is one well-formed source.
    def self.token_source_problem(token)
        keys = token.keys.map(&:to_s)
        unknown = keys - TOKEN_SOURCES - ["account"]
        return "unknown token source key '#{unknown.first}' (want exactly one of env, command or op)" if unknown.any?
        sources = keys & TOKEN_SOURCES
        return "the token needs exactly one of env, command or op (found #{sources.empty? ? "none" : sources.join(", ")})" unless sources.size == 1
        value = token[token.keys.find { |k| k.to_s == sources.first }]
        case sources.first
        when "env"
            return "env must be an environment variable name like SLACK_TOKEN_WORK" unless value.is_a?(String) && value.match?(ENV_NAME_PATTERN)
        when "command"
            ok = (value.is_a?(String) && !value.strip.empty?) ||
                 (value.is_a?(Array) && !value.empty? && value.all? { |a| a.is_a?(String) || a.is_a?(Numeric) })
            return "command must be a non-empty string or a list of strings" unless ok
        when "op"
            return "op must be an op:// reference string" unless value.is_a?(String) && !value.strip.empty?
        end
        account = token.find { |k, _| k.to_s == "account" }&.last
        return "account is used only with op" if keys.include?("account") && sources.first != "op"
        return "account must be a string" if keys.include?("account") && !account.is_a?(String)
        nil
    end
    private_class_method :token_source_problem
end
