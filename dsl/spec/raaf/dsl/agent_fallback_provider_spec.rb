# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::DSL::Agent, ".fallback" do
  # What config/ai_agents.yml says about the agent under test.
  before do
    allow(RAAF::DSL::Config).to receive(:for_agent).and_return(yml.with_indifferent_access)
    RAAF::Models::FallbackProvider.reset_cooldowns!
  end

  def agent_class(&block)
    Class.new(described_class) do
      agent_name "RoutedAgent"
      class_eval(&block) if block
    end
  end

  def provider_of(klass)
    klass.new.instance_variable_get(:@provider)
  end

  describe "RAAF::DSL::Config" do
    context "with a provider and fallbacks configured" do
      let(:yml) do
        { "model" => "zai-org/GLM-5.3-Flash", "provider" => "hetzner",
          "fallbacks" => [{ "provider" => "mistral", "model" => "zai-glm-5-3-flash", "options" => { "region" => "eu" } },
                          { "model" => "no-provider-named" }] }
      end

      it "reads the provider as a short name" do
        expect(RAAF::DSL::Config.provider_for("routed_agent")).to eq(:hetzner)
      end

      it "reads the fallbacks in order and leaves out one that names no provider" do
        expect(RAAF::DSL::Config.fallbacks_for("routed_agent")).to eq(
          [{ provider: :mistral, model: "zai-glm-5-3-flash", options: { region: "eu" } }]
        )
      end
    end

    context "with nothing configured" do
      let(:yml) { { "model" => "gemini-3.8-flash" } }

      it "names no provider and no fallbacks" do
        expect(RAAF::DSL::Config.provider_for("routed_agent")).to be_nil
        expect(RAAF::DSL::Config.fallbacks_for("routed_agent")).to eq([])
      end
    end
  end

  context "with a provider in the yml and none in the class" do
    let(:yml) { { "model" => "zai-org/GLM-5.3-Flash", "provider" => "hetzner" } }

    it "runs on the yml's provider, which the model id alone would not find" do
      stub_const("ENV", ENV.to_h.merge("HETZNER_INFERENCE_TOKEN" => "test-token"))

      expect(provider_of(agent_class)).to be_a(RAAF::Models::HetznerProvider)
    end

    it "lets the class's own provider win" do
      stub_const("ENV", ENV.to_h.merge("MISTRAL_API_KEY" => "test-key"))

      expect(provider_of(agent_class { provider :mistral })).to be_a(RAAF::Models::MistralProvider)
    end
  end

  context "with fallbacks in the yml" do
    let(:yml) do
      { "model" => "zai-org/GLM-5.3-Flash", "provider" => "hetzner",
        "fallbacks" => [{ "provider" => "mistral", "model" => "zai-glm-5-3-flash" }] }
    end

    it "runs on the provider first and on each fallback after it, under the id the model has there" do
      stub_const("ENV", ENV.to_h.merge("HETZNER_INFERENCE_TOKEN" => "test-token", "MISTRAL_API_KEY" => "test-key"))
      provider = provider_of(agent_class)

      expect(provider).to be_a(RAAF::Models::FallbackProvider)
      expect(provider.routes.map { |route| [route.provider.class, route.model] }).to eq(
        [[RAAF::Models::HetznerProvider, nil], [RAAF::Models::MistralProvider, "zai-glm-5-3-flash"]]
      )
    end

    it "runs on the provider alone when the fallback has no key on this machine" do
      stub_const("ENV", ENV.to_h.merge("HETZNER_INFERENCE_TOKEN" => "test-token").except("MISTRAL_API_KEY"))

      expect(provider_of(agent_class)).to be_a(RAAF::Models::HetznerProvider)
    end

    it "keeps the fallback, under its own model id, when the provider itself cannot be built" do
      stub_const("ENV", ENV.to_h.merge("MISTRAL_API_KEY" => "test-key").except("HETZNER_INFERENCE_TOKEN"))
      provider = provider_of(agent_class)

      expect(provider).to be_a(RAAF::Models::FallbackProvider)
      expect(provider.routes.map(&:model)).to eq(["zai-glm-5-3-flash"])
    end

    it "does not read the yml's fallbacks for a class that declares its own" do
      stub_const("ENV", ENV.to_h.merge("HETZNER_INFERENCE_TOKEN" => "test-token", "SCW_SECRET_KEY" => "test-key"))
      klass = agent_class { fallback provider: :scaleway, model: "glm-5.3" }

      expect(provider_of(klass).routes.last.provider).to be_a(RAAF::Models::ScalewayProvider)
      expect(provider_of(klass).routes.size).to eq(2)
    end
  end

  describe "in the class" do
    let(:yml) { {} }

    it "collects the fallbacks in the order they were declared" do
      klass = agent_class do
        fallback provider: :mistral, model: "zai-glm-5-3-flash", region: :eu
        fallback provider: "scaleway"
      end

      expect(klass.fallback).to eq(
        [{ provider: :mistral, model: "zai-glm-5-3-flash", options: { region: :eu } },
         { provider: :scaleway, model: nil, options: {} }]
      )
    end

    it "is empty for an agent that declares none" do
      expect(agent_class.fallback).to eq([])
    end
  end

  context "without a provider or fallbacks anywhere" do
    let(:yml) { { "model" => "gemini-3.8-flash" } }

    it "still finds the provider from the model id" do
      stub_const("ENV", ENV.to_h.merge("GEMINI_API_KEY" => "test-key"))

      expect(provider_of(agent_class)).to be_a(RAAF::Models::GeminiProvider)
    end
  end

  describe "the estimated cost of a run another route answered" do
    let(:yml) { {} }

    before { allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil) }

    it "is counted at the price of the model that answered, not the one the agent names" do
      usage = { input_tokens: 1_000_000, output_tokens: 0, total_tokens: 1_000_000,
                served_by: [{ provider: "OpenAI", model: "gpt-4o-mini", failover: true, turns: 1,
                              input_tokens: 1_000_000, output_tokens: 0, total_tokens: 1_000_000 }] }

      expect(agent_class.new.send(:calculate_estimated_cost, usage, "gpt-4o")).to eq(0.15)
    end
  end
end
