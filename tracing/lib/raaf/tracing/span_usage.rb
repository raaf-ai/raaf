# frozen_string_literal: true

require "raaf/usage/cost_calculator"

module RAAF

  module Tracing

    # Reads token usage and cost off a span, whatever shape it was recorded in.
    #
    # Usage reaches the database by several routes and every one of them picks
    # its own key. Agent spans emit top-level +input_tokens+ / +output_tokens+ /
    # +total_tokens+ with the model under +agent.model+. +LLMCollector+ emits
    # +llm.tokens.*+ as strings, using the literal "N/A" for a count it did not
    # get. +LLMSpanWrapper+ emits +llm.usage.*+, in either the input/output or
    # the prompt/completion vocabulary. Payloads that came through the alert
    # engine nest the counts under a +usage+ hash. And since
    # +ActiveRecordProcessor+ started copying the counts into native columns
    # there is a faster route that covers only spans written after that change
    # shipped, or backfilled since.
    #
    # A reader that hard-codes one of those shapes reports zero for all the
    # others, which is how a dashboard ends up showing an empty token column
    # above a table of spans that every one recorded its tokens. This module is
    # the one place that knows them all, so a reader asks here instead of
    # digging into the payload itself.
    #
    # @example Reading a persisted span
    #   RAAF::Tracing::SpanUsage.for_span(span)
    #   # => { input: 2832, output: 1569, total: 5747, model: "gemini-2.5-flash" }
    #
    # @example Costing it
    #   RAAF::Tracing::SpanUsage.cost_for_span(span) # => 0.004774
    module SpanUsage

      # Model placeholders the tracer emits when a field was not set. Recorded
      # as a value rather than omitted, so they have to be rejected explicitly.
      MODEL_PLACEHOLDERS = %w[N/A n/a unknown].freeze

      # Attribute keys carrying the input token count, most specific first.
      #
      # +llm.tokens.input+ is what +LLMCollector+ emits today; the
      # +llm.usage.*+ pair comes from +LLMSpanWrapper+. Cache-read tokens are
      # deliberately absent — the provider already counts them inside input.
      # CACHED_KEYS says how many of the input tokens they were.
      #
      # +decision.tokens.*+ is what +DecisionCollector+ writes. A decision span
      # is billed by the fee it reports rather than by these, but the counts
      # still say how much state was sent, which is the figure a caller tunes.
      INPUT_KEYS = ["input_tokens", "llm.usage.input_tokens", "llm.usage.prompt_tokens",
                    "llm.tokens.input", "decision.tokens.input"].freeze

      # Attribute keys carrying the output token count, most specific first.
      OUTPUT_KEYS = ["output_tokens", "llm.usage.output_tokens", "llm.usage.completion_tokens",
                     "llm.tokens.output", "decision.tokens.output"].freeze

      # Attribute keys carrying the total token count, most specific first.
      TOTAL_KEYS = ["total_tokens", "llm.usage.total_tokens", "llm.tokens.total",
                    "decision.tokens.total"].freeze

      # Attribute keys carrying how much of the input the provider read from
      # its prompt cache. That part is inside the input count and costs less.
      CACHED_KEYS = ["cached_input_tokens", "llm.usage.cached_input_tokens"].freeze

      # Attribute keys carrying input a provider counts beside +input_tokens+
      # instead of inside it. Anthropic reports what it read from its prompt
      # cache and what it wrote there this way; neither is in the input count
      # and each has a price of its own.
      CACHE_READ_KEYS = ["cache_read_input_tokens", "llm.usage.cache_read_input_tokens"].freeze
      CACHE_WRITE_KEYS = ["cache_creation_input_tokens", "llm.usage.cache_creation_input_tokens"].freeze

      # Attribute keys carrying the model name, most specific first.
      #
      # +decision.result.model+ comes before +decision.model+ because a vendor
      # resolves an alias like +jev-latest+ to a dated build, and the build that
      # answered is the one the call was charged for.
      MODEL_KEYS = ["agent.model", "llm.request.model", "llm.model", "model",
                    "decision.result.model", "decision.model"].freeze

      # Who answered, for a span behind a FallbackProvider. +agent.model+ is
      # the model the agent asked for; these say which provider and model gave
      # the answer, which is what was billed. With turns answered by more than
      # one route, SERVED_ROUTES_KEY holds every route with its own usage and
      # the three above name the route that did the most.
      SERVED_PROVIDER_KEY = "served_by.provider"
      SERVED_MODEL_KEY = "served_by.model"
      SERVED_REGION_KEY = "served_by.region"
      SERVED_FAILOVER_KEY = "served_by.failover"
      SERVED_ROUTES_KEY = "served_by.routes"
      SERVED_KEYS = [SERVED_PROVIDER_KEY, SERVED_MODEL_KEY, SERVED_REGION_KEY,
                     SERVED_FAILOVER_KEY, SERVED_ROUTES_KEY].freeze

      # Span kinds that buy nothing themselves. A job span brackets a run; the
      # spend belongs to the spans inside it, each of which reports its own.
      UNBILLED_KINDS = %w[job].freeze

      # Spans charged per call rather than per token. `search` is the kind a
      # hand-rolled provider sets; `component.type` is what RAAF's own search
      # components record, and it is the axis the spans index already filters
      # on. `decision` is here because a decision provider reports the exact
      # fee for the call it just answered, and no token price table has an
      # entry for a decision model — pricing one off its tokens bills it as
      # free.
      PER_CALL_KINDS = %w[search decision].freeze
      PER_CALL_TYPES = %w[search].freeze

      # Where a per-call charge is recorded, in cents. Written by the component
      # that made the call rather than by the tracer, so more than one spelling
      # is in the field.
      FEE_CENT_KEYS = ["cost_cents", "search.cost_cents", "component.cost_cents",
                       "decision.cost_cents"].freeze

      # Who charged it. A flat fee means nothing without the name beside it,
      # and it is what a per-call span has instead of a model.
      PROVIDER_KEYS = ["provider", "search.provider", "decision.provider"].freeze

      # Where a component says what it is, and what it is called.
      COMPONENT_TYPE_KEY = "component.type"
      COMPONENT_NAME_KEY = "component.name"

      # Keys read from a nested +usage+ hash, by the field they resolve.
      NESTED_USAGE_KEYS = {
        input: %w[input_tokens prompt_tokens],
        output: %w[output_tokens completion_tokens],
        total: %w[total_tokens]
      }.freeze

      # Every top-level attribute key any answer in this module reads.
      #
      # A billing answer needs a handful of scalars out of a payload that also
      # carries the prompt, the messages and the model's whole reply — on a
      # production database that is ~21 kB a span, of which this is a few
      # hundred bytes. A caller that has to total a window can select down to
      # these keys and leave the rest in the database rather than materialising
      # megabytes of conversation it will not read.
      #
      # +usage+ is here as a whole object because {NESTED_USAGE_KEYS} reads
      # inside it; it is small.
      BILLING_KEYS = (INPUT_KEYS + OUTPUT_KEYS + TOTAL_KEYS + CACHED_KEYS +
                      CACHE_READ_KEYS + CACHE_WRITE_KEYS + MODEL_KEYS +
                      FEE_CENT_KEYS + PROVIDER_KEYS + SERVED_KEYS +
                      [COMPONENT_TYPE_KEY, COMPONENT_NAME_KEY, "usage"]).uniq.freeze

      class << self

        # Token usage and model recorded in a span attributes payload.
        #
        # @param attributes [Hash, nil] Span attributes, string or symbol keyed
        # @return [Hash] +{ input:, output:, total:, model: }+, nil where absent,
        #   +cached:+ when the provider read part of the input from its cache,
        #   and +cache_read:+ / +cache_write:+ when it counted cached input
        #   beside the input. For a span behind a FallbackProvider +model:+ is
        #   the model that answered, and the hash also carries +provider:+,
        #   +region:+ where there is one, +requested_model:+ when the agent
        #   asked for another, +failover: true+ when an earlier route gave up,
        #   and +routes:+ when more than one route answered.
        def from_attributes(attributes)
          served = served_from(attributes)

          {
            input: token(attributes, INPUT_KEYS, :input),
            output: token(attributes, OUTPUT_KEYS, :output),
            total: token(attributes, TOTAL_KEYS, :total),
            model: model(attributes)
          }.merge(cached_part(cached_tokens(attributes)))
            .merge(beside_part(beside_tokens(attributes, CACHE_READ_KEYS), beside_tokens(attributes, CACHE_WRITE_KEYS)))
            .then { |usage| with_served(usage, served) }
        end

        # Token usage and model for a span, preferring the native columns.
        #
        # The columns are indexed and cheap, but they were added late and no
        # backfill can be assumed, so a nil column falls through to the payload
        # rather than being reported as "no tokens". Works on a persisted record
        # or on an in-memory +Span+, which exposes the same accessors.
        #
        # @param span [#input_tokens, #span_attributes] Span or span record
        # @return [Hash] +{ input:, output:, total:, model: }+, nil where absent
        def for_span(span)
          payload = from_attributes(attributes_of(span))

          requested = clean_model(column(span, :agent_model)) || payload[:requested_model] || payload[:model]

          { input: token_column(span, :input_tokens) || payload[:input],
            output: token_column(span, :output_tokens) || payload[:output],
            total: token_column(span, :total_tokens) || payload[:total],
            model: requested }
            .merge(cache_parts_for(span, payload))
            .then { |usage| with_served(usage, served_for(span, payload)) }
        end

        # Total tokens a span consumed, however it recorded them.
        #
        # Prefers the reported total over input + output because providers that
        # bill for tokens they do not itemise only report them in the total.
        #
        # @param span [#input_tokens, #span_attributes] Span or span record
        # @return [Integer, nil] Token count, or nil when the span has no usage
        def total_tokens_for_span(span)
          total_tokens(for_span(span))
        end

        # @param usage [Hash] Result of {for_span} or {from_attributes}
        # @return [Integer, nil] Token count, or nil when the span has no usage
        def total_tokens(usage)
          return usage[:total] if usage[:total]

          # A turn answered wholly from the cache has next to no input of its
          # own, so the counts beside the input are usage too.
          summed = usage[:input].to_i + usage[:output].to_i + usage[:cache_read].to_i + usage[:cache_write].to_i
          summed.positive? ? summed : nil
        end

        # Output tokens the provider actually bills for.
        #
        # Gemini 2.5 charges thinking tokens at the output rate but reports them
        # in +thoughtsTokenCount+, outside +candidatesTokenCount+ — so the only
        # trace of them is the gap between the total and input + output. On the
        # spans in a production database that gap averages ~3,100 tokens per
        # gemini-2.5-flash call, which is more than the reported output. Costing
        # +output+ alone charges nothing for the majority of the answer.
        #
        # @param usage [Hash] Result of {for_span} or {from_attributes}
        # @return [Integer] Billable output tokens
        def billable_output(usage)
          input = usage[:input].to_i
          output = usage[:output].to_i
          total = usage[:total]

          return output unless total && total > input + output

          total - input
        end

        # Cost in USD of the usage a span recorded.
        #
        # @param span [#input_tokens, #span_attributes] Span or span record
        # @return [Float, nil] Cost, or nil with no usage or no pricing for the model
        def cost_for_span(span)
          ran_at = span.start_time if span.respond_to?(:start_time)
          cost(for_span(span), ran_at || Time.now)
        end

        # Cost in USD of a usage hash.
        #
        # @param usage [Hash] Result of {for_span} or {from_attributes}
        # @param at [Time, Date] When the usage happened, for a model whose price
        #   changes on a known date. Positional, because callers pass the usage as
        #   bare keywords and a keyword here would stop those reaching +usage+.
        # @return [Float, nil] Cost, or nil with no usage or no pricing for the model
        def cost(usage, at = Time.now)
          cost_breakdown(usage, at)&.fetch(:total_cost)
        end

        # Cost in USD of a usage hash, split into its input and output halves.
        #
        # @param usage [Hash] Result of {for_span} or {from_attributes}
        # @param at [Time, Date] When the usage happened, for a model whose price
        #   changes on a known date
        # @return [Hash, nil] +{ input_cost:, output_cost:, total_cost: }+, or
        #   nil with no usage or no pricing for the model
        def cost_breakdown(usage, at = Time.now)
          return routes_cost_breakdown(usage[:routes], at) if usage[:routes]

          model = usage[:model]
          return nil unless model
          return nil unless total_tokens(usage)

          pricing = pricing_for(model, provider: usage[:provider], region: usage[:region], at: at)
          return nil unless pricing

          input_cost = input_cost_of(usage, pricing)
          output_cost = (billable_output(usage) / 1_000_000.0) * pricing[:output].to_f

          { input_cost: input_cost.round(6),
            output_cost: output_cost.round(6),
            total_cost: (input_cost + output_cost).round(6) }
        end

        # How a span is billed.
        #
        # Cost does not arrive by one route any more than usage does. A model
        # charges per token; a search provider charges per query and reports no
        # tokens at all, so pricing it off a token count bills it as free; and a
        # job charges nothing, because it is a bracket around the spans that do.
        # A reader that assumes tokens reports the first correctly and the other
        # two as zero, which is how a cost page comes to omit an entire class of
        # spend while looking complete.
        #
        # @param span [#kind, #span_attributes] Span or span record
        # @return [Symbol] +:tokens+, +:cost+ or +:none+
        def billing_mode(span)
          kind = kind_of(span)
          return :none if UNBILLED_KINDS.include?(kind)
          return :cost if PER_CALL_KINDS.include?(kind) || per_call_component?(span)

          :tokens
        end

        # Whether a figure counted in tokens belongs beside this span at all.
        #
        # @param span [#kind, #span_attributes] Span or span record
        # @return [Boolean]
        def billed_in_tokens?(span)
          billing_mode(span) == :tokens
        end

        # The flat fee a span recorded for one call, in USD.
        #
        # Prefers the native column for the same reason the token counts do: it
        # is readable without parsing the payload, and a window's worth of fees
        # can then be found by an index rather than by a substring search
        # through every span's whole conversation. A null column falls through
        # to the payload, so a span written before the column existed still
        # reports the fee it recorded.
        #
        # @param span [#span_attributes] Span or span record
        # @return [Float, nil] Fee, or nil when none was recorded
        def fee_for_span(span)
          cents = column(span, :call_fee_cents) || first_present(span, FEE_CENT_KEYS)

          cents && (cents.to_f / 100.0)
        end

        # The flat fee recorded in an attributes payload, in cents.
        #
        # The value as written, so the column and the payload hold the same
        # number and a reader cannot tell which it came from.
        #
        # @param attributes [Hash, nil] Span attributes, string or symbol keyed
        # @return [Numeric, nil] Fee in cents, or nil when none was recorded
        def fee_cents_from(attributes)
          FEE_CENT_KEYS.each do |key|
            value = lookup(attributes, key)
            next if value.nil? || value.to_s.strip.empty?

            number = Float(value.to_s, exception: false)
            return number if number
          end

          nil
        end

        # What a span put on the bill, in whatever unit it is billed in.
        #
        # This is the figure to sum. A per-call span answers with its recorded
        # fee, falling back to its token cost for a provider that answers with a
        # model rather than a price list; a token-priced span answers with its
        # token cost; an unbilled span answers with nothing.
        #
        # Nil is not zero here either — an unpriced model and a search whose
        # component recorded no fee both have an unknown cost, and a total that
        # counts them as free understates itself silently.
        #
        # @param span [#kind, #span_attributes] Span or span record
        # @return [Float, nil] Spend in USD, or nil when unknown or unbilled
        def spend_for_span(span)
          case billing_mode(span)
          when :cost then fee_for_span(span) || cost_for_span(span)
          when :tokens then cost_for_span(span)
          end
        end

        # What to file a span's spend under: its model, or — for a span with no
        # model because it is not billed by one — whoever charged it.
        #
        # @param span [#kind, #span_attributes] Span or span record
        # @return [String, nil]
        def billed_as(span)
          return for_span(span)[:model] if billed_in_tokens?(span)

          provider_for_span(span)
        end

        # The provider named on a per-call span.
        #
        # @param span [#span_attributes] Span or span record
        # @return [String, nil]
        def provider_for_span(span)
          named = first_present(span, PROVIDER_KEYS)
          return named.to_s if named

          # Nothing named itself, so fall back to what the component is called:
          # `Ai::SearchProviders::ScrapingBee` is a provider name with a
          # namespace in front of it.
          component = lookup(attributes_of(span), COMPONENT_NAME_KEY).to_s.split("::").last

          component.to_s.empty? ? nil : component
        end

        # Whether pricing exists for the model a span ran on.
        #
        # Separates "this span cost nothing" from "nobody knows what it cost",
        # which a bare nil cost cannot express.
        #
        # @param usage [Hash] Result of {for_span} or {from_attributes}
        # @return [Boolean]
        def priced?(usage)
          return usage[:routes].all? { |route| priced?(route) } if usage[:routes]

          model = usage[:model]
          return false unless model

          !pricing_for(model, provider: usage[:provider], region: usage[:region]).nil?
        end

        # Drop the memoised pricing table, so the next lookup consults
        # +CostCalculator+ again. For tests and for a process that wants to pick
        # up refreshed pricing without restarting.
        #
        # @return [void]
        def reset_pricing_cache!
          @pricing_cache = nil
        end

        private

        # Pricing for a model, memoised for the life of the process.
        #
        # Costing a page of spans asks for the same handful of models thousands
        # of times, and +CostCalculator.get_pricing+ is not a cheap constant
        # lookup: it consults +PricingDataManager+, which re-attempts its
        # Helicone fetch on every call for as long as that fetch keeps failing.
        # Without this cache one dashboard render is one blocking HTTP attempt
        # per span. A nil result is cached too — an unpriced model is the case
        # that would otherwise retry hardest. A price that depends on the day
        # (a dated price change, or a host that bills in another currency at
        # the exchange rate of the day) stays out of the cache, because it
        # needs no fetch and the cache would answer for the wrong day.
        #
        # The provider and region are part of the key: one model id has
        # another price at another provider, or in another of its regions.
        def pricing_for(model, provider: nil, region: nil, at: Time.now)
          calculator = RAAF::Usage::CostCalculator
          if calculator.price_depends_on_day?(model, provider: provider, region: region)
            return calculator.get_pricing(model, provider: provider, region: region, at: at)
          end

          key = [model, provider.to_s.downcase, region.to_s.downcase]
          @pricing_cache ||= {}
          return @pricing_cache[key] if @pricing_cache.key?(key)

          @pricing_cache[key] = calculator.get_pricing(model, provider: provider, region: region)
        end

        # A span's kind, downcased, or "" for a shape that carries none.
        def kind_of(span)
          span.respond_to?(:kind) ? span.kind.to_s.downcase : ""
        end

        def per_call_component?(span)
          PER_CALL_TYPES.include?(lookup(attributes_of(span), COMPONENT_TYPE_KEY).to_s)
        end

        # The first of +keys+ the span actually recorded a value for.
        def first_present(span, keys)
          attrs = attributes_of(span)
          keys.each do |key|
            value = lookup(attrs, key)
            return value unless value.nil? || value.to_s.strip.empty?
          end

          nil
        end

        # Attributes payload of a span record or an in-memory span.
        def attributes_of(span)
          if span.respond_to?(:span_attributes)
            span.span_attributes
          elsif span.respond_to?(:attributes)
            span.attributes
          end
        end

        # Read a native column, tolerating records written before it existed
        # and models whose schema never grew one.
        def column(span, name)
          span.respond_to?(name) ? span.public_send(name) : nil
        end

        # Read a native token column as a non-negative integer.
        def token_column(span, name)
          to_token(column(span, name))
        end

        # First resolvable token count across the flat keys, then the nested hash.
        def token(attributes, keys, nested_field)
          keys.each do |key|
            value = to_token(lookup(attributes, key))
            return value if value
          end

          NESTED_USAGE_KEYS.fetch(nested_field).each do |key|
            value = to_token(lookup(lookup(attributes, "usage"), key))
            return value if value
          end

          nil
        end

        # Input tokens the provider read from its cache: a flat key, or the
        # block a nested +usage+ hash carries them in.
        def cached_tokens(attributes)
          CACHED_KEYS.each do |key|
            value = to_token(lookup(attributes, key))
            return value if value
          end

          details = lookup(lookup(attributes, "usage"), "input_tokens_details")
          to_token(lookup(details, "cached_tokens"))
        end

        # +cached:+ only when there is something to say, so a span without
        # cached input reads as it always did.
        def cached_part(cached)
          cached.to_i.positive? ? { cached: cached } : {}
        end

        # What the input of a usage costs: fresh input, the part read from
        # the cache, and what Anthropic read and wrote beside the input.
        def input_cost_of(usage, pricing)
          RAAF::Usage::CostCalculator.input_cost(
            { input_tokens: usage[:input].to_i, input_tokens_details: { cached_tokens: usage[:cached].to_i },
              cache_read_input_tokens: usage[:cache_read].to_i, cache_creation_input_tokens: usage[:cache_write].to_i },
            pricing
          )
        end

        # The cost of a span whose turns were answered by more than one
        # route: each route's usage at the price of its own model. One route
        # without a price leaves the whole span without one, because a sum
        # that leaves a part out is not what the span cost.
        def routes_cost_breakdown(routes, at)
          parts = routes.map { |route| cost_breakdown(route, at) }
          return nil if parts.empty? || parts.any?(&:nil?)

          %i[input_cost output_cost total_cost].to_h { |key| [key, parts.sum { |part| part[key] }.round(6)] }
        end

        # What an attributes payload says about who answered.
        def served_from(attributes)
          { provider: present_string(lookup(attributes, SERVED_PROVIDER_KEY)),
            model: clean_model(lookup(attributes, SERVED_MODEL_KEY)),
            region: present_string(lookup(attributes, SERVED_REGION_KEY)),
            failover: lookup(attributes, SERVED_FAILOVER_KEY),
            routes: lookup(attributes, SERVED_ROUTES_KEY) }
        end

        # The same for a span, each part from its column where the table has
        # one and the span filled it.
        def served_for(span, payload_usage)
          payload = served_from(attributes_of(span))

          { provider: present_string(column(span, :served_provider)) || payload[:provider] || payload_usage[:provider],
            model: clean_model(column(span, :served_model)) || payload[:model],
            region: present_string(column(span, :served_region)) || payload[:region],
            failover: column(span, :failover) || payload[:failover],
            routes: column(span, :served_routes) || payload[:routes] }
        end

        # A usage with who answered laid over it. Without a served model the
        # usage comes back as it was, so a span no FallbackProvider touched
        # reads as it always did.
        def with_served(usage, served)
          return usage unless served[:model]

          requested = usage[:model]
          routes = route_usages(served[:routes])
          extra = { requested_model: (requested unless requested == served[:model]),
                    provider: served[:provider],
                    region: served[:region],
                    failover: (true if [true, "true"].include?(served[:failover])),
                    routes: (routes if routes.size > 1) }

          usage.merge(model: served[:model]).merge(extra.compact)
        end

        # The routes of a span as usages {cost_breakdown} can price.
        def route_usages(routes)
          return [] unless routes.is_a?(Array)

          routes.grep(Hash).map { |route| route_usage(route) }
        end

        def route_usage(route)
          count = ->(key) { to_token(lookup(route, key)) }
          name = ->(key) { present_string(lookup(route, key)) }

          { input: count["input_tokens"], output: count["output_tokens"], total: count["total_tokens"],
            model: clean_model(lookup(route, "model")), provider: name["provider"], region: name["region"] }
            .compact
            .merge(cached_part(count["cached_input_tokens"]))
            .merge(beside_part(count["cache_read_input_tokens"], count["cache_creation_input_tokens"]))
        end

        def present_string(value)
          str = value.to_s.strip
          str.empty? ? nil : str.slice(0, 100)
        end

        # The cache counts of a span, each from its column where the table
        # has one and the span filled it, and from the payload otherwise.
        def cache_parts_for(span, payload)
          cached_part(token_column(span, :cached_input_tokens) || payload[:cached])
            .merge(beside_part(token_column(span, :cache_read_input_tokens) || payload[:cache_read],
                               token_column(span, :cache_creation_input_tokens) || payload[:cache_write]))
        end

        # A count the provider reports beside the input: a flat key, or the
        # same name inside a nested +usage+ hash.
        def beside_tokens(attributes, keys)
          keys.each do |key|
            value = to_token(lookup(attributes, key))
            return value if value
          end

          to_token(lookup(lookup(attributes, "usage"), keys.first))
        end

        # +cache_read:+ and +cache_write:+ only where there is something to
        # say, for the same reason as {cached_part}.
        def beside_part(read, written)
          part = {}
          part[:cache_read] = read if read.to_i.positive?
          part[:cache_write] = written if written.to_i.positive?
          part
        end

        def model(attributes)
          MODEL_KEYS.each do |key|
            value = clean_model(lookup(attributes, key))
            return value if value
          end

          nil
        end

        # Read a key from an attributes hash, tolerating string or symbol keys.
        def lookup(attributes, key)
          return nil unless attributes.is_a?(Hash)

          attributes[key].nil? ? attributes[key.to_sym] : attributes[key]
        end

        # Coerce a token value to a non-negative integer, or nil if not numeric.
        def to_token(value)
          return nil if value.nil?
          return value if value.is_a?(Integer)

          str = value.to_s.strip
          str.match?(/\A\d+\z/) ? str.to_i : nil
        end

        # Clean a model value, rejecting placeholders like "N/A".
        def clean_model(value)
          return nil if value.nil?

          str = value.to_s.strip
          return nil if str.empty? || MODEL_PLACEHOLDERS.include?(str)

          str.slice(0, 100)
        end

      end

    end

  end

end
