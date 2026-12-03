# frozen_string_literal: true

require "raaf-core"
require "mcp"

require_relative "mcp/version"
require_relative "mcp/errors"
require_relative "mcp/tool_result"
require_relative "mcp/tool_factory"
require_relative "mcp/server"

module RAAF

  ##
  # Gives RAAF agents the tools of a Model Context Protocol server.
  #
  # The official MCP Ruby SDK (the `mcp` gem, top-level `::MCP`) speaks the
  # protocol. This module adds what an agent needs on top: each server tool as
  # a RAAF::FunctionTool, a server that connects on first use and reconnects
  # after a dropped session, an optional cache for the tool listing, and one
  # shared connection per server per process.
  #
  # @example A remote server, for a plain agent
  #   server = RAAF::MCP.server(
  #     name: "docs",
  #     url: "https://mcp.example.com/mcp",
  #     headers: { "Authorization" => "Bearer #{ENV.fetch('DOCS_TOKEN')}" }
  #   )
  #   agent = RAAF::Agent.new(name: "Helper", instructions: "...", tools: server.tools)
  #
  # @example A local server started as a subprocess
  #   server = RAAF::MCP.server(name: "files", command: "npx",
  #                             args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"])
  #
  module MCP

    @servers = {}
    @servers_lock = Mutex.new

    class << self

      ##
      # The process-wide server for this configuration, created on first use.
      #
      # Two calls with the same configuration share one server, and so one
      # connection or subprocess. Use {Server.new} for a server of your own,
      # which you then close yourself.
      #
      # @param options [Hash] see {Server#initialize}
      # @return [Server]
      def server(**options)
        key = Server.pool_key(options)
        @servers_lock.synchronize { @servers[key] ||= Server.new(**options) }
      end

      ##
      # Closes every shared server: connections, sessions and subprocesses.
      # Runs at exit; call it yourself after forking or in tests.
      def close_all
        servers = @servers_lock.synchronize do
          @servers.values.tap { @servers = {} }
        end
        servers.each(&:close)
      end

    end

    at_exit { close_all }

  end

end
