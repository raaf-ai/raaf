# frozen_string_literal: true

$VERBOSE = nil

require "bundler/setup"

ENV["RAAF_LOG_LEVEL"] = "fatal"
ENV["OPENAI_API_KEY"] = "test-api-key" if ENV["OPENAI_API_KEY"].to_s.empty?

require "raaf-mcp"
require "faraday/rack"
require_relative "fixtures/test_server"

module MCPSpecHelpers

  FIXTURE_SERVER = File.expand_path("fixtures/test_server.rb", __dir__)

  # A server that runs the fixture as a subprocess over stdio.
  def stdio_server(**options)
    RAAF::MCP::Server.new(name: "test", command: RbConfig.ruby, args: [FIXTURE_SERVER], **options)
  end

  # A server that reaches the fixture over Streamable HTTP, served in process.
  def http_server(**options)
    app = ::MCP::Server::Transports::StreamableHTTPTransport.new(TestServer.build, dns_rebinding_protection: false)
    server = RAAF::MCP::Server.new(name: "test", url: "http://localhost/mcp", **options)
    server.instance_variable_set(:@rack_app, app)
    server.define_singleton_method(:build_transport) do
      rack_app = @rack_app
      ::MCP::Client::HTTP.new(url: "http://localhost/mcp") { |faraday| faraday.adapter(:rack, rack_app) }
    end
    server
  end

end

RSpec.configure do |config|
  config.include MCPSpecHelpers
  config.expect_with(:rspec) { |c| c.include_chain_clauses_in_custom_matcher_descriptions = true }
  config.mock_with(:rspec) { |m| m.verify_partial_doubles = true }
  config.disable_monkey_patching!
  config.order = :random
  config.after { RAAF::MCP.close_all }
end
