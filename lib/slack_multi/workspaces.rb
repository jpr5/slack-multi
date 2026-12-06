# frozen_string_literal: true

require "yaml"

module SlackMulti
    Workspace = Struct.new(:name, :team_id, :domain, :token, :blocked_channels, keyword_init: true) do
        def blocked?(channel_id)
            (blocked_channels || []).include?(channel_id.to_s)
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
                team_id: w["team_id"],
                domain: w["domain"],
                token: token,
                blocked_channels: Array(w["blocked_channels"]).map(&:to_s),
            )
        end
    end
end
