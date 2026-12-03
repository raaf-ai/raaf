# frozen_string_literal: true

RSpec.describe RAAF::MCP::ToolResult do
  def parse(result, output_schema: nil)
    described_class.parse(result, tool_name: "lookup", output_schema: output_schema)
  end

  it "returns structured content when the server sends it" do
    result = { "content" => [{ "type" => "text", "text" => "5" }], "structuredContent" => { "sum" => 5 } }

    expect(parse(result)).to eq("sum" => 5)
  end

  it "joins the text parts" do
    result = { "content" => [{ "type" => "text", "text" => "one" }, { "type" => "text", "text" => "two" }] }

    expect(parse(result)).to eq("one\ntwo")
  end

  it "parses JSON text when the tool declares no output schema" do
    expect(parse({ "content" => [{ "type" => "text", "text" => '[{"id":1}]' }] })).to eq([{ "id" => 1 }])
  end

  it "keeps JSON text as text when the tool declares an output schema" do
    result = { "content" => [{ "type" => "text", "text" => '{"id":1}' }] }

    expect(parse(result, output_schema: { "type" => "object" })).to eq('{"id":1}')
  end

  it "keeps text that only looks like JSON" do
    expect(parse({ "content" => [{ "type" => "text", "text" => "{not json" }] })).to eq("{not json")
  end

  it "returns nil for an empty result" do
    expect(parse({ "content" => [] })).to be_nil
  end

  it "describes content it cannot pass on as text" do
    result = { "content" => [{ "type" => "image", "mimeType" => "image/png", "data" => "..." }] }

    expect(parse(result)).to eq("[image content (image/png) omitted]")
  end

  it "uses the text of an embedded resource" do
    result = { "content" => [{ "type" => "resource", "resource" => { "uri" => "file:///a", "text" => "body" } }] }

    expect(parse(result)).to eq("body")
  end

  it "raises the server's message for a result marked as an error" do
    result = { "isError" => true, "content" => [{ "type" => "text", "text" => "not found" }] }

    expect { parse(result) }.to raise_error(RAAF::MCP::ToolCallError, "not found")
  end

  it "raises a general message for an error without text" do
    expect { parse({ "isError" => true }) }
      .to raise_error(RAAF::MCP::ToolCallError, "MCP tool lookup returned an error")
  end
end
