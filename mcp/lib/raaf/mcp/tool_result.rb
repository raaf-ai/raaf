# frozen_string_literal: true

require "json"

module RAAF

  module MCP

    ##
    # Turns the result of an MCP `tools/call` into what the agent gets back.
    #
    # Structured content wins when the server sends it. Otherwise the text parts
    # are joined; text that holds JSON is parsed when the tool declares no output
    # schema, because agents expect an object there, not a string of one. A
    # result marked `isError` raises {ToolCallError}, so the runner hands the
    # message to the model as a failed tool call.
    module ToolResult

      module_function

      # @param result [Hash] the JSON-RPC `result` member of the response
      # @param tool_name [String] the tool's name on the server, for messages
      # @param output_schema [Hash, nil] the tool's declared output schema
      # @return [Hash, Array, String, nil]
      # @raise [ToolCallError] when the server marked the result as an error
      def parse(result, tool_name:, output_schema: nil)
        result ||= {}
        text = text_of(result["content"])
        raise ToolCallError, error_message(text, tool_name) if result["isError"]
        return result["structuredContent"] unless result["structuredContent"].nil?

        decode(text, parse_json: output_schema.nil?)
      end

      def error_message(text, tool_name)
        text.empty? ? "MCP tool #{tool_name} returned an error" : text
      end

      # Empty text is no result; JSON text becomes the object it holds.
      def decode(text, parse_json:)
        return nil if text.empty?
        return text unless parse_json && text.start_with?("{", "[")

        JSON.parse(text)
      rescue JSON::ParserError
        text
      end

      def text_of(content)
        Array(content).filter_map { |part| part_text(part) }.join("\n").strip
      end

      def part_text(part)
        case part["type"]
        when "text" then part["text"]
        when "resource" then resource_text(part["resource"] || {})
        when "resource_link" then "[resource link: #{part["uri"]}]"
        else omitted(part["type"], part["mimeType"])
        end
      end

      def resource_text(resource)
        resource["text"] || omitted("resource #{resource["uri"]}", resource["mimeType"])
      end

      # Names content the agent cannot read, with its type when the server gave one.
      def omitted(kind, mime_type)
        mime_type ? "[#{kind} content (#{mime_type}) omitted]" : "[#{kind} content omitted]"
      end

    end

  end

end
