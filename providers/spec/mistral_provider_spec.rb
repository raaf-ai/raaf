# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Models::MistralProvider do
  let(:provider) { described_class.new(api_key: "test-key") }
  let(:endpoint) { "https://api.eu.mistral.ai/v1/chat/completions" }
  let(:messages) { [{ role: "user", content: "Hello" }] }
  let(:answer) do
    { "model" => "zai-glm-5-3-flash",
      "choices" => [{ "message" => { "role" => "assistant", "content" => "Hi" }, "finish_reason" => "stop" }],
      "usage" => { "prompt_tokens" => 10, "completion_tokens" => 4, "total_tokens" => 14 } }
  end

  def sent_body(url = endpoint)
    body = nil
    stub_request(:post, url).with { |request| body = JSON.parse(request.body) }
                            .to_return(status: 200, body: answer.to_json)
    yield
    body
  end

  describe "region" do
    it "uses the EU endpoint unless told otherwise" do
      expect(provider.instance_variable_get(:@api_base)).to eq("https://api.eu.mistral.ai/v1")
    end

    it "uses the endpoint of the region asked for" do
      global = described_class.new(api_key: "test-key", region: :global)

      expect(global.instance_variable_get(:@api_base)).to eq("https://api.mistral.ai/v1")
    end

    it "lets an explicit base URL win over the region" do
      custom = described_class.new(api_key: "test-key", region: :us, api_base: "https://proxy.example/v1")

      expect(custom.instance_variable_get(:@api_base)).to eq("https://proxy.example/v1")
    end

    it "says which region it is on, because the region decides the price" do
      expect(provider.provider_region).to eq("eu")
      expect(described_class.new(api_key: "test-key", region: :global).provider_region).to eq("global")
      expect(described_class.new(api_key: "test-key", api_base: "https://proxy.example/v1").provider_region).to be_nil
    end

    it "refuses a region Mistral does not have" do
      expect { described_class.new(api_key: "test-key", region: :asia) }
        .to raise_error(ArgumentError, /Unknown Mistral region: asia/)
    end
  end

  it "reads the key from MISTRAL_API_KEY" do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("MISTRAL_API_KEY", nil).and_return("from-env")

    expect(described_class.new.instance_variable_get(:@api_key)).to eq("from-env")
  end

  it "is reachable through the registry as :mistral" do
    expect(RAAF::ProviderRegistry.create(:mistral, api_key: "test-key")).to be_a(described_class)
  end

  it "accepts any model id, because the catalogue is Mistral's" do
    expect { provider.validate_model("some-new-model") }.not_to raise_error
    expect { provider.validate_model("") }.to raise_error(ArgumentError)
  end

  it "sends the seed as random_seed" do
    body = sent_body { provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash", seed: 7) }

    expect(body).to include("random_seed" => 7)
    expect(body).not_to have_key("seed")
  end

  describe "reasoning effort" do
    it "sends low for GLM when the caller names none" do
      body = sent_body { provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash") }

      expect(body["reasoning_effort"]).to eq("low")
    end

    it "moves a level GLM does not have to the nearest one that is not weaker" do
      body = sent_body do
        provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash", thinking_level: "medium")
      end

      expect(body["reasoning_effort"]).to eq("high")
    end

    it "sends none for a model that does not reason" do
      body = sent_body do
        provider.chat_completion(messages: messages, model: "mistral-small-latest", thinking_level: "low")
      end

      expect(body).not_to have_key("reasoning_effort")
    end
  end

  describe "an answer in parts" do
    let(:answer_in_parts) do
      answer.merge("choices" => [{
                     "message" => { "role" => "assistant", "content" => [
                       { "type" => "thinking", "thinking" => [{ "type" => "text", "text" => "Let me think." }] },
                       { "type" => "text", "text" => '{"verdict":' },
                       { "type" => "text", "text" => '"yes"}' }
                     ] },
                     "finish_reason" => "stop"
                   }])
    end

    it "keeps the answer and drops the reasoning" do
      stub_request(:post, endpoint).to_return(status: 200, body: answer_in_parts.to_json)
      result = provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash")

      expect(result.dig("choices", 0, "message", "content")).to eq('{"verdict":"yes"}')
    end
  end

  it "streams the answer and leaves the reasoning parts out" do
    events = [
      { "choices" => [{ "delta" => { "content" => [{ "type" => "thinking",
                                                     "thinking" => [{ "type" => "text", "text" => "Hm." }] }] } }] },
      { "choices" => [{ "delta" => { "content" => [{ "type" => "thinking", "thinking" => [] },
                                                   { "type" => "text", "text" => "Hel" }] } }] },
      { "choices" => [{ "delta" => { "content" => "lo" } }] }
    ]
    stream = "#{events.map { |event| "data: #{event.to_json}" }.join("\n")}\ndata: [DONE]\n"
    stub_request(:post, endpoint).to_return(status: 200, body: stream)

    chunks = []
    provider.stream_completion(messages: messages, model: "zai-glm-5-3-flash") do |chunk|
      chunks << chunk[:content] if chunk[:type] == "content"
    end

    expect(chunks).to eq(%w[Hel lo])
  end

  describe "errors" do
    before { provider.configure_retry(max_attempts: 1) }

    it "reports a request Mistral cannot read" do
      stub_request(:post, endpoint).to_return(status: 422, body: '{"detail":"random_seed must be an integer"}')

      expect { provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash") }
        .to raise_error(RAAF::Models::APIError, /random_seed must be an integer/)
    end

    # The bodies and the header below are what api.eu.mistral.ai answered on
    # 2026-12-02 to a key whose plan has neither GLM nor any chat allowance.
    it "reports a model outside the subscription tier as a quota, so a fallback skips the route for a while" do
      stub_request(:post, endpoint).to_return(
        status: 403,
        body: '{"object":"error","message":"This model is not available in your subscription tier",' \
              '"type":"tier_not_allowed","param":null,"code":"1910","raw_status_code":403}'
      )

      expect { provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash") }
        .to raise_error(RAAF::Models::QuotaExceededError, /not available in your subscription tier/)
    end

    it "reports a key with no request allowance at all as a quota, not as a rate limit to wait out" do
      stub_request(:post, endpoint).to_return(
        status: 429, headers: { "x-ratelimit-limit-req-minute" => "0", "x-ratelimit-remaining-req-minute" => "0" },
        body: '{"object":"error","message":"Rate limit exceeded","type":"rate_limited","code":"1300"}'
      )

      expect { provider.chat_completion(messages: messages, model: "mistral-small-latest") }
        .to raise_error(RAAF::Models::QuotaExceededError, /no request allowance/)
    end

    it "reports the message of a refused request, not the whole body" do
      stub_request(:post, endpoint).to_return(
        status: 400,
        body: '{"object":"error","message":"Invalid model: zai-glm-9","type":"invalid_model","code":"1500"}'
      )

      expect { provider.chat_completion(messages: messages, model: "zai-glm-9") }
        .to raise_error(RAAF::Models::APIError, /Mistral API error: Invalid model: zai-glm-9\z/)
    end

    it "reports a rate limit as one" do
      stub_request(:post, endpoint).to_return(status: 429, body: "{}")

      expect { provider.chat_completion(messages: messages, model: "zai-glm-5-3-flash") }
        .to raise_error(RAAF::Models::RateLimitError)
    end
  end
end
