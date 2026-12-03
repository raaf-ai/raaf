# frozen_string_literal: true

require_relative "lib/raaf/mcp/version"

Gem::Specification.new do |spec|
  spec.name = "raaf-mcp"
  spec.version = RAAF::MCP::VERSION
  spec.authors = ["Bert Hajee"]
  spec.email = ["bert.hajee@enterprisemodules.com"]

  spec.summary = "MCP server tools for Ruby AI Agents Factory agents"
  spec.description = "Connects RAAF agents to Model Context Protocol servers over Streamable HTTP or stdio, " \
                     "and offers each server tool to the agent as a RAAF function tool."
  spec.homepage = "https://github.com/raaf-ai/ruby-ai-agents-factory"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/raaf-ai/ruby-ai-agents-factory"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.chdir(__dir__) do
    `git ls-files -z`.split("\x0").reject do |f|
      (File.expand_path(f) == __FILE__) || f.start_with?(*%w[bin/ test/ spec/ features/ .git .github Gemfile])
    end
  end
  spec.require_paths = ["lib"]

  # The official MCP Ruby SDK does the protocol: handshake and version
  # negotiation, pagination, and both transports.
  spec.add_dependency "event_stream_parser", ">= 1.0", "< 2.0" # SSE responses over Streamable HTTP
  spec.add_dependency "faraday", "~> 2.0"                      # the SDK's HTTP transport
  spec.add_dependency "mcp", ">= 1.7", "< 2.0"
  spec.add_dependency "raaf-core", "0.1.0"
end
