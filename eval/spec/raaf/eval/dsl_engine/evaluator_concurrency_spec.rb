# frozen_string_literal: true

require "spec_helper"

# An evaluator class builds its evaluator once and every job uses that one
# (EvaluatorDefinition#evaluator), so two worker threads grade two spans through
# the same object. What belongs to one run may not be visible to the other.
RSpec.describe RAAF::Eval::DslEngine::Evaluator do
  let(:fields) { (1..10).map { |number| :"field_#{number}" } }
  let(:span) { fields.to_h { |field| [field, "value of #{field}"] } }
  let(:events) { Queue.new }
  let(:evaluator) do
    names = fields
    recorded = events
    RAAF::Eval.define do
      names.each do |name|
        select name.to_s, as: name
        evaluate_field(name) { evaluate_with :token_efficiency }
      end
      on_progress { |event| recorded << [Thread.current[:run], event.type, event.progress] }
    end
  end

  # Holds the thread marked :slow inside its nth field until the block is done,
  # and returns what that slow run graded, or the error that ended it.
  def slow_run(only_fields:, held_at:)
    reached = Queue.new
    release = Queue.new
    allow_any_instance_of(RAAF::Eval::DSL::FieldEvaluatorSet).to receive(:evaluate) do
      if Thread.current[:run] == :slow && (Thread.current[:graded] = Thread.current[:graded].to_i + 1) == held_at
        reached << true
        release.pop
      end
      { combined: { passed: true, score: 1.0, label: "good" }, individual: {} }
    end

    slow = Thread.new do
      Thread.current[:run] = :slow
      evaluator.evaluate(span, only_fields: only_fields).field_results.keys
    rescue StandardError => e
      "#{e.class}: #{e.message}"
    end
    reached.pop
    yield
    release << true
    slow.value
  end

  it "finishes a run while another one starts and ends" do
    graded = slow_run(only_fields: fields, held_at: 9) { evaluator.evaluate(span, only_fields: [:field_1]) }

    expect(graded).to eq(fields)
  end

  it "reports each run's own progress" do
    slow_run(only_fields: fields, held_at: 5) { evaluator.evaluate(span, only_fields: %i[field_1 field_2]) }

    slow_progress = Array.new(events.size) { events.pop }
                         .filter_map { |run, type, progress| progress if run == :slow && type == :evaluator_start }
    expect(slow_progress).to eq([0.0, 10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, 90.0])
  end

  it "grades the fields each run asked for" do
    started = Queue.new
    resume = Queue.new
    allow(RAAF::Eval::DslEngine::SpanExtractor).to receive(:extract_fields).and_wrap_original do |real, *args, **opts|
      real.call(*args, **opts).tap do
        if Thread.current[:run] == :slow
          started << true
          resume.pop
        end
      end
    end

    slow = Thread.new do
      Thread.current[:run] = :slow
      evaluator.evaluate(span, only_fields: %i[field_1 field_2]).field_results.keys
    end
    started.pop
    evaluator.evaluate(span, only_fields: %i[field_2 field_3])
    resume << true

    expect(slow.value).to eq(%i[field_1 field_2])
  end
end
