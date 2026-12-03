# frozen_string_literal: true

require "spec_helper"

# Stand-ins for the providers in raaf-providers, which this gem does not load.
module SpanReplayerSpec
  # A provider that keeps what it was built with and what it was asked.
  Gateway = Class.new do
    attr_reader :options, :requests

    def initialize(**options)
      @options = options
      @requests = []
    end

    def responses_completion(**params)
      @requests << params
      { "choices" => [{ "message" => { "content" => '{"score":80}' } }],
        "usage" => { "input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15 } }
    end
  end

  # The same for a provider with regions, as Mistral has.
  Regional = Class.new(Gateway) do
    def initialize(region: nil, **options)
      super
    end
  end
end

RSpec.describe RAAF::Eval::SpanReplayer do
  let(:span) do
    instance_double(
      "RAAF::Rails::Tracing::SpanRecord",
      span_id: "span_abc123",
      span_attributes: attributes
    )
  end

  let(:replayer) { described_class.new(span) }

  describe "#original_messages" do
    context "when the span records the answer the agent produced" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.conversation_messages" => JSON.generate([
                                                           { role: "system", content: "Score the prospect" },
                                                           { role: "user", content: "<input_data>...</input_data>" },
                                                           { role: "assistant", content: '{"score":80}' }
                                                         ])
        }
      end

      it "stops at the last user turn so the model answers again instead of continuing" do
        expect(replayer.original_messages).to eq([
                                                   { role: "system", content: "Score the prospect" },
                                                   { role: "user", content: "<input_data>...</input_data>" }
                                                 ])
      end
    end

    context "when the recorded answer is a structured content array" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.conversation_messages" => JSON.generate([
                                                           { role: "user", content: "Score it" },
                                                           { role: "assistant",
                                                             content: [{ type: "text", text: '{"score":80}' }] }
                                                         ])
        }
      end

      it "drops it rather than sending a content object where a string belongs" do
        expect(replayer.original_messages).to eq([{ role: "user", content: "Score it" }])
      end
    end

    context "when assistant and tool turns sit before the last user turn" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.conversation_messages" => JSON.generate([
                                                           { role: "user", content: "First question" },
                                                           { role: "assistant", content: "First answer" },
                                                           { role: "user", content: "Second question" }
                                                         ])
        }
      end

      it "keeps them, because they are part of the prompt" do
        expect(replayer.original_messages.map { |msg| msg[:role] }).to eq(%w[user assistant user])
      end
    end

    context "when no user turn was recorded" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.conversation_messages" => JSON.generate([{ role: "system", content: "Score the prospect" }])
        }
      end

      it "leaves the conversation alone" do
        expect(replayer.original_messages).to eq([{ role: "system", content: "Score the prospect" }])
      end
    end
  end

  describe "#replayable?" do
    let(:attributes) do
      {
        "agent.model" => "gemini-2.5-flash",
        "agent.conversation_messages" => JSON.generate([
                                                         { role: "user", content: "Score it" },
                                                         { role: "assistant", content: '{"score":80}' }
                                                       ])
      }
    end

    it "stays replayable once the recorded answer is dropped" do
      expect(replayer).to be_replayable
    end
  end

  describe "model settings" do
    subject(:settings) { replayer.send(:extract_model_settings) }

    context "when the agent ran at temperature zero" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.temperature" => 0,
          "agent.top_p" => "N/A",
          "agent.max_tokens" => "N/A"
        }
      end

      # The bug this pins: temperature 0 was coerced to 0.0 and then dropped
      # by a blanket "reject every zero" rule, so the replay ran at the
      # provider default and every rerun consistency check read the agent as
      # disagreeing with itself on identical input.
      it "keeps the zero, because it is a setting rather than an absent value" do
        expect(settings).to include(temperature: 0.0)
      end

      it "drops the settings recorded as N/A rather than coercing them to zero" do
        expect(settings.keys).not_to include(:top_p, :max_tokens)
      end
    end

    context "when the settings carry ordinary numbers" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.temperature" => "0.7",
          "agent.top_p" => 0.95,
          "agent.max_tokens" => "2048"
        }
      end

      it "reads them whether they were recorded as strings or numbers" do
        expect(settings).to include(temperature: 0.7, top_p: 0.95, max_tokens: 2048)
      end
    end

    context "when a token budget of zero was recorded" do
      let(:attributes) do
        { "agent.model" => "gemini-2.5-flash", "agent.max_tokens" => 0 }
      end

      it "drops it, since zero is not a budget" do
        expect(settings).not_to have_key(:max_tokens)
      end
    end

    context "when model_settings_json carries settings of its own" do
      let(:attributes) do
        {
          "agent.model" => "gemini-2.5-flash",
          "agent.model_settings_json" => JSON.generate(temperature: 0.9, top_p: 0.5),
          "agent.temperature" => 0,
          "agent.top_p" => "N/A"
        }
      end

      it "lets a recorded number override it and leaves the rest alone" do
        expect(settings).to include(temperature: 0.0, top_p: 0.5)
      end
    end

    # The collector used to write the inspect string of a ModelSettings
    # object. It parses as a JSON string, and calling transform_keys on it
    # failed every replay of an agent that sets a seed or a thinking level.
    context "when model_settings_json holds the inspect string of a settings object" do
      let(:attributes) do
        {
          "agent.model" => "gemini-3.8-flash",
          "agent.model_settings_json" => JSON.generate("#<RAAF::ModelSettings:0x00007f58c97fba60>"),
          "agent.temperature" => 0
        }
      end

      it "falls back to the recorded numbers instead of raising" do
        expect(settings).to eq(temperature: 0.0)
      end
    end
  end

  describe "request parameters" do
    subject(:params) do
      replayer.send(:build_request_params,
                    messages: [{ role: "user", content: "Score the prospect" }],
                    model: "gemini-3.8-flash",
                    settings: replayer.send(:extract_model_settings),
                    response_format: nil)
    end

    context "when the agent ran with a seed and a thinking level" do
      let(:attributes) do
        {
          "agent.model" => "gemini-3.8-flash",
          "agent.model_settings_json" => JSON.generate(seed: 1430, thinking_level: "low")
        }
      end

      it "replays with both, so the rerun asks the same question" do
        expect(params).to include(seed: 1430, thinking_level: "low")
      end
    end

    context "when the agent ran without them" do
      let(:attributes) { { "agent.model" => "gemini-3.8-flash", "agent.model_settings_json" => "{}" } }

      it "sends neither" do
        expect(params.keys).to contain_exactly(:messages, :model)
      end
    end
  end

  describe "the provider a replay runs on" do
    let(:built) { [] }

    before do
      { "HetznerProvider" => SpanReplayerSpec::Gateway, "MistralProvider" => SpanReplayerSpec::Regional,
        "GeminiProvider" => SpanReplayerSpec::Gateway }.each { |name, stand_in| stub_const("RAAF::Models::#{name}", stand_in) }
      allow(RAAF::ProviderRegistry).to receive(:create).and_wrap_original do |original, *args, **options|
        original.call(*args, **options).tap { |provider| built << provider }
      end
      allow(RAAF::Models::ResponsesProvider).to receive(:new).and_raise("the replay went to OpenAI")
    end

    def replayer_for(model, served = {}, **attributes)
      attributes = { "agent.name" => "ProspectScorer", "agent.model" => model,
                     "agent.conversation_messages" => JSON.generate([{ role: "user", content: "Score" }]) }
                   .merge(attributes)
      span = instance_double("RAAF::Rails::Tracing::SpanRecord", span_id: "span_abc123",
                                                                 span_attributes: attributes, **served)
      described_class.new(span)
    end

    def hetzner = { served_provider: "Hetzner", served_model: "zai-org/GLM-5.3-Flash", served_region: nil }
    def mistral_eu = { served_provider: "Mistral", served_model: "zai-glm-5-3-flash", served_region: "eu" }

    it "replays at Hetzner when Hetzner answered the original call", :aggregate_failures do
      result = replayer_for("zai-org/GLM-5.3-Flash", hetzner).replay

      expect(result).to include(success: true, provider: :hetzner, model: "zai-org/GLM-5.3-Flash")
      expect(built.last.requests.last[:model]).to eq("zai-org/GLM-5.3-Flash")
    end

    it "replays at Mistral EU, under Mistral's model id, when the call failed over there", :aggregate_failures do
      result = replayer_for("zai-org/GLM-5.3-Flash", mistral_eu).replay

      expect(result).to include(success: true, provider: :mistral, region: "eu", model: "zai-glm-5-3-flash")
      expect(built.last.options).to include(region: :eu)
      expect(built.last.requests.last[:model]).to eq("zai-glm-5-3-flash")
    end

    it "keeps the served route when the model override names the model the agent asked for" do
      expect(replayer_for("zai-org/GLM-5.3-Flash", mistral_eu).replay(model: "zai-org/GLM-5.3-Flash"))
        .to include(success: true, provider: :mistral, model: "zai-glm-5-3-flash")
    end

    it "reads the route from the attributes of a span without the columns, at Mistral's default region",
       :aggregate_failures do
      replayer = replayer_for("zai-org/GLM-5.3-Flash", {}, "served_by.provider" => "mistral",
                                                           "served_by.model" => "zai-glm-5-3-flash")

      expect(replayer.replay).to include(success: true, provider: :mistral, model: "zai-glm-5-3-flash", region: nil)
      expect(built.last.options).to eq(region: nil)
    end

    it "replays on the provider the agent configures when the span names none" do
      stub_const("RAAF::DSL::Config", Class.new { def self.provider_for(_agent_name) = :hetzner })

      expect(replayer_for("zai-org/GLM-5.3-Flash").replay)
        .to include(success: true, provider: :hetzner, model: "zai-org/GLM-5.3-Flash")
    end

    it "replays a Gemini model at Gemini, as before" do
      expect(replayer_for("gemini-3.8-flash").replay).to include(success: true, provider: :gemini)
    end

    it "fails for a model no provider is known for, instead of sending it to OpenAI", :aggregate_failures do
      result = replayer_for("zai-org/GLM-5.3-Flash").replay

      expect(result).to include(success: false, error_class: "ArgumentError")
      expect(result[:error]).to include('no provider is known for model "zai-org/GLM-5.3-Flash"')
      expect(RAAF::ProviderRegistry).not_to have_received(:create)
    end

    it "goes where an overriding model is served, not where the recorded one was" do
      expect(replayer_for("zai-org/GLM-5.3-Flash", hetzner).replay(model: "gemini-3.8-flash"))
        .to include(success: true, provider: :gemini)
    end

    it "uses an explicit provider name over the route on the span" do
      expect(replayer_for("zai-org/GLM-5.3-Flash", mistral_eu).replay(provider: "hetzner"))
        .to include(success: true, provider: :hetzner, model: "zai-org/GLM-5.3-Flash")
    end

    it "uses a provider instance as given", :aggregate_failures do
      instance = SpanReplayerSpec::Gateway.new

      expect(replayer_for("zai-org/GLM-5.3-Flash", mistral_eu).replay(provider: instance)).to include(success: true)
      expect(instance.requests.size).to eq(1)
    end

    it "fails for a provider name the registry does not know" do
      expect(replayer_for("zai-org/GLM-5.3-Flash").replay(provider: :nowhere))
        .to include(success: false, error_class: "ArgumentError")
    end
  end
end
