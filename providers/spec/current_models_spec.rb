# frozen_string_literal: true

require "spec_helper"

# Model ids each vendor served or documented on 2026-11-04. Validation raises on
# an id missing from a provider's list, so a new model is unusable until it is here.
RSpec.describe "Current vendor models" do
  {
    RAAF::Models::ResponsesProvider => %w[gpt-6.1-sol gpt-6.1-terra gpt-6-luna gpt-5.6-sol gpt-5.5 gpt-5.4-mini o3],
    RAAF::Models::OpenAIProvider => %w[gpt-6.1-sol gpt-6-luna gpt-5.6-terra o3],
    RAAF::Models::AnthropicProvider => %w[claude-fable-5-1 claude-opus-5-5 claude-opus-5 claude-sonnet-5-5
                                          claude-haiku-5-5],
    RAAF::Models::GeminiProvider => %w[gemini-4-argon gemini-3.1-pro-preview gemini-3.1-flash-lite],
    RAAF::Models::XAIProvider => %w[grok-4.7 grok-4.6 grok-4.5 grok-4.3 grok-build-0.1 grok-4.20-0309-reasoning],
    RAAF::Models::DeepSeekProvider => %w[deepseek-flash],
    RAAF::Models::MoonshotProvider => %w[kimi-k3.1-pro kimi-k3.1-pro-highspeed kimi-k3 kimi-k2.7-code kimi-k2.6],
    RAAF::Models::GLMProvider => %w[glm-5.3 glm-5.3-flash glm-5.3-flashx glm-5.2 glm-5.1],
    RAAF::Models::QwenProvider => %w[qwen3.8-max qwen3.8-flash qwen3.7-flash],
    RAAF::Models::CohereProvider => %w[command-a-plus-05-2026 command-a-03-2025 command-a-reasoning-08-2025],
    RAAF::Models::GroqProvider => %w[openai/gpt-oss-120b openai/gpt-oss-20b qwen/qwen3.8-27b]
  }.each do |provider, models|
    it "#{provider.name} lists the current ids" do
      expect(provider::SUPPORTED_MODELS).to include(*models)
    end
  end

  it "treats new GPT-5 and GPT-6 models as reasoning models, so temperature is not sent" do
    expect(RAAF::Models::ResponsesProvider::REASONING_MODELS)
      .to include("gpt-6.1-sol", "gpt-6-luna", "gpt-5.6-terra", "o3")
  end
end
