# frozen_string_literal: true

require_relative "slack_client"
require_relative "token_source"
require_relative "workspaces"

module SlackMulti
    class UsageError < StandardError; end

    # A write that Slack may have done: the connection failed after the request
    # could have been sent, the reply could not be read, or Slack said it failed
    # part way through.
    class OutcomeUnknown < SlackError; end

    # Fans read calls out across every configured workspace and tags each result
    # with the workspace it came from. A workspace that fails (missing or revoked
    # token, Slack error) yields a per-workspace error entry; it never fails the call.
    # The write calls (send_message, add_reaction, open_conversation) act on one
    # workspace, as the token's user, and refuse blocked channels just like the reads.
    class Hub
        attr_reader :workspaces

        # Seconds during which a token that the source gave back unchanged after
        # Slack rejected it is not read again (see with_client).
        REREAD_BACKOFF = 60

        # A Slack user ID: U... or, on Enterprise Grid, W..., upper-case.
        USER_ID = /\A[UW][A-Z0-9]+\z/

        # conversations.open takes at most 8 users (a group DM with you makes 9).
        MAX_OPEN_USERS = 8

        def initialize(workspaces:, token_resolver: TokenResolver.new,
                       client_factory: ->(token) { SlackClient.new(token) },
                       log: $stderr, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
            @workspaces = workspaces
            @token_resolver = token_resolver
            @client_factory = client_factory
            @log = log
            @clock = clock
            @rejected = {}
            @rejected_lock = Mutex.new
            # Slack conversation IDs are global: a Slack Connect or shared channel
            # keeps one ID in every workspace that has it. So an ID blocked in any
            # workspace is blocked in all of them. Maps each blocked ID (folded the
            # same way as Workspace#blocked?) to the first workspace that lists it.
            @blocked = {}
            @workspaces.each do |w|
                (w.blocked_channels || []).each { |b| @blocked[b.to_s.strip.upcase] ||= w.name }
            end
            @blocked.freeze
            # Each blocked ID with each workspace that lists it, for open_conversation.
            @blocked_by = @workspaces.flat_map { |w| (w.blocked_channels || []).map { |b| [b.to_s.strip.upcase, w] } }
                                     .uniq { |id, w| [id, w.name] }.freeze
            # Per process: each workspace's own user ID (auth.test), and what each
            # blocked ID is, per workspace that lists it (see blocked_lookup).
            @callers = {}
            @blocked_lookups = {}
            @lookup_lock = Mutex.new
        end

        # Fixed and short, as for SlackClient: no token is shown. pp uses it too.
        def inspect
            "#<#{self.class.name} workspaces=#{@workspaces.map(&:name)}>"
        end
        alias to_s inspect

        def search(query:, count: 20, sort: "timestamp", sort_dir: "desc", workspaces: nil)
            raise UsageError, "query is required" if query.to_s.strip.empty?
            # An explicit null means the default, as for count.
            sort = "timestamp" if sort.nil?
            sort_dir = "desc" if sort_dir.nil?
            count = 20 if count.nil?
            count = count.to_i if count.is_a?(String) && count.match?(/\A\d+\z/)
            raise UsageError, "count must be an integer" unless count.is_a?(Integer)
            count = count.clamp(1, 100)
            targets = workspaces ? Array(workspaces).map { |w| find_workspace(w) }.uniq(&:name) : @workspaces
            per = fan_out(targets) do |ws, client|
                body = client.call("search.messages", query: query, count: count, sort: sort, sort_dir: sort_dir)
                msgs = body.dig("messages", "matches")
                msgs = [] unless msgs.is_a?(Array)
                # A match is kept only if it names its channel by conversation ID and
                # that channel is not blocked. A match with no usable channel ID cannot
                # be checked against the blocklist, so it is dropped (fail closed).
                kept = msgs.select do |m|
                    id = m.is_a?(Hash) && m["channel"].is_a?(Hash) ? m["channel"]["id"] : nil
                    id.is_a?(String) && id.match?(CONVERSATION_ID) && !blocked?(id)
                end
                # Only the number of matches returned is reported. Slack's own total
                # counts hits in blocked channels (on every page, not just this one),
                # so neither it nor a count of dropped hits is passed on. This narrows
                # the signal but does not close it: returned < count can still mean
                # that hits were dropped, some of them possibly in a blocked channel.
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
                body = write_call(client, "chat.postMessage", "the message may have been posted",
                                  channel: channel, text: text, thread_ts: thread_ts)
                posted = { channel: body["channel"] || channel, ts: body["ts"], thread_ts: thread_ts }
                # Defense in depth: if Slack put the message in a blocked channel
                # anyway, say so plainly (the post has happened) and look up nothing more.
                if blocked?(posted[:channel])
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
                write_call(client, "reactions.add", "the reaction may have been added",
                           channel: channel, timestamp: ts, name: name)
                { channel: channel, ts: ts, emoji: name }
            end
        end

        # Opens (or finds) the DM with one user, or the group DM with 2-8 users, as
        # the token's user, and returns its conversation ID for the other tools.
        # Opening an existing conversation returns the same ID, so a retry cannot
        # make a second one.
        #
        # conversations.open is not free of side effects: it reopens a DM or group
        # DM the user has closed. The hub cannot know the conversation's ID until
        # Slack has opened it, so before the call it reads each blocked ID: its kind
        # (conversations.info, not the ID prefix) and, for a DM or group DM of the
        # kind asked for, its members. It refuses when the users asked for, with the
        # caller added, are exactly those members. Blocked channels are ignored. If
        # it cannot read a blocked ID listed by this workspace, it refuses every
        # conversation of that kind in this workspace (see open_refusal). The ID
        # Slack returns is checked again afterwards.
        def open_conversation(workspace:, users:)
            given = Array(users)
            unless given.size.between?(1, MAX_OPEN_USERS)
                raise UsageError, "users must list 1 to #{MAX_OPEN_USERS} user IDs (got #{given.size})"
            end
            ids = given.map { |u| u.to_s.strip }.uniq
            if (bad = ids.find { |u| !u.match?(USER_ID) })
                raise UsageError, "#{bad.inspect} is not a user ID (U... or W..., upper-case)"
            end
            ws = find_workspace(workspace)
            one(ws) do |client|
                me = caller_id(ws, client)
                # Slack adds the caller itself, so [me, other] opens the DM with other.
                expected = (ids - [me]).size > 1 ? "group_dm" : "dm"
                if (refusal = open_refusal(ws, expected, (ids + [me]).uniq.sort))
                    next { ok: false, error: refusal }
                end
                body = begin
                    client.call("conversations.open", users: ids.join(","))
                rescue SlackError => e
                    raise unless e.message.end_with?(": missing_scope")
                    scope = expected == "dm" ? "im:write" : "mpim:write"
                    raise SlackError, "#{e.message}; opening a #{expected == "dm" ? "DM" : "group DM"} needs the " \
                                      "#{scope} user scope: add it to the app and reinstall the app"
                end
                ch = body["channel"]
                channel = ch.is_a?(Hash) ? ch["id"] : nil
                unless channel.is_a?(String) && channel.match?(CONVERSATION_ID)
                    next { ok: false, error: "conversations.open: Slack returned no conversation ID" }
                end
                next { ok: false, error: "the conversation Slack opened is blocked by config" } if blocked?(channel)
                { channel: channel, kind: conversation_kind(ch, channel, expected), users: ids }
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
            if (owner = @blocked[id.upcase])
                raise UsageError, "channel #{id} in #{owner} is blocked by config"
            end
            id
        end

        # True if any configured workspace blocks the ID (see initialize).
        def blocked?(channel_id)
            @blocked.key?(channel_id.to_s.strip.upcase)
        end

        # The reason open_conversation in ws must not open a conversation of this
        # kind with these members (the caller included, sorted), or nil. A DM always
        # has a D... ID, so a DM is checked against the blocked D... IDs and a group
        # DM against every other blocked ID; conversations.info says which of those
        # is a group DM (a new one can have a C... ID). Each ID is read with the
        # token of each workspace that lists it. A read that fails in ws refuses
        # every conversation of the kind (fail closed); one that fails in another
        # workspace is logged and skipped, and the ID Slack returns is still checked
        # after the open.
        def open_refusal(ws, kind, members)
            what = kind == "dm" ? "DM" : "group DM"
            @blocked_by.each do |id, owner|
                next unless id.start_with?("D") == (kind == "dm")
                begin
                    found = blocked_lookup(id, owner)
                rescue StandardError => e
                    if owner.name != ws.name
                        @log.puts("slack-multi: open_conversation in #{ws.name}: could not read the blocked " \
                                  "conversation #{id} (in #{owner.name}): #{safe_error(e)}")
                        next
                    end
                    fix = e.is_a?(MissingScope) && e.needed ? " Slack says reading it needs the #{e.needed} user scope: " \
                                                              "add it to the app and reinstall the app." : ""
                    return "could not read the blocked conversation #{id} (in #{owner.name}): #{safe_error(e)}.#{fix} " \
                           "Until then open_conversation refuses every #{what} in #{owner.name}, so that a blocked " \
                           "#{what} is never reopened"
                end
                if found[:kind] == kind && found[:members] == members
                    return "the conversation with these users is the blocked #{what} #{id} (in #{owner.name}), " \
                           "so open_conversation does not open it"
                end
            end
            nil
        end

        # The workspace user's own ID, from auth.test, read once per process.
        def caller_id(ws, client)
            if (known = @lookup_lock.synchronize { @callers[ws.name] })
                return known
            end
            me = client.call("auth.test")["user_id"]
            raise SlackError, "auth.test: Slack returned no user ID" unless me.is_a?(String) && !me.empty?
            @lookup_lock.synchronize { @callers[ws.name] = me }
        end

        # What a blocked ID is, read once per process per workspace that lists it,
        # with that workspace's token: { kind: "dm" or "group_dm", members: sorted
        # member IDs }, or { kind: nil } for a channel (public or private), which
        # open_conversation cannot open. conversations.info gives the kind and a
        # DM's other user (the token's user is the second member); conversations.members
        # lists a group DM. Only reads; nothing is opened. A failed read is not kept.
        def blocked_lookup(id, ws)
            key = [ws.name, id]
            if (known = @lookup_lock.synchronize { @blocked_lookups[key] })
                return known
            end
            found = with_client(ws) do |client|
                if id.start_with?("D")
                    ch = client.call("conversations.info", channel: id)["channel"]
                    user = ch.is_a?(Hash) ? ch["user"] : nil
                    raise SlackError, "conversations.info: Slack returned no user for the DM" unless user.is_a?(String) && user.match?(USER_ID)
                    { kind: "dm", members: [user, caller_id(ws, client)].uniq.sort.freeze }
                elsif group_dm?(client, id)
                    { kind: "group_dm", members: group_members(client, id).uniq.sort.freeze }
                else
                    { kind: nil }
                end
            end
            @lookup_lock.synchronize { @blocked_lookups[key] = found.freeze }
        end

        # Scopes that only reading a channel (not a DM or group DM) needs.
        CHANNEL_SCOPES = %w[channels:read groups:read].freeze

        # True if conversations.info says the non-D... ID is a group DM, false if it
        # says it is a channel. Reading a channel needs channels:read or groups:read,
        # which the app does not request: a missing_scope that needs only those
        # scopes also means a channel. Anything else raises (fail closed).
        def group_dm?(client, id)
            ch = begin
                client.call("conversations.info", channel: id)["channel"]
            rescue MissingScope => e
                raise unless e.needed && (e.needed.split(",") - CHANNEL_SCOPES).empty?
                return false
            end
            return true if ch.is_a?(Hash) && ch["is_mpim"] == true
            return false if ch.is_a?(Hash) && ch["is_mpim"] == false && ch["is_im"] != true
            raise SlackError, "conversations.info: Slack did not say whether it is a group DM"
        end

        def group_members(client, id)
            members = []
            cursor = nil
            loop do
                body = client.call("conversations.members", { channel: id, limit: 200, cursor: cursor }.compact)
                page = body["members"]
                unless page.is_a?(Array) && page.all? { |u| u.is_a?(String) && u.match?(USER_ID) }
                    raise SlackError, "conversations.members: Slack returned no member list"
                end
                members.concat(page)
                cursor = body.dig("response_metadata", "next_cursor")
                break if cursor.to_s.empty?
            end
            raise SlackError, "conversations.members: Slack returned no members" if members.empty?
            members
        end

        # dm or group_dm, from Slack's reply: is_im / is_mpim, else the ID prefix
        # (D... is a DM, G... a group DM), else what the user list implied.
        def conversation_kind(reply, id, expected)
            return "dm" if reply["is_im"] == true
            return "group_dm" if reply["is_mpim"] == true
            return "dm" if id.start_with?("D")
            return "group_dm" if id.start_with?("G")
            expected
        end

        # The Slack error codes that make the hub read the token again: invalid_auth,
        # not_authed, account_inactive, token_revoked and token_expired. Any other
        # error keeps the cached token.
        AUTH_ERRORS = /: (?:invalid_auth|not_authed|account_inactive|token_revoked|token_expired)\z/

        # Slack error codes that say the server failed during the operation. Slack
        # documents that part of the operation may have succeeded, so on a write they
        # leave the outcome unknown. Any other error code is a definite failure.
        MAYBE_DONE = /: (fatal_error|internal_error|service_unavailable|request_timeout)\z/

        # Network errors raised before a request can have been sent. Any other
        # network error on a write leaves the outcome unknown.
        NOT_SENT = [Net::OpenTimeout, SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH,
                    Errno::ENETUNREACH, Errno::EADDRNOTAVAIL].freeze

        # Runs the block with a client for ws. If Slack rejects the token, the cached
        # token is dropped and resolved again, at most once per call; if the source
        # now gives a different token (it was rotated), the block runs once more with
        # it. A rejected token means Slack did nothing, so running a write again cannot
        # duplicate it. If the source gives back the same token, that token is
        # remembered as rejected: for REREAD_BACKOFF seconds a rejection of it is
        # reported at once, without running the source again (one 1Password prompt
        # per backoff period, not one per call).
        def with_client(ws)
            token = @token_resolver.fetch(ws.token)
            begin
                yield @client_factory.call(token)
            rescue SlackError => e
                raise unless e.message.match?(AUTH_ERRORS) && @token_resolver.respond_to?(:forget)
                raise if recently_rejected?(ws, token)
                @token_resolver.forget(ws.token, token)
                begin
                    fresh = @token_resolver.fetch(ws.token)
                rescue StandardError => re
                    raise SlackError, "#{e.message}; re-reading the token failed: #{safe_error(re)}"
                end
                if fresh == token
                    remember_rejected(ws, token)
                    raise e
                end
                forget_rejected(ws)
                yield @client_factory.call(fresh)
            end
        end

        def recently_rejected?(ws, token)
            @rejected_lock.synchronize do
                seen, at = @rejected[ws.name]
                seen == digest(token) && @clock.call - at < REREAD_BACKOFF
            end
        end

        # Only a digest of the rejected token is kept, so the hub holds no token.
        def remember_rejected(ws, token)
            @rejected_lock.synchronize { @rejected[ws.name] = [digest(token), @clock.call] }
        end

        def digest(token)
            OpenSSL::Digest::SHA256.hexdigest(token.to_s)
        end

        def forget_rejected(ws)
            @rejected_lock.synchronize { @rejected.delete(ws.name) }
        end

        # Calls a write method. A network error that can come after the request was
        # sent (a read timeout, a reset, an early EOF) does not mean the write failed:
        # Slack may have done it. That is reported as outcome_unknown, so the caller
        # checks before retrying instead of making a duplicate. So is a reply that
        # is not a Slack JSON object (an HTTP 5xx page, or a gateway's JSON object
        # with no "ok" field): the gateway can answer after Slack has done the write.
        # So is a Slack error code in MAYBE_DONE. Any other Slack error code (an auth
        # error too, which with_client retries) is passed on unchanged.
        def write_call(client, method, maybe, **params)
            client.call(method, params)
        rescue *NOT_SENT
            raise
        rescue UnparsedResponse => e
            raise OutcomeUnknown, "#{method}: outcome_unknown (HTTP #{e.status}); #{maybe}, check before retrying"
        rescue SlackError => e
            code = e.message[MAYBE_DONE, 1]
            raise unless code
            raise OutcomeUnknown, "#{method}: outcome_unknown (#{code}); #{maybe}, check before retrying"
        rescue SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError,
               Net::ProtocolError, Net::HTTPBadResponse => e
            raise OutcomeUnknown, "#{method}: outcome_unknown (#{e.class}); #{maybe}, check before retrying"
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
        # token or a raw body. Any other error is reported to the client by class
        # only. An unexpected one is also logged with its class and first backtrace
        # lines, so it can be diagnosed; not its message, which can quote a response body.
        def safe_error(e)
            case e
            when TokenError, SlackError then e.message
            when SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError,
                 Net::ProtocolError, Net::HTTPBadResponse
                "network error (#{e.class})"
            else
                log_internal(e)
                "unexpected error (#{e.class})"
            end
        end

        def log_internal(err)
            @log.puts("slack-multi: internal error: #{err.class} (#{Array(err.backtrace).first(3).join(" <- ")})")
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

    # Stands in for Hub when there is no config file, so the server can still
    # answer initialize and tools/list. Every tool call fails with the config
    # error, which McpServer#call_tool returns as a tool error. It keeps no list of
    # tool names: any method Object does not define raises the config error, so a
    # tool added to the server later gets it too. Conversion methods (to_str,
    # to_ary and so on) are not answered, so the hub never passes for a string or
    # an array.
    class UnconfiguredHub
        def initialize(message)
            @message = message
        end

        def method_missing(name, *_args, **_kwargs, &_block)
            return super if name.start_with?("to_")
            raise UsageError, @message
        end

        def respond_to_missing?(name, include_private = false)
            !name.start_with?("to_") || super
        end
    end
end
