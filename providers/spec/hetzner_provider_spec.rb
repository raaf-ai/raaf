# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Models::HetznerProvider do
  let(:provider) { described_class.new(api_key: "test-token") }
  let(:endpoint) { "https://inference.hetzner.com/v1/chat/completions" }
  let(:messages) { [{ role: "user", content: "Hello" }] }
  let(:answer) do
    { "model" => "zai-org/GLM-5.3-Flash",
      "choices" => [{ "message" => { "role" => "assistant", "content" => "Hi" }, "finish_reason" => "stop" }],
      "usage" => { "prompt_tokens" => 10, "completion_tokens" => 4, "total_tokens" => 14,
                   "completion_tokens_details" => { "reasoning_tokens" => 2 } } }
  end

  def sent_body
    body = nil
    stub_request(:post, endpoint).with { |request| body = JSON.parse(request.body) }
                                 .to_return(status: 200, body: answer.to_json)
    yield
    body
  end

  describe "#initialize" do
    it "reads the token from HETZNER_INFERENCE_TOKEN" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("HETZNER_INFERENCE_TOKEN", nil).and_return("from-env")

      expect(described_class.new.instance_variable_get(:@api_key)).to eq("from-env")
    end

    it "refuses to start without a token" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("HETZNER_INFERENCE_TOKEN", nil).and_return(nil)

      expect { described_class.new }.to raise_error(RAAF::Models::AuthenticationError)
    end

    it "waits as long as the API lets a request run" do
      expect(provider.instance_variable_get(:@timeout)).to eq(300)
    end
  end

  it "is reachable through the registry as :hetzner" do
    expect(RAAF::ProviderRegistry.create(:hetzner, api_key: "test-token")).to be_a(described_class)
  end

  it "accepts any model id, because the catalogue is the host's" do
    expect { provider.validate_model("some/New-Model") }.not_to raise_error
    expect { provider.validate_model("") }.to raise_error(ArgumentError)
  end

  describe "#reasoning_effort_for" do
    it "sends low when the caller names nothing, because the model's own default is max" do
      expect(provider.reasoning_effort_for("zai-org/GLM-5.3-Flash", nil)).to eq("low")
    end

    it "keeps a level the model has" do
      expect(provider.reasoning_effort_for("zai-org/GLM-5.3", "high")).to eq("high")
    end

    it "moves a level GLM does not have to the next one it has, never silently to max", :aggregate_failures do
      expect(provider.reasoning_effort_for("zai-org/GLM-5.3-Flash", "minimal")).to eq("low")
      expect(provider.reasoning_effort_for("zai-org/GLM-5.3-Flash", :medium)).to eq("high")
      expect(provider.reasoning_effort_for("zai-org/GLM-5.3-Flash", "xhigh")).to eq("max")
    end

    it "passes every level on to Kolibri, which has them all" do
      expect(provider.reasoning_effort_for("Aleph-Alpha/Kolibri-1", "none")).to eq("none")
    end

    it "leaves the level alone for a model it does not know" do
      expect(provider.reasoning_effort_for("some/New-Model", "medium")).to eq("medium")
    end

    it "uses the default given at construction" do
      thorough = described_class.new(api_key: "test-token", reasoning_effort: :high)

      expect(thorough.reasoning_effort_for("zai-org/GLM-5.3-Flash", nil)).to eq("high")
    end
  end

  describe "#chat_completion" do
    it "always sends a reasoning effort" do
      body = sent_body { provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3-Flash") }

      expect(body).to include("model" => "zai-org/GLM-5.3-Flash", "reasoning_effort" => "low")
    end

    it "takes the effort from the agent's thinking level" do
      body = sent_body do
        provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3-Flash", thinking_level: "medium")
      end

      expect(body["reasoning_effort"]).to eq("high")
    end

    it "prefers the agent's reasoning effort over its thinking level" do
      body = sent_body do
        provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3", thinking_level: "low",
                                 reasoning: { reasoning_effort: "max" })
      end

      expect(body["reasoning_effort"]).to eq("max")
    end

    it "forwards the seed, the temperature and the response format", :aggregate_failures do
      format = { type: "json_schema", json_schema: { name: "answer", strict: true, schema: { type: "object" } } }
      body = sent_body do
        provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3-Flash", seed: 1430,
                                 temperature: 0.1, response_format: format)
      end

      expect(body).to include("seed" => 1430, "temperature" => 0.1)
      expect(body.dig("response_format", "json_schema", "name")).to eq("answer")
    end

    it "authenticates with the token as a bearer" do
      stub_request(:post, endpoint).to_return(status: 200, body: answer.to_json)

      provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3-Flash")

      expect(WebMock).to have_requested(:post, endpoint).with(headers: { "Authorization" => "Bearer test-token" })
    end

    it "reports the tokens, with the reasoning among the output" do
      stub_request(:post, endpoint).to_return(status: 200, body: answer.to_json)

      usage = provider.chat_completion(messages: messages, model: "zai-org/GLM-5.3-Flash")["usage"]

      expect(usage).to include(input_tokens: 10, output_tokens: 4)
    end
  end

  describe "errors" do
    before { provider.configure_retry(max_attempts: 1) if provider.respond_to?(:configure_retry) }

    it "says the spending cap is reached, which waiting does not cure" do
      stub_request(:post, endpoint).to_return(status: 429, body: "ResourceExhausted - token limit exceeded")

      expect { provider.send(:make_request, { model: "m", messages: messages }) }
        .to raise_error(RAAF::Models::APIError, /spending cap/)
    end

    it "treats the rate limit as a rate limit" do
      stub_request(:post, endpoint).to_return(status: 429, body: "ResourceExhausted - rate limit exceeded",
                                              headers: { "Retry-After" => "7" })

      expect { provider.send(:make_request, { model: "m", messages: messages }) }
        .to raise_error(RAAF::Models::RateLimitError, /7/)
    end

    it "names the 300 second limit on a 504" do
      stub_request(:post, endpoint).to_return(status: 504, body: "")

      expect { provider.send(:make_request, { model: "m", messages: messages }) }
        .to raise_error(RAAF::Models::APIError, /300 seconds/)
    end
  end
end
