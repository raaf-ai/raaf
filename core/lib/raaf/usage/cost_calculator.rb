# frozen_string_literal: true

require "date"
require_relative "pricing_data_manager"
require_relative "exchange_rates"

module RAAF

  module Usage

    # Calculates costs for LLM usage across different providers and models
    #
    # Pricing is per 1M tokens and updated as of January 2025.
    # Pass normalized usage hash with model identifier to calculate costs.
    #
    # Costs are in dollars unless a caller asks for another currency. A price
    # entry may carry two things beside +input+ and +output+:
    #
    # - +currency+: the currency the host bills in, when that is not the
    #   dollar. The entry's prices are then in that currency, as on the host's
    #   own price list, and a cost in dollars is converted at the rate in
    #   ExchangeRates. The amount in the host's currency is returned too, as
    #   +billed_total_cost+, and that is the one an invoice shows.
    # - +cached_input+: the price of input the host read from its prompt
    #   cache. Without it, and without a rule for the vendor in
    #   CACHE_PRICE_RULES, cached input costs the full input price.
    #
    # Cached input reaches a usage in one of two shapes, and both are costed.
    # Most vendors (OpenAI, Gemini, and every host that follows the OpenAI
    # format) count it inside +input_tokens+ and repeat it in
    # +input_tokens_details.cached_tokens+. Anthropic reports it beside
    # +input_tokens+, as +cache_read_input_tokens+ and
    # +cache_creation_input_tokens+.
    class CostCalculator

      DEFAULT_CURRENCY = "USD"

      # Pricing per 1M tokens, in dollars unless the entry names a currency
      PRICING = {
        # OpenAI
        "gpt-4o" => { input: 2.50, cached_input: 1.250, output: 10.00 },
        "gpt-4o-2024-11-20" => { input: 2.50, cached_input: 1.250, output: 10.00 },
        "gpt-4o-2024-08-06" => { input: 2.50, cached_input: 1.250, output: 10.00 },
        "gpt-4o-mini" => { input: 0.15, cached_input: 0.075, output: 0.60 },
        "gpt-4o-mini-2024-07-18" => { input: 0.15, cached_input: 0.075, output: 0.60 },
        "o1-preview" => { input: 15.00, cached_input: 7.500, output: 60.00 },
        "o1-preview-2024-09-12" => { input: 15.00, cached_input: 7.500, output: 60.00 },
        "o1-mini" => { input: 3.00, cached_input: 1.500, output: 12.00 },
        "o1-mini-2024-09-12" => { input: 3.00, cached_input: 1.500, output: 12.00 },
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
        # cached_input is the "context caching price": what input costs that
        # Gemini read from its cache, which it does by itself from 2.5 on for a
        # prompt that starts like an earlier one. Checked 2026-12-01.
        # Gemini 4 Argon, 3.6 and 3.8 Flash carry their launch price here;
        # PRICE_CHANGES holds what they cost after it. Checked 2026-11-04 against
        # https://aistudio.google.com/docs/pricing.
        "gemini-4-argon" => { input: 2.00, cached_input: 0.05, output: 10.00 },
        "gemini-3.8-flash" => { input: 0.75, cached_input: 0.075, output: 3.75 },
        "gemini-3.6-flash" => { input: 0.75, cached_input: 0.075, output: 3.75 },
        "gemini-3.5-flash-lite" => { input: 0.30, cached_input: 0.03, output: 2.50 },
        "gemini-3.1-pro-preview" => { input: 2.00, cached_input: 0.20, output: 12.00 },
        "gemini-3.1-flash-lite" => { input: 0.25, output: 1.50 },
        "gemini-3-flash-preview" => { input: 0.50, cached_input: 0.05, output: 3.00 },
        "gemini-2.5-flash" => { input: 0.30, cached_input: 0.03, output: 2.50 },
        "gemini-2.5-flash-lite" => { input: 0.10, cached_input: 0.01, output: 0.40 },
        "gemini-2.5-pro" => { input: 1.25, cached_input: 0.125, output: 10.00 },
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

        # Hetzner Inference API, in euros as Hetzner bills them. Checked
        # 2026-12-01 against https://www.hetzner.com/ai/inference-api
        "zai-org/GLM-5.3-Flash" => { input: 0.10, cached_input: 0.025, output: 0.40, currency: "EUR" },
        "zai-org/GLM-5.3" => { input: 0.63, cached_input: 0.158, output: 2.52, currency: "EUR" },
        "Aleph-Alpha/Kolibri-1" => { input: 0.07, cached_input: 0.018, output: 0.28, currency: "EUR" },

        # GLM as Mistral hosts it, on the EU endpoint, which costs 10% more
        # than the list price (0.15 / 0.03 cached / 0.50, and 1.40 / 4.40).
        # Checked 2026-12-01 against https://docs.mistral.ai/resources/changelogs
        # and https://docs.mistral.ai/inference/regional-inference
        # This is the price when nothing says which endpoint answered;
        # PROVIDER_PRICING has the price per endpoint.
        "zai-glm-5-3-flash" => { input: 0.165, cached_input: 0.033, output: 0.55 },
        "zai-glm-5-3" => { input: 1.54, output: 4.84 },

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

      # Prices that depend on who serves the model, and from where.
      #
      # PRICING is keyed on the model id, which is enough while one id means
      # one price. It stops being enough when a provider charges by region:
      # Mistral serves +zai-glm-5-3-flash+ from its global endpoint at the list
      # price and from its EU endpoint for 10% more, under the same id.
      #
      # Keyed provider, then region, then model id. The provider is the
      # provider's name in lower case, the region what its +provider_region+
      # answers; ANY_REGION holds a price for every region of a provider. A
      # lookup that finds nothing here falls back to PRICING, so a model only
      # needs an entry where its price differs from the one under its id.
      #
      # Mistral's US endpoint has no entry: its price was not checked, so it
      # falls back to the EU price in PRICING and may read 10% high.
      ANY_REGION = "*"
      MISTRAL_GLM_LIST_PRICE = {
        "zai-glm-5-3-flash" => { input: 0.15, cached_input: 0.03, output: 0.50 }.freeze,
        "zai-glm-5-3" => { input: 1.40, output: 4.40 }.freeze
      }.freeze
      PROVIDER_PRICING = {
        "mistral" => {
          "global" => MISTRAL_GLM_LIST_PRICE,
          "eu" => {
            "zai-glm-5-3-flash" => { input: 0.165, cached_input: 0.033, output: 0.55 }.freeze,
            "zai-glm-5-3" => { input: 1.54, output: 4.84 }.freeze
          }.freeze
        }.freeze
      }.freeze

      # List prices that change on a known date, by model. The new price applies
      # from the +from+ day (UTC) onward; before it, the model's PRICING entry does.
      # Dated rather than edited by hand in January, because a forgotten edit
      # under-reports every call by half without anything failing.
      GEMINI_3_FLASH_PRICE_CHANGE = {
        from: Date.new(2027, 1, 1), input: 1.50, cached_input: 0.15, output: 7.50
      }.freeze
      # What cached input costs as a share of the input price, for a vendor that
      # prices its cache by one rule for every model. +read+ is input read from
      # the cache, +write+ input written to it. Anthropic: a cache read costs a
      # tenth of the input price and a five-minute cache write a quarter more.
      # An entry with its own +cached_input+ does not use this.
      CACHE_PRICE_RULES = {
        /\Aclaude-/ => { read: 0.1, write: 1.25 }.freeze
      }.freeze

      PRICE_CHANGES = {
        "gemini-4-argon" => { from: Date.new(2026, 12, 1), input: 4.00, cached_input: 0.10, output: 20.00 }.freeze,
        "gemini-3.8-flash" => GEMINI_3_FLASH_PRICE_CHANGE,
        "gemini-3.6-flash" => GEMINI_3_FLASH_PRICE_CHANGE
      }.freeze

      # Calculate cost for a single usage record
      #
      # @param usage [Hash] Normalized usage hash with token counts. Cached
      #   input is read from +input_tokens_details.cached_tokens+ and counts as
      #   part of +input_tokens+.
      # @param model [String] Model identifier for pricing lookup
      # @param provider [String, Symbol, nil] Who served the model, for a
      #   price that depends on it (see PROVIDER_PRICING)
      # @param region [String, Symbol, nil] The provider's region
      # @param at [Time, Date] When the usage happened. It decides the price
      #   of a model whose price changes on a known date, and the exchange
      #   rate for a host that bills in another currency. Pass it when costing
      #   past usage, or that usage is converted at today's rate.
      # @param currency [String] The currency of the three cost fields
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
      #     billed_total_cost: 0.0075,
      #     billed_currency: "USD",
      #     pricing_date: "2025-01"
      #   }
      def self.calculate_cost(usage, model:, provider: nil, region: nil, at: Time.now, currency: DEFAULT_CURRENCY)
        routes = usage[:served_by] || usage["served_by"]
        return calculate_route_costs(routes, at: at, currency: currency) if routes.is_a?(Array) && routes.any?

        pricing = native_pricing(model, provider: provider, region: region, at: at)
        return nil unless pricing

        billed_currency = pricing[:currency] || DEFAULT_CURRENCY
        billed_input = input_cost(usage, pricing)
        billed_output = ((usage[:output_tokens] || 0) / 1_000_000.0) * pricing[:output]
        rate = ExchangeRates.convert(1, from: billed_currency, to: currency, at: at)

        {
          input_cost: (billed_input * rate).round(6),
          output_cost: (billed_output * rate).round(6),
          total_cost: ((billed_input + billed_output) * rate).round(6),
          currency: currency.to_s.upcase,
          billed_total_cost: (billed_input + billed_output).round(6),
          billed_currency: billed_currency,
          pricing_date: "2025-01"
        }
      end

      # The cost of a run whose turns were answered by the routes of a
      # FallbackProvider, each route at the price of its own model. The model
      # the agent asked for plays no part: it is not what was billed.
      #
      # @param routes [Array<Hash>] The +:served_by+ of a run's usage, as
      #   Accumulator.add_route keeps it
      # @param at [Time, Date] When the usage happened
      # @param currency [String] The currency of the three cost fields
      # @return [Hash, nil] As calculate_cost, or nil when a route has no
      #   price: part of a cost is not a cost
      def self.calculate_route_costs(routes, at: Time.now, currency: DEFAULT_CURRENCY)
        costs = routes.map do |route|
          route = route.to_h.transform_keys(&:to_sym)
          calculate_cost(route_usage(route), model: route[:model].to_s, provider: route[:provider],
                                             region: route[:region], at: at, currency: currency)
        end
        return nil if costs.any?(&:nil?)

        billed = costs.map { |cost| cost[:billed_currency] }.uniq
        summed = %i[input_cost output_cost total_cost].to_h { |key| [key, costs.sum { |cost| cost[key] }.round(6)] }
        # Routes that bill in one currency add up to an amount on one invoice.
        # Routes that do not have no such amount, only the converted one.
        one_invoice = billed.size == 1
        summed.merge(
          currency: currency.to_s.upcase,
          billed_total_cost: one_invoice ? costs.sum { |cost| cost[:billed_total_cost] }.round(6) : summed[:total_cost],
          billed_currency: one_invoice ? billed.first : currency.to_s.upcase,
          pricing_date: costs.first[:pricing_date]
        )
      end

      # One route's entry as a usage calculate_cost can price.
      def self.route_usage(route)
        usage = route.except(:served_by)
        cached = usage[:cached_input_tokens].to_i
        usage[:input_tokens_details] = { cached_tokens: cached } if cached.positive?
        usage
      end

      # What the input of a usage costs at a price, in the price's own
      # currency: fresh input at the input price, input read from the cache
      # at the cache price, and input written to the cache at the write price
      # where the vendor charges one.
      #
      # @param usage [Hash] Normalized usage hash
      # @param pricing [Hash] A price entry, with +cached_input+ and
      #   +cache_write+ where the model has them
      # @return [Float]
      def self.input_cost(usage, pricing)
        input = usage[:input_tokens] || usage["input_tokens"] || 0
        read_price = pricing[:cached_input] || pricing[:input]
        inside = [cached_tokens(usage), input].min
        beside = (usage[:cache_read_input_tokens] || usage["cache_read_input_tokens"]).to_i
        written = (usage[:cache_creation_input_tokens] || usage["cache_creation_input_tokens"]).to_i

        (((input - inside) / 1_000_000.0) * pricing[:input]) +
          (((inside + beside) / 1_000_000.0) * read_price) +
          ((written / 1_000_000.0) * (pricing[:cache_write] || pricing[:input]))
      end

      # Input tokens a usage counts inside its input and says came from the
      # host's prompt cache.
      #
      # @param usage [Hash] Normalized usage hash
      # @return [Integer]
      def self.cached_tokens(usage)
        details = usage[:input_tokens_details] || usage["input_tokens_details"]
        # A summed usage counts with a default of 0, and an Integer answers #[] too.
        return 0 unless details.is_a?(Hash)

        (details[:cached_tokens] || details["cached_tokens"]).to_i
      end

      # A price entry with the cache prices its vendor's rule gives it, for an
      # entry that names none itself.
      #
      # @param model [String] Model identifier
      # @param pricing [Hash, nil] A price entry
      # @return [Hash, nil]
      def self.with_cache_prices(model, pricing)
        return pricing if pricing.nil? || pricing.key?(:cached_input)

        rule = CACHE_PRICE_RULES.find { |pattern, _| model.to_s.match?(pattern) }&.last
        return pricing unless rule

        pricing.merge(cached_input: (pricing[:input] * rule[:read]).round(6),
                      cache_write: (pricing[:input] * rule[:write]).round(6))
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
      # A price that depends on the provider and region (PROVIDER_PRICING) is
      # that host's price list and wins over both.
      #
      # @param model [String] Model identifier
      # @param provider [String, Symbol, nil] Who served the model
      # @param region [String, Symbol, nil] The provider's region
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
      def self.get_pricing(model, provider: nil, region: nil, at: Time.now)
        hosted = provider_pricing(model, provider: provider, region: region)
        return in_dollars(with_cache_prices(model, hosted), at: at) if hosted

        scheduled = scheduled_pricing(model, at: at)
        return scheduled if scheduled

        # A price in a host's own currency is that host's price list. Helicone
        # knows a model by name only, and the same model costs something else
        # at every host.
        return in_dollars(PRICING[model], at: at) if host_price?(PRICING[model])

        dynamic_pricing = dynamic_pricing_for(model)

        if dynamic_pricing
          RAAF.logger.debug "Using dynamic pricing for #{model} from Helicone"
          return with_table_cache_price(model, dynamic_pricing)
        end

        # Fall back to hardcoded PRICING constant
        if PRICING.key?(model)
          RAAF.logger.debug "Using hardcoded pricing for #{model} (Helicone data unavailable)"
          return in_dollars(with_cache_prices(model, PRICING[model]), at: at)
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
        day >= change[:from] ? change.slice(:input, :cached_input, :output) : in_dollars(PRICING[model], at: at)
      end

      # The price a provider charges for a model in a region, where that
      # differs from the price under the model id.
      #
      # @param model [String] Model identifier
      # @param provider [String, Symbol, nil] The provider's name, in any case
      # @param region [String, Symbol, nil] The provider's region
      # @return [Hash, nil] The price entry, or nil when PRICING is the answer
      def self.provider_pricing(model, provider:, region: nil)
        regions = PROVIDER_PRICING[provider.to_s.downcase]
        return nil unless regions

        regions.dig(region.to_s.downcase, model) || regions.dig(ANY_REGION, model)
      end

      # The price of a model as its host lists it, in the host's currency.
      #
      # @param model [String] Model identifier
      # @param provider [String, Symbol, nil] Who served the model
      # @param region [String, Symbol, nil] The provider's region
      # @param at [Time, Date] When the usage happened
      # @return [Hash, nil] The price entry, or nil for an unknown model
      def self.native_pricing(model, provider: nil, region: nil, at: Time.now)
        hosted = provider_pricing(model, provider: provider, region: region)
        return with_cache_prices(model, hosted) if hosted

        change = PRICE_CHANGES[model]
        if change
          day = at.respond_to?(:getutc) ? at.getutc.to_date : at.to_date
          return change.slice(:input, :output, :cached_input, :currency) if day >= change[:from]
        end

        with_cache_prices(model, PRICING[model])
      end

      # A price entry with its prices in dollars. An entry that is in dollars
      # already comes back as it is.
      #
      # @param pricing [Hash, nil] A price entry
      # @param at [Time, Date] The day the price is asked for, which decides
      #   the exchange rate
      # @return [Hash, nil]
      def self.in_dollars(pricing, at: Time.now)
        return pricing if pricing.nil? || pricing[:currency].nil? || pricing[:currency] == DEFAULT_CURRENCY

        rate = ExchangeRates.usd_per(pricing[:currency], at: at)
        converted = pricing.slice(:input, :output, :cached_input, :cache_write)
                           .transform_values { |price| (price * rate).round(6) }
        converted.merge(currency: DEFAULT_CURRENCY, billed_currency: pricing[:currency])
      end

      # Whether the price of a model in dollars depends on the day: its list
      # price changes on a known date, or its host bills in another currency
      # and the exchange rate of the day decides. Such a price must not be
      # kept in a cache that outlives the day. It also never comes from
      # Helicone, so asking for it again costs no fetch.
      #
      # @param model [String] Model identifier
      # @param provider [String, Symbol, nil] Who served the model
      # @param region [String, Symbol, nil] The provider's region
      # @return [Boolean]
      def self.price_depends_on_day?(model, provider: nil, region: nil)
        hosted = provider_pricing(model, provider: provider, region: region)
        return host_price?(hosted) && hosted[:currency] != DEFAULT_CURRENCY if hosted

        PRICE_CHANGES.key?(model) || (host_price?(PRICING[model]) && PRICING[model][:currency] != DEFAULT_CURRENCY)
      end

      # Whether an entry is one host's own price list.
      def self.host_price?(pricing)
        !pricing.nil? && pricing.key?(:currency)
      end

      # A price from Helicone with its cache prices under the names this
      # class costs with. Helicone lists a cache price for some models
      # (+prompt_cache_read+, +prompt_cache_write+) and those win. For a model
      # it lists none for, the cache price this table knows is kept at the
      # same share of the input price.
      def self.with_table_cache_price(model, dynamic)
        priced = dynamic.dup
        priced[:cached_input] ||= dynamic[:prompt_cache_read] if dynamic[:prompt_cache_read]
        priced[:cache_write] ||= dynamic[:prompt_cache_write] if dynamic[:prompt_cache_write]

        table = with_cache_prices(model, PRICING[model])
        return priced unless table && table[:input].to_f.positive?

        input = dynamic[:input].to_f
        priced[:cached_input] ||= (input * table[:cached_input] / table[:input]).round(6) if table[:cached_input]
        priced[:cache_write] ||= (input * table[:cache_write] / table[:input]).round(6) if table[:cache_write]
        priced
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
