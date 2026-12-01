# frozen_string_literal: true

require_relative "openai_compatible_provider"

module RAAF
  module Models
    ##
    # Hetzner Inference API provider (OpenAI-compatible, EU-hosted)
    #
    # Hetzner serves open-weight models (GLM 5.3, GLM 5.3 Flash, Kolibri 1)
    # from its own data centres in Europe and states that prompts and answers
    # are neither stored nor used for training.
    #
    # This is a **gateway** provider: pick it explicitly with
    # `provider :hetzner`. The catalogue is host-managed, so any non-empty
    # model id is accepted; SUPPORTED_MODELS is a documented reference, not an
    # allow-list. GET https://inference.hetzner.com/v1/models lists what a
    # token may use. Model ids are case-sensitive, and the API answers 401
    # for one it does not know.
    #
    # == Reasoning
    #
    # The models reason before they answer, and the reasoning is billed as
    # output. Left alone GLM reasons at `max`, and it also falls back to `max`
    # without an error for a level it does not know. So this provider always
    # sends `reasoning_effort`, translated to a level the model has. It reads,
    # in this order, the agent's `reasoning_effort`, its `thinking_level`, and
    # the provider's own default (`low`).
    #
    # == Limits
    #
    # 100 requests a minute for each model and token, and 300 seconds for one
    # request, after which the API answers 504. A token has a monthly spending
    # cap (10 euro unless raised); at the cap every request answers 429 until
    # the next month.
    #
    # @example
    #   provider = HetznerProvider.new(api_key: ENV["HETZNER_INFERENCE_TOKEN"])
    #   provider.chat_completion(
    #     messages: [{ role: "user", content: "Hello!" }],
    #     model: "zai-org/GLM-5.3-Flash"
    #   )
    #
    # @example In an agent
    #   class EntityClassifierAgent < RAAF::DSL::Agent
    #     provider :hetzner
    #     model "zai-org/GLM-5.3-Flash"
    #     thinking_level :low
    #   end
    #
    class HetznerProvider < OpenAICompatibleProvider
      API_BASE = "https://inference.hetzner.com/v1"
      API_KEY_ENV = "HETZNER_INFERENCE_TOKEN"
      PROVIDER_DISPLAY_NAME = "Hetzner"
      USAGE_PROVIDER_KEY = "hetzner"

      # The API ends a request after 300 seconds; waiting longer gains nothing.
      DEFAULT_TIMEOUT = 300

      # Reference only: the catalogue is host-managed and changes. Not enforced.
      SUPPORTED_MODELS = %w[
        zai-org/GLM-5.3-Flash
        zai-org/GLM-5.3
        Aleph-Alpha/Kolibri-1
      ].freeze

      # The effort sent when the caller names none.
      DEFAULT_REASONING_EFFORT = "low"

      # Every level a caller may name, weakest first. `minimal`, `medium` and
      # `xhigh` come from OpenAI and Gemini; not every model here has them.
      EFFORT_ORDER = %w[none minimal low medium high xhigh max].freeze

      # The levels a model family accepts, by a pattern on the model id.
      # Checked 2026-12-01 against
      # https://docs.hetzner.com/ai/inference-api/models/models-and-licences
      MODEL_EFFORTS = {
        /glm/i => %w[low high max],
        /kolibri/i => EFFORT_ORDER
      }.freeze

      ##
      # @param reasoning_effort [String, Symbol, nil] The effort for a call that names none
      #
      def initialize(reasoning_effort: nil, **options)
        super(**options)
        @default_reasoning_effort = (reasoning_effort || DEFAULT_REASONING_EFFORT).to_s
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

      ##
      # The effort this provider sends for a model, given what the caller asked.
      #
      # A level the model has is sent as it is. Any other becomes the nearest
      # level the model has that is not weaker, and the strongest one when
      # there is none: `medium` on GLM is `high`, `minimal` is `low`. A model
      # this table does not know gets the caller's level unchanged.
      #
      # @param model [String] Model id
      # @param requested [String, Symbol, nil] Level the caller asked for
      # @return [String]
      #
      def reasoning_effort_for(model, requested)
        wanted = requested.to_s.downcase
        wanted = @default_reasoning_effort unless EFFORT_ORDER.include?(wanted)

        supported = MODEL_EFFORTS.find { |pattern, _| model.to_s.match?(pattern) }&.last
        return wanted if supported.nil? || supported.include?(wanted)

        rank = EFFORT_ORDER.index(wanted)
        supported.find { |level| EFFORT_ORDER.index(level) >= rank } || supported.last
      end

      private

      def extra_request_params(model, kwargs)
        reasoning = kwargs[:reasoning]
        requested = kwargs[:reasoning_effort] ||
                    (reasoning.is_a?(Hash) && (reasoning[:reasoning_effort] || reasoning["reasoning_effort"] ||
                                                reasoning[:effort] || reasoning["effort"])) ||
                    kwargs[:thinking_level]

        { reasoning_effort: reasoning_effort_for(model, requested) }
      end

      ##
      # A 429 is one of two things here, and only one of them passes by itself.
      #
      def handle_api_error(response, provider)
        if response.code.to_i == 429 && response.body.to_s.include?("token limit exceeded")
          raise APIError, "#{provider} spending cap reached for this token; raise it in the Hetzner Console"
        end
        if response.code.to_i == 504
          raise APIError, "#{provider} ended the request after 300 seconds; lower max_tokens or the reasoning effort"
        end

        super
      end
    end
  end
end
