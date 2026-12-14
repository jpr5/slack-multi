# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"

module SlackMulti
    class SlackError < StandardError; end

    # missing_scope, with the scope Slack says the call needs (its "needed"
    # field), or nil if Slack did not name one in the expected form.
    class MissingScope < SlackError
        attr_reader :needed

        def initialize(message, needed)
            super(message)
            @needed = needed
        end
    end

    # A reply that is not a Slack JSON object: not JSON (an HTTP error page, say),
    # not an object, or an object with no true/false "ok" field (a gateway's
    # {"message":"Bad Gateway"}, say). It does not say whether Slack did the request.
    class UnparsedResponse < SlackError
        attr_reader :status

        def initialize(message, status)
            super(message)
            @status = status
        end
    end

    # Minimal Slack Web API client for one user token.
    #
    # The server is a single stdio loop, so a rate-limited workspace must not stall
    # it: a 429 is retried at most once, and only when Slack asks for a short wait.
    # A longer wait, or a second 429, fails fast with a rate_limited error.
    class SlackClient
        BASE = "https://slack.com/api/"
        OPEN_TIMEOUT = 5
        READ_TIMEOUT = 15
        MAX_RETRY_WAIT = 5
        # Slack error codes are short snake_case words. Anything else (an object, a
        # long or free-form string) is not echoed, for the same reason as the body.
        ERROR_CODE = /\A[a-z0-9_]{1,64}\z/
        # The "needed" field of a missing_scope reply: one scope or a comma-separated
        # list (e.g. groups:read). Anything else is not echoed.
        SCOPE_LIST = /\A[a-z][a-z0-9_.:,]{0,199}\z/

        def initialize(token, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT,
                       transport: nil, sleeper: ->(s) { sleep(s) })
            @token = token
            @open_timeout = open_timeout
            @read_timeout = read_timeout
            @transport = transport || method(:http_post)
            @sleeper = sleeper
        end

        # The token never shows up in inspect, to_s, or anything that formats the client.
        def inspect
            "#<#{self.class.name}>"
        end
        alias to_s inspect

        # TLS peer verification is always on; it is set here explicitly so no
        # global default can turn it off.
        def http_options
            { use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_PEER,
              open_timeout: @open_timeout, read_timeout: @read_timeout, write_timeout: @read_timeout }
        end

        def call(method, params = {})
            uri = URI.join(BASE, method)
            form = params.compact.transform_values(&:to_s)
            res = @transport.call(uri, form)
            if res.code == "429"
                wait = retry_after(res)
                raise SlackError, "#{method}: rate_limited (retry after #{wait}s)" if wait > MAX_RETRY_WAIT
                @sleeper.call(wait)
                res = @transport.call(uri, form)
                raise SlackError, "#{method}: rate_limited (retry after #{retry_after(res)}s)" if res.code == "429"
            end
            body = parse(method, res)
            unless body["ok"]
                code = error_code(body)
                raise MissingScope.new("#{method}: #{code}", needed_scope(body)) if code == "missing_scope"
                raise SlackError, "#{method}: #{code}"
            end
            body
        end

        private

        def http_post(uri, form)
            Net::HTTP.start(uri.host, uri.port, **http_options) do |http|
                req = Net::HTTP::Post.new(uri)
                req["Authorization"] = "Bearer #{@token}"
                req.set_form_data(form)
                http.request(req)
            end
        end

        def error_code(body)
            code = body["error"]
            code.is_a?(String) && code.match?(ERROR_CODE) ? code : "unknown_error"
        end

        def needed_scope(body)
            needed = body["needed"]
            needed.is_a?(String) && needed.match?(SCOPE_LIST) ? needed : nil
        end

        def retry_after(res)
            [res["Retry-After"].to_i, 1].max
        end

        # The body is never echoed into the error: it could be a proxy page or
        # anything else, and errors are shown to the MCP client.
        def parse(method, res)
            body = JSON.parse(res.body.to_s)
            return body if body.is_a?(Hash) && [true, false].include?(body["ok"])

            raise UnparsedResponse.new("#{method}: HTTP #{res.code} unexpected response shape", res.code)
        rescue JSON::ParserError
            raise UnparsedResponse.new("#{method}: HTTP #{res.code} non-JSON response", res.code)
        end
    end
end
