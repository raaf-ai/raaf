# frozen_string_literal: true

module RAAF
  module DSL
    # Gives a DSL agent the tools of MCP servers.
    #
    #   class SupportAgent < RAAF::DSL::Agent
    #     agent_name "Support"
    #     model "gpt-4o"
    #
    #     mcp_server :docs,
    #                url: "https://mcp.example.com/mcp",
    #                headers: -> { { "Authorization" => "Bearer #{api_token}" } },
    #                allowed_tools: %w[search fetch]
    #   end
    #
    # Each server's tools join the agent's own, named `<server>_<tool>`. The
    # server's instructions are appended to the agent's instructions, unless
    # the server is declared with `instructions: false`.
    #
    # An option given as a Proc is evaluated on the agent instance, so it can
    # read context, such as a per-tenant token. Servers are shared per process
    # (see RAAF::MCP.server): agents that declare the same server use one
    # connection.
    #
    # The client lives in the raaf-mcp gem, which this loads on first use.
    module AgentMCPIntegration
      def self.included(base)
        base.extend(ClassMethods)
      end

      module ClassMethods
        # Declares an MCP server whose tools the agent may use.
        #
        # @param name [Symbol, String] the server's name, also the tool name prefix
        # @param optional [Boolean] true lets the agent run without this
        #   server's tools when it cannot be reached; the failure is logged
        # @param instructions [Boolean] false leaves out the server's instructions
        # @param options [Hash] connection settings, see RAAF::MCP::Server#initialize:
        #   url:, headers:, command:, args:, env:, allowed_tools:, prefix:, timeout:, cache:, cache_ttl:
        def mcp_server(name, optional: false, instructions: true, **options)
          _mcp_servers_config << { name: name.to_s, optional: optional, instructions: instructions, options: options }
        end

        def _mcp_servers_config
          @_mcp_servers_config ||= Concurrent::Array.new
        end
      end

      # The agent's own tools, followed by those of its MCP servers.
      def build_tools_from_config
        super + mcp_server_entries.flat_map { |entry| mcp_tools_of(entry) }
      end

      # The `<mcp_instructions>` block for the agent's instructions, or nil
      # when no server with tools sent any.
      def mcp_instructions
        servers = mcp_server_entries.select { |entry| entry[:config][:instructions] }.filter_map do |entry|
          text = mcp_safely(entry) { entry[:server].instructions if entry[:server].tools.any? }
          next if text.nil?

          indented = text.strip.gsub(/^/, "    ")
          %(  <server name="#{entry[:server].name}">\n#{indented}\n  </server>)
        end
        return if servers.empty?

        "<mcp_instructions>\n#{servers.join("\n")}\n</mcp_instructions>"
      end

      private

      def mcp_server_entries
        @mcp_server_entries ||= begin
          configs = self.class._mcp_servers_config
          configs.empty? ? [] : configs.map { |config| { config: config, server: build_mcp_server(config) } }
        end
      end

      def build_mcp_server(config)
        require_raaf_mcp
        options = config[:options].transform_values do |value|
          value.is_a?(Proc) ? instance_exec(&value) : value
        end
        RAAF::MCP.server(name: config[:name], **options)
      end

      def mcp_tools_of(entry)
        mcp_safely(entry) { entry[:server].tools } || []
      end

      # Runs the block; for an optional server, a failure is logged and gives nil.
      def mcp_safely(entry)
        yield
      rescue RAAF::MCP::Error, ::MCP::Client::ServerError => e
        raise unless entry[:config][:optional]

        RAAF.logger.warn("[RAAF] MCP server #{entry[:server].name} unavailable, continuing without it: #{e.message}")
        nil
      end

      def require_raaf_mcp
        require "raaf-mcp"
      rescue LoadError
        raise LoadError, "mcp_server needs the raaf-mcp gem: add gem \"raaf-mcp\" to your Gemfile"
      end
    end
  end
end
