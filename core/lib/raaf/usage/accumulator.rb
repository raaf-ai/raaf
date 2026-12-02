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

      end

    end

  end

end
