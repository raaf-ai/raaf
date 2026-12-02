# frozen_string_literal: true

require "spec_helper"
require "raaf/usage/cost_calculator"

RSpec.describe RAAF::Usage::CostCalculator do
  describe ".calculate_cost" do
    context "with gpt-4o model" do
      let(:usage) { { input_tokens: 1000, output_tokens: 500 } }

      it "calculates cost correctly" do
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        # gpt-4o: $2.50 per 1M input, $10.00 per 1M output
        expect(result[:input_cost]).to eq(0.0025)  # 1000 * 2.50 / 1M
        expect(result[:output_cost]).to eq(0.005)  # 500 * 10.00 / 1M
        expect(result[:total_cost]).to eq(0.0075)
        expect(result[:currency]).to eq("USD")
        expect(result[:pricing_date]).to eq("2025-01")
      end
    end

    context "with gpt-4o-mini model" do
      let(:usage) { { input_tokens: 10_000, output_tokens: 5_000 } }

      it "calculates cost correctly" do
        result = described_class.calculate_cost(usage, model: "gpt-4o-mini")

        # gpt-4o-mini: $0.15 per 1M input, $0.60 per 1M output
        expect(result[:input_cost]).to eq(0.0015)   # 10K * 0.15 / 1M
        expect(result[:output_cost]).to eq(0.003)   # 5K * 0.60 / 1M
        expect(result[:total_cost]).to eq(0.0045)
      end
    end

    context "with claude-3-5-sonnet model" do
      let(:usage) { { input_tokens: 2000, output_tokens: 1000 } }

      it "calculates cost correctly" do
        result = described_class.calculate_cost(usage, model: "claude-3-5-sonnet-20241022")

        # claude-3-5-sonnet: $3.00 per 1M input, $15.00 per 1M output
        expect(result[:input_cost]).to eq(0.006)    # 2K * 3.00 / 1M
        expect(result[:output_cost]).to eq(0.015)   # 1K * 15.00 / 1M
        expect(result[:total_cost]).to eq(0.021)
      end
    end

    context "with gemini-2.5-flash model" do
      let(:usage) { { input_tokens: 5000, output_tokens: 2500 } }

      it "calculates cost correctly" do
        result = described_class.calculate_cost(usage, model: "gemini-2.5-flash")

        # gemini-2.5-flash paid tier: $0.30 per 1M input, $2.50 per 1M output
        expect(result[:input_cost]).to eq(0.0015)    # 5K * 0.30 / 1M
        expect(result[:output_cost]).to eq(0.00625)  # 2.5K * 2.50 / 1M
        expect(result[:total_cost]).to eq(0.00775)
      end
    end

    context "with a model whose list price changes on a known date" do
      let(:usage) { { input_tokens: 1_000_000, output_tokens: 1_000_000 } }

      it "charges the launch price through 2026-12-31" do
        result = described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Time.utc(2026, 12, 31, 23, 59, 59))

        expect(result[:input_cost]).to eq(0.75)
        expect(result[:output_cost]).to eq(3.75)
      end

      it "charges the regular price from 2027-01-01" do
        result = described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Time.utc(2027, 1, 1))

        expect(result[:input_cost]).to eq(1.50)
        expect(result[:output_cost]).to eq(7.50)
      end

      it "reads a Date as that calendar day, whatever the local time zone" do
        result = described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Date.new(2027, 1, 1))

        expect(result[:total_cost]).to eq(9.0)
      end

      it "compares a time with an offset on its UTC day" do
        just_before = Time.new(2027, 1, 1, 0, 30, 0, "+01:00")

        expect(described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: just_before)[:total_cost]).to eq(4.5)
      end

      it "uses today when no date is given" do
        allow(Time).to receive(:now).and_return(Time.utc(2027, 2, 1))

        expect(described_class.calculate_cost(usage, model: "gemini-3.8-flash")[:total_cost]).to eq(9.0)
      end

      it "gives gemini-3.6-flash the same prices" do
        expect(described_class.calculate_cost(usage, model: "gemini-3.6-flash", at: Date.new(2026, 12, 1))[:total_cost]).to eq(4.5)
        expect(described_class.calculate_cost(usage, model: "gemini-3.6-flash", at: Date.new(2027, 1, 1))[:total_cost]).to eq(9.0)
      end

      it "leaves a model without a price change alone" do
        result = described_class.calculate_cost(usage, model: "gemini-2.5-flash", at: Date.new(2027, 1, 1))

        expect(result[:total_cost]).to eq(2.8)
      end
    end

    context "with gemini-2.5-flash-lite model" do
      let(:usage) { { input_tokens: 5000, output_tokens: 2500 } }

      it "calculates cost correctly" do
        result = described_class.calculate_cost(usage, model: "gemini-2.5-flash-lite")

        # gemini-2.5-flash-lite paid tier: $0.10 per 1M input, $0.40 per 1M output
        expect(result[:input_cost]).to eq(0.0005)   # 5K * 0.10 / 1M
        expect(result[:output_cost]).to eq(0.001)   # 2.5K * 0.40 / 1M
        expect(result[:total_cost]).to eq(0.0015)
      end
    end

    context "with unknown model" do
      let(:usage) { { input_tokens: 1000, output_tokens: 500 } }

      it "returns nil when pricing unavailable" do
        result = described_class.calculate_cost(usage, model: "unknown-model")

        expect(result).to be_nil
      end
    end

    context "with zero tokens" do
      let(:usage) { { input_tokens: 0, output_tokens: 0 } }

      it "returns zero costs" do
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        expect(result[:input_cost]).to eq(0.0)
        expect(result[:output_cost]).to eq(0.0)
        expect(result[:total_cost]).to eq(0.0)
      end
    end

    context "with missing token fields" do
      it "treats missing input_tokens as 0" do
        usage = { output_tokens: 500 }
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        expect(result[:input_cost]).to eq(0.0)
        expect(result[:output_cost]).to eq(0.005)
      end

      it "treats missing output_tokens as 0" do
        usage = { input_tokens: 1000 }
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        expect(result[:input_cost]).to eq(0.0025)
        expect(result[:output_cost]).to eq(0.0)
      end
    end

    context "with large token counts" do
      let(:usage) { { input_tokens: 1_000_000, output_tokens: 500_000 } }

      it "handles large numbers correctly" do
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        # 1M input tokens * $2.50 = $2.50
        # 500K output tokens * $10.00 = $5.00
        expect(result[:input_cost]).to eq(2.5)
        expect(result[:output_cost]).to eq(5.0)
        expect(result[:total_cost]).to eq(7.5)
      end
    end

    context "with fractional costs" do
      let(:usage) { { input_tokens: 123, output_tokens: 456 } }

      it "rounds to 6 decimal places" do
        result = described_class.calculate_cost(usage, model: "gpt-4o")

        # 123 * 2.50 / 1M = 0.0003075 → 0.000308 (rounded)
        # 456 * 10.00 / 1M = 0.00456 → 0.00456
        expect(result[:input_cost]).to eq(0.000308)
        expect(result[:output_cost]).to eq(0.00456)
        expect(result[:total_cost]).to eq(0.004868)
      end
    end
  end

  describe ".calculate_total_cost" do
    context "with multiple usage records from same model" do
      let(:usages) do
        [
          {
            input_tokens: 1000,
            output_tokens: 500,
            provider_metadata: { model: "gpt-4o" }
          },
          {
            input_tokens: 2000,
            output_tokens: 1000,
            provider_metadata: { model: "gpt-4o" }
          }
        ]
      end

      it "aggregates costs correctly" do
        result = described_class.calculate_total_cost(usages)

        # First: 1K input ($0.0025) + 500 output ($0.005) = $0.0075
        # Second: 2K input ($0.005) + 1K output ($0.01) = $0.015
        # Total: $0.0225
        expect(result[:input_cost]).to eq(0.0075)   # $0.0025 + $0.005
        expect(result[:output_cost]).to eq(0.015)   # $0.005 + $0.01
        expect(result[:total_cost]).to eq(0.0225)
        expect(result[:currency]).to eq("USD")
      end
    end

    context "with multiple usage records from different models" do
      let(:usages) do
        [
          {
            input_tokens: 1000,
            output_tokens: 500,
            provider_metadata: { model: "gpt-4o" }
          },
          {
            input_tokens: 10_000,
            output_tokens: 5_000,
            provider_metadata: { model: "gpt-4o-mini" }
          }
        ]
      end

      it "aggregates costs across models" do
        result = described_class.calculate_total_cost(usages)

        # gpt-4o: $0.0025 + $0.005 = $0.0075
        # gpt-4o-mini: $0.0015 + $0.003 = $0.0045
        # Total: $0.012
        expect(result[:total_cost]).to eq(0.012)
      end
    end

    context "with empty usage list" do
      it "returns zero costs" do
        result = described_class.calculate_total_cost([])

        expect(result[:input_cost]).to eq(0.0)
        expect(result[:output_cost]).to eq(0.0)
        expect(result[:total_cost]).to eq(0.0)
      end
    end

    context "with usages missing model metadata" do
      let(:usages) do
        [
          { input_tokens: 1000, output_tokens: 500 }, # No provider_metadata
          {
            input_tokens: 2000,
            output_tokens: 1000,
            provider_metadata: { model: "gpt-4o" }
          }
        ]
      end

      it "skips usages without model info" do
        result = described_class.calculate_total_cost(usages)

        # Only second usage counted: $0.005 + $0.01 = $0.015
        expect(result[:total_cost]).to eq(0.015)
      end
    end

    context "with usages from unknown models" do
      let(:usages) do
        [
          {
            input_tokens: 1000,
            output_tokens: 500,
            provider_metadata: { model: "unknown-model" }
          },
          {
            input_tokens: 2000,
            output_tokens: 1000,
            provider_metadata: { model: "gpt-4o" }
          }
        ]
      end

      it "skips usages from unknown models" do
        result = described_class.calculate_total_cost(usages)

        # Only gpt-4o usage counted: $0.005 + $0.01 = $0.015
        expect(result[:total_cost]).to eq(0.015)
      end
    end
  end

  describe ".pricing_available?" do
    context "with hardcoded pricing only" do
      it "returns true for known models" do
        expect(described_class.pricing_available?("gpt-4o")).to be true
        expect(described_class.pricing_available?("claude-3-5-sonnet-20241022")).to be true
        expect(described_class.pricing_available?("gemini-2.5-flash")).to be true
      end

      it "returns false for unknown models" do
        expect(described_class.pricing_available?("unknown-model")).to be false
      end
    end

    context "with dynamic pricing from PricingDataManager" do
      let(:pricing_manager) { instance_double(RAAF::Usage::PricingDataManager) }

      before do
        allow(RAAF::Usage::PricingDataManager).to receive(:instance).and_return(pricing_manager)
      end

      it "returns true when dynamic pricing available" do
        # Model has dynamic pricing but not in hardcoded PRICING
        dynamic_pricing = { input: 1.00, output: 2.00, domain: "example.com" }
        allow(pricing_manager).to receive(:get_pricing).with("custom-model").and_return(dynamic_pricing)

        expect(described_class.pricing_available?("custom-model")).to be true
      end

      it "returns true when only hardcoded pricing available" do
        # PricingDataManager returns nil but model in PRICING
        allow(pricing_manager).to receive(:get_pricing).with("gpt-4o").and_return(nil)

        expect(described_class.pricing_available?("gpt-4o")).to be true
      end

      it "returns false when neither source has pricing" do
        # PricingDataManager returns nil and model not in PRICING
        allow(pricing_manager).to receive(:get_pricing).with("unknown-model").and_return(nil)

        expect(described_class.pricing_available?("unknown-model")).to be false
      end

      it "prefers dynamic pricing over hardcoded" do
        # Both sources have data, should check dynamic first
        dynamic_pricing = { input: 3.00, output: 12.00, domain: "openai.com" }
        allow(pricing_manager).to receive(:get_pricing).with("gpt-4o").and_return(dynamic_pricing)

        expect(described_class.pricing_available?("gpt-4o")).to be true
        expect(pricing_manager).to have_received(:get_pricing).with("gpt-4o")
      end
    end
  end

  describe ".get_pricing" do
    context "with hardcoded pricing only" do
      it "returns pricing hash for known models" do
        pricing = described_class.get_pricing("gpt-4o")

        expect(pricing[:input]).to eq(2.50)
        expect(pricing[:output]).to eq(10.00)
      end

      it "returns nil for unknown models" do
        pricing = described_class.get_pricing("unknown-model")

        expect(pricing).to be_nil
      end
    end

    context "with dynamic pricing from PricingDataManager" do
      let(:pricing_manager) { instance_double(RAAF::Usage::PricingDataManager) }

      before do
        allow(RAAF::Usage::PricingDataManager).to receive(:instance).and_return(pricing_manager)
      end

      it "uses dynamic pricing when available" do
        # PricingDataManager has data for gpt-4o
        dynamic_pricing = {
          input: 3.00,
          output: 12.00,
          domain: "openai.com"
        }
        allow(pricing_manager).to receive(:get_pricing).with("gpt-4o").and_return(dynamic_pricing)
        allow(RAAF.logger).to receive(:debug)

        pricing = described_class.get_pricing("gpt-4o")

        # Helicone lists no cache price, so the table's share of the input
        # price (1.25 of 2.50) carries over to the dynamic input price.
        expect(pricing).to eq(dynamic_pricing.merge(cached_input: 1.5))
        expect(RAAF.logger).to have_received(:debug).with("Using dynamic pricing for gpt-4o from Helicone")
      end

      it "falls back to hardcoded pricing when dynamic unavailable" do
        # PricingDataManager returns nil (no data)
        allow(pricing_manager).to receive(:get_pricing).with("gpt-4o").and_return(nil)
        allow(RAAF.logger).to receive(:debug)

        pricing = described_class.get_pricing("gpt-4o")

        expect(pricing[:input]).to eq(2.50) # Hardcoded PRICING
        expect(pricing[:output]).to eq(10.00)
        expect(RAAF.logger).to have_received(:debug).with("Using hardcoded pricing for gpt-4o (Helicone data unavailable)")
      end

      it "returns nil when neither source has pricing" do
        # PricingDataManager returns nil and model not in PRICING
        allow(pricing_manager).to receive(:get_pricing).with("unknown-model").and_return(nil)
        allow(RAAF.logger).to receive(:warn)

        pricing = described_class.get_pricing("unknown-model")

        expect(pricing).to be_nil
        expect(RAAF.logger).to have_received(:warn).with("No pricing available for model: unknown-model")
      end

      it "includes domain from dynamic pricing" do
        dynamic_pricing = {
          input: 3.00,
          output: 15.00,
          domain: "anthropic.com"
        }
        allow(pricing_manager).to receive(:get_pricing).with("claude-3-5-sonnet-20241022").and_return(dynamic_pricing)

        pricing = described_class.get_pricing("claude-3-5-sonnet-20241022")

        expect(pricing[:domain]).to eq("anthropic.com")
      end

      it "includes cache costs from dynamic pricing when present" do
        dynamic_pricing = {
          input: 2.50,
          output: 10.00,
          domain: "openai.com",
          prompt_cache_read: 0.25,
          prompt_cache_write: 1.25
        }
        allow(pricing_manager).to receive(:get_pricing).with("gpt-4o").and_return(dynamic_pricing)

        pricing = described_class.get_pricing("gpt-4o")

        expect(pricing[:prompt_cache_read]).to eq(0.25)
        expect(pricing[:prompt_cache_write]).to eq(1.25)
      end
    end
  end

  describe "PRICING constant" do
    it "includes all major OpenAI models" do
      expect(described_class::PRICING).to have_key("gpt-4o")
      expect(described_class::PRICING).to have_key("gpt-4o-mini")
      expect(described_class::PRICING).to have_key("o1-preview")
      expect(described_class::PRICING).to have_key("gpt-4-turbo")
    end

    it "includes all major Anthropic models" do
      expect(described_class::PRICING).to have_key("claude-3-5-sonnet-20241022")
      expect(described_class::PRICING).to have_key("claude-3-opus-20240229")
      expect(described_class::PRICING).to have_key("claude-3-haiku-20240307")
    end

    it "includes all major Gemini models" do
      expect(described_class::PRICING).to have_key("gemini-2.5-flash")
      expect(described_class::PRICING).to have_key("gemini-2.5-flash-lite")
      expect(described_class::PRICING).to have_key("gemini-2.5-pro")
      expect(described_class::PRICING).to have_key("gemini-1.5-pro")
    end

    it "includes Perplexity models" do
      expect(described_class::PRICING).to have_key("perplexity")
      expect(described_class::PRICING).to have_key("sonar")
      expect(described_class::PRICING).to have_key("sonar-pro")
    end
  end

  describe ".get_pricing for a model whose list price changes on a known date" do
    it "follows the date" do
      expect(described_class.get_pricing("gemini-3.8-flash", at: Date.new(2026, 12, 31))).to include(input: 0.75, output: 3.75)
      expect(described_class.get_pricing("gemini-3.8-flash", at: Date.new(2027, 1, 1))).to include(input: 1.50, output: 7.50)
    end

    it "does not let a flat Helicone price overrule the dated one" do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).with("gemini-3.8-flash")
                                                                              .and_return({ input: 0.75, output: 3.75 })

      expect(described_class.get_pricing("gemini-3.8-flash", at: Date.new(2027, 1, 1))).to include(input: 1.50, output: 7.50)
    end
  end

  describe "vendor list prices, checked 2026-11-04" do
    # USD per 1M tokens, from each vendor's own pricing page.
    {
      "gpt-6.1-sol" => [2.00, 10.00],
      "gpt-6-luna" => [0.10, 0.50],
      "gpt-5.6-terra" => [2.00, 12.00],
      "gpt-5" => [1.25, 10.00],
      "o3" => [2.00, 8.00],
      "claude-opus-5-5" => [4.00, 20.00],
      "claude-fable-5-1" => [10.00, 50.00],
      "claude-sonnet-5-5" => [2.00, 10.00],
      "claude-haiku-5-5" => [0.10, 0.50],
      "claude-haiku-4-5" => [1.00, 5.00],
      "gemini-3.5-flash-lite" => [0.30, 2.50],
      "gemini-3.1-pro-preview" => [2.00, 12.00],
      "gemini-3.1-flash-lite" => [0.25, 1.50],
      "grok-4.7" => [2.00, 6.00],
      "grok-4.3" => [1.25, 2.50],
      "grok-build-0.1" => [1.00, 2.00],
      "deepseek-flash" => [0.30, 1.20],
      "deepseek-v4-pro" => [1.32, 3.96],
      "kimi-k3.1-pro" => [2.00, 10.00],
      "kimi-k2.7-code" => [0.95, 4.00],
      "glm-5.3" => [1.40, 4.40],
      "glm-4.7-flash" => [0.00, 0.00],
      "qwen3.8-max" => [2.00, 6.00],
      "qwen3.7-flash" => [0.03, 0.13],
      "command-r-plus-08-2024" => [2.50, 10.00]
    }.each do |model, (input, output)|
      it "prices #{model} at $#{input} in and $#{output} out" do
        cost = described_class.calculate_cost({ input_tokens: 1_000_000, output_tokens: 1_000_000 }, model: model)

        expect(cost).to include(input_cost: input, output_cost: output)
      end
    end

    it "raises gemini-4-argon's introductory price on 2026-12-01" do
      usage = { input_tokens: 1_000_000, output_tokens: 1_000_000 }

      expect(described_class.calculate_cost(usage, model: "gemini-4-argon", at: Date.new(2026, 11, 30))[:total_cost]).to eq(12.0)
      expect(described_class.calculate_cost(usage, model: "gemini-4-argon", at: Date.new(2026, 12, 1))[:total_cost]).to eq(24.0)
    end
  end

  describe "cached input" do
    after { RAAF::Usage::ExchangeRates.reset! }

    it "costs the cache price for the part of the input the host read from its cache" do
      usage = { input_tokens: 1_000_000, output_tokens: 0, input_tokens_details: { cached_tokens: 400_000 } }

      # 600k fresh at 0.75 + 400k cached at 0.075
      cost = described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Date.new(2026, 12, 1))

      expect(cost[:input_cost]).to eq(0.48)
    end

    it "follows a dated price change for the cache price too" do
      usage = { input_tokens: 1_000_000, output_tokens: 0, input_tokens_details: { cached_tokens: 1_000_000 } }

      expect(described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Date.new(2026, 12, 31))[:input_cost])
        .to eq(0.075)
      expect(described_class.calculate_cost(usage, model: "gemini-3.8-flash", at: Date.new(2027, 1, 1))[:input_cost])
        .to eq(0.15)
    end

    it "costs the full input price for a model that lists no cache price" do
      usage = { input_tokens: 1_000_000, output_tokens: 0, input_tokens_details: { cached_tokens: 400_000 } }

      expect(described_class.calculate_cost(usage, model: "sonar-pro")[:input_cost]).to eq(3.0)
    end

    it "never counts more cached input than there was input" do
      usage = { input_tokens: 100, output_tokens: 0, input_tokens_details: { cached_tokens: 5_000 } }

      expect(described_class.calculate_cost(usage, model: "gpt-4o")[:input_cost]).to eq(0.000125)
    end

    it "reads string keys as well" do
      usage = { input_tokens: 1_000_000, output_tokens: 0, "input_tokens_details" => { "cached_tokens" => 1_000_000 } }

      expect(described_class.calculate_cost(usage, model: "gpt-4o")[:input_cost]).to eq(1.25)
    end

    it "costs Anthropic's cache reads and writes, which it reports beside the input" do
      usage = { input_tokens: 1_000_000, output_tokens: 0,
                cache_read_input_tokens: 1_000_000, cache_creation_input_tokens: 1_000_000 }

      # 3.00 fresh + 0.30 read (a tenth) + 3.75 written (a quarter more)
      expect(described_class.calculate_cost(usage, model: "claude-sonnet-4-6")[:input_cost]).to eq(7.05)
    end

    it "uses the cache prices Helicone lists, also for a model this table does not know" do
      allow(described_class).to receive(:dynamic_pricing_for)
        .and_return({ input: 2.0, output: 8.0, prompt_cache_read: 0.2, prompt_cache_write: 2.5 })

      expect(described_class.get_pricing("some-model-only-helicone-knows"))
        .to include(cached_input: 0.2, cache_write: 2.5)
    end

    it "gives a Claude model its cache prices by the vendor's rule" do
      allow(described_class).to receive(:dynamic_pricing_for).and_return(nil)

      expect(described_class.get_pricing("claude-sonnet-4-6")).to include(cached_input: 0.3, cache_write: 3.75)
    end
  end

  describe "past usage at a host that bills in another currency" do
    before do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil)
      RAAF::Usage::ExchangeRates.set("EUR", 1.00, as_of: Date.new(2026, 6, 1))
      RAAF::Usage::ExchangeRates.set("EUR", 1.20, as_of: Date.new(2026, 9, 1))
    end

    after { RAAF::Usage::ExchangeRates.reset! }

    # zai-org/GLM-5.3-Flash: 0.10 euro per million input tokens.
    let(:usage) { { input_tokens: 1_000_000, output_tokens: 0 } }

    it "converts at the rate of the day the usage happened" do
      june = described_class.calculate_cost(usage, model: "zai-org/GLM-5.3-Flash", at: Date.new(2026, 6, 15))
      october = described_class.calculate_cost(usage, model: "zai-org/GLM-5.3-Flash", at: Time.utc(2026, 10, 15))

      expect([june[:total_cost], october[:total_cost]]).to eq([0.10, 0.12])
      expect([june[:billed_total_cost], october[:billed_total_cost]]).to eq([0.10, 0.10])
    end

    it "gives the price in dollars of that day" do
      expect(described_class.get_pricing("zai-org/GLM-5.3-Flash", at: Date.new(2026, 6, 15))).to include(input: 0.10)
      expect(described_class.get_pricing("zai-org/GLM-5.3-Flash", at: Date.new(2026, 10, 15))).to include(input: 0.12)
    end
  end

  describe "a host that bills in another currency" do
    before { RAAF::Usage::ExchangeRates.set("EUR", 1.10, as_of: Date.new(2026, 12, 1)) }
    after { RAAF::Usage::ExchangeRates.reset! }

    let(:usage) do
      { input_tokens: 1_000_000, output_tokens: 1_000_000, input_tokens_details: { cached_tokens: 500_000 } }
    end

    it "gives the cost in dollars and the amount the host bills in its own currency" do
      cost = described_class.calculate_cost(usage, model: "zai-org/GLM-5.3-Flash")

      # In euros: 500k fresh at 0.10 + 500k cached at 0.025 + 1M out at 0.40 = 0.4625
      expect(cost).to include(billed_total_cost: 0.4625, billed_currency: "EUR", currency: "USD")
      expect(cost[:total_cost]).to eq(0.50875)
    end

    it "gives the cost in the currency asked for" do
      cost = described_class.calculate_cost(usage, model: "zai-org/GLM-5.3-Flash", currency: "EUR")

      expect(cost).to include(total_cost: 0.4625, currency: "EUR")
    end

    it "converts a dollar price to euros on request" do
      cost = described_class.calculate_cost({ input_tokens: 1_000_000, output_tokens: 0 }, model: "gpt-4o",
                                                                                           currency: "EUR")

      expect(cost).to include(total_cost: 2.272727, billed_total_cost: 2.5, billed_currency: "USD")
    end

    it "prices the model in dollars for a caller that reads the price table" do
      expect(described_class.get_pricing("zai-org/GLM-5.3-Flash")).to eq(
        input: 0.11, cached_input: 0.0275, output: 0.44, currency: "USD", billed_currency: "EUR"
      )
    end

    it "does not ask Helicone, which knows a model by name and not by host" do
      allow(RAAF::Usage::PricingDataManager).to receive(:instance)

      described_class.get_pricing("zai-org/GLM-5.3-Flash")

      expect(RAAF::Usage::PricingDataManager).not_to have_received(:instance)
    end

    it "keeps totals in dollars across hosts" do
      total = described_class.calculate_total_cost(
        [{ input_tokens: 1_000_000, output_tokens: 0, provider_metadata: { model: "zai-org/GLM-5.3-Flash" } },
         { input_tokens: 1_000_000, output_tokens: 0, provider_metadata: { model: "gpt-4o" } }]
      )

      expect(total).to include(total_cost: 2.61, currency: "USD")
    end
  end

  describe "a run answered by more than one route" do
    before { allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil) }

    let(:usage) do
      { input_tokens: 2_000_000, output_tokens: 0, total_tokens: 2_000_000,
        served_by: [
          { provider: "OpenAI", model: "gpt-4o", failover: false, turns: 1, input_tokens: 1_000_000, output_tokens: 0 },
          { provider: "OpenAI", model: "gpt-4o-mini", failover: true, turns: 1, input_tokens: 1_000_000, output_tokens: 0 }
        ] }
    end

    it "costs each turn at the price of the model that answered it" do
      cost = described_class.calculate_cost(usage, model: "gpt-4o")

      # 1M at 2.50 plus 1M at 0.15; the agent's model alone would say 5.00.
      expect(cost[:total_cost]).to eq(2.65)
    end

    it "costs a single route at its model, not at the one the agent asked for" do
      one = { input_tokens: 1_000_000, output_tokens: 0,
              served_by: [{ provider: "OpenAI", model: "gpt-4o-mini", failover: true, turns: 1,
                            input_tokens: 1_000_000, output_tokens: 0 }] }

      expect(described_class.calculate_cost(one, model: "gpt-4o")[:total_cost]).to eq(0.15)
    end

    it "has no cost when one of the routes has no price" do
      usage[:served_by].last[:model] = "a-model-nobody-priced"

      expect(described_class.calculate_cost(usage, model: "gpt-4o")).to be_nil
    end
  end

  describe "a price per provider and region" do
    before { allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil) }

    let(:usage) { { input_tokens: 1_000_000, output_tokens: 1_000_000 } }

    it "prices GLM Flash on Mistral's global endpoint at the list price" do
      cost = described_class.calculate_cost(usage, model: "zai-glm-5-3-flash", provider: "Mistral", region: "global")

      expect(cost[:total_cost]).to eq(0.65)
    end

    it "prices it on the EU endpoint 10% above that" do
      cost = described_class.calculate_cost(usage, model: "zai-glm-5-3-flash", provider: "mistral", region: :eu)

      expect(cost[:total_cost]).to eq(0.715)
    end

    it "falls back to the price under the model id when the provider is not known" do
      expect(described_class.calculate_cost(usage, model: "zai-glm-5-3-flash")[:total_cost]).to eq(0.715)
    end

    it "falls back to it for a provider or region the table has no price for" do
      other = described_class.calculate_cost(usage, model: "zai-glm-5-3-flash", provider: "Somebody", region: "global")
      unknown_region = described_class.calculate_cost(usage, model: "zai-glm-5-3-flash", provider: "Mistral", region: "moon")

      expect([other[:total_cost], unknown_region[:total_cost]]).to eq([0.715, 0.715])
    end

    it "gives get_pricing the same answer, without asking Helicone" do
      expect(RAAF::Usage::PricingDataManager.instance).not_to receive(:get_pricing)

      pricing = described_class.get_pricing("zai-glm-5-3-flash", provider: "Mistral", region: "global")

      expect(pricing).to include(input: 0.15, cached_input: 0.03, output: 0.50)
    end

    it "prices each route of a run at its own provider and region" do
      routes = [
        { provider: "Mistral", region: "global", model: "zai-glm-5-3-flash", input_tokens: 1_000_000, output_tokens: 0 },
        { provider: "Mistral", region: "eu", model: "zai-glm-5-3-flash", input_tokens: 1_000_000, output_tokens: 0 }
      ]

      cost = described_class.calculate_cost({ served_by: routes }, model: "zai-glm-5-3-flash")

      expect(cost[:total_cost]).to eq(0.315)
    end
  end
