# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::RunExecutor, "#populate_span_usage" do
  let(:executor) { described_class.allocate }
  let(:span) { { attributes: {} } }

  def result_with(usage)
    Struct.new(:usage).new(usage)
  end

  it "writes how much of the input the provider read from its cache" do
    executor.send(:populate_span_usage, span, result_with(
      input_tokens: 6000, output_tokens: 10, total_tokens: 6010, input_tokens_details: { cached_tokens: 4096 }
    ))

    expect(span[:attributes]).to include(input_tokens: 6000, cached_input_tokens: 4096)
  end

  it "writes no cache count for a run without cached input" do
    executor.send(:populate_span_usage, span, result_with(input_tokens: 6000, output_tokens: 10, total_tokens: 6010))

    expect(span[:attributes]).not_to have_key(:cached_input_tokens)
  end

  it "writes what Anthropic read from and wrote to its cache, beside the input" do
    usage = { input_tokens: 200, output_tokens: 10, total_tokens: 210,
              cache_read_input_tokens: 9000, cache_creation_input_tokens: 1200 }
    executor.send(:populate_span_usage, span, result_with(usage))

    expect(span[:attributes]).to include(cache_read_input_tokens: 9000, cache_creation_input_tokens: 1200)
  end

  it "writes neither for a run without them" do
    executor.send(:populate_span_usage, span, result_with(input_tokens: 200, output_tokens: 10))

    expect(span[:attributes].keys).not_to include(:cache_read_input_tokens, :cache_creation_input_tokens)
  end

  context "when a fallback provider says who answered" do
    let(:mistral) do
      { provider: "Mistral", model: "zai-glm-5-3-flash", region: "eu", failover: true, turns: 1,
        input_tokens: 300, output_tokens: 30, total_tokens: 330 }
    end
    let(:hetzner) do
      { provider: "Hetzner", model: "zai-org/GLM-5.3-Flash", failover: false, turns: 1,
        input_tokens: 100, output_tokens: 20, total_tokens: 120 }
    end

    it "writes the provider and model that answered, and that it was a failover" do
      executor.send(:populate_span_usage, span, result_with(
                                                  input_tokens: 300, output_tokens: 30, total_tokens: 330, served_by: [mistral]
                                                ))

      expect(span[:attributes]).to include(
        "served_by.provider": "Mistral", "served_by.model": "zai-glm-5-3-flash",
        "served_by.region": "eu", "served_by.failover": true
      )
      expect(span[:attributes]).not_to have_key(:"served_by.routes")
    end

    it "writes every route with its own usage when more than one answered" do
      executor.send(:populate_span_usage, span, result_with(
                                                  input_tokens: 400, output_tokens: 50, total_tokens: 450, served_by: [hetzner, mistral]
                                                ))

      expect(span[:attributes]).to include("served_by.model": "zai-glm-5-3-flash", "served_by.failover": true)
      expect(span[:attributes][:"served_by.routes"]).to contain_exactly(
        a_hash_including("provider" => "Hetzner", "model" => "zai-org/GLM-5.3-Flash", "input_tokens" => 100),
        a_hash_including("provider" => "Mistral", "model" => "zai-glm-5-3-flash", "input_tokens" => 300)
      )
    end

    it "writes nothing about routes for a run that had no fallback provider" do
      executor.send(:populate_span_usage, span, result_with(input_tokens: 1, output_tokens: 1, total_tokens: 2))

      expect(span[:attributes].keys.grep(/served_by/)).to be_empty
    end
  end
end
