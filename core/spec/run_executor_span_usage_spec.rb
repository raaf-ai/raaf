# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::RunExecutor, "#populate_span_usage" do
  let(:executor) { described_class.allocate }
  let(:span) { { attributes: {} } }

  def result_with(usage)
    Struct.new(:usage).new(usage)
  end

  it "writes how much of the input the provider read from its cache" do
    executor.send(:populate_span_usage, span, result_with(
      input_tokens: 6000, output_tokens: 10, total_tokens: 6010, input_tokens_details: { cached_tokens: 4096 }
    ))

    expect(span[:attributes]).to include(input_tokens: 6000, cached_input_tokens: 4096)
  end

  it "writes no cache count for a run without cached input" do
    executor.send(:populate_span_usage, span, result_with(input_tokens: 6000, output_tokens: 10, total_tokens: 6010))

    expect(span[:attributes]).not_to have_key(:cached_input_tokens)
  end

  it "writes what Anthropic read from and wrote to its cache, beside the input" do
    usage = { input_tokens: 200, output_tokens: 10, total_tokens: 210,
              cache_read_input_tokens: 9000, cache_creation_input_tokens: 1200 }
    executor.send(:populate_span_usage, span, result_with(usage))

    expect(span[:attributes]).to include(cache_read_input_tokens: 9000, cache_creation_input_tokens: 1200)
  end

  it "writes neither for a run without them" do
    executor.send(:populate_span_usage, span, result_with(input_tokens: 200, output_tokens: 10))

    expect(span[:attributes].keys).not_to include(:cache_read_input_tokens, :cache_creation_input_tokens)
  end
end