end

RSpec.describe RAAF::Usage::ExchangeRates do
  after { described_class.reset! }

  it "starts with a euro rate and the day it was read" do
    expect(described_class.usd_per("EUR")).to eq(1.09)
    expect(described_class.as_of("EUR")).to eq(Date.new(2026, 11, 30))
  end

  it "converts through the dollar" do
    described_class.set("EUR", 1.25)
    described_class.set("GBP", 1.5)

    expect(described_class.convert(10, from: "EUR", to: "USD")).to eq(12.5)
    expect(described_class.convert(12.5, from: :usd, to: :eur)).to eq(10.0)
    expect(described_class.convert(15, from: "GBP", to: "EUR")).to eq(18.0)
    expect(described_class.convert(7, from: "EUR", to: "eur")).to eq(7.0)
  end

  describe "a rate that applies from a day" do
    before do
      described_class.set("EUR", 1.05, as_of: Date.new(2026, 6, 1))
      described_class.set("EUR", 1.20, as_of: Date.new(2026, 9, 1))
    end

    it "gives the rate that was in force on the day asked for" do
      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.05)
      expect(described_class.usd_per("EUR", at: Date.new(2026, 9, 1))).to eq(1.20)
      expect(described_class.usd_per("EUR", at: Date.new(2026, 12, 1))).to eq(1.09)
    end

    it "counts a time on its UTC day" do
      expect(described_class.usd_per("EUR", at: Time.utc(2026, 8, 31, 23, 59))).to eq(1.05)
      expect(described_class.usd_per("EUR", at: Time.new(2026, 9, 1, 1, 0, 0, "+02:00"))).to eq(1.05)
    end

    it "uses the earliest rate for a day before any rate" do
      expect(described_class.usd_per("EUR", at: Date.new(2020, 1, 1))).to eq(1.05)
    end

    it "does not use a rate before its day has come" do
      allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 2, 12))
      described_class.set("EUR", 2.0, as_of: Date.new(2027, 1, 1))

      expect(described_class.usd_per("EUR")).to eq(1.09)
      expect(described_class.usd_per("EUR", at: Date.new(2027, 1, 2))).to eq(2.0)
    end

    it "says from which day the rate in force applies" do
      expect(described_class.as_of("EUR", at: Date.new(2026, 10, 1))).to eq(Date.new(2026, 9, 1))
    end

    it "converts at the rate of the day" do
      expect(described_class.convert(10, from: "EUR", to: "USD", at: Date.new(2026, 7, 1))).to eq(10.5)
      expect(described_class.convert(10, from: "EUR", to: "USD", at: Date.new(2026, 10, 1))).to eq(12.0)
    end

    it "replaces the rate of a day that is set again" do
      described_class.set("EUR", 1.06, as_of: Date.new(2026, 6, 1))

      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.06)
    end

    it "lists the rates of a currency, oldest first" do
      expect(described_class.rates("EUR")).to eq(
        [{ as_of: Date.new(2026, 6, 1), usd_per_unit: 1.05 }, { as_of: Date.new(2026, 9, 1), usd_per_unit: 1.20 },
         { as_of: Date.new(2026, 11, 30), usd_per_unit: 1.09 }]
      )
    end

    it "makes a rate set without a day the only one, as it always was" do
      described_class.set("EUR", 1.25)

      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.25)
      expect(described_class.as_of("EUR")).to be_nil
    end
  end

  it "refuses a currency it has no rate for" do
    expect { described_class.usd_per("JPY") }.to raise_error(ArgumentError, /No exchange rate for JPY/)
  end

  it "refuses a rate that is not positive, and a rate for the dollar" do
    expect { described_class.set("EUR", 0) }.to raise_error(ArgumentError, /must be positive/)
    expect { described_class.set("USD", 1.1) }.to raise_error(ArgumentError, /dollar is the unit/)
  end
end
