# frozen_string_literal: true

RSpec.describe RAAF::MCP::ToolFactory do
  let(:server) { instance_double(RAAF::MCP::Server) }
  let(:definition) do
    {
      "name" => "search.issues",
      "description" => "Finds issues",
      "input_schema" => {
        "$schema" => "http://json-schema.org/draft-07/schema#",
        "type" => "object",
        "properties" => { "query" => { "type" => "string" }, "limit" => { "type" => "integer" } },
        "required" => ["query"],
        "additionalProperties" => false
      },
      "output_schema" => nil
    }
  end

  let(:tool) { described_class.build(server, definition, prefix: "tracker_") }

  it "names the tool after the server and the server tool, in characters function names allow" do
    expect(tool.name).to eq("tracker_search_issues")
  end

  it "keeps the server's schema, with symbol keys and without $schema" do
    expect(tool.parameters).to eq(
      type: "object",
      properties: { query: { type: "string" }, limit: { type: "integer" } },
      required: ["query"],
      additionalProperties: false
    )
  end

  it "opts out of strict mode, so optional parameters stay optional" do
    expect(tool.strict).to be(false)
  end

  it "calls the server by the tool's own name" do
    allow(server).to receive(:call_tool).and_return("found")

    expect(tool.call(query: "bug")).to eq("found")
    expect(server).to have_received(:call_tool).with("search.issues", { query: "bug" }, output_schema: nil)
  end

  it "gives a tool without an input schema an empty object schema" do
    bare = described_class.build(server, definition.merge("input_schema" => nil), prefix: nil)

    expect(bare.parameters).to eq(type: "object", properties: {})
  end

  it "cuts the name to 64 characters" do
    long = described_class.build(server, definition.merge("name" => "x" * 80), prefix: "p_")

    expect(long.name.length).to eq(64)
  end
end
