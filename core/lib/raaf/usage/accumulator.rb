# frozen_string_literal: true

module RAAF

  module Usage

    # Adds one turn's usage to a run's total
    #
    # A run takes several turns, and the span records one usage for all of
    # them. Two places add the turns up: ConversationManager for a provider
    # that speaks Chat Completions, and the Runner for the Responses API. What
    # one of them forgets to add is costed as if it was never used, so the
    # parts both must carry are added here.
    #
    # == Who answered
    #
    # A FallbackProvider says on every answer which provider and model gave
    # it. The turns of one run can come from different routes, each with its
    # own price, so the run's total is not enough to cost it. +add_route+
    # keeps the usage of every route apart under +:served_by+:
    #
    #   usage[:served_by]
    #   # => [{ provider: "Hetzner", model: "zai-org/GLM-5.3-Flash", failover: false, turns: 2,
    #   #       input_tokens: 900, output_tokens: 80, total_tokens: 980 },
    #   #     { provider: "Mistral", model: "zai-glm-5-3-flash", region: "eu", failover: true, turns: 1,
    #   #       input_tokens: 500, output_tokens: 40, total_tokens: 540, cached_input_tokens: 400 }]
    #
    # The key is absent for a run no provider said this about.
    module Accumulator

      # Counts a provider reports beside +input_tokens+ rather than inside it.
      # Anthropic does this for input it read from its prompt cache and input
      # it wrote there; each has a price of its own.
      BESIDE_INPUT = %i[cache_read_input_tokens cache_creation_input_tokens].freeze

      class << self

        # Add the counts a turn reports beside its input. A key is only
        # created when a turn has the count, so a run without them keeps the
        # usage it always had.
        #
        # @param total [Hash] The run's usage so far, symbol keyed
        # @param usage [Hash] One turn's usage, string or symbol keyed
        # @return [Hash] +total+
        def add_beside_input(total, usage)
          BESIDE_INPUT.each do |key|
            count = usage[key] || usage[key.to_s]
            next unless count.is_a?(Numeric) && count.positive?

            total[key] = total[key].to_i + count
          end

          total
        end

        # Add a turn's usage to the route that answered it.
        #
        # @param total [Hash] The run's usage so far, symbol keyed
        # @param usage [Hash, nil] One turn's usage, string or symbol keyed
        # @param served_by [Hash, nil] What the provider said about who
        #   answered: provider, model, failover and, where it has one, region
        # @return [Hash] +total+
        def add_route(total, usage, served_by)
          identity = route_identity(served_by)
          return total if identity.empty? || !usage.respond_to?(:[])

          entry = route_entry(total, identity)
          entry[:failover] ||= read(served_by, :failover) == true
          entry[:turns] += 1
          add_counts(entry, usage)
          total
        end

        # The route a run is filed under when it has to be one: the one that
        # used the most tokens, and of two that used as many the later.
        #
        # @param total [Hash] A run's usage
        # @return [Hash, nil] An entry of +:served_by+, or nil without routes
        def primary_route(total)
          routes = total[:served_by] || total["served_by"]
          return nil unless routes.is_a?(Array) && routes.any?

          routes.each_with_index.max_by { |route, index| [route[:total_tokens].to_i, index] }.first
        end

        private

        def read(hash, key)
          return nil unless hash.respond_to?(:[])

          value = hash[key]
          value.nil? ? hash[key.to_s] : value
        end

        # What tells one route from another. Region is part of it: the same
        # model at the same provider has another price in another region.
        def route_identity(served_by)
          %i[provider model region].each_with_object({}) do |key, identity|
            value = read(served_by, key)
            identity[key] = value.to_s unless value.nil? || value.to_s.empty?
          end
        end

        def route_entry(total, identity)
          routes = (total[:served_by] ||= [])
          entry = routes.find { |route| route.slice(:provider, :model, :region) == identity }
          return entry if entry

          entry = identity.merge(failover: false, turns: 0, input_tokens: 0, output_tokens: 0, total_tokens: 0)
          routes << entry
          entry
        end

        def add_counts(entry, usage)
          input = (read(usage, :input_tokens) || read(usage, :prompt_tokens)).to_i
          output = (read(usage, :output_tokens) || read(usage, :completion_tokens)).to_i
          cached = read(read(usage, :input_tokens_details), :cached_tokens).to_i

          entry[:input_tokens] += input
          entry[:output_tokens] += output
          entry[:total_tokens] += read(usage, :total_tokens) || (input + output)
          entry[:cached_input_tokens] = entry[:cached_input_tokens].to_i + cached if cached.positive?
          add_beside_input(entry, usage)
        end

      end

    end

  end

end
