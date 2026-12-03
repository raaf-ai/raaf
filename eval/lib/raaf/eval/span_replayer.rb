# frozen_string_literal: true

module RAAF
  module Eval
    ##
    # SpanReplayer replays an LLM API call using the data captured in a span.
    #
    # This is a much simpler approach than re-instantiating agents because:
    # - We don't need to resolve prompt classes (no more context.account errors)
    # - We don't need to deserialize ActiveRecord objects from context
    # - We use exactly the same prompts that were originally sent
    # - It's a true "replay" of the original API call
    #
    # The span already contains everything we need:
    # - agent.conversation_messages: The exact messages sent to the LLM
    # - agent.model: The model name
    # - agent.temperature, agent.max_tokens, etc.: Model settings
    # - agent.response_format: The JSON schema (if used)
    #
    # @example Basic usage
    #   span = RAAF::Rails::Tracing::SpanRecord.find_by(span_id: "span_abc123")
    #   replayer = RAAF::Eval::SpanReplayer.new(span)
    #   result = replayer.replay
    #
    # @example With configuration overrides
    #   result = replayer.replay(
    #     model: "gpt-4-turbo",      # Override model
    #     temperature: 0.5           # Override temperature
    #   )
    #
    class SpanReplayer
      # The names a span or a caller may use for a provider that are not its
      # registry key. A span records the provider's display name, and only
      # OVHcloud's differs from its key by more than case.
      PROVIDER_ALIASES = { ovhcloud: :ovh, google: :gemini }.freeze

      attr_reader :span

      ##
      # Initialize with a span record
      # @param span [SpanRecord] The span to replay
      def initialize(span)
        @span = span
        @attrs = span.span_attributes || {}
      end

      ##
      # Replay the API call captured in the span
      #
      # The replay runs where the original call was answered; see
      # {#resolve_route} for the order the provider is chosen in.
      #
      # @param overrides [Hash] Override any settings (model, temperature, provider, etc.)
      # @return [Hash] Result with :success, :content, :usage, :raw_response,
      #   :model, :provider (registry key, nil for a given instance) and :region keys
      def replay(**overrides)
        started_at = Time.current

        # Extract original configuration
        messages = extract_messages
        validate_messages!(messages)
        validate_model!(overrides[:model].presence || extract_model)

        # Where the replay goes, and under which model id that host knows it
        route = resolve_route(overrides)
        model = route[:model]
        settings = extract_model_settings.merge(overrides.except(:model))
        response_format = extract_response_format
        provider = route[:provider]

        # Build the request parameters
        request_params = build_request_params(
          messages: messages,
          model: model,
          settings: settings,
          response_format: response_format
        )

        RAAF.logger.info "[SpanReplayer] Replaying span #{span.span_id} with model: #{model}"
        RAAF.logger.debug "[SpanReplayer] Messages count: #{messages.size}"
        RAAF.logger.debug "[SpanReplayer] Settings: #{settings.inspect}"
        RAAF.logger.debug "[SpanReplayer] Response format present: #{response_format.present?}"
        RAAF.logger.debug "[SpanReplayer] Response format type: #{response_format[:type]}" if response_format.present?

        # Log first message for debugging (truncated)
        if messages.any?
          first_msg = messages.first
          content_preview = (first_msg[:content] || first_msg["content"]).to_s[0..200]
          RAAF.logger.debug "[SpanReplayer] First message role: #{first_msg[:role] || first_msg["role"]}"
          RAAF.logger.debug "[SpanReplayer] First message preview: #{content_preview}..."
        end

        # Make the API call
        response = provider.responses_completion(**request_params)

        completed_at = Time.current
        duration_ms = ((completed_at - started_at) * 1000).round

        {
          success: true,
          content: extract_response_content(response),
          usage: extract_usage(response),
          raw_response: response,
          duration_ms: duration_ms,
          model: model,
          provider: route[:provider_type],
          region: route[:region],
          settings: settings
        }
      rescue StandardError => e
        RAAF.logger.error "[SpanReplayer] Replay failed: #{e.message}"
        RAAF.logger.error "[SpanReplayer] Backtrace: #{e.backtrace.first(5).join("\n")}"

        {
          success: false,
          error: e.message,
          error_class: e.class.name,
          content: nil,
          usage: nil
        }
      end

      ##
      # Check if this span can be replayed
      # @return [Boolean] True if span has required data for replay
      def replayable?
        messages = extract_messages
        model = extract_model

        messages.present? && model.present?
      end

      ##
      # Get the original model from the span
      # @return [String, nil] Model name
      def original_model
        extract_model
      end

      ##
      # Get the original settings from the span
      # @return [Hash] Model settings
      def original_settings
        extract_model_settings
      end

      ##
      # Get the original messages from the span
      # @return [Array<Hash>] Messages array
      def original_messages
        extract_messages
      end

      private

      # What a recorded model setting looks like when it holds a number. An
      # unset one is the string "N/A", which must not become 0.0.
      NUMERIC_ATTRIBUTE = /\A-?\d+(?:\.\d+)?\z/

      ##
      # A span attribute as a Float, or nil when it carries no number.
      # @param key [String] the span attribute name
      # @return [Float, nil]
      def numeric_attribute(key)
        value = @attrs[key]
        return value.to_f if value.is_a?(Numeric)
        return nil if value.nil?

        string = value.to_s.strip
        string.match?(NUMERIC_ATTRIBUTE) ? string.to_f : nil
      end

      ##
      # Extract messages from span attributes
      # @return [Array<Hash>] Array of message hashes
      def extract_messages
        messages_json = @attrs["agent.conversation_messages"]
        return [] unless messages_json.present?

        begin
          messages = messages_json.is_a?(String) ? JSON.parse(messages_json) : messages_json
          # Ensure messages have the correct structure
          normalized = messages.map do |msg|
            {
              role: msg["role"] || msg[:role],
              content: msg["content"] || msg[:content]
            }.compact
          end

          prompt_messages(normalized)
        rescue JSON::ParserError => e
          RAAF.logger.warn "[SpanReplayer] Failed to parse messages: #{e.message}"
          []
        end
      end

      ##
      # Cut the captured conversation back to the prompt
      #
      # A span records the whole conversation, so it ends with the answer the agent
      # produced. Sending that back asks the model to continue past its own answer
      # rather than produce a fresh one, which is not a replay of the original call
      # -- and Gemini rejects the request outright when the recorded answer is a
      # structured content array rather than a string. Assistant and tool turns
      # before the last user message are part of the prompt and stay.
      #
      # @param messages [Array<Hash>] The full captured conversation
      # @return [Array<Hash>] Messages up to and including the last user turn
      def prompt_messages(messages)
        last_user = messages.rindex { |msg| msg[:role].to_s == "user" }
        return messages unless last_user

        dropped = messages.size - (last_user + 1)
        if dropped.positive?
          RAAF.logger.debug "[SpanReplayer] Dropping #{dropped} recorded answer message(s) after the last user turn"
        end

        messages.first(last_user + 1)
      end

      ##
      # Extract model from span attributes
      # @return [String, nil] Model name
      def extract_model
        @attrs["agent.model"] || @attrs["model"] || @attrs.dig("llm", "request", "model")
      end

      ##
      # Extract model settings from span attributes
      #
      # Only attributes that carry an actual number are used. An unset model
      # setting is recorded as the string "N/A", and +to_f+ turns that into
      # 0.0, which is why this method used to drop every zero on its way out.
      # That blanket rule also dropped a deliberate +temperature: 0+: the
      # replay then ran at the provider default, and every rerun consistency
      # check reported the agent disagreeing with itself on identical input.
      # Reading the string before coercing it means only real numbers survive,
      # and a zero that is there on purpose survives with them.
      #
      # @return [Hash] Settings hash with symbolized keys
      def extract_model_settings
        settings = {}

        # Try to get from model_settings_json first (most complete). Spans
        # recorded before the collector wrote a hash hold the inspect string of
        # a ModelSettings object, which parses as a JSON string, not a hash.
        if @attrs["agent.model_settings_json"].present?
          begin
            parsed = JSON.parse(@attrs["agent.model_settings_json"])
            settings = parsed.transform_keys(&:to_sym) if parsed.is_a?(Hash)
          rescue JSON::ParserError
            # Fall through to individual attributes
          end
        end

        # Override with individual attributes, where one carries a number.
        {
          temperature: numeric_attribute("agent.temperature"),
          max_tokens: numeric_attribute("agent.max_tokens")&.to_i,
          top_p: numeric_attribute("agent.top_p"),
          frequency_penalty: numeric_attribute("agent.frequency_penalty"),
          presence_penalty: numeric_attribute("agent.presence_penalty")
        }.each { |key, value| settings[key] = value unless value.nil? }

        # A token budget of zero is not a budget. Every other zero is a setting.
        settings.delete(:max_tokens) if settings[:max_tokens]&.zero?

        settings.compact
      end

      ##
      # Extract response format (JSON schema) from span attributes
      # @return [Hash, nil] Response format hash with symbolized keys
      def extract_response_format
        format_json = @attrs["agent.response_format"]
        return nil unless format_json.present?

        begin
          parsed = format_json.is_a?(String) ? JSON.parse(format_json) : format_json
          # Deep symbolize keys - providers expect symbol keys (:type, :json_schema, etc.)
          deep_symbolize_keys(parsed)
        rescue JSON::ParserError
          nil
        end
      end

      ##
      # Deep symbolize keys in a hash/array structure
      # @param obj [Hash, Array, Object] Object to transform
      # @return [Hash, Array, Object] Transformed object with symbol keys
      def deep_symbolize_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), result|
            result[key.to_sym] = deep_symbolize_keys(value)
          end
        when Array
          obj.map { |item| deep_symbolize_keys(item) }
        else
          obj
        end
      end

      ##
      # Validate that we have messages to replay
      # @raise [ArgumentError] If messages are empty
      def validate_messages!(messages)
        return unless messages.empty?

        raise ArgumentError, "Cannot replay span: no messages found in span #{span.span_id}"
      end

      ##
      # Validate that we have a model
      # @raise [ArgumentError] If model is missing
      def validate_model!(model)
        return unless model.blank?

        raise ArgumentError, "Cannot replay span: no model found in span #{span.span_id}"
      end

      ##
      # Where a replay goes: the provider, the model id that host knows the
      # model by, and the region. The first source that names a provider wins:
      #
      # 1. +overrides[:provider]+, a provider instance or a name;
      # 2. the route that answered the original call (+served_provider+,
      #    +served_model+, +served_region+). Behind a FallbackProvider that is
      #    the route the call failed over to, under its own model id;
      # 3. the +provider:+ the agent's YAML configuration names;
      # 4. what ProviderRegistry.detect makes of the model id.
      #
      # A model override other than the recorded model skips 2 and 3, which
      # are about the recorded one. Without any provider this raises rather
      # than send the span to OpenAI: a gateway model id such as
      # "zai-org/GLM-5.3-Flash" is one no pattern recognises, and a replay at
      # OpenAI fails without a key or, worse, hands the prompt to a party the
      # original call never went to.
      #
      # @param overrides [Hash] The overrides given to {#replay}
      # @return [Hash] :provider (instance), :provider_type, :model, :region
      # @raise [ArgumentError] when no provider can be found or built
      def resolve_route(overrides)
        recorded = extract_model
        model = overrides[:model].presence || recorded
        explicit = overrides[:provider]
        explicit = nil if explicit.respond_to?(:empty?) && explicit.empty?

        return { provider: explicit, provider_type: nil, model: model, region: nil } if explicit && !name?(explicit)

        route = if explicit
                  { provider_type: provider_key(explicit), model: model }
                elsif model_kept?(model, recorded)
                  served_route(recorded) || configured_route(model) || detected_route(model)
                else
                  detected_route(model)
                end

        unless route && route[:provider_type]
          raise ArgumentError,
                "Cannot replay: no provider is known for model #{model.inspect}. " \
                "The span records none, the agent configures none, and the model id matches no provider. " \
                "Pass provider: to replay it."
        end

        RAAF.logger.info "[SpanReplayer] Replaying on #{route[:provider_type]}" \
                         "#{" (#{route[:region]})" if route[:region]} with model #{route[:model]}"

        route.merge(provider: build_provider(route[:provider_type], route[:region]))
      end

      def name?(value)
        value.is_a?(String) || value.is_a?(Symbol)
      end

      # A model override that names the recorded model, or the model the
      # original call was answered with, keeps the recorded route.
      def model_kept?(model, recorded)
        model == recorded || (model.present? && model == served_value(:model))
      end

      ##
      # The route that answered the original call, from the span's columns
      # (migration 010) or, on a span without them, its attributes.
      # @return [Hash, nil]
      def served_route(recorded)
        name = served_value(:provider)
        return nil if name.blank?

        key = provider_key(name)
        unless key
          RAAF.logger.warn "[SpanReplayer] The span was served by #{name}, which the registry does not know"
          return nil
        end

        { provider_type: key, model: served_value(:model).presence || recorded, region: served_value(:region).presence }
      end

      def served_value(part)
        column = :"served_#{part}"
        value = span.public_send(column) if span.respond_to?(column)
        value = @attrs["served_by.#{part}"] if value.blank?
        value = @attrs.dig("served_by", part.to_s) if value.blank? && @attrs["served_by"].is_a?(Hash)
        value.to_s.strip.presence
      end

      ##
      # The provider the agent's YAML configuration names, when raaf-dsl is
      # loaded and the span says which agent it is.
      # @return [Hash, nil]
      def configured_route(model)
        agent_name = @attrs["agent.name"] || @attrs["agent_name"]
        return nil if agent_name.blank? || !defined?(RAAF::DSL::Config) || !RAAF::DSL::Config.respond_to?(:provider_for)

        key = provider_key(RAAF::DSL::Config.provider_for(agent_name))
        key && { provider_type: key, model: model }
      rescue StandardError => e
        RAAF.logger.warn "[SpanReplayer] Could not read the configured provider of #{agent_name}: #{e.message}"
        nil
      end

      def detected_route(model)
        key = provider_key(RAAF::ProviderRegistry.detect(model))
        key && { provider_type: key, model: model }
      end

      ##
      # A provider name as the registry key: "Hetzner" and :hetzner both
      # become :hetzner, "OVHcloud" becomes :ovh.
      # @param name [String, Symbol, nil]
      # @return [Symbol, nil] nil for a name the registry does not know
      def provider_key(name)
        return nil if name.blank?

        key = name.to_s.downcase.gsub(/[^a-z0-9_]/, "").to_sym
        key = PROVIDER_ALIASES.fetch(key, key)
        key if RAAF::ProviderRegistry.registered?(key)
      end

      ##
      # The provider instance for a registry key, in the region given where
      # the provider has regions.
      # @raise [ArgumentError] when the provider cannot be built
      def build_provider(provider_type, region = nil)
        registered_provider(provider_type, region) ||
          raise(ArgumentError, "Cannot replay: provider #{provider_type} is unknown or cannot start")
      end

      ##
      # A provider the registry knows by name. Every provider goes through
      # here, the gateways (:hetzner, :mistral, :scaleway, :ovh, :nebius) as
      # much as OpenAI or Gemini, so a name RAAF cannot build is an error
      # rather than a replay at OpenAI.
      # @param provider_type [Symbol, nil] Provider short name
      # @param region [String, nil] The region the original call ran in
      # @return [Object, nil] Provider instance, or nil when the name is unknown or it cannot start
      def registered_provider(provider_type, region = nil)
        return nil if provider_type.nil? || !RAAF::ProviderRegistry.registered?(provider_type)

        options = region && regional?(provider_type) ? { region: region.to_s.downcase.to_sym } : {}
        RAAF::ProviderRegistry.create(provider_type, **options)
      rescue StandardError => e
        RAAF.logger.warn "[SpanReplayer] Could not build provider #{provider_type}: #{e.message}"
        nil
      end

      # Whether the provider's constructor takes a region (Mistral does).
      def regional?(provider_type)
        class_path = RAAF::ProviderRegistry::PROVIDER_CLASSES[provider_type]
        return false unless class_path && Object.const_defined?(class_path)

        Object.const_get(class_path).instance_method(:initialize).parameters.any? { |_kind, name| name == :region }
      end

      ##
      # Build the request parameters for the API call
      # @param messages [Array<Hash>] Messages
      # @param model [String] Model name
      # @param settings [Hash] Model settings
      # @param response_format [Hash, nil] Response format
      # @return [Hash] Request parameters
      def build_request_params(messages:, model:, settings:, response_format:)
        params = {
          messages: messages,
          model: model
        }

        # Add settings
        params[:temperature] = settings[:temperature] if settings[:temperature]
        params[:max_tokens] = settings[:max_tokens] if settings[:max_tokens]
        params[:top_p] = settings[:top_p] if settings[:top_p]
        # A replay that drops these answers a different question: the agent ran
        # with a fixed seed and a thinking level, the rerun would run without.
        params[:seed] = settings[:seed] if settings[:seed]
        params[:thinking_level] = settings[:thinking_level] if settings[:thinking_level]

        # Add response format if present
        params[:response_format] = response_format if response_format.present?

        params
      end

      ##
      # Extract content from the API response
      # Handles both symbol and string keys since different providers may use different key types.
      # @param response [Hash] API response
      # @return [String] Response content
      def extract_response_content(response)
        RAAF.logger.debug "[SpanReplayer] Extracting content from response keys: #{begin
          response.keys.inspect
        rescue StandardError
          "no keys"
        end}"

        # Helper to access keys with indifferent access (both string and symbol)
        get = ->(hash, key) { hash[key.to_s] || hash[key.to_sym] }

        # Handle different response structures
        content = nil

        choices = get.call(response, :choices)
        output = get.call(response, :output)
        direct_content = get.call(response, :content)

        if choices
          # Standard OpenAI Chat Completions format: choices[0]['message']['content']
          first_choice = choices.is_a?(Array) ? choices.first : nil
          if first_choice.is_a?(Hash)
            message = get.call(first_choice, :message)
            content = get.call(message, :content) if message.is_a?(Hash)
          end
          RAAF.logger.debug "[SpanReplayer] Extracted from 'choices' format: #{content.present?}"
        elsif output
          # Responses API format or Gemini format (both use 'output')
          RAAF.logger.debug "[SpanReplayer] Processing 'output' format, is_array: #{output.is_a?(Array)}, size: #{output.is_a?(Array) ? output.size : "n/a"}"

          if output.is_a?(Array) && output.any?
            first_item = output.first
            RAAF.logger.debug "[SpanReplayer] first_item keys: #{begin
              first_item.keys.inspect
            rescue StandardError
              "n/a"
            end}"

            if first_item.is_a?(Hash)
              # Gemini format: output[0]['message']['content']
              message = get.call(first_item, :message)
              if message.is_a?(Hash)
                content = get.call(message, :content)
                RAAF.logger.debug "[SpanReplayer] Extracted from Gemini output format: #{content.present?}"
              end

              # OpenAI Responses API format: output[0] has 'type' => 'message'
              if content.nil?
                item_type = get.call(first_item, :type)
                if item_type == "message"
                  # Try nested content[0]['text'] first
                  item_content = get.call(first_item, :content)
                  if item_content.is_a?(Array) && item_content.any?
                    first_content = item_content.first
                    content = get.call(first_content, :text) if first_content.is_a?(Hash)
                  end
                  # Fallback to direct content string
                  content ||= item_content if item_content.is_a?(String)
                  RAAF.logger.debug "[SpanReplayer] Extracted from OpenAI Responses API format: #{content.present?}"
                end
              end

              # Final fallback for first_item: try text or content directly
              if content.nil?
                content = get.call(first_item, :text) || get.call(first_item, :content)
                content = nil if content.is_a?(Hash) || content.is_a?(Array) # Only accept strings
                RAAF.logger.debug "[SpanReplayer] Extracted from fallback format: #{content.present?}"
              end
            end
          elsif output.is_a?(String)
            content = output
            RAAF.logger.debug "[SpanReplayer] Output is string directly"
          end
        elsif direct_content
          content = direct_content if direct_content.is_a?(String)
          RAAF.logger.debug "[SpanReplayer] Extracted from direct 'content' key: #{content.present?}"
        end

        # Final fallback
        if content.nil? || (content.is_a?(String) && content.empty?)
          RAAF.logger.warn "[SpanReplayer] Could not extract content, response structure: #{response.inspect[0..1000]}"
          content = nil
        else
          RAAF.logger.info "[SpanReplayer] Successfully extracted content (#{content.to_s.length} chars)"
        end

        content
      end

      ##
      # Extract usage statistics from the API response
      # Handles both symbol and string keys.
      # @param response [Hash] API response
      # @return [Hash] Usage statistics
      def extract_usage(response)
        # Helper for indifferent access
        get = ->(hash, key) { hash[key.to_s] || hash[key.to_sym] }

        usage = get.call(response, :usage) || {}
        {
          input_tokens: get.call(usage, :input_tokens) || get.call(usage, :prompt_tokens) || 0,
          output_tokens: get.call(usage, :output_tokens) || get.call(usage, :completion_tokens) || 0,
          total_tokens: get.call(usage, :total_tokens) || 0
        }
      end
    end
  end
end
