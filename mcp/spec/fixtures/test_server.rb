# frozen_string_literal: true

# A small MCP server the specs talk to: over stdio when this file is run, and
# as a Rack app when it is required (see TestServer.build).
require "mcp"

module TestServer

  INSTRUCTIONS = "Use echo to repeat text."

  module_function

  def build
    ::MCP::Server.new(name: "test_server", instructions: INSTRUCTIONS, tools: tools)
  end

  def tools
    [echo, add, failing, json_text]
  end

  def echo
    ::MCP::Tool.define(
      name: "echo",
      description: "Repeats a message",
      input_schema: {
        type: "object",
        properties: { message: { type: "string" }, shout: { type: "boolean" } },
        required: ["message"]
      }
    ) do |message:, shout: false, **|
      ::MCP::Tool::Response.new([{ type: "text", text: shout ? message.upcase : message }])
    end
  end

  def add
    ::MCP::Tool.define(
      name: "add",
      description: "Adds two numbers",
      input_schema: {
        type: "object",
        properties: { a: { type: "number" }, b: { type: "number" } },
        required: %w[a b]
      },
      output_schema: { type: "object", properties: { sum: { type: "number" } }, required: ["sum"] }
    ) do |a:, b:, **|
      ::MCP::Tool::Response.new([{ type: "text", text: (a + b).to_s }], structured_content: { sum: a + b })
    end
  end

  def failing
    ::MCP::Tool.define(name: "failing", description: "Always fails") do |**|
      ::MCP::Tool::Response.new([{ type: "text", text: "the database is down" }], error: true)
    end
  end

  def json_text
    ::MCP::Tool.define(name: "json_text", description: "Returns JSON as text") do |**|
      ::MCP::Tool::Response.new([{ type: "text", text: '{"ok":true}' }])
    end
  end

end

MCP::Server::Transports::StdioTransport.new(TestServer.build).open if $PROGRAM_NAME == __FILE__
