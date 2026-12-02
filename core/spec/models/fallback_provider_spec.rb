# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Models::FallbackProvider do
  # A provider that answers, or raises what it is told to.
  let(:provider_class) do
    Class.new(RAAF::Models::ModelInterface) do
      attr_reader :calls
      attr_accessor :http_timeout

      def initialize(name, failure: nil)
        @name = name
        @failure = failure
        @calls = []
        super()
      end

      def provider_name = @name

      def supported_models = ["model-at-#{@name.downcase}"]

      def perform_chat_completion(messages:, model:, **_kwargs)
        @calls << model
        raise @failure if @failure

        { "model" => model, "choices" => [{ "message" => { "role" => "assistant", "content" => "from #{@name}" } }] }
      end

      def perform_stream_completion(messages:, model:, tools: nil)
        @calls << model
        yield({ type: "content", content: "a" }) if @name == "Halfway"
        raise @failure if @failure

        yield({ type: "content", content: "from #{@name}" })
      end
    end
  end

  let(:messages) { [{ role: "user", content: "Hello" }] }
  let(:secondary) { provider_class.new("Second") }

  def failing(error)
    provider_class.new("First", failure: error).tap { |provider| provider.configure_retry(base_delay: 0, max_delay: 0) }
  end

  def fallback_over(primary, **options)
    described_class.new(
      routes: [{ provider: primary, model: "model-one" }, { provider: secondary, model: "model-two" }], **options
    )
  end

  before { described_class.reset_cooldowns! }
  after { described_class.on_failover = nil }

  it "refuses to start without a route" do
    expect { described_class.new(routes: []) }.to raise_error(ArgumentError, /at least one route/)
  end

  it "answers from the first route when that works" do
    primary = provider_class.new("First")
    answer = fallback_over(primary).chat_completion(messages: messages, model: "asked")

    expect(answer.dig("choices", 0, "message", "content")).to eq("from First")
    expect(answer["served_by"]).to eq("provider" => "First", "model" => "model-one", "failover" => false)
    expect(secondary.calls).to be_empty
  end

  it "sends the caller's model id to a route that names none" do
    primary = provider_class.new("First")
    described_class.new(routes: [{ provider: primary }]).chat_completion(messages: messages, model: "asked")

    expect(primary.calls).to eq(["asked"])
  end

  {
    "a rate limit" => RAAF::Models::RateLimitError.new("Rate limit exceeded"),
    "a server error" => RAAF::Models::ServerError.new("Server error: 500"),
    "a rejected key" => RAAF::Models::AuthenticationError.new("Invalid API key"),
    "a spent budget" => RAAF::Models::QuotaExceededError.new("spending cap reached"),
    "a refused request" => RAAF::Models::APIError.new("API error: unknown field"),
    "a timeout" => Net::ReadTimeout.new,
    "a refused connection" => Errno::ECONNREFUSED.new
  }.each do |description, error|
    it "hands the request to the next route on #{description}, under that route's model id" do
      answer = fallback_over(failing(error)).chat_completion(messages: messages, model: "asked")

      expect(answer["served_by"]).to eq("provider" => "Second", "model" => "model-two", "failover" => true)
      expect(secondary.calls).to eq(["model-two"])
    end
  end

  it "does not move on for an error in the caller's own code" do
    primary = failing(ArgumentError.new("Model id is required"))

    expect { fallback_over(primary).chat_completion(messages: messages, model: "asked") }
      .to raise_error(ArgumentError)
    expect(secondary.calls).to be_empty
  end

  it "raises the last error when every route fails" do
    secondary_failing = provider_class.new("Second", failure: RAAF::Models::ServerError.new("second is down"))
    provider = described_class.new(
      routes: [{ provider: failing(RAAF::Models::ServerError.new("first is down")) }, { provider: secondary_failing }]
    )
    secondary_failing.configure_retry(max_attempts: 1)

    expect { provider.chat_completion(messages: messages, model: "asked") }
      .to raise_error(RAAF::Models::ServerError, "second is down")
  end

  it "holds every route but the last to the given number of tries" do
    primary = failing(RAAF::Models::RateLimitError.new("Rate limit exceeded"))
    fallback_over(primary, attempts: 2).chat_completion(messages: messages, model: "asked")

    expect(primary.calls.size).to eq(2)
    expect(secondary.retry_config[:max_attempts]).to eq(RAAF::RetryHandler::DEFAULT_MAX_ATTEMPTS)
  end

  it "fails over on the Responses path too" do
    answer = fallback_over(failing(RAAF::Models::ServerError.new("down")))
             .responses_completion(messages: messages, model: "asked")

    expect(answer[:output] || answer["output"]).to be_present
    expect(answer[:served_by] || answer["served_by"]).to include("provider" => "Second", "failover" => true)
  end

  describe "cooling down" do
    it "skips a route that failed, for every FallbackProvider in the process" do
      primary = failing(RAAF::Models::RateLimitError.new("Rate limit exceeded"))
      fallback_over(primary).chat_completion(messages: messages, model: "asked")
      tries_so_far = primary.calls.size

      fallback_over(primary).chat_completion(messages: messages, model: "asked")

      expect(primary.calls.size).to eq(tries_so_far)
      expect(secondary.calls.size).to eq(2)
    end

    it "does not skip a route for a request it refused" do
      primary = failing(RAAF::Models::APIError.new("API error: unknown field"))
      2.times { fallback_over(primary).chat_completion(messages: messages, model: "asked") }

      expect(primary.calls.size).to eq(2)
    end

    it "tries every route again when all are cooling down" do
      primary = provider_class.new("First")
      described_class.cool_down("#{primary.class.name}|model-one", 60)
      described_class.cool_down("#{secondary.class.name}|model-two", 60)

      answer = fallback_over(primary).chat_completion(messages: messages, model: "asked")

      expect(answer["served_by"]["provider"]).to eq("First")
    end

    it "keeps the cooldowns of two endpoints of one provider apart" do
      regional = Class.new(provider_class) do
        def initialize(name, api_base:, failure: nil)
          super(name, failure: failure)
          @api_base = api_base
        end
      end
      eu = regional.new("EU", api_base: "https://api.eu.example/v1",
                              failure: RAAF::Models::RateLimitError.new("Rate limit exceeded"))
      eu.configure_retry(base_delay: 0, max_delay: 0)
      global = regional.new("Global", api_base: "https://api.example/v1")
      routes = [{ provider: eu, model: "same-model" }, { provider: global, model: "same-model" }]

      described_class.new(routes: routes).chat_completion(messages: messages, model: "asked")
      answer = described_class.new(routes: routes.reverse).chat_completion(messages: messages, model: "asked")

      expect(answer["served_by"]).to include("provider" => "Global", "failover" => false)
      expect(described_class.cooling_down?(described_class::Route.new(provider: global, model: "same-model").key))
        .to be(false)
      expect(described_class.cooling_down?(described_class::Route.new(provider: eu, model: "same-model").key))
        .to be(true)
    end

    it "keeps one cooldown for two providers of one class on the same endpoint" do
      one = provider_class.new("One")
      other = provider_class.new("Other")

      expect(described_class::Route.new(provider: one, model: "m").key)
        .to eq(described_class::Route.new(provider: other, model: "m").key)
    end

    it "keeps no cooldown when the cooldown is zero" do
      primary = failing(RAAF::Models::RateLimitError.new("Rate limit exceeded"))
      2.times { fallback_over(primary, cooldown: 0, attempts: 1).chat_completion(messages: messages, model: "asked") }

      expect(primary.calls.size).to eq(2)
    end
  end

  it "tells on_failover which route was given up on and which comes next" do
    events = []
    described_class.on_failover = ->(event) { events << event }
    error = RAAF::Models::ServerError.new("down")

    fallback_over(failing(error)).chat_completion(messages: messages, model: "asked")

    expect(events).to contain_exactly(
      hash_including(from: "First/model-one", to: "Second/model-two", error: error, model: "asked")
    )
  end

  it "answers even when on_failover raises" do
    described_class.on_failover = ->(_event) { raise "broken hook" }

    answer = fallback_over(failing(RAAF::Models::ServerError.new("down")))
             .chat_completion(messages: messages, model: "asked")

    expect(answer["served_by"]["provider"]).to eq("Second")
  end

  describe "#stream_completion" do
    it "streams from the next route when the first never started" do
      chunks = []
      fallback_over(failing(RAAF::Models::ServerError.new("down")))
        .stream_completion(messages: messages, model: "asked") { |chunk| chunks << chunk[:content] }

      expect(chunks).to eq(["from Second"])
    end

    it "does not hand over a stream that had already begun" do
      halfway = provider_class.new("Halfway", failure: RAAF::Models::ServerError.new("cut off"))
      halfway.configure_retry(max_attempts: 1)
      provider = described_class.new(routes: [{ provider: halfway }, { provider: secondary }], attempts: nil)

      expect { provider.stream_completion(messages: messages, model: "asked") { |_chunk| nil } }
        .to raise_error(RAAF::Models::ServerError, "cut off")
      expect(secondary.calls).to be_empty
    end
  end

  it "describes itself by its routes" do
    provider = fallback_over(provider_class.new("First"))

    expect(provider.provider_name).to eq("First > Second")
    expect(provider.supported_models).to eq(%w[model-one model-two])
  end

  it "passes the runner's timeout to every route" do
    primary = provider_class.new("First")
    fallback_over(primary).http_timeout = 45

    expect([primary.http_timeout, secondary.http_timeout]).to eq([45, 45])
  end

  it "says which region answered, for a provider that has one" do
    regional = provider_class.new("Second")
    regional.define_singleton_method(:provider_region) { "eu" }
    fallback = described_class.new(routes: [{ provider: regional, model: "model-two" }])

    answer = fallback.chat_completion(messages: messages, model: "model")

    expect(answer["served_by"]).to eq("provider" => "Second", "model" => "model-two", "failover" => false,
                                      "region" => "eu")
  end
end
