# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Rails::Tracing::SpanReplayJob, type: :job do
  describe "the route the replayed span records" do
    subject(:attrs) { described_class.new.send(:build_span_attributes, replay, result, original) }

    let(:original) do
      instance_double(
        RAAF::Rails::Tracing::SpanRecord,
        span_attributes: {
          "agent.model" => "zai-org/GLM-5.3-Flash",
          "agent.conversation_messages" => '[{"role":"user","content":"Score"}]',
          "served_by.provider" => "Mistral",
          "served_by.model" => "zai-glm-5-3-flash",
          "served_by.region" => "eu",
          "served_by.failover" => true
        }
      )
    end
    let(:replay) do
      instance_double(RAAF::Rails::Tracing::SpanReplay, id: 1, original_span_id: "span_1", user_messages: nil,
                                                        configuration_changes: {})
    end

    context "when the replay ran on another route than the original" do
      let(:result) { { success: true, content: "{}", model: "zai-org/GLM-5.3-Flash", provider: :hetzner, region: nil } }

      it "names the replay's route, not the original's" do
        expect(attrs).to include("served_by.provider" => "hetzner", "served_by.model" => "zai-org/GLM-5.3-Flash")
        expect(attrs.keys).not_to include("served_by.region", "served_by.failover")
      end
    end

    context "when the replay ran on a provider instance it was handed" do
      let(:result) { { success: true, content: "{}", model: "zai-org/GLM-5.3-Flash", provider: nil } }

      it "names no route rather than the original's" do
        expect(attrs.keys.grep(/\Aserved_by/)).to be_empty
      end
    end
  end
end
