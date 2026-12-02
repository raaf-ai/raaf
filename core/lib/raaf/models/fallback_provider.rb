# frozen_string_literal: true

require "openssl"
require "socket"
require "timeout"
require_relative "interface"

module RAAF

  module Models

    ##
    # A provider that hands a request to the next provider when one fails
    #
    # It wraps an ordered list of routes. A route is a provider and the name
    # the model has there, because the same model has a different id at every
    # host. A request goes to the first route; when that provider gives up, the
    # same request goes to the next, and so on. The caller sees one provider.
    #
    # == When it moves on
    #
    # On an error that says something about the provider: no connection, a
    # timeout, a rate limit, a server error, a rejected key, a spent budget, or
    # a request the provider refuses. It does not move on for an error in the
    # caller's own code (ArgumentError and the like), which the next provider
    # would meet too.
    #
    # Each provider first retries by its own rules. To keep that short, every
    # route but the last is held to `attempts` tries.
    #
    # == Cooling down
    #
    # A provider that failed for a reason that outlasts one request (anything
    # but a refused request) is skipped for `cooldown` seconds by every
    # FallbackProvider in the process, so a hundred jobs do not each wait for
    # the same rate limit. When every route is cooling down, all are tried.
    # A cooldown belongs to a provider at an endpoint under a model id, so two
    # routes to one provider in different regions cool down apart.
    #
    # == Knowing who answered
    #
    # The answer carries `"served_by"` with the provider, the model, whether
    # an earlier route failed and, for a provider that has regions, the
    # region. The run keeps each route's usage apart (Usage::Accumulator),
    # writes who answered on the agent span as `served_by.*`, and the cost is
    # counted at the price of the model that answered, turn by turn.
    # `FallbackProvider.on_failover` is called for every route that is given
    # up on, for counting and alerting.
    #
    # @example
    #   provider = RAAF::Models::FallbackProvider.new(
    #     routes: [
    #       { provider: RAAF::Models::HetznerProvider.new, model: "zai-org/GLM-5.3-Flash" },
    #       { provider: RAAF::Models::MistralProvider.new, model: "zai-glm-5-3-flash" }
    #     ]
    #   )
    #   runner = RAAF::Runner.new(agent: agent, provider: provider)
    #
    class FallbackProvider < ModelInterface

      # One place a request can go.
      Route = Struct.new(:provider, :model, keyword_init: true) do
        # What this route is called in logs and in `served_by`.
        def label(requested_model = nil)
          "#{provider.provider_name}/#{model || requested_model}"
        end

        # The key its cooldown is kept under: the provider's class, the
        # endpoint it talks to and the model. The endpoint is part of it
        # because one provider can be reached at more than one (Mistral's EU
        # and global endpoints are separate services with separate limits),
        # and a rate limit at one says nothing about the other. A provider
        # that names no endpoint keeps the key of its class and model.
        def key
          endpoint = provider.endpoint if provider.respond_to?(:endpoint)

          [provider.class.name, endpoint, model].compact.join("|")
        end
      end

      # Errors that say something about the provider, not about the caller.
      FAILOVER_ERRORS = [
        AuthenticationError, RateLimitError, ServerError, APIError, RAAF::ProviderError,
        Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError
      ].freeze

      DEFAULT_COOLDOWN = 60
      DEFAULT_ATTEMPTS = 2

      @cooldowns = {}
      @cooldown_mutex = Mutex.new

      class << self

        # Called for every route that is given up on, with a Hash of :from,
        # :to (nil when there is no route left), :error and :model.
        #
        # @return [#call, nil]
        attr_accessor :on_failover

        # Whether a route is being skipped.
        def cooling_down?(key)
          @cooldown_mutex.synchronize do
            till = @cooldowns[key]
            next false unless till
            next true if till > now

            @cooldowns.delete(key)
            false
          end
        end

        # Skip a route for a number of seconds.
        def cool_down(key, seconds)
          return unless seconds.positive?

          @cooldown_mutex.synchronize { @cooldowns[key] = now + seconds }
        end

        # Forget every cooldown.
        def reset_cooldowns!
          @cooldown_mutex.synchronize { @cooldowns.clear }
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

      end

      # @return [Array<Route>]
      attr_reader :routes

      # @return [Route, nil] The route that gave the last answer
      attr_reader :last_route

      ##
      # @param routes [Array<Hash, Route>] In order of preference; each has a
      #   :provider and, unless the caller's model id is right there too, a :model
      # @param cooldown [Numeric] Seconds a failed route is skipped
      # @param attempts [Integer, nil] Tries a route gets before the next one
      #   is used; nil leaves each provider's own retry rules alone
      # @raise [ArgumentError] without a route
      #
      def initialize(routes:, cooldown: DEFAULT_COOLDOWN, attempts: DEFAULT_ATTEMPTS, **options)
        @routes = routes.map { |route| route.is_a?(Route) ? route : Route.new(**route.to_h.slice(:provider, :model)) }
        raise ArgumentError, "FallbackProvider needs at least one route" if @routes.empty?

        super(**options)

        @cooldown = cooldown.to_f
        limit_attempts(attempts) if attempts
      end

      def chat_completion(messages:, model:, **kwargs)
        with_failover(model) do |route|
          route.provider.chat_completion(messages: messages, model: route.model || model, **kwargs)
        end
      end

      def responses_completion(messages:, model:, **kwargs)
        with_failover(model) do |route|
          route.provider.responses_completion(messages: messages, model: route.model || model, **kwargs)
        end
      end

      ##
      # Streams from the first route that starts answering. Once a route has
      # sent a chunk the answer is its to finish: handing over then would send
      # the caller the beginning twice.
      #
      def stream_completion(messages:, model:, tools: nil, &block)
        with_failover(model) do |route|
          started = false
          begin
            route.provider.stream_completion(messages: messages, model: route.model || model, tools: tools) do |chunk|
              started = true
              block&.call(chunk)
            end
          rescue *FAILOVER_ERRORS => e
            raise StreamInterrupted, e if started

            raise
          end
        end
      rescue StreamInterrupted => e
        raise e.cause_error
      end

      # @return [String] For example "Hetzner > Mistral"
      def provider_name
        @routes.map { |route| route.provider.provider_name }.join(" > ")
      end

      def supported_models
        @routes.flat_map { |route| route.model ? [route.model] : route.provider.supported_models }.uniq
      end

      # A request can end up at any route, so a capability counts only when
      # every route has it.
      def supports_function_calling?
        @routes.all? { |route| route.provider.supports_function_calling? }
      end

      # The timeout the runner sets reaches every route that takes one.
      def http_timeout=(seconds)
        @routes.each do |route|
          route.provider.http_timeout = seconds if route.provider.respond_to?(:http_timeout=)
        end
      end

      private

      # Carries an error out of a stream that had already begun.
      class StreamInterrupted < StandardError

        attr_reader :cause_error

        def initialize(cause_error)
          @cause_error = cause_error
          super(cause_error.message)
        end

      end
      private_constant :StreamInterrupted

      def with_failover(requested_model)
        candidates = candidate_routes
        failures = 0

        candidates.each_with_index do |route, index|
          response = yield(route)
          @last_route = route
          return annotate(response, route, requested_model, failures)
        rescue *FAILOVER_ERRORS => e
          failures += 1
          self.class.cool_down(route.key, @cooldown) unless request_specific?(e)
          following = candidates[index + 1]
          report_failover(route, following, e, requested_model)
          raise unless following
        end
      end

      # The routes to try, in order. Routes that are cooling down are left
      # out, unless that leaves none.
      def candidate_routes
        available = @routes.reject { |route| self.class.cooling_down?(route.key) }
        available.empty? ? @routes : available
      end

      # A refused request says nothing about the next request. The subclasses
      # of APIError (a spent budget, for one) do.
      def request_specific?(error)
        error.instance_of?(APIError)
      end

      def annotate(response, route, requested_model, failures)
        return response unless response.is_a?(Hash)

        key = response.keys.first.is_a?(Symbol) ? :served_by : "served_by"
        response[key] = {
          "provider" => route.provider.provider_name,
          "model" => route.model || requested_model,
          "failover" => failures.positive?
        }
        region = route.provider.provider_region if route.provider.respond_to?(:provider_region)
        response[key]["region"] = region.to_s if region
        response
      end

      def report_failover(from, to, error, requested_model)
        log_warn("Provider gave up, #{to ? "trying the next" : "no route left"}",
                 from: from.label(requested_model),
                 to: to&.label(requested_model),
                 error_class: error.class.name,
                 error: error.message.to_s[0, 300])

        self.class.on_failover&.call(
          from: from.label(requested_model), to: to&.label(requested_model), error: error, model: requested_model
        )
      rescue StandardError => e
        log_error("on_failover raised", error_class: e.class.name, error: e.message)
      end

      def limit_attempts(attempts)
        @routes[0...-1].each do |route|
          route.provider.configure_retry(max_attempts: attempts) if route.provider.respond_to?(:configure_retry)
        end
      end

    end

  end

end
