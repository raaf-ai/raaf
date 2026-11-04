# frozen_string_literal: true

require "date"
require_relative "pricing_data_manager"

module RAAF

  module Usage

    # Calculates costs for LLM usage across different providers and models
    #
    # Pricing is per 1M tokens and updated as of January 2025.
    # Pass normalized usage hash with model identifier to calculate costs.
    class CostCalculator

      # Pricing per 1M tokens (USD) - Updated January 2025
      PRICING = {
        # OpenAI
        "gpt-4o" => { input: 2.50, output: 10.00 },
        "gpt-4o-2024-11-20" => { input: 2.50, output: 10.00 },
        "gpt-4o-2024-08-06" => { input: 2.50, output: 10.00 },
        "gpt-4o-mini" => { input: 0.15, output: 0.60 },
        "gpt-4o-mini-2024-07-18" => { input: 0.15, output: 0.60 },
        "o1-preview" => { input: 15.00, output: 60.00 },
        "o1-preview-2024-09-12" => { input: 15.00, output: 60.00 },
        "o1-mini" => { input: 3.00, output: 12.00 },
        "o1-mini-2024-09-12" => { input: 3.00, output: 12.00 },
        "gpt-4-turbo" => { input: 10.00, output: 30.00 },
        "gpt-4-turbo-2024-04-09" => { input: 10.00, output: 30.00 },
        "gpt-4" => { input: 30.00, output: 60.00 },
        "gpt-3.5-turbo" => { input: 0.50, output: 1.50 },
        # List prices checked 2026-11-04 against
        # https://developers.openai.com/api/docs/pricing. Models with a long-context
        # rate use the rate for up to 272k input tokens.
        "gpt-6.1-sol" => { input: 2.00, output: 10.00 },
        "gpt-6.1-terra" => { input: 1.00, output: 5.00 },
        "gpt-6-astra" => { input: 10.00, output: 50.00 },
        "gpt-6-sol" => { input: 2.00, output: 10.00 },
        "gpt-6-luna" => { input: 0.10, output: 0.50 },
        "gpt-5.6-sol" => { input: 4.00, output: 20.00 },
        "gpt-5.6-terra" => { input: 2.00, output: 12.00 },
        "gpt-5.6-luna" => { input: 0.20, output: 1.20 },
        "gpt-5.5" => { input: 5.00, output: 30.00 },
        "gpt-5.5-pro" => { input: 30.00, output: 180.00 },
        "gpt-5.4" => { input: 2.50, output: 15.00 },
        "gpt-5.4-pro" => { input: 30.00, output: 180.00 },
        "gpt-5.4-mini" => { input: 0.75, output: 4.50 },
        "gpt-5.4-nano" => { input: 0.20, output: 1.25 },
        "gpt-5.2" => { input: 1.75, output: 14.00 },
        "gpt-5.2-pro" => { input: 21.00, output: 168.00 },
        "gpt-5.1" => { input: 1.25, output: 10.00 },
        "gpt-5" => { input: 1.25, output: 10.00 },
        "gpt-5-mini" => { input: 0.25, output: 2.00 },
        "gpt-5-nano" => { input: 0.05, output: 0.40 },
        "gpt-5-pro" => { input: 15.00, output: 120.00 },
        "gpt-4.1" => { input: 2.00, output: 8.00 },
        "gpt-4.1-mini" => { input: 0.40, output: 1.60 },
        "o3" => { input: 2.00, output: 8.00 },
        "o3-pro" => { input: 20.00, output: 80.00 },

        # Anthropic Claude
        # First-party prices checked 2026-11-04. Haiku 5.5 uses the rate for prompts
        # up to 100k tokens; above that it costs $0.50/$2.50.
        "claude-fable-5-1" => { input: 10.00, output: 50.00 },
        "claude-fable-5" => { input: 10.00, output: 50.00 },
        "claude-opus-5-5" => { input: 4.00, output: 20.00 },
        "claude-opus-5" => { input: 5.00, output: 25.00 },
        "claude-opus-4-8" => { input: 5.00, output: 25.00 },
        "claude-opus-4-7" => { input: 5.00, output: 25.00 },
        "claude-opus-4-6" => { input: 5.00, output: 25.00 },
        "claude-sonnet-5-5" => { input: 2.00, output: 10.00 },
        "claude-sonnet-5" => { input: 2.00, output: 10.00 },
        "claude-sonnet-4-6" => { input: 3.00, output: 15.00 },
        "claude-haiku-5-5" => { input: 0.10, output: 0.50 },
        "claude-haiku-4-5" => { input: 1.00, output: 5.00 },
        "claude-3-5-sonnet-20241022" => { input: 3.00, output: 15.00 },
        "claude-3-5-sonnet-20240620" => { input: 3.00, output: 15.00 },
        "claude-3-5-haiku-20241022" => { input: 0.80, output: 4.00 },
        "claude-3-opus-20240229" => { input: 15.00, output: 75.00 },
        "claude-3-sonnet-20240229" => { input: 3.00, output: 15.00 },
        "claude-3-haiku-20240307" => { input: 0.25, output: 1.25 },

        # Google Gemini — paid-tier list prices, verified August 2026 against
        # https://ai.google.dev/gemini-api/docs/pricing. Output covers thinking
        # tokens: Gemini 2.5 bills them at the output rate and reports them in
        # usageMetadata.thoughtsTokenCount, outside candidatesTokenCount.
        # Gemini 2.5 Pro is tiered on prompt size (1.25/10.00 up to 200k input
        # tokens, 2.50/15.00 above it); a flat table cannot express that, so the
        # common tier is used and long-prompt Pro calls read low.
        # Gemini 4 Argon, 3.6 and 3.8 Flash carry their launch price here;
        # PRICE_CHANGES holds what they cost after it. Checked 2026-11-04 against
        # https://aistudio.google.com/docs/pricing.
        "gemini-4-argon" => { input: 2.00, output: 10.00 },
        "gemini-3.8-flash" => { input: 0.75, output: 3.75 },
        "gemini-3.6-flash" => { input: 0.75, output: 3.75 },
        "gemini-3.5-flash-lite" => { input: 0.30, output: 2.50 },
        "gemini-3.1-pro-preview" => { input: 2.00, output: 12.00 },
        "gemini-3.1-flash-lite" => { input: 0.25, output: 1.50 },
        "gemini-3-flash-preview" => { input: 0.50, output: 3.00 },
        "gemini-2.5-flash" => { input: 0.30, output: 2.50 },
        "gemini-2.5-flash-lite" => { input: 0.10, output: 0.40 },
        "gemini-2.5-pro" => { input: 1.25, output: 10.00 },
        "gemini-2.0-flash-exp" => { input: 0.00, output: 0.00 }, # Free during preview
        "gemini-exp-1206" => { input: 0.00, output: 0.00 }, # Free during preview
        "gemini-1.5-pro" => { input: 1.25, output: 5.00 },
        "gemini-1.5-flash" => { input: 0.075, output: 0.30 },

        # Perplexity
        "perplexity" => { input: 0.20, output: 0.20 },
        "sonar" => { input: 0.20, output: 0.20 },
        "sonar-pro" => { input: 3.00, output: 15.00 },
        "sonar-reasoning" => { input: 5.00, output: 25.00 },

        # Groq
        "llama-3.3-70b-versatile" => { input: 0.59, output: 0.79 },
        "llama-3.1-70b-versatile" => { input: 0.59, output: 0.79 },
        "llama-3.1-8b-instant" => { input: 0.05, output: 0.08 },
        "mixtral-8x7b-32768" => { input: 0.24, output: 0.24 },
        "gemma-7b-it" => { input: 0.07, output: 0.07 },

        # Cohere
        "command-r-plus" => { input: 2.50, output: 10.00 },
        "command-r-plus-08-2024" => { input: 2.50, output: 10.00 },
        "command-r" => { input: 0.15, output: 0.60 },
        "command" => { input: 1.00, output: 2.00 },
        "command-light" => { input: 0.30, output: 0.60 },

        # xAI Grok, checked 2026-11-04 against https://docs.x.ai/docs/models. A prompt
        # of 200k tokens or more bills at double these rates.
        "grok-4.7" => { input: 2.00, output: 6.00 },
        "grok-4.6" => { input: 2.00, output: 6.00 },
        "grok-4.5" => { input: 2.00, output: 6.00 },
        "grok-4.3" => { input: 1.25, output: 2.50 },
        "grok-4.20-0309-reasoning" => { input: 1.25, output: 2.50 },
        "grok-4.20-0309-non-reasoning" => { input: 1.25, output: 2.50 },
        "grok-4.20-multi-agent-0309" => { input: 1.25, output: 2.50 },
        "grok-build-0.1" => { input: 1.00, output: 2.00 },
        "grok-beta" => { input: 5.00, output: 15.00 },

        # DeepSeek, checked 2026-11-04 against
        # https://api-docs.deepseek.com/quick_start/pricing. These are peak rates;
        # off-peak costs half, so off-peak calls read high.
        "deepseek-flash" => { input: 0.30, output: 1.20 },
        "deepseek-v4-flash" => { input: 0.30, output: 1.20 },
        "deepseek-v4-pro" => { input: 1.32, output: 3.96 },

        # Zhipu GLM, checked 2026-11-04 against https://docs.z.ai/guides/overview/pricing
        "glm-5.3" => { input: 1.40, output: 4.40 },
        "glm-5.3-flash" => { input: 0.15, output: 0.50 },
        "glm-5.3-flashx" => { input: 0.37, output: 1.25 },
        "glm-5.3-flashx-legal" => { input: 0.37, output: 1.25 },
        "glm-5.2" => { input: 1.40, output: 4.40 },
        "glm-5.1" => { input: 1.40, output: 4.40 },
        "glm-5" => { input: 1.00, output: 3.20 },
        "glm-4.7" => { input: 0.60, output: 2.20 },
        "glm-4.7-flash" => { input: 0.00, output: 0.00 },
        "glm-4.7-flashx" => { input: 0.07, output: 0.40 },
        "glm-4.6" => { input: 0.60, output: 2.20 },
        "glm-4.5" => { input: 0.60, output: 2.20 },
        "glm-4.5-x" => { input: 2.20, output: 8.90 },
        "glm-4.5-air" => { input: 0.20, output: 1.10 },
        "glm-4.5-airx" => { input: 1.10, output: 4.50 },
        "glm-4.5-flash" => { input: 0.00, output: 0.00 },

        # Alibaba Qwen, international deployment, checked 2026-11-04 against
        # https://www.alibabacloud.com/help/en/model-studio/model-pricing. These are
        # the lowest prompt-size tier at list price, so long prompts read low.
        "qwen3.8-max" => { input: 2.00, output: 6.00 },
        "qwen3.8-flash" => { input: 0.15, output: 0.47 },
        "qwen3.7-max" => { input: 2.50, output: 7.50 },
        "qwen3.7-plus" => { input: 0.40, output: 1.60 },
        "qwen3.7-flash" => { input: 0.03, output: 0.13 },
        "qwen3.6-plus" => { input: 0.50, output: 3.00 },
        "qwen3.6-flash" => { input: 0.25, output: 1.50 },
        "qwen3.5-plus" => { input: 0.40, output: 2.40 },
        "qwen3.5-flash" => { input: 0.10, output: 0.40 },
        "qwen3-coder-flash" => { input: 0.30, output: 1.50 },
        "qwen-max" => { input: 1.60, output: 6.40 },
        "qwen-plus" => { input: 0.40, output: 1.20 },
        "qwen-flash" => { input: 0.05, output: 0.40 },

        # Moonshot, checked 2026-11-04 against the model pages on https://www.kimi.ai/resources
        "kimi-k3.1-pro" => { input: 2.00, output: 10.00 },
        "kimi-k3.1-pro-highspeed" => { input: 4.00, output: 20.00 },
        "kimi-k3" => { input: 3.00, output: 15.00 },
        "kimi-k2.7-code" => { input: 0.95, output: 4.00 },
        "kimi-k2.7-code-highspeed" => { input: 1.90, output: 8.00 },
        "kimi-k2.6" => { input: 0.95, output: 4.00 },
        "moonshot-v1-8k" => { input: 0.12, output: 0.12 },
        "moonshot-v1-32k" => { input: 0.24, output: 0.24 },
        "moonshot-v1-128k" => { input: 0.60, output: 0.60 }
      }.freeze

      # List prices that change on a known date, by model. The new price applies
      # from the +from+ day (UTC) onward; before it, the model's PRICING entry does.
      # Dated rather than edited by hand in January, because a forgotten edit
      # under-reports every call by half without anything failing.
      GEMINI_3_FLASH_PRICE_CHANGE = { from: Date.new(2027, 1, 1), input: 1.50, output: 7.50 }.freeze
      PRICE_CHANGES = {
        "gemini-4-argon" => { from: Date.new(2026, 12, 1), input: 4.00, output: 20.00 }.freeze,
        "gemini-3.8-flash" => GEMINI_3_FLASH_PRICE_CHANGE,
        "gemini-3.6-flash" => GEMINI_3_FLASH_PRICE_CHANGE
      }.freeze

      # Calculate cost for a single usage record
      #
      # @param usage [Hash] Normalized usage hash with token counts
      # @param model [String] Model identifier for pricing lookup
      # @param at [Time, Date] When the usage happened, for a model whose price
      #   changes on a known date. Pass it when costing past usage.
      # @return [Hash, nil] Cost breakdown or nil if pricing unavailable
      #
      # @example
      #   usage = { input_tokens: 1000, output_tokens: 500 }
      #   CostCalculator.calculate_cost(usage, model: "gpt-4o")
      #   #=> {
      #     input_cost: 0.0025,
      #     output_cost: 0.005,
      #     total_cost: 0.0075,
      #     currency: "USD",
      #     pricing_date: "2025-01"
      #   }
      def self.calculate_cost(usage, model:, at: Time.now)
        pricing = scheduled_pricing(model, at: at) || PRICING[model]
        return nil unless pricing

        input_tokens = usage[:input_tokens] || 0
        output_tokens = usage[:output_tokens] || 0

        # Calculate per 1M tokens
        input_cost = (input_tokens / 1_000_000.0) * pricing[:input]
        output_cost = (output_tokens / 1_000_000.0) * pricing[:output]

        {
          input_cost: input_cost.round(6),
          output_cost: output_cost.round(6),
          total_cost: (input_cost + output_cost).round(6),
          currency: "USD",
          pricing_date: "2025-01"
        }
      end

      # Calculate total cost across multiple usage records
      #
      # @param usages [Array<Hash>] Array of normalized usage hashes
      # @return [Hash] Aggregated cost breakdown
      #
      # @example
      #   usages = [
      #     { input_tokens: 1000, output_tokens: 500, provider_metadata: { model: "gpt-4o" } },
      #     { input_tokens: 2000, output_tokens: 1000, provider_metadata: { model: "gpt-4o-mini" } }
      #   ]
      #   CostCalculator.calculate_total_cost(usages)
      #   #=> { total_cost: 0.01, input_cost: 0.003, output_cost: 0.007, currency: "USD" }
      def self.calculate_total_cost(usages)
        total_input_cost = 0.0
        total_output_cost = 0.0

        usages.each do |usage|
          model = usage.dig(:provider_metadata, :model)
          next unless model

          cost = calculate_cost(usage, model: model)
          next unless cost

          total_input_cost += cost[:input_cost]
          total_output_cost += cost[:output_cost]
        end

        {
          input_cost: total_input_cost.round(6),
          output_cost: total_output_cost.round(6),
          total_cost: (total_input_cost + total_output_cost).round(6),
          currency: "USD"
        }
      end

      # Check if pricing is available for a model
      #
      # Checks both dynamic pricing data (from Helicone) and hardcoded PRICING constant.
      #
      # @param model [String] Model identifier
      # @return [Boolean] true if pricing is available
      def self.pricing_available?(model)
        # Try dynamic pricing first, then fall back to hardcoded
        pricing_manager = PricingDataManager.instance
        dynamic_pricing = pricing_manager.get_pricing(model)
        !dynamic_pricing.nil? || PRICING.key?(model)
      end

      # Get pricing information for a model
      #
      # Attempts to retrieve pricing from dynamic source (Helicone API via PricingDataManager)
      # first, then falls back to hardcoded PRICING constant if unavailable.
      #
      # A model in PRICE_CHANGES skips Helicone: one flat price per model cannot
      # say what a call cost on either side of the change.
      #
      # @param model [String] Model identifier
      # @param at [Time, Date] When the usage happened
      # @return [Hash, nil] Pricing hash or nil if unavailable
      #
      # @example Dynamic pricing (from Helicone)
      #   get_pricing("gpt-4o")
      #   # => { input: 2.50, output: 10.00, domain: "openai.com" }
      #
      # @example Fallback to hardcoded pricing
      #   get_pricing("gpt-4o") # If Helicone data is stale/unavailable
      #   # => { input: 2.50, output: 10.00 }
      def self.get_pricing(model, at: Time.now)
        scheduled = scheduled_pricing(model, at: at)
        return scheduled if scheduled

        dynamic_pricing = dynamic_pricing_for(model)

        if dynamic_pricing
          RAAF.logger.debug "Using dynamic pricing for #{model} from Helicone"
          return dynamic_pricing
        end

        # Fall back to hardcoded PRICING constant
        if PRICING.key?(model)
          RAAF.logger.debug "Using hardcoded pricing for #{model} (Helicone data unavailable)"
          return PRICING[model]
        end

        # Model not found in either source
        RAAF.logger.warn "No pricing available for model: #{model}"
        nil
      end

      # Pricing on a given day for a model in PRICE_CHANGES.
      #
      # @param model [String] Model identifier
      # @param at [Time, Date] A Time counts on its UTC day, a Date as that day
      # @return [Hash, nil] Pricing hash, or nil for a model with no price change
      def self.scheduled_pricing(model, at: Time.now)
        change = PRICE_CHANGES[model]
        return nil unless change

        day = at.respond_to?(:getutc) ? at.getutc.to_date : at.to_date
        day >= change[:from] ? change.slice(:input, :output) : PRICING[model]
      end

      # Dynamic pricing from Helicone, or nil if that route cannot answer.
      #
      # +PricingDataManager+ reaches for +RAAF::Configuration+ and the network,
      # neither of which a host is obliged to have. Letting either raise here
      # would take the hardcoded table down with it and turn every cost in the
      # application into an exception, so the whole dynamic route degrades to
      # "no answer" and the caller falls back.
      def self.dynamic_pricing_for(model)
        PricingDataManager.instance.get_pricing(model)
      rescue StandardError, ScriptError => e
        # Deliberately not RAAF.logger: that is defined by the raaf-core entry
        # point, and one of the things this rescue exists to survive is being
        # reached before it has loaded.
        RAAF.logger.debug("Dynamic pricing unavailable for #{model}: #{e.class}: #{e.message}") if RAAF.respond_to?(:logger)
        nil
      end

    end

  end

end
