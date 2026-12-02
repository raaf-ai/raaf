# frozen_string_literal: true

require "spec_helper"

# A whole run behind a FallbackProvider: the first turn is answered by the
# first route, which then gives up, so the second turn is answered by the
# second. The run has to keep the two apart, or it is costed as if one model
# answered both.
RSpec.describe RAAF::Models::FallbackProvider, "#chat_completion" do
  let(:provider_class) do
    Class.new(RAAF::Models::ModelInterface) do
      def initialize(name, answers)
        @name = name
        @answers = answers
        super()
      end

      def provider_name = @name

      def supported_models = ["any"]

      def perform_chat_completion(messages:, model:, **_kwargs)
        answer = @answers.shift
        raise RAAF::Models::ServerError, "#{@name} is down" unless answer

        { "model" => model, "choices" => [{ "message" => answer[:message] }], "usage" => answer[:usage] }
      end
    end
  end

  let(:first) do
    tool_call = { "role" => "assistant", "content" => nil,
                  "tool_calls" => [{ "id" => "call_1", "type" => "function",
                                     "function" => { "name" => "lookup", "arguments" => "{}" } }] }

    provider_class.new("First", [{ message: tool_call,
                                   usage: { input_tokens: 100, output_tokens: 20, total_tokens: 120 } }])
                  .tap { |provider| provider.configure_retry(base_delay: 0, max_delay: 0) }
  end
  let(:second) do
    provider_class.new("Second", [{ message: { "role" => "assistant", "content" => "done" },
                                    usage: { input_tokens: 300, output_tokens: 30, total_tokens: 330 } }])
  end
  let(:agent) do
    RAAF::Agent.new(name: "Assistant", instructions: "Help", model: "model-one").tap do |agent|
      agent.add_tool(RAAF::FunctionTool.new(proc { "found" }, name: "lookup", description: "Look it up"))
    end
  end
  let(:fallback) do
    described_class.new(routes: [{ provider: first, model: "model-one" }, { provider: second, model: "model-two" }])
  end

  before { described_class.reset_cooldowns! }

  it "keeps the usage of each route that answered a turn of a run" do
    result = RAAF::Runner.new(agent: agent, provider: fallback).run("Look it up")

    expect(result.usage).to include(input_tokens: 400, output_tokens: 50, total_tokens: 450)
    expect(result.usage[:served_by]).to contain_exactly(
      a_hash_including(provider: "First", model: "model-one", failover: false, turns: 1,
                       input_tokens: 100, output_tokens: 20),
      a_hash_including(provider: "Second", model: "model-two", failover: true, turns: 1,
                       input_tokens: 300, output_tokens: 30)
    )
  end
end
