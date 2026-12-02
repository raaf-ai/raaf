# frozen_string_literal: true

require "spec_helper"

# Pricing lives in raaf-core and logs through RAAF.logger, which the core entry
# point defines — so load the gem rather than the one file.
require "raaf-core"
require_relative "../../lib/raaf/tracing/span_usage"

RSpec.describe RAAF::Tracing::SpanUsage do
  # A span record stands in for either persisted model: what the module needs
  # is the four native columns and an attributes payload.
  def span(attributes: {}, **columns)
    Struct.new(:span_attributes, :input_tokens, :output_tokens, :total_tokens, :agent_model)
          .new(attributes,
               columns[:input_tokens],
               columns[:output_tokens],
               columns[:total_tokens],
               columns[:agent_model])
  end

  describe ".from_attributes" do
    it "reads the top-level keys an agent span emits" do
      usage = described_class.from_attributes(
        "agent.model" => "gemini-2.5-flash",
        "input_tokens" => 488,
        "output_tokens" => 70,
        "total_tokens" => 941
      )

      expect(usage).to eq(input: 488, output: 70, total: 941, model: "gemini-2.5-flash")
    end

    it "reads the llm.usage.* keys in the input/output vocabulary" do
      usage = described_class.from_attributes(
        "llm.request.model" => "gpt-4o",
        "llm.usage.input_tokens" => 100,
        "llm.usage.output_tokens" => 40,
        "llm.usage.total_tokens" => 140
      )

      expect(usage).to eq(input: 100, output: 40, total: 140, model: "gpt-4o")
    end

    it "reads the llm.usage.* keys in the prompt/completion vocabulary" do
      usage = described_class.from_attributes(
        "llm.request.model" => "gpt-4o",
        "llm.usage.prompt_tokens" => 10,
        "llm.usage.completion_tokens" => 20
      )

      expect(usage).to eq(input: 10, output: 20, total: nil, model: "gpt-4o")
    end

    it "reads the stringified llm.tokens.* keys LLMCollector emits" do
      usage = described_class.from_attributes(
        "llm.model" => "gpt-4o",
        "llm.tokens.input" => "1250",
        "llm.tokens.output" => "342",
        "llm.tokens.total" => "1592"
      )

      expect(usage).to eq(input: 1250, output: 342, total: 1592, model: "gpt-4o")
    end

    it "reads counts nested under a usage hash" do
      usage = described_class.from_attributes(
        "model" => "claude-3-haiku-20240307",
        "usage" => { "prompt_tokens" => 30, "completion_tokens" => 12 }
      )

      expect(usage).to eq(input: 30, output: 12, total: nil, model: "claude-3-haiku-20240307")
    end

    it "treats the tracer's N/A placeholders as absent rather than as data" do
      usage = described_class.from_attributes(
        "agent.model" => "N/A",
        "agent.max_tokens" => "N/A",
        "llm.tokens.input" => "N/A"
      )

      expect(usage).to eq(input: nil, output: nil, total: nil, model: nil)
    end

    it "reports nothing for a span that recorded no usage" do
      expect(described_class.from_attributes("agent.name" => "Researcher"))
        .to eq(input: nil, output: nil, total: nil, model: nil)
    end

    it "tolerates a nil payload" do
      expect(described_class.from_attributes(nil))
        .to eq(input: nil, output: nil, total: nil, model: nil)
    end
  end

  describe ".for_span" do
    it "prefers the native columns" do
      record = span(input_tokens: 10, output_tokens: 5, total_tokens: 15, agent_model: "gpt-4o",
                    attributes: { "input_tokens" => 999, "agent.model" => "gpt-3.5-turbo" })

      expect(described_class.for_span(record))
        .to eq(input: 10, output: 5, total: 15, model: "gpt-4o")
    end

    # The columns arrived after most spans were written and no backfill can be
    # assumed, so a nil column means "not copied yet", not "no tokens".
    it "falls back to the payload for a column that was never filled" do
      record = span(input_tokens: 488, output_tokens: 70, agent_model: "gemini-2.5-flash",
                    attributes: { "total_tokens" => 941 })

      expect(described_class.for_span(record))
        .to eq(input: 488, output: 70, total: 941, model: "gemini-2.5-flash")
    end
  end

  describe ".total_tokens" do
    it "prefers the reported total over input + output" do
      expect(described_class.total_tokens(input: 488, output: 70, total: 941)).to eq(941)
    end

    it "falls back to the sum when no total was reported" do
      expect(described_class.total_tokens(input: 100, output: 40, total: nil)).to eq(140)
    end

    it "is nil rather than zero when nothing was recorded" do
      expect(described_class.total_tokens(input: nil, output: nil, total: nil)).to be_nil
    end
  end

  describe ".billable_output" do
    # Gemini 2.5 charges thinking tokens at the output rate but reports them
    # only inside the total, so the gap is the sole evidence they existed.
    it "counts tokens the provider billed for but did not itemise" do
      expect(described_class.billable_output(input: 488, output: 70, total: 941)).to eq(453)
    end

    it "is the reported output when the total accounts for input and output alone" do
      expect(described_class.billable_output(input: 100, output: 40, total: 140)).to eq(40)
    end

    it "is the reported output when no total was recorded" do
      expect(described_class.billable_output(input: 100, output: 40, total: nil)).to eq(40)
    end

    # A total below input + output means the provider itemised more than it
    # totalled; trusting the gap would subtract tokens that were really billed.
    it "does not go below the reported output when the total is smaller" do
      expect(described_class.billable_output(input: 100, output: 40, total: 120)).to eq(40)
    end
  end

  describe ".cost" do
    context "with a model whose list price changes on a known date" do
      let(:usage) { { input: 1_000_000, output: 1_000_000, total: nil, model: "gemini-3.8-flash" } }

      it "prices at the given date" do
        expect(described_class.cost(usage, Date.new(2026, 12, 31))).to eq(4.5)
        expect(described_class.cost(usage, Date.new(2027, 1, 1))).to eq(9.0)
      end

      it "does not keep the old price in the pricing cache across the change" do
        allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 31))
        expect(described_class.cost(usage)).to eq(4.5)

        allow(Time).to receive(:now).and_return(Time.utc(2027, 1, 1))
        expect(described_class.cost(usage)).to eq(9.0)
      end

      it "prices a span on the day it ran" do
        timed_span = Struct.new(:span_attributes, :input_tokens, :output_tokens, :total_tokens, :agent_model,
                                :start_time)
        span = timed_span.new({}, 1_000_000, 1_000_000, nil, "gemini-3.8-flash", Time.utc(2026, 12, 15))

        allow(Time).to receive(:now).and_return(Time.utc(2027, 2, 1))

        expect(described_class.cost_for_span(span)).to eq(4.5)
      end
    end

    it "prices input and output at the model's per-million rates" do
      # gemini-2.5-flash: $0.30 in, $2.50 out per 1M tokens.
      cost = described_class.cost(input: 1_000_000, output: 1_000_000, total: nil,
                                  model: "gemini-2.5-flash")

      expect(cost).to eq(2.8)
    end

    it "charges for unitemised tokens at the output rate" do
      priced = described_class.cost(input: 488, output: 70, total: 941, model: "gemini-2.5-flash")
      ignoring_the_total = described_class.cost(input: 488, output: 70, total: nil,
                                                model: "gemini-2.5-flash")

      expect(priced).to be > ignoring_the_total
      expect(priced).to eq(((488 / 1_000_000.0) * 0.30).round(6) + ((453 / 1_000_000.0) * 2.50).round(6))
    end

    # Nil, not zero: a dashboard has to be able to say "unknown" rather than
    # print $0.00 over a run that certainly cost something.
    it "is nil for a model with no pricing entry" do
      expect(described_class.cost(input: 100, output: 40, total: nil, model: "some-new-model"))
        .to be_nil
    end

    it "is nil when the span recorded no model" do
      expect(described_class.cost(input: 100, output: 40, total: nil, model: nil)).to be_nil
    end

    it "is nil when the span recorded no tokens" do
      expect(described_class.cost(input: nil, output: nil, total: nil, model: "gpt-4o")).to be_nil
    end
  end

  # A span that carries a kind, for the billing rules — which the token
  # readers above deliberately do not need.
  def billed_span(kind:, attributes: {}, **columns)
    Struct.new(:kind, :span_attributes, :input_tokens, :output_tokens, :total_tokens, :agent_model)
          .new(kind, attributes,
               columns[:input_tokens], columns[:output_tokens],
               columns[:total_tokens], columns[:agent_model])
  end

  # A span from a schema that has the fee column, which the struct above
  # deliberately lacks: a reader must work on both, because the column arrived
  # after the spans that record a fee in their payload.
  def fee_column_span(kind:, call_fee_cents:, attributes: {})
    Struct.new(:kind, :span_attributes, :call_fee_cents).new(kind, attributes, call_fee_cents)
  end

  describe ".billing_mode" do
    it "bills a model call by the token" do
      expect(described_class.billing_mode(billed_span(kind: "llm"))).to eq(:tokens)
    end

    it "bills a search by the call, however it named itself" do
      by_kind = billed_span(kind: "search")
      by_type = billed_span(kind: "component", attributes: { "component.type" => "search" })

      expect(described_class.billing_mode(by_kind)).to eq(:cost)
      expect(described_class.billing_mode(by_type)).to eq(:cost)
    end

    # A job brackets a run; the money belongs to the spans inside it, and
    # billing it as well would count the same spend twice.
    it "bills a job not at all" do
      expect(described_class.billing_mode(billed_span(kind: "job"))).to eq(:none)
    end

    # The token readers take a span with no kind at all, and used to be the
    # only callers; they must not start resolving to :none.
    it "falls back to tokens for a shape that carries no kind" do
      expect(described_class.billing_mode(span)).to eq(:tokens)
    end
  end

  describe ".fee_for_span" do
    it "reads a per-call charge in cents, whichever key recorded it" do
      %w[cost_cents search.cost_cents component.cost_cents].each do |key|
        recorded = billed_span(kind: "search", attributes: { key => 0.5 })

        expect(described_class.fee_for_span(recorded)).to be_within(1e-9).of(0.005)
      end
    end

    it "is nil for a span that recorded none" do
      expect(described_class.fee_for_span(billed_span(kind: "search"))).to be_nil
    end

    # The column is there so a window's fees can be found by an index instead
    # of by a substring search through every span's whole payload.
    it "reads the column where the schema has one" do
      recorded = fee_column_span(kind: "search", call_fee_cents: 0.5)

      expect(described_class.fee_for_span(recorded)).to be_within(1e-9).of(0.005)
    end

    # A span written before the column existed still recorded its fee, and is
    # still owed the charge.
    it "falls back to the payload where the column is empty" do
      recorded = fee_column_span(kind: "search", call_fee_cents: nil,
                                 attributes: { "cost_cents" => 0.5 })

      expect(described_class.fee_for_span(recorded)).to be_within(1e-9).of(0.005)
    end
  end

  describe ".fee_cents_from" do
    it "reads the first key that recorded a number, in cents as written" do
      expect(described_class.fee_cents_from({ "search.cost_cents" => "0.5" })).to eq(0.5)
    end

    it "prefers the plainest spelling where a payload carries more than one" do
      attributes = { "cost_cents" => 1, "search.cost_cents" => 2 }

      expect(described_class.fee_cents_from(attributes)).to eq(1)
    end

    it "is nil for a payload with no fee, so nothing is billed as free" do
      expect(described_class.fee_cents_from({ "cost_cents" => "n/a" })).to be_nil
      expect(described_class.fee_cents_from({})).to be_nil
      expect(described_class.fee_cents_from(nil)).to be_nil
    end
  end

  describe ".spend_for_span" do
    it "charges a search its recorded fee" do
      recorded = billed_span(kind: "search", attributes: { "cost_cents" => 0.5 })

      expect(described_class.spend_for_span(recorded)).to be_within(1e-9).of(0.005)
    end

    # Perplexity answers with a model rather than a price list, so the call it
    # made is what it charged for.
    it "falls back to the token cost for a search priced by a model" do
      recorded = billed_span(kind: "search",
                             attributes: { "component.type" => "search" },
                             input_tokens: 1_000_000, output_tokens: 0, agent_model: "gpt-4o")

      expect(described_class.spend_for_span(recorded)).to be > 0
    end

    it "charges a model call for its tokens" do
      recorded = billed_span(kind: "llm", input_tokens: 1_000_000, output_tokens: 0,
                             agent_model: "gpt-4o")

      expect(described_class.spend_for_span(recorded)).to eq(described_class.cost_for_span(recorded))
    end

    it "charges a job nothing, even when a child's counts landed on it" do
      recorded = billed_span(kind: "job", input_tokens: 1_000_000, agent_model: "gpt-4o")

      expect(described_class.spend_for_span(recorded)).to be_nil
    end
  end

  describe ".billed_as" do
    it "files a model call under its model" do
      recorded = billed_span(kind: "llm", agent_model: "gpt-4o", input_tokens: 10)

      expect(described_class.billed_as(recorded)).to eq("gpt-4o")
    end

    # A search has no model to group a spend breakdown by, and a row labelled
    # nothing gets dropped from one.
    it "files a search under whoever charged it" do
      named = billed_span(kind: "search", attributes: { "provider" => "scraping_bee" })
      unnamed = billed_span(kind: "component",
                            attributes: { "component.type" => "search",
                                          "component.name" => "Ai::SearchProviders::ScrapingBee" })

      expect(described_class.billed_as(named)).to eq("scraping_bee")
      expect(described_class.billed_as(unnamed)).to eq("ScrapingBee")
    end
  end

  describe ".priced?" do
    it "separates a known model from one nobody has rates for" do
      expect(described_class.priced?(model: "gpt-4o")).to be(true)
      expect(described_class.priced?(model: "some-new-model")).to be(false)
      expect(described_class.priced?(model: nil)).to be(false)
    end
  end

  describe "cached input" do
    it "reads the cache counts Anthropic reports beside the input" do
      usage = described_class.from_attributes(
        "input_tokens" => 200, "output_tokens" => 10, "total_tokens" => 210, "agent.model" => "claude-sonnet-5",
        "cache_read_input_tokens" => 9000, "cache_creation_input_tokens" => 1200
      )

      expect(usage).to include(cache_read: 9000, cache_write: 1200)
    end

    it "reads them from a nested usage hash too" do
      usage = described_class.from_attributes(
        "usage" => { "input_tokens" => 200, "output_tokens" => 10, "cache_read_input_tokens" => 9000 },
        "agent.model" => "claude-sonnet-5"
      )

      expect(usage[:cache_read]).to eq(9000)
    end

    it "costs a cache read at a tenth and a cache write at a quarter more than the input price" do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil)
      described_class.reset_pricing_cache!
      # claude-sonnet-5: 2.00 input, so 0.20 read and 2.50 write, per million.
      usage = { input: 1_000_000, output: 0, total: 1_000_000, model: "claude-sonnet-5",
                cache_read: 1_000_000, cache_write: 1_000_000 }

      expect(described_class.cost_breakdown(usage)).to include(input_cost: 4.7, total_cost: 4.7)
    end

    it "counts a span that only read from the cache as usage" do
      expect(described_class::BILLING_KEYS).to include("cache_read_input_tokens", "cache_creation_input_tokens")
    end

    it "prefers the native columns for them" do
      record = Struct.new(:span_attributes, :input_tokens, :output_tokens, :total_tokens, :agent_model,
                          :cache_read_input_tokens, :cache_creation_input_tokens)
                     .new({}, 200, 10, 210, "claude-sonnet-5", 9000, 1200)

      expect(described_class.for_span(record)).to include(cache_read: 9000, cache_write: 1200)
    end

    it "reads how much of the input came from the provider's cache" do
      usage = described_class.from_attributes("input_tokens" => 6000, "output_tokens" => 10, "total_tokens" => 6010,
                                              "cached_input_tokens" => 4000, "agent.model" => "gemini-3.8-flash")

      expect(usage[:cached]).to eq(4000)
    end

    it "reads it from a nested usage hash too" do
      usage = described_class.from_attributes(
        "usage" => { "input_tokens" => 6000, "output_tokens" => 10,
                     "input_tokens_details" => { "cached_tokens" => 4000 } },
        "model" => "gpt-4o"
      )

      expect(usage[:cached]).to eq(4000)
    end

    it "costs that part at the cache price" do
      usage = { input: 1_000_000, output: 0, total: 1_000_000, cached: 400_000, model: "gemini-3.8-flash" }

      # 600k at 0.75 + 400k at 0.075
      expect(described_class.cost(usage, Date.new(2026, 12, 1))).to eq(0.48)
    end

    it "costs a span without it as before" do
      usage = { input: 1_000_000, output: 0, total: 1_000_000, model: "gemini-3.8-flash" }

      expect(described_class.cost(usage, Date.new(2026, 12, 1))).to eq(0.75)
    end

    it "is among the keys a billing query selects" do
      expect(described_class::BILLING_KEYS).to include("cached_input_tokens")
    end
  end

  describe "a span answered by another route than the agent asked for" do
    before do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil)
      described_class.reset_pricing_cache!
    end

    let(:attributes) do
      { "agent.model" => "gpt-4o", "input_tokens" => 1_000_000, "output_tokens" => 0, "total_tokens" => 1_000_000,
        "served_by.provider" => "OpenAI", "served_by.model" => "gpt-4o-mini", "served_by.failover" => true }
    end

    it "reports the model that answered, the one that was asked for, and that it was a failover" do
      expect(described_class.from_attributes(attributes)).to include(
        model: "gpt-4o-mini", requested_model: "gpt-4o", provider: "OpenAI", failover: true
      )
    end

    it "costs the span at the price of the model that answered" do
      expect(described_class.cost(described_class.from_attributes(attributes))).to eq(0.15)
    end

    it "files the spend under the model that answered" do
      expect(described_class.billed_as(span(attributes: attributes))).to eq("gpt-4o-mini")
    end

    it "does not call a span a failover when the first route answered" do
      usage = described_class.from_attributes(attributes.merge("served_by.failover" => false))

      expect(usage).not_to have_key(:failover)
    end

    it "costs every route at its own price when more than one answered" do
      mixed = attributes.merge(
        "input_tokens" => 2_000_000, "total_tokens" => 2_000_000,
        "served_by.routes" => [
          { "provider" => "OpenAI", "model" => "gpt-4o", "failover" => false,
            "input_tokens" => 1_000_000, "output_tokens" => 0, "total_tokens" => 1_000_000 },
          { "provider" => "OpenAI", "model" => "gpt-4o-mini", "failover" => true,
            "input_tokens" => 1_000_000, "output_tokens" => 0, "total_tokens" => 1_000_000 }
        ]
      )

      # 2.50 + 0.15; the last route alone would say 0.30, the agent's model 5.00.
      expect(described_class.cost(described_class.from_attributes(mixed))).to eq(2.65)
    end

    it "has no cost when one of the routes has no price" do
      mixed = attributes.merge("served_by.routes" => [
                                 { "model" => "gpt-4o", "input_tokens" => 10, "output_tokens" => 1 },
                                 { "model" => "a-model-nobody-priced", "input_tokens" => 10, "output_tokens" => 1 }
                               ])

      expect(described_class.cost(described_class.from_attributes(mixed))).to be_nil
    end

    it "prefers the native columns" do
      record = Struct.new(:span_attributes, :input_tokens, :output_tokens, :total_tokens, :agent_model,
                          :served_provider, :served_model, :served_region, :failover, :served_routes)
                     .new({}, 1_000_000, 0, 1_000_000, "gpt-4o", "OpenAI", "gpt-4o-mini", "eu", true, nil)

      expect(described_class.for_span(record)).to include(
        model: "gpt-4o-mini", requested_model: "gpt-4o", provider: "OpenAI", region: "eu", failover: true
      )
    end

    it "asks for the keys it reads" do
      expect(described_class::BILLING_KEYS).to include(
        "served_by.provider", "served_by.model", "served_by.region", "served_by.failover", "served_by.routes"
      )
    end
  end

  describe "a price that depends on the provider and region that answered" do
    before do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil)
      described_class.reset_pricing_cache!
    end

    let(:usage) { { input: 1_000_000, output: 1_000_000, total: 2_000_000, model: "zai-glm-5-3-flash" } }

    it "costs Mistral's global endpoint at the list price" do
      expect(described_class.cost(usage.merge(provider: "Mistral", region: "global"))).to eq(0.65)
    end

    it "costs the same model at the EU price when nothing says where it ran" do
      expect(described_class.cost(usage)).to eq(0.715)
    end

    it "does not let one region's price answer for another from the cache" do
      described_class.cost(usage.merge(provider: "Mistral", region: "global"))

      expect(described_class.cost(usage.merge(provider: "Mistral", region: "eu"))).to eq(0.715)
    end
  end

  describe "a span at a host that bills in another currency" do
    before do
      allow(RAAF::Usage::PricingDataManager.instance).to receive(:get_pricing).and_return(nil)
      described_class.reset_pricing_cache!
      RAAF::Usage::ExchangeRates.set("EUR", 1.00, as_of: Date.new(2026, 6, 1))
      RAAF::Usage::ExchangeRates.set("EUR", 1.20, as_of: Date.new(2026, 9, 1))
    end

    after { RAAF::Usage::ExchangeRates.reset! }

    let(:usage) { { input: 1_000_000, output: 0, total: 1_000_000, model: "zai-org/GLM-5.3-Flash" } }

    it "is converted at the rate of the day it ran, whatever was costed before it" do
      expect(described_class.cost(usage, Time.utc(2026, 10, 15))).to eq(0.12)
      expect(described_class.cost(usage, Time.utc(2026, 6, 15))).to eq(0.10)
    end
  end
end
