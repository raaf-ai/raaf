# frozen_string_literal: true

require "digest"
require "json"
require "monitor"

module RAAF

  module MCP

    ##
    # One MCP server an agent can use: over Streamable HTTP (`url:`) or as a
    # subprocess speaking stdio (`command:`).
    #
    # The server connects the first time it is needed: to list its tools, or to
    # call one when the listing came from the cache. A failed connect or an
    # expired session is retried once on a new connection, and so is a failed
    # listing. A tool call that fails in transit is not: the server may have
    # run it already. Requests are
    # serialized, so a server is safe to share between threads, and between the
    # parallel tool calls of one agent turn.
    #
    # @example
    #   server = RAAF::MCP::Server.new(name: "docs", url: "https://mcp.example.com/mcp",
    #                                  allowed_tools: %w[search fetch])
    #   server.tools        # => [RAAF::FunctionTool docs_search, docs_fetch]
    #   server.instructions # => the server's own guidance, or nil
    #   server.close
    class Server

      include RAAF::Logger

      # Errors from the transport: the request may or may not have reached the server.
      TRANSPORT_ERRORS = [::MCP::Client::RequestHandlerError, IOError, SystemCallError].freeze

      attr_reader :name

      # Settings and their defaults; see {#initialize}.
      DEFAULTS = {
        url: nil, headers: {}, command: nil, args: [], env: nil,
        allowed_tools: nil, prefix: true, timeout: 30, cache: nil, cache_ttl: 3600
      }.freeze

      ##
      # @param name [String, Symbol] what the server is called here: the prefix
      #   of its tool names, and the name in logs and errors
      # @param options [Hash] the server's settings:
      # @option options [String] :url Streamable HTTP endpoint of a remote server
      # @option options [Hash] :headers HTTP headers sent with every request, such as Authorization
      # @option options [String] :command executable that starts a local server
      # @option options [Array<String>] :args arguments for the command
      # @option options [Hash] :env environment for the subprocess
      # @option options [Array<String>] :allowed_tools server tool names to offer;
      #   leave it out to offer every tool the server lists
      # @option options [Boolean, String] :prefix true (the default) prefixes tool
      #   names with "<name>_", a String is used as the prefix, false uses the
      #   server's names as they are
      # @option options [Numeric] :timeout seconds a request may take (30)
      # @option options [#fetch] :cache a cache store such as Rails.cache: the tool
      #   listing and instructions are kept there, so an agent can start without
      #   waiting for the server
      # @option options [Integer] :cache_ttl seconds the listing stays cached (3600)
      def initialize(name:, **options)
        unknown = options.keys - DEFAULTS.keys
        raise ArgumentError, "MCP server #{name}: unknown option #{unknown.join(", ")}" if unknown.any?

        @name = name.to_s
        @config = DEFAULTS.merge(options)
        url, command = @config.values_at(:url, :command)
        raise ArgumentError, "MCP server #{name}: give either url: or command:, not both" if url && command
        raise ArgumentError, "MCP server #{name}: give url: or command:" unless url || command

        @monitor = Monitor.new
        @client = nil
      end

      ##
      # The key under which {MCP.server} shares a server: every setting that
      # changes which tools it offers or how it reaches the server.
      def self.pool_key(options)
        Digest::SHA256.hexdigest(JSON.generate(options.sort_by { |key, _| key.to_s }.map { |k, v| [k.to_s, v.to_s] }))
      end

      # @return [Array<RAAF::FunctionTool>] the offered tools, as agent tools
      def tools
        @monitor.synchronize do
          @tools ||= listing["tools"]
                     .select { |definition| offered?(definition["name"]) }
                     .map { |definition| ToolFactory.build(self, definition, prefix: tool_prefix) }
        end
      end

      # @return [String, nil] the instructions the server sent with its handshake
      def instructions
        text = listing["instructions"]
        text unless text.nil? || text.strip.empty?
      end

      ##
      # Calls a tool on the server.
      #
      # @param tool_name [String] the tool's name on the server
      # @param arguments [Hash] the arguments from the model
      # @return [Hash, Array, String, nil] see {ToolResult.parse}
      # @raise [ToolCallError] when the server reports that the tool failed
      def call_tool(tool_name, arguments = {}, output_schema: nil)
        response = request(retry_on: [::MCP::Client::SessionExpiredError]) do |client|
          client.call_tool(name: tool_name, arguments: stringify_keys(arguments))
        end
        ToolResult.parse(response["result"], tool_name: tool_name, output_schema: output_schema)
      end

      # @return [Boolean] whether a connection is open
      def connected?
        @monitor.synchronize { !@client.nil? }
      end

      # Closes the connection: ends the HTTP session or stops the subprocess.
      # The next request opens a new one.
      def close
        @monitor.synchronize do
          client = @client
          @client = nil
          client&.transport&.close
        rescue StandardError => e
          log_warn("Closing MCP server failed", server: @name, error: e.message)
        end
      end

      def inspect
        "#<#{self.class.name} #{@name} #{@config[:url] || @config[:command]}>"
      end

      private

      # The raw listing, from the cache or the server:
      # { "tools" => [{ "name", "description", "input_schema", "output_schema" }], "instructions" => String }
      def listing
        @monitor.synchronize do
          @listing ||= if @config[:cache]
                         @config[:cache].fetch(cache_key, expires_in: @config[:cache_ttl]) { fetch_listing }
                       else
                         fetch_listing
                       end
        end
      end

      def fetch_listing
        request(retry_on: TRANSPORT_ERRORS) do |client|
          {
            "tools" => client.tools.map do |tool|
              {
                "name" => tool.name,
                "description" => tool.description,
                "input_schema" => tool.input_schema,
                "output_schema" => tool.output_schema
              }
            end,
            "instructions" => client.instructions
          }
        end
      end

      # Runs a request on an open connection, opening one when needed. Opening
      # is retried once, and so is the request itself when it fails with one
      # of `retry_on`. Any other transport failure closes the connection and is
      # raised as a {ConnectionError}.
      def request(retry_on:)
        @monitor.synchronize do
          attempts = 0
          begin
            attempts += 1
            connection = nil
            connection = connect_client
            yield connection
          rescue *TRANSPORT_ERRORS => e
            close
            retry if attempts < 2 && (connection.nil? || retry_on.any? { |klass| e.is_a?(klass) })
            raise ConnectionError, "MCP server #{@name} failed: #{e.message}"
          end
        end
      end

      def connect_client
        return @client if @client

        transport = build_transport
        client = ::MCP::Client.new(transport: transport)
        begin
          client.connect(client_info: { name: "raaf", version: RAAF::MCP::VERSION })
        rescue StandardError
          transport.close # a subprocess that failed its handshake must not linger
          raise
        end
        @client = client
      end

      def build_transport
        url, timeout = @config.values_at(:url, :timeout)
        if url
          ::MCP::Client::HTTP.new(url: url, headers: @config[:headers] || {}) do |faraday|
            faraday.options.timeout = timeout
            faraday.options.open_timeout = timeout
          end
        else
          ::MCP::Client::Stdio.new(command: @config[:command], args: Array(@config[:args]),
                                   env: @config[:env], read_timeout: timeout)
        end
      end

      def offered?(tool_name)
        allowed = @config[:allowed_tools]
        allowed.nil? || allowed.map(&:to_s).include?(tool_name)
      end

      def tool_prefix
        case @config[:prefix]
        when true then "#{@name}_"
        when String then @config[:prefix]
        end
      end

      # Hashes every setting that changes the listing, so a token in the
      # headers never appears in the key itself.
      def cache_key
        source = @config.slice(:url, :headers, :command, :args, :env)
        "raaf/mcp/listing/#{Digest::SHA256.hexdigest(JSON.generate(source))}"
      end

      def stringify_keys(arguments)
        (arguments || {}).to_h { |key, value| [key.to_s, value] }
      end

    end

  end

end
