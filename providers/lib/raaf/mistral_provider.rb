# frozen_string_literal: true

require_relative "openai_compatible_provider"

module RAAF
  module Models
    ##
    # Mistral AI provider, on the EU endpoint unless told otherwise
    #
    # Mistral serves its own models and, without modification, open-weight
    # models of others (GLM 5.3, GLM 5.3 Flash, DeepSeek). Its chat completions
    # endpoint follows the OpenAI format with two differences this provider
    # hides: the seed is called `random_seed`, and a model that reasons answers
    # with a list of parts (the reasoning and the answer) where OpenAI sends a
    # string.
    #
    # == Region
    #
    # Mistral has three endpoints. The global one (api.mistral.ai) makes no
    # promise about where a request is processed. The EU one
    # (api.eu.mistral.ai) processes in EU and EFTA countries and costs 10%
    # more. This provider uses the EU endpoint by default; pass `region:
    # :global` or `:us` for another. A regional endpoint serves only the models
    # hosted in that region. GET /v1/models lists what the key may use there,
    # which depends on its subscription as well: on 2026-12-02 a key on a plan
    # without GLM got 51 models from the EU and the global endpoint and 18
    # from the US one, none of them GLM, and a 403 `tier_not_allowed` for
    # `zai-glm-5-3-flash`. So a missing id in that list means "not for this
    # key here", not "does not exist".
    #
    # This is a **gateway** provider: pick it explicitly with
    # `provider :mistral`. The catalogue is host-managed, so any non-empty
    # model id is accepted; SUPPORTED_MODELS is a documented reference, not an
    # allow-list.
    #
    # == Reasoning
    #
    # GLM reasons at its highest level unless told otherwise, so a GLM request
    # always carries `reasoning_effort`, translated to a level the model has.
    # See OpenAICompatibleProvider#extra_request_params for where the level
    # comes from. Other models get the field only when MODEL_EFFORTS names
    # them.
    #
    # @example
    #   provider = MistralProvider.new(api_key: ENV["MISTRAL_API_KEY"])
    #   provider.chat_completion(
    #     messages: [{ role: "user", content: "Hello!" }],
    #     model: "zai-glm-5-3-flash"
    #   )
    #
    # @example In an agent
    #   class EntityClassifierAgent < RAAF::DSL::Agent
    #     provider :mistral
    #     model "zai-glm-5-3-flash"
    #     thinking_level :low
    #   end
    #
    class MistralProvider < OpenAICompatibleProvider
      # Base URL for each region. Checked 2026-12-01 against
      # https://docs.mistral.ai/inference/regional-inference
      REGIONS = {
        eu: "https://api.eu.mistral.ai/v1",
        us: "https://api.us.mistral.ai/v1",
        global: "https://api.mistral.ai/v1"
      }.freeze

      API_BASE = REGIONS.fetch(:eu)
      API_KEY_ENV = "MISTRAL_API_KEY"
      PROVIDER_DISPLAY_NAME = "Mistral"
      USAGE_PROVIDER_KEY = "mistral"

      # Reasoning models take minutes on a long prompt.
      DEFAULT_TIMEOUT = 300

      SEED_PARAM = :random_seed

      # The header a 429 carries the key's allowance of requests a minute in.
      REQUEST_LIMIT_HEADER = "x-ratelimit-limit-req-minute"

      # Reference only: the catalogue is host-managed and changes. Not enforced.
      SUPPORTED_MODELS = %w[
        zai-glm-5-3-flash
        zai-glm-5-3
        mistral-small-latest
        mistral-medium-latest
        mistral-large-latest
      ].freeze

      # The levels a model family accepts, by a pattern on the model id.
      # Checked 2026-12-01 against
      # https://docs.mistral.ai/inference/conversations/reasoning
      MODEL_EFFORTS = {
        /glm/i => %w[low high max],
        /mistral-large-4/i => %w[low medium high]
      }.freeze

      ##
      # @param region [Symbol, String, nil] :eu (default), :us or :global; ignored when api_base is given
      # @raise [ArgumentError] for a region Mistral does not have
      #
      def initialize(region: nil, api_base: nil, **options)
        if region && api_base.nil?
          api_base = REGIONS.fetch(region.to_sym) do
            raise ArgumentError, "Unknown Mistral region: #{region}. Available: #{REGIONS.keys.join(', ')}"
          end
        end

        super(api_base: api_base, **options)
      end

      ##
      # The region of the endpoint in use, which decides the price: the EU
      # endpoint costs 10% more than the global one.
      #
      # @return [String, nil] "eu", "us" or "global"; nil for an endpoint that is none of Mistral's own
      #
      def provider_region
        REGIONS.key(@api_base.to_s.chomp("/"))&.to_s
      end

      ##
      # Gateway providers accept any model id from the remote catalogue.
      #
      # @param model [String] Model id
      # @raise [ArgumentError] only if the model id is blank
      #
      def validate_model(model)
        raise ArgumentError, "Model id is required for #{provider_name}" if model.nil? || model.to_s.empty?
      end

      private

      ##
      # Mistral's errors, where they differ from OpenAI's. Seen on
      # api.eu.mistral.ai on 2026-12-02:
      #
      # - The body is flat: `{"object":"error","message":...,"type":...}`,
      #   with no `error` object around it.
      # - 422 for a request it cannot read, where OpenAI answers 400.
      # - 403 with type `tier_not_allowed` for a model the key's subscription
      #   does not include. GLM is such a model: a key on a plan without it
      #   gets this for `zai-glm-5-3-flash`, where an id that does not exist
      #   gets 400 `invalid_model`.
      # - 429 with an allowance of 0 requests a minute for a key whose plan
      #   has no chat allowance at all. It is worded as a rate limit and no
      #   amount of waiting ends it.
      #
      # The last two are raised as QuotaExceededError: retrying is pointless,
      # and a FallbackProvider moves on and leaves the route alone for a while.
      #
      def handle_api_error(response, provider)
        status = response.code.to_i
        error = parsed_error(response)
        message = error["message"]

        if status == 403 && error["type"] == "tier_not_allowed"
          raise QuotaExceededError, "#{provider}: #{message}; the key's plan does not include this model"
        end
        if status == 429 && response[REQUEST_LIMIT_HEADER].to_s.strip == "0"
          raise QuotaExceededError, "#{provider}: this key has no request allowance (0 requests a minute); " \
                                    "its plan includes no chat completions"
        end
        if status == 422
          detail = (error["detail"] || message || response.body).to_s[0, 500]
          raise APIError, "#{provider} API error: #{detail}"
        end
        raise APIError, "#{provider} API error: #{message}" if status == 400 && message

        super
      end

      # The error Mistral put in a response body, or an empty Hash.
      def parsed_error(response)
        body = JSON.parse(response.body.to_s)
        body.is_a?(Hash) ? body : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
