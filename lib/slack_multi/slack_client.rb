# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module SlackMulti
    class SlackError < StandardError; end

    # Minimal Slack Web API client for one user token. Read-only methods only.
    class SlackClient
        BASE = "https://slack.com/api/"

        def initialize(token, timeout: 20)
            @token = token
            @timeout = timeout
        end

        def call(method, params = {})
            uri = URI.join(BASE, method)
            attempts = 0
            begin
                attempts += 1
                res = Net::HTTP.start(uri.host, uri.port, use_ssl: true,
                                      open_timeout: @timeout, read_timeout: @timeout) do |http|
                    req = Net::HTTP::Post.new(uri)
                    req["Authorization"] = "Bearer #{@token}"
                    req.set_form_data(params.compact.transform_values(&:to_s))
                    http.request(req)
                end
                if res.code == "429" && attempts < 3
                    sleep([res["Retry-After"].to_i, 1].max.clamp(1, 10))
                    raise RetryableError
                end
                body = JSON.parse(res.body)
                raise SlackError, "#{method}: #{body["error"]}" unless body["ok"]
                body
            rescue RetryableError
                retry
            rescue JSON::ParserError
                raise SlackError, "#{method}: HTTP #{res&.code} non-JSON response"
            end
        end

        class RetryableError < StandardError; end
    end
end
