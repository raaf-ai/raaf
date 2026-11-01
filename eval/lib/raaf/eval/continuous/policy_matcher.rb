# frozen_string_literal: true

module RAAF
  module Eval
    module Continuous
      ##
      # PolicyMatcher determines which evaluation policies should be applied
      # to a given span based on targeting criteria and sampling rules.
      # This is the core component that bridges span creation with policy evaluation.
      #
      # @example Find policies for a span
      #   span = SpanRecord.last
      #   matcher = PolicyMatcher.new(span)
      #
      #   # Get all matching policies (before sampling)
      #   policies = matcher.matching_policies
      #
      #   # Get policies that should actually be evaluated (after sampling)
      #   to_evaluate = matcher.policies_to_evaluate
      #
      # @example Use in span creation hook
      #   class SpanRecord < ActiveRecord::Base
      #     after_commit :enqueue_continuous_evaluation, on: :create
      #
      #     def enqueue_continuous_evaluation
      #       matcher = PolicyMatcher.new(self)
      #       matcher.policies_to_evaluate.each do |policy|
      #         EvaluationJob.perform_later(self, policy)
      #       end
      #     end
      #   end
      #
      # @see EvaluationPolicy The policies being matched
      # @see EvaluationJob The job that processes matched policies
      class PolicyMatcher
        attr_reader :span

        ##
        # Initialize with a span to match against policies.
        #
        # @param span [Object] Span record or span-like object with agent_name, environment, model
        #
        # @example Initialize with a span record
        #   span = SpanRecord.find(123)
        #   matcher = PolicyMatcher.new(span)
        def initialize(span)
          @span = span
          @span_attributes = nil
        end

        ##
        # Find all matching policies that should trigger evaluation for this span.
        # Policies are matched based on agent name, environment, and model patterns.
        #
        # @return [Array<EvaluationPolicy>] Matching policies ordered by priority (highest first)
        #
        # @example Get matching policies
        #   matcher.matching_policies
        #   #=> [<Policy priority:100>, <Policy priority:80>, <Policy priority:50>]
        def matching_policies
          Models::EvaluationPolicy
            .active
            .by_priority
            .select { |policy| policy.matches_span?(span_attributes) }
        end

        ##
        # Get policies that should be evaluated after applying sampling rules.
        # Returns empty array if backpressure is active to prevent queue overflow.
        # Returns empty array for evaluation-generated spans to prevent recursive evaluation.
        # Filters out manual-only policies (trigger_mode: "manual") since those
        # should only be triggered via the UI "Evaluate" button.
        #
        # @return [Array<EvaluationPolicy>] Policies to evaluate
        def policies_to_evaluate
          # Skip evaluation spans to prevent recursive evaluation loops
          # Evaluation-generated spans should not count toward policy sampling percentages
          if evaluation_span?
            RAAF.logger.debug "[ContinuousEval] Skipping span evaluation: span source is evaluation_run"
            return []
          end

          # Skip all evaluations when backpressure is active
          if Continuous.configuration.backpressure_active
            RAAF.logger.debug "[ContinuousEval] Skipping span evaluation: backpressure active"
            return []
          end

          # Filter to only automatic policies and apply sampling rules
          # Manual policies are shown in UI but don't auto-evaluate
          matching_policies.select do |policy|
            policy.automatic? && should_evaluate?(policy)
          end
        end

        ##
        # Determine if a span should be evaluated for a given policy
        # based on sampling rules and daily limits
        # @param policy [EvaluationPolicy] Policy to check
        # @return [Boolean]
        def should_evaluate?(policy)
          return false if daily_limit_reached?(policy)

          case policy.sampling_mode
          when "all"
            true
          when "every_n"
            check_and_increment_counter(policy)
          else
            false
          end
        end

        ##
        # Extract relevant attributes from span for policy matching.
        #
        # Public because the question is also asked in the other direction:
        # given a policy, which recent spans would it match. Reading the
        # attributes from here means that answer is computed from the same
        # extraction as the pipeline's, rather than from a second guess at
        # where an agent name is stored on a span.
        #
        # @return [Hash] Span attributes for matching
        def extract_span_attributes
          return @span_attributes if @span_attributes

          @span_attributes = {}

          # Try direct attribute access first
          %i[agent_name environment model version].each do |attr|
            @span_attributes[attr] = extract_attribute(attr)
          end

          @span_attributes
        end

        alias span_attributes extract_span_attributes

        private

        ##
        # Extract a single attribute from the span
        # @param attr [Symbol] Attribute name
        # @return [Object] Attribute value
        def extract_attribute(attr)
          # Try direct method first
          if span.respond_to?(attr)
            value = span.public_send(attr)
            return value if value.present?
          end

          # Try span_attributes hash (for SpanRecord with JSONB column)
          if span.respond_to?(:span_attributes) && span.span_attributes.is_a?(Hash)
            attrs = span.span_attributes
            # Try different key formats: agent_name, agent.name, etc.
            value = attrs[attr.to_s] || attrs[attr] ||
                    attrs["#{attr.to_s.gsub("_", ".")}"] ||
                    attrs.dig(attr.to_s.split("_").first, attr.to_s.split("_").last)
            return value if value.present?
          end

          # Try span_data hash (for other span types)
          if span.respond_to?(:span_data) && span.span_data.is_a?(Hash)
            data = span.span_data
            return data[attr.to_s] || data[attr]
          end

          # Try as hash
          return span[attr] || span[attr.to_s] if span.is_a?(Hash)

          nil
        end

        ##
        # Check if the span was generated by an evaluation run.
        # Evaluation-generated spans should not be re-evaluated to prevent
        # recursive loops and inflated sampling counts.
        # @return [Boolean] true if span source is "evaluation_run"
        def evaluation_span?
          source = extract_attribute(:source)
          source.to_s == "evaluation_run"
        end

        ##
        # Check if daily evaluation limit has been reached
        # @param policy [EvaluationPolicy] Policy to check
        # @return [Boolean]
        def daily_limit_reached?(policy)
          return false if policy.max_daily_evaluations.nil?

          policy.ahead_of_daily_pace?
        end

        ##
        # Check counter for every_n sampling and increment if needed
        # @param policy [EvaluationPolicy] Policy with every_n sampling
        # @return [Boolean] true if this span should be sampled
        def check_and_increment_counter(policy)
          policy.should_sample?
        end
      end
    end
  end
end
