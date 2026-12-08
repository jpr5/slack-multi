# frozen_string_literal: true

require "yaml"
require_relative "token_source"

module SlackMulti
    # A config file that is missing, unreadable, or malformed. Its message is one
    # line, names the file, and never includes a token value. The server exits 1 on
    # any ConfigError, except a ConfigMissing for the default path.
    class ConfigError < ArgumentError; end

    # The config file does not exist. At the default path the server still starts,
    # and each tool call returns this error; a missing SLACK_MULTI_CONFIG path stops
    # it with status 1 (see bin/slack-multi-mcp).
    class ConfigMissing < ConfigError; end

    # A Slack conversation ID: C (channel), G (private channel or group DM) or D (DM),
    # upper-case letters and digits only. Channel names (#general) and user IDs
    # (U..., W...) are not conversation IDs.
    CONVERSATION_ID = /\A[CGD][A-Z0-9]+\z/

    # An `op read` reference: the op:// scheme and something after it.
    OP_REF_PATTERN = %r{\Aop://\S}
    # A 1Password account (sign-in address, email or ID): no whitespace, no leading "-".
    OP_ACCOUNT_PATTERN = /\A[^\s-]\S*\z/

    Workspace = Struct.new(:name, :team_id, :domain, :token, :blocked_channels, keyword_init: true) do
        # Strips whitespace and folds case on both sides, so a variant of a blocked
        # ID never counts as a different channel.
        def blocked?(channel_id)
            id = channel_id.to_s.strip.upcase
            (blocked_channels || []).any? { |b| b.to_s.strip.upcase == id }
        end

        # The strings that select this workspace (see Hub#find_workspace), folded.
        def keys
            [name, team_id, domain].compact.map { |k| k.to_s.strip.downcase }.reject(&:empty?).uniq
        end
    end

    # $SLACK_MULTI_CONFIG, else $XDG_CONFIG_HOME/slack-multi/workspaces.yml, else
    # ~/.config/slack-multi/workspaces.yml. Empty values count as unset, and so does a
    # relative XDG_CONFIG_HOME (the XDG spec says to ignore one).
    def self.config_path(env = ENV)
        return env["SLACK_MULTI_CONFIG"] if config_explicit?(env)
        xdg = env["XDG_CONFIG_HOME"].to_s
        base = xdg.start_with?("/") ? xdg : File.expand_path("~/.config")
        File.join(base, "slack-multi", "workspaces.yml")
    end

    # True when SLACK_MULTI_CONFIG names the config file. That file must exist; only
    # the default path may be missing (see bin/slack-multi-mcp).
    def self.config_explicit?(env = ENV)
        !env["SLACK_MULTI_CONFIG"].to_s.empty?
    end

    # The config file lives outside the repo. It names each workspace and says where
    # its token comes from; it never holds a token value, and the loader refuses one.
    # Every key a workspace entry may have, and every top-level key. Anything else is
    # refused, so a misspelled key (blocked_channel) fails loudly instead of being
    # ignored.
    WORKSPACE_KEYS = %w[name team_id domain token blocked_channels].freeze
    TOP_LEVEL_KEYS = %w[workspaces].freeze

    def self.load_workspaces(path = config_path)
        data = read_config(path)
        # The parsed document, keys and values at every depth, before any shape check.
        # This catches a token spelled with YAML escapes, which the raw scan cannot see.
        raise token_error(path) if token_like?(data)
        raise ConfigError, "#{path}: the top level must be a mapping with a 'workspaces' list" unless data.is_a?(Hash)
        list = data["workspaces"]
        raise ConfigError, "#{path}: missing 'workspaces' list" unless list.is_a?(Array)
        # reject, not find: find returns nil both for "none" and for a null key (`~:`).
        unknown = data.keys.reject { |k| TOP_LEVEL_KEYS.include?(k) }
        raise ConfigError, "#{path}: unknown top-level key '#{key_label(unknown.first)}' (want only workspaces)" unless unknown.empty?
        raise ConfigError, "#{path}: no workspaces configured (the 'workspaces' list is empty)" if list.empty?
        list.each_with_index.map do |w, i|
            raise ConfigError, "#{path}: workspace #{i + 1} is not a mapping" unless w.is_a?(Hash)
            name = w["name"]
            raise ConfigError, "#{path}: workspace #{i + 1} is missing 'name'" if name.nil? || name.to_s.strip.empty?
            raise ConfigError, "#{path}: workspace #{i + 1}: 'name' must be a string" unless name.is_a?(String) || name.is_a?(Integer)
            unknown = w.keys.reject { |k| WORKSPACE_KEYS.include?(k) }
            unless unknown.empty?
                raise ConfigError, "#{path}: workspace #{name}: unknown key '#{key_label(unknown.first)}' " \
                                   "(want #{WORKSPACE_KEYS.join(", ")})"
            end
            %w[team_id domain].each do |field|
                next if w[field].nil? || w[field].is_a?(String) || w[field].is_a?(Integer)
                raise ConfigError, "#{path}: workspace #{name}: '#{field}' must be a string, got #{w[field].class}"
            end
            token = w["token"]
            raise ConfigError, "#{path}: workspace #{name} needs a 'token' source (env, command or op)" unless token.is_a?(Hash)
            problem = token_source_problem(token)
            raise ConfigError, "#{path}: workspace #{name}: #{problem}" if problem
            Workspace.new(
                name: name.to_s,
                team_id: w["team_id"]&.to_s,
                domain: w["domain"]&.to_s,
                token: token,
                blocked_channels: parse_blocked_channels(path, name, w["blocked_channels"], w.key?("blocked_channels")),
            )
        end.tap { |all| check_unique_keys(path, all) }
    end

    # blocked_channels must be a list of conversation IDs. Anything else is an error,
    # because a list that matches nothing would block nothing without saying so.
    # Lower-case entries are refused rather than upcased: Slack IDs are upper-case,
    # and a lower-case word cannot be told apart from a channel name.
    # A key with no value (`blocked_channels:`) reads as null and is refused too; an
    # empty blocklist must be written as [].
    def self.parse_blocked_channels(path, name, raw, present)
        return [] if raw.nil? && !present
        if raw.nil?
            raise ConfigError, "#{path}: workspace #{name}: blocked_channels must be a list of channel IDs, " \
                               "got nothing (write [] for an empty list)"
        end
        unless raw.is_a?(Array)
            raise ConfigError, "#{path}: workspace #{name}: blocked_channels must be a list of channel IDs, got #{raw.class}"
        end
        raw.map do |entry|
            id = entry.is_a?(String) ? entry.strip : nil
            next id if id&.match?(CONVERSATION_ID)
            raise ConfigError, "#{path}: workspace #{name}: blocked_channels entry #{entry.inspect} is not a " \
                                 "conversation ID (C..., G... or D..., upper-case, e.g. C0123ABCD); " \
                                 "channel names and user IDs are not allowed"
        end
    end

    # No two workspaces may share a name, team_id or domain: a key that selects more
    # than one workspace could send a write to the wrong one.
    def self.check_unique_keys(path, all)
        all.flat_map { |ws| ws.keys.map { |k| [k, ws.name] } }.group_by(&:first).each do |key, owners|
            next if owners.size < 2
            raise ConfigError, "#{path}: workspace key '#{key}' is used by more than one workspace " \
                                 "(#{owners.map(&:last).join(", ")})"
        end
    end

    # A key for an error message: one line, at most 40 characters. The caller has
    # already refused token-shaped keys, so this never echoes a token. A null key
    # (`~:` or `null:`) shows as null.
    def self.key_label(key)
        label = key.nil? ? "null" : key.to_s.gsub(/[[:cntrl:]]/, "?")
        label.length > 40 ? "#{label[0, 40]}..." : label
    end
    private_class_method :key_label

    # The raw bytes are scanned for a token before parsing, so a token in a comment, in
    # a second YAML document, or under a duplicate key (YAML keeps only the last) is
    # still refused. The parser then reads the same bytes. A file with more than one
    # YAML document is refused: only the first would be read, so the rest of the file
    # would be ignored without a word and never checked.
    RAW_TOKEN_PATTERN = Regexp.new(TOKEN_PATTERN.source.b, TOKEN_PATTERN.options)

    def self.read_config(path)
        warn_if_writable(path)
        raw = File.binread(path)
        raise token_error(path) if raw.match?(RAW_TOKEN_PATTERN)
        text = raw.force_encoding(Encoding::UTF_8)
        stream = YAML.parse_stream(text, filename: path)
        if stream.children.size > 1
            raise ConfigError, "#{path}: the file has more than one YAML document (only one is allowed)"
        end
        check_duplicate_keys(path, stream)
        YAML.safe_load(text, filename: path) || {}
    rescue Errno::ENOENT
        # A symlink that points nowhere is a broken setup, not a missing file.
        raise ConfigError, "#{path}: config symlink points to a missing file" if File.symlink?(path)
        raise ConfigMissing, "#{path}: config file not found (set SLACK_MULTI_CONFIG, or see workspaces.example.yml)"
    rescue SystemCallError => e
        raise ConfigError, "#{path}: cannot read config: #{e.class.name.split("::").last}"
    rescue Psych::DisallowedClass => e
        raise ConfigError, "#{path}: YAML tags are not allowed (#{yaml_detail(e.message)})"
    rescue Psych::Exception => e
        raise ConfigError, "#{path}: invalid YAML: #{yaml_detail(e.message.sub(/\A\(.*?\): /, ""))}"
    end

    # YAML keeps only the last of two equal keys in one mapping, so a second
    # `blocked_channels:` (or a second `workspaces:`) would silently replace the first.
    # Every mapping in the parsed tree is checked, at any depth. Keys are compared as
    # written. The walk uses a stack, not recursion. A token-shaped key is refused as
    # a token, so the message never shows one.
    #
    # A merge key (`<<`, quoted or not, with a mapping or a list of mappings) is
    # refused too: the parser applies it while loading, so it could replace
    # blocked_channels or the whole workspaces list without a repeat ever showing
    # up here. Anchors and aliases (`&a`, `*a`) are already refused by the parser.
    def self.check_duplicate_keys(path, stream)
        stack = [stream]
        until stack.empty?
            node = stack.pop
            stack.concat(node.children || [])
            next unless node.is_a?(Psych::Nodes::Mapping)
            seen = {}
            node.children.each_slice(2) do |key, _|
                next unless key.is_a?(Psych::Nodes::Scalar)
                raise token_error(path) if key.value.match?(TOKEN_PATTERN)
                if key.value == "<<"
                    raise ConfigError, "#{path}: merge key '<<' is not allowed " \
                                       "(it would silently replace keys that are already set)"
                end
                if seen[key.value]
                    raise ConfigError, "#{path}: duplicate key '#{key_label(key.value)}' in one mapping " \
                                       "(YAML would keep only the last one)"
                end
                seen[key.value] = true
            end
        end
    end
    private_class_method :check_duplicate_keys

    def self.token_error(path)
        ConfigError.new("#{path}: a key or value looks like a Slack token; " \
                        "the config says where a token comes from (env, command or op), never the token itself")
    end
    private_class_method :token_error

    # Psych quotes tag and alias names from the file in its messages; a token-shaped
    # one is dropped rather than echoed.
    def self.yaml_detail(message)
        message.match?(TOKEN_PATTERN) ? "the detail looks like a Slack token and is not shown" : message.lines.first.to_s.chomp
    end
    private_class_method :yaml_detail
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
            # `op read <ref>`: a value starting with "-" would be read as an option.
            return "op must be an op:// reference string (op://vault/item/field)" unless value.is_a?(String) && value.match?(OP_REF_PATTERN)
        end
        account = token.find { |k, _| k.to_s == "account" }&.last
        return "account is used only with op" if keys.include?("account") && sources.first != "op"
        if keys.include?("account") && !(account.is_a?(String) && account.match?(OP_ACCOUNT_PATTERN))
            return "account must be a string without spaces that does not start with '-' (e.g. my.1password.com)"
        end
        nil
    end
    private_class_method :token_source_problem
end
