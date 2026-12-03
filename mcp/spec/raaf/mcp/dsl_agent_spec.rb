# frozen_string_literal: true

require "raaf-dsl"

RSpec.describe "mcp_server in a DSL agent" do
  let(:fixture) { MCPSpecHelpers::FIXTURE_SERVER }

  def agent_class(&block)
    Class.new(RAAF::DSL::Agent) do
      agent_name "McpAgent"
      model "gpt-4o"
      static_instructions "You help."
      class_eval(&block)
    end
  end

  it "gives the agent the server's tools next to its own" do
    path = fixture
    agent = agent_class { mcp_server :test, command: RbConfig.ruby, args: [path], allowed_tools: %w[echo add] }.new

    expect(agent.tools.map(&:name)).to contain_exactly("test_echo", "test_add")
  end

  it "appends the server's instructions to the agent's" do
    path = fixture
    agent = agent_class { mcp_server :test, command: RbConfig.ruby, args: [path] }.new

    expect(agent.build_instructions).to eq(<<~TEXT.chomp)
      You help.

      <mcp_instructions>
        <server name="test">
          #{TestServer::INSTRUCTIONS}
        </server>
      </mcp_instructions>
    TEXT
  end

  it "leaves the instructions out when asked" do
    path = fixture
    agent = agent_class { mcp_server :test, command: RbConfig.ruby, args: [path], instructions: false }.new

    expect(agent.build_instructions).to eq("You help.")
  end

  it "evaluates an option given as a Proc on the agent" do
    path = fixture
    klass = agent_class do
      mcp_server :test, command: RbConfig.ruby, args: -> { [path] }, allowed_tools: -> { tool_list }
    end
    klass.define_method(:tool_list) { %w[echo] }

    expect(klass.new.tools.map(&:name)).to eq(["test_echo"])
  end

  it "runs without an optional server that cannot be reached" do
    agent = agent_class { mcp_server :down, command: RbConfig.ruby, args: ["-e", "exit 1"], optional: true }.new

    expect(agent.tools).to eq([])
    expect(agent.build_instructions).to eq("You help.")
  end

  it "fails when a required server cannot be reached" do
    agent = agent_class { mcp_server :down, command: RbConfig.ruby, args: ["-e", "exit 1"] }.new

    expect { agent.tools }.to raise_error(RAAF::MCP::ConnectionError)
  end

  it "hands the tools to the Responses API without strict mode" do
    path = fixture
    agent = agent_class { mcp_server :test, command: RbConfig.ruby, args: [path], allowed_tools: %w[echo] }.new
    provider = RAAF::Models::ResponsesProvider.new(api_key: "test")

    converted = provider.send(:convert_tools, agent.tools)[:tools]

    expect(converted).to eq([{
                              type: "function",
                              name: "test_echo",
                              description: "Repeats a message",
                              parameters: {
                                type: "object",
                                properties: { message: { type: "string" }, shout: { type: "boolean" } },
                                required: ["message"]
                              },
                              strict: false
                            }])
  end
end
