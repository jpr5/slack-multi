# frozen_string_literal: true

require "yaml"

module SlackMulti
    # A Slack conversation ID: C (channel), G (private channel or group DM) or D (DM),
    # upper-case letters and digits only. Channel names (#general) and user IDs
    # (U..., W...) are not conversation IDs.
    CONVERSATION_ID = /\A[CGD][A-Z0-9]+\z/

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

    DEFAULT_CONFIG = File.join(ENV.fetch("XDG_CONFIG_HOME", File.expand_path("~/.config")), "slack-multi", "workspaces.yml")

    # The config file lives outside the repo. It names each workspace and says where
    # its token comes from; it should never hold a token value itself.
    def self.load_workspaces(path = ENV.fetch("SLACK_MULTI_CONFIG", DEFAULT_CONFIG))
        data = YAML.safe_load_file(path) || {}
        list = data.fetch("workspaces") { raise ArgumentError, "#{path}: missing 'workspaces' list" }
        list.map do |w|
            name = w.fetch("name") { raise ArgumentError, "#{path}: a workspace is missing 'name'" }
            token = w["token"]
            raise ArgumentError, "#{path}: workspace #{name} needs a 'token' source (env, command or op)" unless token.is_a?(Hash)
            if token.keys.map(&:to_s).include?("value")
                raise ArgumentError, "#{path}: workspace #{name}: inline token values are not supported; use env, command or op"
            end
            Workspace.new(
                name: name.to_s,
                team_id: w["team_id"]&.to_s,
                domain: w["domain"]&.to_s,
                token: token,
                blocked_channels: parse_blocked_channels(path, name, w["blocked_channels"]),
            )
        end.tap { |all| check_unique_keys(path, all) }
    end

    # blocked_channels must be a list of conversation IDs. Anything else is an error,
    # because a list that matches nothing would block nothing without saying so.
    # Lower-case entries are refused rather than upcased: Slack IDs are upper-case,
    # and a lower-case word cannot be told apart from a channel name.
    def self.parse_blocked_channels(path, name, raw)
        return [] if raw.nil?
        unless raw.is_a?(Array)
            raise ArgumentError, "#{path}: workspace #{name}: blocked_channels must be a list of channel IDs, got #{raw.class}"
        end
        raw.map do |entry|
            id = entry.is_a?(String) ? entry.strip : nil
            next id if id&.match?(CONVERSATION_ID)
            raise ArgumentError, "#{path}: workspace #{name}: blocked_channels entry #{entry.inspect} is not a " \
                                 "conversation ID (C..., G... or D..., upper-case, e.g. C0123ABCD); " \
                                 "channel names and user IDs are not allowed"
        end
    end

    # No two workspaces may share a name, team_id or domain: a key that selects more
    # than one workspace could send a write to the wrong one.
    def self.check_unique_keys(path, all)
        all.flat_map { |ws| ws.keys.map { |k| [k, ws.name] } }.group_by(&:first).each do |key, owners|
            next if owners.size < 2
            raise ArgumentError, "#{path}: workspace key '#{key}' is used by more than one workspace " \
                                 "(#{owners.map(&:last).join(", ")})"
        end
    end
end
