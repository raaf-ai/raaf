# frozen_string_literal: true

module RAAF

  module MCP

    ##
    # Builds the RAAF::FunctionTool that stands for one MCP server tool.
    #
    # The name the model sees is the server tool's name, prefixed with the
    # server's name unless the server is configured without a prefix, and
    # reduced to what function names allow (letters, digits, `_` and `-`, at
    # most 64 characters). The tool still calls the server by its own name.
    #
    # The input schema is passed on as written, with `strict: false`: strict
    # mode would make every optional parameter required, and server schemas
    # are not written for it.
    module ToolFactory

      NAME_LIMIT = 64

      module_function

      # @param server [Server] the server that runs the tool
      # @param definition [Hash] the tool as listed: "name", "description",
      #   "input_schema" and "output_schema", with string keys
      # @param prefix [String, nil] prefix for the name the model sees
      # @return [RAAF::FunctionTool]
      def build(server, definition, prefix:)
        remote_name = definition["name"]
        output_schema = definition["output_schema"]

        callable = lambda do |**arguments|
          server.call_tool(remote_name, arguments, output_schema: output_schema)
        end

        RAAF::FunctionTool.new(
          callable,
          name: function_name(remote_name, prefix),
          description: definition["description"].to_s,
          parameters: parameters(definition["input_schema"]),
          strict: false
        )
      end

      def function_name(remote_name, prefix)
        "#{prefix}#{remote_name}".gsub(/[^a-zA-Z0-9_-]/, "_")[0, NAME_LIMIT]
      end

      # The schema with symbol keys, the way every RAAF provider reads tool
      # parameters, and always an object with properties.
      def parameters(schema)
        params = deep_symbolize(schema.is_a?(Hash) ? schema : {})
        params.delete(:$schema)
        params[:type] ||= "object"
        params[:properties] ||= {}
        params
      end

      def deep_symbolize(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_sym, deep_symbolize(item)] }
        when Array then value.map { |item| deep_symbolize(item) }
        else value
        end
      end

    end

  end

end
