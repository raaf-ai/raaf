# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
# Interface is required from raaf-core gem

module RAAF
  module Models
    ##
    # Base class for providers exposing an OpenAI-compatible chat completions API
    #
    # Many newer model vendors (DeepSeek, Alibaba Qwen/DashScope, Zhipu GLM,
    # Xiaomi MiMo, ...) ship an endpoint that speaks the exact OpenAI
    # `/chat/completions` wire format. Their providers differ only in a handful
    # of constants, so they subclass this base instead of duplicating the HTTP,
    # streaming, and error-handling logic.
    #
    # Subclasses MUST define these constants:
    # - +API_BASE+ [String] default base URL (OpenAI-compatible, ending before /chat/completions)
    # - +SUPPORTED_MODELS+ [Array<String>] whitelisted model ids
    # - +API_KEY_ENV+ [String] environment variable holding the API key
    # - +PROVIDER_DISPLAY_NAME+ [String] human-readable provider name
    # - +USAGE_PROVIDER_KEY+ [String] key passed to the usage normalizer
    #
    # Subclasses MAY define:
    # - +DEFAULT_TIMEOUT+ [Integer] seconds to wait for an answer
    # - +SEED_PARAM+ [Symbol] the request field the vendor reads the seed from
    # - +MODEL_EFFORTS+ [Hash{Regexp=>Array<String>}] the reasoning levels a
    #   model family accepts; a model that matches gets +reasoning_effort+
    #   on every request, translated to a level it has
    # - +ALWAYS_SEND_REASONING_EFFORT+ [Boolean] send it for every model
    # and MAY override +extra_request_params+ to add fields the vendor reads
    # beside the OpenAI ones.
    #
    # @example Defining a new OpenAI-compatible provider
    #   class MyProvider < OpenAICompatibleProvider
    #     API_BASE = "https://api.example.com/v1"
    #     SUPPORTED_MODELS = %w[example-model].freeze
    #     API_KEY_ENV = "EXAMPLE_API_KEY"
    #     PROVIDER_DISPLAY_NAME = "Example"
    #     USAGE_PROVIDER_KEY = "example"
    #   end
    #
    class OpenAICompatibleProvider < ModelInterface
      # Seconds to wait for the answer. Net::HTTP's own default, kept so that
      # a subclass that does not set it behaves as before.
      DEFAULT_TIMEOUT = 60

      # Seconds to wait for the connection.
      OPEN_TIMEOUT = 20

      # The request field that carries the seed.
      SEED_PARAM = :seed

      # Every reasoning level a caller may name, weakest first. `minimal`,
      # `medium` and `xhigh` come from OpenAI and Gemini, `max` from GLM; no
      # model has all of them.
      EFFORT_ORDER = %w[none minimal low medium high xhigh max].freeze

      # The levels a model family accepts, by a pattern on the model id. Empty
      # here: a vendor that serves reasoning models fills it in.
      MODEL_EFFORTS = {}.freeze

      # Whether a model outside MODEL_EFFORTS also gets `reasoning_effort`.
      ALWAYS_SEND_REASONING_EFFORT = false

      # The effort sent when the caller names none.
      DEFAULT_REASONING_EFFORT = "low"

      ##
      # Initialize a new OpenAI-compatible provider
      #
      # @param api_key [String, nil] API key (defaults to the subclass API_KEY_ENV var)
      # @param api_base [String, nil] API base URL (defaults to the subclass API_BASE)
      # @param timeout [Integer, nil] Seconds to wait for an answer (defaults to the subclass DEFAULT_TIMEOUT)
      # @param reasoning_effort [String, Symbol, nil] The effort for a call that names none
      # @param options [Hash] Additional options for the provider
      # @raise [AuthenticationError] if API key is not provided
      #
      def initialize(api_key: nil, api_base: nil, timeout: nil, reasoning_effort: nil, **options)
        super(api_key: api_key, api_base: api_base, **options)
        @api_key ||= ENV.fetch(self.class::API_KEY_ENV, nil)
        @api_base ||= api_base || self.class::API_BASE
        @timeout = timeout || self.class::DEFAULT_TIMEOUT
        @default_reasoning_effort = (reasoning_effort || self.class::DEFAULT_REASONING_EFFORT).to_s

        raise AuthenticationError, "#{provider_name} API key is required" unless @api_key
      end

      ##
      # Performs a chat completion using the vendor's OpenAI-compatible API
      #
      # @param messages [Array<Hash>] Conversation messages
      # @param model [String] Model id to use
      # @param tools [Array<Hash>, nil] Tools/functions available to the model
      # @param stream [Boolean] Whether to stream the response
      # @param kwargs [Hash] Additional parameters (temperature, max_tokens, etc.)
      # @return [Hash] Response in OpenAI format
      # @raise [ArgumentError] if model is not supported
      # @raise [APIError] if the API request fails
      #
      def perform_chat_completion(messages:, model:, tools: nil, stream: false, **kwargs, &block)
        validate_model(model)

        body = {
          model: model,
          messages: messages,
          stream: stream
        }

        if tools.present?
          body[:tools] = prepare_tools(tools)
          body[:tool_choice] = kwargs[:tool_choice] if kwargs[:tool_choice]
        end

        body[:temperature] = kwargs[:temperature] if kwargs[:temperature]
        body[:max_tokens] = kwargs[:max_tokens] if kwargs[:max_tokens]
        body[:top_p] = kwargs[:top_p] if kwargs[:top_p]
        body[:stop] = kwargs[:stop] if kwargs[:stop]
        body[:presence_penalty] = kwargs[:presence_penalty] if kwargs[:presence_penalty]
        body[:frequency_penalty] = kwargs[:frequency_penalty] if kwargs[:frequency_penalty]
        body[:user] = kwargs[:user] if kwargs[:user]
        body[:response_format] = kwargs[:response_format] if kwargs[:response_format]
        # An agent that fixes its seed asks for a repeatable answer; dropping
        # it here made the same agent repeatable on one provider and not on
        # the next.
        body[self.class::SEED_PARAM] = kwargs[:seed] if kwargs[:seed]
        body.merge!(extra_request_params(model, kwargs))

        if stream
          stream_response(body, &block)
        else
          make_request(body)
        end
      end

      ##
      # Streams a chat completion
      #
      # @param messages [Array<Hash>] Conversation messages
      # @param model [String] Model id to use
      # @param tools [Array<Hash>, nil] Available tools
      # @param kwargs [Hash] Additional parameters
      # @yield [Hash] Yields streaming chunks
      # @return [Hash] Final accumulated response
      #
      def perform_stream_completion(messages:, model:, tools: nil, **kwargs, &block)
        perform_chat_completion(
          messages: messages,
          model: model,
          tools: tools,
          stream: true,
          **kwargs,
          &block
        )
      end

      ##
      # Returns list of supported models
      #
      # @return [Array<String>] Supported model names
      #
      def supported_models
        self.class::SUPPORTED_MODELS
      end

      ##
      # Returns the provider name
      #
      # @return [String] The vendor display name
      #
      def provider_name
        self.class::PROVIDER_DISPLAY_NAME
      end

      ##
      # The effort this provider sends for a model, given what the caller asked.
      #
      # A level the model has is sent as it is. Any other becomes the nearest
      # level the model has that is not weaker, and the strongest one when
      # there is none: `medium` on a model with low/high/max is `high`,
      # `minimal` is `low`. A model MODEL_EFFORTS does not know gets the
      # caller's level unchanged.
      #
      # @param model [String] Model id
      # @param requested [String, Symbol, nil] Level the caller asked for
      # @return [String]
      #
      def reasoning_effort_for(model, requested)
        wanted = requested.to_s.downcase
        wanted = @default_reasoning_effort unless EFFORT_ORDER.include?(wanted)

        supported = efforts_of(model)
        return wanted if supported.nil? || supported.include?(wanted)

        rank = EFFORT_ORDER.index(wanted)
        supported.find { |level| EFFORT_ORDER.index(level) >= rank } || supported.last
      end

      private

      ##
      # Request fields the vendor reads beside the OpenAI ones. Here that is
      # `reasoning_effort`, for a model the vendor says reasons.
      #
      # A reasoning model left alone reasons at its own default, which is the
      # most expensive level on GLM, and the reasoning is billed as output. So
      # a model that reasons always gets a level, read in this order from the
      # agent's `reasoning_effort`, its `thinking_level`, and the provider's
      # default. A model that does not reason gets none, because a vendor may
      # reject the field for it.
      #
      # @param model [String] Model id of the request
      # @param kwargs [Hash] The call's parameters
      # @return [Hash] Fields merged into the request body
      # @private
      #
      def extra_request_params(model, kwargs)
        return {} unless self.class::ALWAYS_SEND_REASONING_EFFORT || efforts_of(model)

        { reasoning_effort: reasoning_effort_for(model, requested_effort(kwargs)) }
      end

      # The level the caller named, wherever the caller put it.
      def requested_effort(kwargs)
        reasoning = kwargs[:reasoning]
        kwargs[:reasoning_effort] ||
          (reasoning.is_a?(Hash) && (reasoning[:reasoning_effort] || reasoning["reasoning_effort"] ||
                                      reasoning[:effort] || reasoning["effort"])) ||
          kwargs[:thinking_level]
      end

      # The levels the model accepts, or nil for a model the table does not know.
      def efforts_of(model)
        self.class::MODEL_EFFORTS.find { |pattern, _| model.to_s.match?(pattern) }&.last
      end

      ##
      # The answer text of a message's `content`.
      #
      # Most vendors send a string. Some send a list of parts for a model that
      # reasons: the reasoning as one part and the answer as another. Only the
      # answer is kept, so the caller reads the same string from every vendor.
      #
      # @param content [String, Array, nil]
      # @return [String, nil]
      # @private
      #
      def text_of(content)
        return content unless content.is_a?(Array)

        content.filter_map do |part|
          next part if part.is_a?(String)
          next unless part.is_a?(Hash) && (part["type"] || part[:type]).to_s == "text"

          part["text"] || part[:text]
        end.join
      end

      ##
      # A connection to the vendor, with this provider's timeouts.
      #
      # @param uri [URI] The endpoint
      # @return [Net::HTTP]
      # @private
      #
      def http_for(uri)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = @timeout
        http
      end

      ##
      # Handles streaming responses (Server-Sent Events)
      #
      # @param body [Hash] Request body
      # @yield [Hash] Yields streaming chunks with type and content
      # @return [Hash] Final accumulated response
      # @private
      #
      def stream_response(body)
        body[:stream] = true

        accumulated_content = ""
        accumulated_tool_calls = []

        make_streaming_request(body) do |chunk|
          next unless chunk.start_with?("data: ")

          data = chunk[6..].strip

          if data == "[DONE]"
            yield({ type: "done", content: accumulated_content, tool_calls: accumulated_tool_calls }) if block_given?
            next
          end

          begin
            parsed = RAAF::Utils.parse_json(data)

            content = text_of(parsed.dig("choices", 0, "delta", "content"))
            if content && !content.empty?
              accumulated_content += content
              yield({ type: "content", content: content, accumulated_content: accumulated_content }) if block_given?
            end

            if parsed.dig("choices", 0, "delta", "tool_calls")
              tool_calls = parsed["choices"][0]["delta"]["tool_calls"]
              accumulated_tool_calls.concat(tool_calls)
              if block_given?
                yield({ type: "tool_calls", tool_calls: tool_calls, accumulated_tool_calls: accumulated_tool_calls })
              end
            end

            if parsed.dig("choices", 0, "finish_reason") && block_given?
              yield({
                type: "finish",
                finish_reason: parsed["choices"][0]["finish_reason"],
                content: accumulated_content,
                tool_calls: accumulated_tool_calls
              })
            end
          rescue JSON::ParserError => e
            log_debug("Failed to parse streaming chunk: #{e.message}",
                      provider: self.class.name,
                      error_class: e.class.name)
          end
        end

        { content: accumulated_content, tool_calls: accumulated_tool_calls }
      end

      ##
      # Makes a non-streaming request to the vendor API
      #
      # @param body [Hash] Request body
      # @return [Hash] Parsed response with normalized usage
      # @raise [APIError] on request failure
      # @private
      #
      def make_request(body)
        uri = URI("#{@api_base}/chat/completions")
        http = http_for(uri)

        request = Net::HTTP::Post.new(uri)
        request["Authorization"] = "Bearer #{@api_key}"
        request["Content-Type"] = "application/json"
        request.body = body.to_json

        response = http.request(request)

        handle_api_error(response, provider_name) unless response.code.start_with?("2")

        result = RAAF::Utils.parse_json(response.body)

        Array(result["choices"]).each do |choice|
          message = choice["message"]
          message["content"] = text_of(message["content"]) if message.is_a?(Hash) && message["content"].is_a?(Array)
        end

        if result["usage"]
          normalized_usage = RAAF::Usage::Normalizer.normalize(
            result,
            provider_name: self.class::USAGE_PROVIDER_KEY,
            model: result["model"] || body[:model]
          )
          result["usage"] = normalized_usage if normalized_usage
        end

        result
      end

      ##
      # Makes a streaming request to the vendor API
      #
      # @param body [Hash] Request body
      # @yield [String] Yields raw SSE lines
      # @private
      #
      def make_streaming_request(body)
        body[:stream] = true
        uri = URI("#{@api_base}/chat/completions")

        http_for(uri).start do |http|
          request = Net::HTTP::Post.new(uri)
          request["Authorization"] = "Bearer #{@api_key}"
          request["Content-Type"] = "application/json"
          request["Accept"] = "text/event-stream"
          request.body = body.to_json

          http.request(request) do |response|
            handle_api_error(response, provider_name) unless response.code.start_with?("2")

            response.read_body do |chunk|
              chunk.split("\n").each do |line|
                yield line if block_given?
              end
            end
          end
        end
      end

      ##
      # Handles vendor API errors with OpenAI-style error bodies
      #
      # @param response [HTTPResponse] API response
      # @param provider [String] Provider name
      # @raise [AuthenticationError] for 401 errors
      # @raise [RateLimitError] for 429 errors
      # @raise [APIError] for other 4xx errors
      # @private
      #
      def handle_api_error(response, provider)
        case response.code.to_i
        when 401
          raise AuthenticationError, "Invalid #{provider} API key"
        when 429
          retry_after = response["retry-after"] || response["x-ratelimit-reset"]
          raise RateLimitError, "#{provider} rate limit exceeded. Retry after: #{retry_after}"
        when 400
          begin
            error_data = JSON.parse(response.body)
            error_message = error_data.dig("error", "message") || response.body
          rescue StandardError
            error_message = response.body
          end
          raise APIError, "#{provider} API error: #{error_message}"
        else
          super
        end
      end
    end
  end
end
