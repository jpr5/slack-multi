# frozen_string_literal: true

require_relative "slack_client"
require_relative "token_source"
require_relative "workspaces"

module SlackMulti
    class UsageError < StandardError; end

    # Fans read calls out across every configured workspace and tags each result
    # with the workspace it came from. A workspace that fails (missing or revoked
    # token, Slack error) yields a per-workspace error entry; it never fails the call.
    # The write calls (send_message, add_reaction) act on one workspace, as the
    # token's user, and refuse blocked channels just like the reads.
    class Hub
        attr_reader :workspaces

        def initialize(workspaces:, token_resolver: TokenResolver.new,
                       client_factory: ->(token) { SlackClient.new(token) })
            @workspaces = workspaces
            @token_resolver = token_resolver
            @client_factory = client_factory
        end

        def search(query:, count: 20, sort: "timestamp", sort_dir: "desc", workspaces: nil)
            raise UsageError, "query is required" if query.to_s.strip.empty?
            count = 20 if count.nil?
            count = count.to_i if count.is_a?(String) && count.match?(/\A\d+\z/)
            raise UsageError, "count must be an integer" unless count.is_a?(Integer)
            count = count.clamp(1, 100)
            targets = workspaces ? Array(workspaces).map { |w| find_workspace(w) }.uniq(&:name) : @workspaces
            per = fan_out(targets) do |ws, client|
                body = client.call("search.messages", query: query, count: count, sort: sort, sort_dir: sort_dir)
                msgs = body.dig("messages", "matches") || []
                kept = msgs.reject { |m| ws.blocked?(m.dig("channel", "id")) }
                # Only the number of matches returned is reported. Slack's own total
                # counts hits in blocked channels (on every page, not just this one),
                # so neither it nor a count of dropped hits is passed on: either would
                # tell the caller that a blocked channel matched the query.
                { returned: kept.size, matches: kept.map { |m| tag_search_match(ws, m) } }
            end
            lists = per.map { |r| r.delete(:matches) || [] }
            matches =
                if sort.to_s == "score"
                    # Each workspace ranks its own results and the scores do not compare
                    # across workspaces, so take rank 1 from each, then rank 2, and so on.
                    lists.map(&:size).max.to_i.times.flat_map { |i| lists.filter_map { |l| l[i] } }
                else
                    sorted = lists.flatten.sort_by { |m| m[:ts].to_f }
                    sort_dir.to_s == "asc" ? sorted : sorted.reverse
                end
            { query: query, workspaces: per, matches: matches }
        end

        def read_channel(workspace:, channel:, oldest: nil, latest: nil, limit: 50)
            limit = 50 if limit.nil?
            limit = limit.to_i if limit.is_a?(String) && limit.match?(/\A\d+\z/)
            raise UsageError, "limit must be an integer" unless limit.is_a?(Integer)
            ws = find_workspace(workspace)
            channel = guard!(ws, channel)
            one(ws) do |client|
                body = client.call("conversations.history", channel: channel, oldest: oldest,
                                                             latest: latest, limit: limit.clamp(1, 200))
                { channel: channel, has_more: body["has_more"],
                  messages: (body["messages"] || []).map { |m| tag_message(ws, channel, m) } }
            end
        end

        def read_thread(workspace:, channel:, ts:, oldest: nil, limit: 100)
            raise UsageError, "ts is required" if ts.to_s.empty?
            limit = 100 if limit.nil?
            limit = limit.to_i if limit.is_a?(String) && limit.match?(/\A\d+\z/)
            raise UsageError, "limit must be an integer" unless limit.is_a?(Integer)
            ws = find_workspace(workspace)
            channel = guard!(ws, channel)
            one(ws) do |client|
                body = client.call("conversations.replies", channel: channel, ts: ts, oldest: oldest,
                                                             limit: limit.clamp(1, 200))
                { channel: channel, thread_ts: ts, has_more: body["has_more"],
                  messages: (body["messages"] || []).map { |m| tag_message(ws, channel, m) } }
            end
        end

        def get_reactions(workspace:, channel:, ts:)
            raise UsageError, "ts is required" if ts.to_s.empty?
            ws = find_workspace(workspace)
            channel = guard!(ws, channel)
            one(ws) do |client|
                body = client.call("reactions.get", channel: channel, timestamp: ts, full: true)
                msg = body["message"] || {}
                { channel: channel, ts: ts,
                  reactions: (msg["reactions"] || []).map { |r| { name: r["name"], count: r["count"], users: r["users"] } } }
            end
        end

        # Posts as the token's user. Never sets reply_broadcast, so a thread reply
        # stays in the thread. A permalink lookup failure after a successful post is
        # reported in permalink_error; the post itself is not reported as failed.
        def send_message(workspace:, channel:, text:, thread_ts: nil)
            raise UsageError, "text is required" if text.to_s.strip.empty?
            ws = find_workspace(workspace)
            channel = guard!(ws, channel)
            one(ws) do |client|
                body = client.call("chat.postMessage", channel: channel, text: text, thread_ts: thread_ts)
                posted = { channel: body["channel"] || channel, ts: body["ts"], thread_ts: thread_ts }
                # Defense in depth: if Slack put the message in a blocked channel
                # anyway, say so plainly (the post has happened) and look up nothing more.
                if ws.blocked?(posted[:channel])
                    next posted.merge(ok: false, error: "Slack posted the message to #{posted[:channel]}, " \
                                         "which is blocked by config; delete it by hand").compact
                end
                begin
                    link = client.call("chat.getPermalink", channel: posted[:channel], message_ts: posted[:ts])
                    posted[:permalink] = link["permalink"]
                rescue StandardError => e
                    # The post went out; reporting it as failed would invite a duplicate retry.
                    posted[:permalink_error] = safe_error(e)
                end
                posted.compact
            end
        end

        def add_reaction(workspace:, channel:, ts:, emoji:)
            raise UsageError, "ts is required" if ts.to_s.empty?
            name = emoji.to_s.strip.delete_prefix(":").delete_suffix(":")
            raise UsageError, "emoji is required" if name.empty?
            ws = find_workspace(workspace)
            channel = guard!(ws, channel)
            one(ws) do |client|
                client.call("reactions.add", channel: channel, timestamp: ts, name: name)
                { channel: channel, ts: ts, emoji: name }
            end
        end

        def list_workspaces
            per = fan_out(@workspaces) do |_ws, client|
                body = client.call("auth.test")
                { team: body["team"], team_id: body["team_id"], user: body["user"], user_id: body["user_id"], url: body["url"] }
            end
            { workspaces: per }
        end

        # A key selects the one workspace whose name, team_id or domain equals it
        # (case and surrounding whitespace ignored). A key that selects more than one
        # workspace is refused, never resolved to the first: a write could otherwise
        # go to the wrong workspace.
        def find_workspace(key)
            k = key.to_s.strip.downcase
            hits = k.empty? ? [] : @workspaces.select { |w| w.keys.include?(k) }
            raise UsageError, "unknown workspace '#{key}' (have: #{@workspaces.map(&:name).join(", ")})" if hits.empty?
            if hits.size > 1
                raise UsageError, "workspace '#{key}' is ambiguous: it matches #{hits.map(&:name).join(", ")}; use the workspace name"
            end
            hits.first
        end

        private

        # Every tool that takes a channel accepts only a conversation ID. Slack also
        # accepts a channel name or a user ID (which opens the DM) and resolves it
        # itself, which would let a blocked channel or DM be reached under another
        # name. Lower-case input is refused, not upcased: it reads as a name.
        # Returns the ID with surrounding whitespace removed.
        def guard!(ws, channel)
            id = channel.to_s.strip
            raise UsageError, "channel is required" if id.empty?
            unless id.match?(CONVERSATION_ID)
                raise UsageError, "channel #{channel.inspect} is not a conversation ID (C..., G... or D..., upper-case); " \
                                  "channel names and user IDs are not accepted, use the channel or DM ID"
            end
            raise UsageError, "channel #{id} in #{ws.name} is blocked by config" if ws.blocked?(id)
            id
        end

        # Slack errors that mean the token itself is no longer good.
        AUTH_ERRORS = /: (?:invalid_auth|token_revoked|token_expired)\z/

        # Runs the block with a client for ws. If Slack rejects the token, the cached
        # token is dropped and resolved again; if the source now gives a different
        # token (it was rotated), the block runs once more with it. A rejected token
        # means Slack did nothing, so running a write again cannot duplicate it.
        def with_client(ws)
            token = @token_resolver.fetch(ws.token)
            begin
                yield @client_factory.call(token)
            rescue SlackError => e
                raise unless e.message.match?(AUTH_ERRORS) && @token_resolver.respond_to?(:forget)
                @token_resolver.forget(ws.token, token)
                fresh = @token_resolver.fetch(ws.token)
                raise if fresh == token
                yield @client_factory.call(fresh)
            end
        end

        def fan_out(targets)
            threads = targets.map do |ws|
                Thread.new do
                    base = { workspace: ws.name }
                    begin
                        base.merge(ok: true).merge(with_client(ws) { |client| yield(ws, client) })
                    rescue StandardError => e
                        # However one workspace fails, it becomes that workspace's error entry.
                        base.merge(ok: false, error: safe_error(e))
                    end
                end
            end
            threads.map(&:value)
        end

        # TokenError and SlackError messages are built by this gem and never hold a
        # token or a raw body. Any other error is reported by class only.
        def safe_error(e)
            case e
            when TokenError, SlackError then e.message
            when SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError,
                 Net::ProtocolError, Net::HTTPBadResponse
                "network error (#{e.class})"
            else "unexpected error (#{e.class})"
            end
        end

        def one(ws, &blk)
            fan_out([ws]) { |_w, client| blk.call(client) }.first
        end

        def tag_search_match(ws, m)
            {
                workspace: ws.name,
                channel_id: m.dig("channel", "id"),
                channel_name: m.dig("channel", "name"),
                ts: m["ts"],
                thread_ts: thread_ts_from(m["permalink"]),
                user: m["user"],
                username: m["username"],
                text: m["text"],
                permalink: m["permalink"],
            }.compact
        end

        def tag_message(ws, channel, m)
            {
                workspace: ws.name,
                channel_id: channel,
                ts: m["ts"],
                thread_ts: m["thread_ts"],
                reply_count: m["reply_count"],
                user: m["user"] || m["bot_id"],
                text: m["text"],
                reactions: m["reactions"]&.map { |r| { name: r["name"], count: r["count"] } },
                files: m["files"]&.map { |f| f["name"] },
            }.compact
        end

        def thread_ts_from(permalink)
            permalink.to_s[/[?&]thread_ts=([\d.]+)/, 1]
        end
    end
end
