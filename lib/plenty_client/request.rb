require 'faraday'
require 'typhoeus'
# The retry middleware moved out of faraday core in 2.0, and the typhoeus
# adapter out of typhoeus itself.
require 'faraday/retry'
require 'faraday/typhoeus'

module PlentyClient
  module Request
    module ClassMethods
      def request(http_method, path, params = {})
        raise ArgumentError, 'http_method or path is missing' if http_method.nil? || path.nil?
        unless %w[post put patch delete get].include?(http_method.to_s)
          raise ArgumentError, "unsupported http_method: #{http_method}"
        end

        login_check unless PlentyClient::Config.tokens_valid?

        params = stringify_symbol_keys(params) if params.is_a?(Hash)

        throttle_delay_request

        perform_signed_in(http_method, path, params)
      end

      def post(path, body = {})
        request(:post, path, body)
      end

      def put(path, body = {})
        request(:put, path, body)
      end

      def patch(path, body = {})
        request(:patch, path, body)
      end

      def delete(path, body = {})
        request(:delete, path, body)
      end

      def get(path, params = {})
        page = 1
        rval_array = []
        if block_given?
          loop do
            response = request(:get, path, params.merge('page' => page))
            yield response['entries']
            break if response['isLastPage'] == true

            page += 1
          end
        else
          rval_array = request(:get, path, { 'page' => page }.merge(params))
        end
        return rval_array.flatten if rval_array.is_a?(Array)

        rval_array
      end

      private

      def stringify_symbol_keys(hash)
        new_hash = {}
        hash.each do |k, v|
          k = k.to_s if k.is_a?(Symbol)
          new_hash[k] = v
        end
        new_hash
      end

      # Plenty can end a session before the expiry date it gave at login, and then answers 401
      # while tokens_valid? still says yes. Log in once more and resend once; a second 401 is
      # raised. A write is safe to send again: Plenty refused it before carrying it out. Threads
      # share the tokens, so only the first one to get the 401 logs in; the others resend with
      # its new token.
      def perform_signed_in(http_method, path, params)
        token = PlentyClient::Config.access_token
        perform(http_method, path, params)
      rescue Unauthenticated
        login_check if PlentyClient::Config.access_token == token
        throttle_delay_request
        perform(http_method, path, params)
      end

      def login_check
        PlentyClient::Config.validate_credentials
        result = perform(:post, '/login', username: PlentyClient::Config.api_user,
                                          password: PlentyClient::Config.api_password)
        PlentyClient::Config.access_token  = result['accessToken']
        PlentyClient::Config.refresh_token = result['refreshToken']
        PlentyClient::Config.expiry_date   = Time.now + result['expiresIn']
      end

      def perform(http_method, path, params = {})
        conn = Faraday.new(url: PlentyClient::Config.site_url) do |faraday|
          faraday = headers(faraday)
          if PlentyClient::Config.log
            faraday.response :logger do |logger|
              logger.filter(/password=([^&]+)/, 'password=[FILTERED]')
            end
          end
          # Retry 429 (rate-limited) and 503 with capped, jittered exponential backoff so a
          # transient throttle doesn't abort the whole run. Plenty's short window resets in
          # ~1s, so 0.5s -> 1s -> 2s clears it within a retry or two, and the jitter de-syncs
          # racing client instances. Every verb is retried on those: Plenty refused the request
          # without carrying it out.
          # A timeout is retried for a GET alone. A write that timed out may have been carried
          # out all the same, and sending it again would do it twice: a record made twice, stock
          # booked or moved twice (bookIncomingItems and redistribute are PUTs). It raises
          # Faraday::TimeoutError instead, and the caller checks what Plenty did.
          faraday.request :retry,
                          max: PlentyClient::Config.attempt_count,
                          interval: 0.5,
                          interval_randomness: 0.5,
                          backoff_factor: 2,
                          max_interval: 30,
                          retry_statuses: [429, 503],
                          methods: %i[get],
                          retry_if: ->(_env, error) { error.is_a?(Faraday::RetriableResponse) }
        end
        conn.adapter :typhoeus
        conn.options.open_timeout = PlentyClient::Config.open_timeout
        conn.options.timeout      = PlentyClient::Config.timeout
        verb = http_method.to_s.downcase
        # DELETE with an Array body (used by /pim/variations/* bulk-delete endpoints)
        # needs the JSON body set explicitly via the block form, because Faraday's
        # `conn.delete(url, params)` treats the 2nd arg as query params, not a body.
        # Legacy DELETE callers pass a Hash and rely on the query-param behavior, so
        # those go through the standard send path unchanged.
        if verb == 'delete' && params.is_a?(Array)
          body = params.to_json
          response = conn.delete(base_url(path)) { |req| req.body = body }
        else
          params = params.to_json unless %w[get delete].include?(verb)
          response = conn.send(verb, base_url(path), params)
        end
        throttle_check_short_period(response)
        assert_success_status_code(response)
        parse_body(response)
      end

      def headers(adapter)
        adapter.headers['Content-type'] = 'application/json'
        unless PlentyClient::Config.access_token.nil?
          adapter.headers['Authorization'] = "Bearer #{PlentyClient::Config.access_token}"
        end
        adapter.headers['Accept'] = 'application/x.plentymarkets.v1+json'
        adapter
      end

      def base_url(path)
        uri = URI(PlentyClient::Config.site_url)
        url = "#{uri.scheme}://#{uri.host}/rest"
        url += path.start_with?('/') ? path : "/#{path}"
        url
      end

      # 2017-12-04 DO: there has to be a supervisor watching over the users limits
      #                BEFORE the request actually happens
      #                response_header is after the request and useless if you have multiple instances of the Client
      def throttle_check_short_period(response_header)
        short_calls_left = response_header['X-Plenty-Global-Short-Period-Calls-Left']
        short_seconds_left = response_header['X-Plenty-Global-Short-Period-Decay']
        return if short_calls_left&.empty? || short_seconds_left&.empty?
        return if short_calls_left.to_i > 1

        PlentyClient::Config.request_wait_until = Time.now + short_seconds_left.to_i
      end

      def throttle_delay_request
        delay_time = PlentyClient::Config.request_wait_until
        return unless delay_time
        return if Time.now > delay_time

        wait_until = (delay_time - Time.now)
        $stdout.write "Plenty client => delaying request:  #{wait_until} seconds"
        sleep(wait_until.round)
      end

      def parse_body(response)
        return nil if response.body.strip == ''

        content_type = response.env.response_headers['Content-Type']
        case content_type
        when %r{(?:application|text)/json}
          json = JSON.parse(response.body)
          errors = error_check(json)
          raise PlentyClient::NotFound, errors if errors.is_a?(String) && errors =~ /no query results/i
          raise PlentyClient::ResponseError, errors if errors && !errors.empty?

          json
        when %r{application/pdf}
          response.body
        else
          raise PlentyClient::ResponseError, "unsupported response Content-Type: #{content_type}"
        end
      rescue JSON::ParserError
        raise PlentyClient::ResponseError, 'invalid response'
      end

      def error_check(response)
        return if response.nil? || response.empty?

        response = response.first if response.is_a?(Array)
        return unless response.is_a?(Hash) && response.key?('error')

        check_for_invalid_credentials(response)
        extract_message(response)
      end

      def check_for_invalid_credentials(response)
        raise PlentyClient::Config::InvalidCredentials if response['error'] == 'invalid_credentials'
      end

      def extract_message(response)
        errors = response['validation_errors']
        return response.dig('error', 'message') if errors.nil? || errors.empty?

        # Plenty sends validation errors either keyed by field or as a list, and
        # a list can hold the same per-field hashes or plain messages.
        messages = case errors
                   when Hash then errors.values
                   when Array then errors.map { |error| error.is_a?(Hash) ? error.values : error }
                   else [errors]
                   end
        messages.flatten.join(', ')
      end

      def assert_success_status_code(response)
        error = case response.status
                when 300..399 then RedirectionError
                when 401 then Unauthenticated
                when 400..499 then ClientError
                when 500..599 then ServerError
                end
        raise error, "Invalid response: HTTP status: #{response.status}: #{response.body}" if error
      end
    end

    def self.included(base)
      base.extend(ClassMethods)
    end
  end
end
