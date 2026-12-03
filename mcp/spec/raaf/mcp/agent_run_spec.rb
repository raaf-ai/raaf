# frozen_string_literal: true

RSpec.describe "an agent run that calls an MCP tool" do
  # Answers the first turn with a call to the MCP echo tool and the second
  # with text, and keeps what each turn was sent.
  let(:provider_class) do
    Class.new(RAAF::Models::ResponsesProvider) do
      attr_reader :calls

      def initialize
        super(api_key: "test")
        @calls = []
      end

      def responses_completion(**kwargs)
        @calls << kwargs
        output = if @calls.size == 1
                   [{ type: "function_call", name: "test_echo", call_id: "call_1",
                      arguments: '{"message":"hello","shout":true}' }]
                 else
                   [{ type: "message", role: "assistant", content: [{ type: "output_text", text: "Done" }] }]
                 end
        { id: "resp_#{@calls.size}", output: output, usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 } }
      end
    end
  end

  it "runs the tool on the server and gives its result to the model" do
    server = stdio_server(allowed_tools: %w[echo])
    agent = RAAF::Agent.new(name: "Helper", instructions: "Help", model: "gpt-4o", tools: server.tools)
    provider = provider_class.new

    RAAF::Runner.new(agent: agent, provider: provider).run("Shout hello")

    second_turn = provider.calls.last.to_s
    expect(provider.calls.size).to eq(2)
    expect(second_turn).to include("HELLO")
  ensure
    server&.close
  end
end
