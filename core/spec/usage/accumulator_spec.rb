# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Usage::Accumulator do
  let(:total) { { input_tokens: 0, output_tokens: 0, total_tokens: 0 } }
  let(:hetzner) { { "provider" => "Hetzner", "model" => "zai-org/GLM-5.3-Flash", "failover" => false } }
  let(:mistral) { { "provider" => "Mistral", "model" => "zai-glm-5-3-flash", "region" => "eu", "failover" => true } }

  describe ".add_route" do
    it "keeps one entry for the route that answered, with what it used" do
      described_class.add_route(total, { input_tokens: 100, output_tokens: 20, total_tokens: 120 }, hetzner)

      expect(total[:served_by]).to eq(
        [{ provider: "Hetzner", model: "zai-org/GLM-5.3-Flash", failover: false, turns: 1,
           input_tokens: 100, output_tokens: 20, total_tokens: 120 }]
      )
    end

    it "keeps the turns of each route apart" do
      described_class.add_route(total, { input_tokens: 100, output_tokens: 20, total_tokens: 120 }, hetzner)
      described_class.add_route(total, { input_tokens: 300, output_tokens: 30, total_tokens: 330,
                                         input_tokens_details: { cached_tokens: 250 } }, mistral)
      described_class.add_route(total, { input_tokens: 400, output_tokens: 40, total_tokens: 440 }, mistral)

      expect(total[:served_by]).to contain_exactly(
        a_hash_including(provider: "Hetzner", turns: 1, input_tokens: 100, output_tokens: 20),
        a_hash_including(provider: "Mistral", model: "zai-glm-5-3-flash", region: "eu", failover: true, turns: 2,
                         input_tokens: 700, output_tokens: 70, total_tokens: 770, cached_input_tokens: 250)
      )
    end

    it "remembers that a route was reached by failover, even when a later turn went straight to it" do
      described_class.add_route(total, { input_tokens: 1, output_tokens: 1 }, mistral)
      described_class.add_route(total, { input_tokens: 1, output_tokens: 1 }, mistral.merge("failover" => false))

      expect(total[:served_by].first).to include(failover: true, turns: 2, total_tokens: 4)
    end

    it "keeps the counts Anthropic reports beside the input with the route" do
      described_class.add_route(total, { input_tokens: 10, output_tokens: 1, cache_read_input_tokens: 900,
                                         cache_creation_input_tokens: 50 },
                                { provider: "Anthropic", model: "claude-sonnet-5", failover: false })

      expect(total[:served_by].first).to include(cache_read_input_tokens: 900, cache_creation_input_tokens: 50)
    end

    it "leaves a usage alone when nobody said who answered" do
      described_class.add_route(total, { input_tokens: 100, output_tokens: 20 }, nil)

      expect(total).not_to have_key(:served_by)
    end
  end

  describe ".primary_route" do
    it "is the route that used the most tokens" do
      described_class.add_route(total, { input_tokens: 100, output_tokens: 20, total_tokens: 120 }, hetzner)
      described_class.add_route(total, { input_tokens: 700, output_tokens: 70, total_tokens: 770 }, mistral)

      expect(described_class.primary_route(total)).to include(provider: "Mistral")
    end

    it "is nil for a usage without routes" do
      expect(described_class.primary_route(total)).to be_nil
    end
  end
end
