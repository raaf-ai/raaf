# frozen_string_literal: true

module RAAF
  module Rails
    module Continuous
      ##
      # EvaluationJob executes evaluators on a span based on policy configuration.
      # This is the core job that processes individual evaluation requests.
      #
      # Flow:
      # 1. Fetch span and policy from database
      # 2. Create/update queue item with 'running' status
      # 3. Execute each configured evaluator
      # 4. Store results in ContinuousEvaluationResult
      # 5. Mark queue item as completed
      # 6. Increment policy evaluation counter
      #
      # Error Handling:
      # - Retries on transient failures (network, rate limits)
      # - Discards on permanent failures (span not found)
      # - Updates queue item with failure status and error details
      class EvaluationJob < RAAF::Rails::ApplicationJob
        queue_as :raaf_evaluations

        # How many recent spans historical consistency scans for ones sharing
        # the evaluated span's input. A bound because the digest has to be
        # computed in Ruby from each candidate's recorded messages; past this
        # many spans without a repeat, the answer is that the question was not
        # asked again.
        HISTORICAL_SCAN_LIMIT = 50

        # Discard on permanent errors
        discard_on RAAF::Eval::SpanNotFoundError
        discard_on ActiveRecord::RecordNotFound

        # Retry on transient errors with exponential backoff
        retry_on RAAF::Eval::RateLimitError, wait: :polynomially_longer, attempts: 5
        retry_on Timeout::Error, wait: :polynomially_longer, attempts: 3

        # Faraday is not a dependency of this engine — it arrives, or does not,
        # with whatever HTTP client the host's providers use. Naming the
        # constant unconditionally raised NameError while the class was being
        # loaded, so the job could not be defined at all in an application
        # without it.
        if defined?(Faraday::ConnectionFailed)
          retry_on Faraday::ConnectionFailed, wait: :polynomially_longer, attempts: 3
        end

        ##
        # Execute evaluation for a span
        # @param span_id [String] Span UUID
        # @param policy_id [Integer] EvaluationPolicy ID
        # @param force [Boolean] Force re-evaluation even if already completed (default: false)
        # @param manual [Boolean] Manual evaluation from UI (runs all evaluators) vs automatic (runs only automatic trigger mode checks)
        def perform(span_id:, policy_id:, force: false, manual: false)
          ::Rails.logger.info "🎯🎯🎯 [EvaluationJob] CODE VERSION 2025-12-03 - perform called for span #{span_id}, policy #{policy_id}, force: #{force}, manual: #{manual}"
          @manual_evaluation = manual

          # Load span and policy
          span = find_span(span_id)
          policy = find_policy(policy_id)

          # Create or find queue item
          queue_item = find_or_create_queue_item(span, policy)

          # Skip if already successfully completed WITH results (job retry after previous success)
          # This prevents InvalidStateTransition errors when job retries
          # against an already-completed queue item
          # successful? returns true for both "completed" and "partial" status
          # But we only skip if there are actual results stored - otherwise reset and re-run
          # UNLESS force: true is passed (manual re-evaluation from UI)
          if queue_item.successful? && !force
            has_results = queue_item.continuous_evaluation_results.exists?
            if has_results
              RAAF.logger.info "[ContinuousEval] Queue item already completed (#{queue_item.status}) with results, skipping re-evaluation for span #{span_id}"
              return
            else
              # Queue item marked complete but no results - reset and re-run
              RAAF.logger.info "[ContinuousEval] Queue item marked #{queue_item.status} but has no results, resetting for span #{span_id}"
              queue_item.retry!
            end
          elsif queue_item.successful? && force
            # Force re-evaluation: reset the queue item
            RAAF.logger.info "[ContinuousEval] Force re-evaluation requested, resetting queue item for span #{span_id}"
            queue_item.retry!
          end

          # The daily cap is checked here as well as at enqueue time, because at
          # enqueue time it cannot bind. PolicyMatcher reads
          # today_evaluation_count, and nothing increments that until an
          # evaluation has already run and spent — so every span in a burst is
          # admitted before the first of them finishes. Measured on a policy
          # capped at 2: 25 spans produced 25 enqueued evaluations, counter still
          # at 0. The cap only ever limited a queue that was already empty.
          #
          # Checked before start!, so a span over the limit costs a row and no
          # model call. A manual evaluation is exempt: somebody pressed a button
          # and is entitled to an answer.
          if !manual && policy.ahead_of_daily_pace?
            RAAF.logger.info(
              "[ContinuousEval] Policy #{policy.id} is ahead of its daily pace " \
              "(#{policy.today_evaluation_count}/#{policy.max_daily_evaluations}); skipping span #{span_id}"
            )
            queue_item.cancel!
            return
          end

          # Execute evaluation with partial failure handling
          begin
            queue_item.start!

            # Execute each evaluator, tracking success/failure
            results = execute_evaluators_with_partial_failure(span, policy, queue_item)

            # Determine final status based on results
            finalize_queue_item(queue_item, results)

            # Increment policy evaluation counter if any succeeded
            policy.increment_evaluation_count! if results[:succeeded] > 0
          rescue StandardError => e
            # Catastrophic failure (before any evaluator ran) - mark as failed
            queue_item.fail!(e.message, e.class.name) if queue_item.processing?
            raise
          end
        end

        private

        ##
        # Execute all evaluators with individual error handling
        # @return [Hash] Results with :succeeded, :failed counts and :errors array
        def execute_evaluators_with_partial_failure(span, policy, queue_item)
          results = { succeeded: 0, failed: 0, errors: [] }

          # For manual evaluations, run all evaluators (all checks)
          # For automatic evaluations, only run evaluators with automatic trigger mode checks
          evaluators_to_run = if @manual_evaluation
                                RAAF.logger.info "[ContinuousEval] Manual evaluation - running all evaluators"
                                policy.evaluators_for_manual_evaluation
                              else
                                RAAF.logger.info "[ContinuousEval] Automatic evaluation - running only automatic trigger mode checks"
                                policy.evaluators_for_auto_evaluation
                              end

          evaluators_to_run = evaluators_due_today(evaluators_to_run, policy) unless @manual_evaluation

          if evaluators_to_run.empty?
            RAAF.logger.info "[ContinuousEval] No evaluators to run (all checks may be manual trigger mode)"
            return results
          end

          evaluators_to_run.each do |evaluator_config|
            evaluator_name = evaluator_config["name"] || evaluator_config[:name] || "unknown"
            begin
              execute_and_store_evaluator(span, policy, queue_item, evaluator_config)
              results[:succeeded] += 1
              RAAF.logger.debug "[ContinuousEval] Evaluator '#{evaluator_name}' succeeded for span #{span.span_id}"
            rescue StandardError => e
              results[:failed] += 1
              results[:errors] << { evaluator: evaluator_name, error: e.message, error_class: e.class.name }
              RAAF.logger.warn "[ContinuousEval] Evaluator '#{evaluator_name}' failed for span #{span.span_id}: #{e.message}"

              # Store failure result
              store_failure_result(span, policy, queue_item, evaluator_config, e)
            end
          end

          results
        end

        ##
        # An entry may run on one of the day's samples instead of all of them, so a
        # dear replay can be sampled less often than the cheap judges beside it.
        # Counted from 1, and read before this evaluation is counted.
        def evaluators_due_today(evaluators, policy)
          evaluators.select do |config|
            only_on = config["only_on_daily_sample"] || config[:only_on_daily_sample]

            only_on.nil? || policy.today_evaluation_count + 1 == only_on
          end
        end

        ##
        # Finalize queue item status based on execution results
        def finalize_queue_item(queue_item, results)
          if results[:failed] == 0
            # All evaluators succeeded
            queue_item.complete!
          elsif results[:succeeded] == 0
            # All evaluators failed - use fail! for retry logic
            error_summary = results[:errors].map { |e| "#{e[:evaluator]}: #{e[:error]}" }.join("; ")
            queue_item.fail!(error_summary, "MultipleEvaluatorFailure")
          else
            # Some succeeded, some failed - partial completion
            error_summary = results[:errors].map { |e| "#{e[:evaluator]}: #{e[:error]}" }.join("; ")
            queue_item.complete_partial!(error_summary)
          end
        end

        ##
        # Store a failure result when an evaluator fails
        def store_failure_result(span, policy, queue_item, evaluator_config, error)
          RAAF::Eval::Models::ContinuousEvaluationResult.create!(
            span_id: span.span_id,
            trace_id: span.trace_id,
            evaluation_policy_id: policy.id,
            **policy_provenance(policy),
            queue_item_id: queue_item.id,
            evaluation_type: "automated",
            evaluator_name: evaluator_config["name"] || evaluator_config[:name],
            evaluator_type: evaluator_config["type"] || evaluator_config[:type],
            evaluator_version: nil,
            agent_name: extract_agent_name(span),
            agent_version: extract_agent_version(span),
            model: extract_model(span),
            provider: extract_provider(span),
            environment: ::Rails.env,
            status: "error",
            score: nil,
            scores: {},
            metrics: extract_metrics(span),
            reasoning: nil,
            details: {
              error_message: error.message,
              error_class: error.class.name,
              backtrace: error.backtrace&.first(10)
            },
            evaluation_duration_ms: nil,
            evaluation_started_at: nil,
            evaluation_completed_at: Time.current,
            metadata: { failure: true }
          )
        rescue StandardError => e
          # Log but don't fail if we can't store the failure result
          RAAF.logger.error "[ContinuousEval] Failed to store failure result: #{e.message}"
        end

        def find_span(span_id)
          span = RAAF::Rails::Tracing::SpanRecord.find_by(span_id: span_id)
          raise RAAF::Eval::SpanNotFoundError, "Span not found: #{span_id}" unless span

          span
        end

        def find_policy(policy_id)
          RAAF::Eval::Models::EvaluationPolicy.find(policy_id)
        end

        def find_or_create_queue_item(span, policy)
          RAAF::Eval::Models::EvaluationQueueItem.find_or_create_by!(
            span_id: span.span_id,
            trace_id: span.trace_id,
            evaluation_policy: policy
          ) do |item|
            item.priority = policy.priority
            item.max_attempts = policy.max_retries
            item.status = "pending"
            item.scheduled_at = Time.current
          end
        end

        def execute_and_store_evaluator(span, policy, queue_item, evaluator_config)
          started_at = Time.current
          ::Rails.logger.info "🚀 [EvaluationJob] execute_and_store_evaluator starting for span #{span.span_id}"
          ::Rails.logger.info "🚀 [EvaluationJob] evaluator_config keys: #{evaluator_config.keys.inspect}"

          # Build evaluator from config using EvaluatorDiscovery
          evaluator = RAAF::Eval::Continuous::EvaluatorDiscovery.build(evaluator_config)

          # Extract checks (enabled fields) from config
          # Checks are in format "field_name:evaluator_type" (e.g., "individual_scores:consistency")
          # We need to extract just the field name for filtering
          checks = evaluator_config["checks"] || evaluator_config[:checks]
          only_fields = if checks.present?
                          checks.map do |check|
                            # Extract field name from "field:evaluator" or just "field" format
                            field_name = check.to_s.split(":").first
                            field_name.to_sym
                          end.uniq
                        end

          # Check if this is a statistical evaluator that needs historical consistency or re-runs
          evaluator_type = evaluator_config["type"] || evaluator_config[:type]

          # Also check if any specific evaluators require statistical processing (consistency, no_regression)
          # This handles the case where evaluator_type is 'rule_based' but individual checks use 'consistency'
          check_specific_evaluators = evaluator_config["check_specific_evaluators"] || evaluator_config[:check_specific_evaluators] || {}
          has_statistical_checks = check_specific_evaluators.values.any? do |v|
            %w[consistency no_regression].include?(v)
          end

          ::Rails.logger.info "🔍 [EvaluationJob] evaluator_type from config: #{evaluator_type.inspect}"
          ::Rails.logger.info "🔍 [EvaluationJob] check_specific_evaluators: #{check_specific_evaluators.inspect}"
          ::Rails.logger.info "🔍 [EvaluationJob] has_statistical_checks: #{has_statistical_checks}"

          if evaluator_type == "statistical" || has_statistical_checks
            # For statistical evaluators or checks with consistency/no_regression, use statistical path
            ::Rails.logger.info "🔬 [EvaluationJob] Taking STATISTICAL path"
            stat_result = execute_statistical_evaluator(span, evaluator, evaluator_config, only_fields)
            # Statistical path returns { result: EvaluationResult, evaluation_metadata: Hash }
            result = stat_result[:result]
            evaluation_metadata = stat_result[:evaluation_metadata] || {}
            ::Rails.logger.info "🔬 [EvaluationJob] Got evaluation_metadata: #{evaluation_metadata.inspect}"
          else
            ::Rails.logger.info "📊 [EvaluationJob] Taking STANDARD path"
            # Convert span to span_data hash format expected by evaluators
            span_data = span_to_result_hash(span)

            # Debug: Log evaluator type and method resolution
            RAAF.logger.info "[EvaluationJob] Evaluator object: #{evaluator.inspect[0..200]}"
            RAAF.logger.info "[EvaluationJob] Evaluator is a Class: #{evaluator.is_a?(Class)}"
            RAAF.logger.info "[EvaluationJob] Evaluator responds to evaluate: #{evaluator.respond_to?(:evaluate)}"

            # Check criterion_scores type before evaluation
            sample_criterion = span_data.dig(:prospect_evaluations, 0, :criterion_scores)
            RAAF.logger.info "[EvaluationJob] criterion_scores type BEFORE evaluate: #{sample_criterion.class}"

            # Execute evaluation with optional field filtering
            result = evaluator.evaluate(span_data, only_fields: only_fields)
            evaluation_metadata = { mode: "standard" }
          end

          completed_at = Time.current
          duration_ms = ((completed_at - started_at) * 1000).round

          # Store individual result for each checked field (with evaluation metadata)
          store_per_field_results(span, policy, queue_item, evaluator_config, result, started_at, completed_at,
                                  duration_ms, only_fields, evaluation_metadata)
        end

        ##
        # Execute statistical evaluator using historical spans or re-running the agent.
        # Mode is determined by consistency_mode in evaluator config:
        # - "historical" (default): Fetch N recent spans and compare field values
        # - "rerun": Re-execute the agent N times with the same input
        # @param span [SpanRecord] The current span being evaluated
        # @param evaluator [Object] The evaluator instance
        # @param evaluator_config [Hash] Evaluator configuration
        # @param only_fields [Array<Symbol>, nil] Fields to evaluate
        # @return [EvaluationResult] Evaluation result
        def execute_statistical_evaluator(span, evaluator, evaluator_config, only_fields)
          ::Rails.logger.info "🔬 [EvaluationJob] execute_statistical_evaluator called for fields: #{only_fields.inspect}"

          # Get trials configuration (default to 3)
          check_trials = evaluator_config["check_trials"] || evaluator_config[:check_trials] || {}
          ::Rails.logger.info "🔬 [EvaluationJob] check_trials config: #{check_trials.inspect}"
          default_trials = evaluator_config.dig("config", "trials") ||
                           evaluator_config.dig(:config, :trials) || 3

          # Get consistency mode configuration (default to "historical")
          check_consistency_modes = evaluator_config["check_consistency_modes"] || evaluator_config[:check_consistency_modes] || {}

          # Get the original checks to find full check names (field:evaluator format)
          checks = evaluator_config["checks"] || evaluator_config[:checks] || []

          # Determine consistency mode - check per-field first, then default
          # check_consistency_modes uses full check names (e.g., "product_market_fit_score:consistency")
          # while only_fields contains just field names (e.g., :product_market_fit_score)
          primary_field = only_fields&.first&.to_s
          consistency_mode = if primary_field
                               # Find the full check name that starts with this field name
                               matching_check = checks.find { |c| c.to_s.split(":").first == primary_field }
                               if matching_check
                                 RAAF.logger.info "[ContinuousEval] Looking up consistency_mode for check: #{matching_check}"
                                 check_consistency_modes[matching_check] || check_consistency_modes[matching_check.to_s] || "historical"
                               else
                                 # Fallback to just the field name
                                 check_consistency_modes[primary_field] || check_consistency_modes[primary_field.to_sym] || "historical"
                               end
                             else
                               evaluator_config["consistency_mode"] || evaluator_config[:consistency_mode] || "historical"
                             end

          ::Rails.logger.info "🔬 [EvaluationJob] Determined consistency_mode: #{consistency_mode}"
          agent_name = extract_agent_name(span)
          ::Rails.logger.info "🔬 [EvaluationJob] agent_name from span: #{agent_name}"

          if consistency_mode == "rerun"
            ::Rails.logger.info "🔄 [EvaluationJob] Calling execute_statistical_with_rerun"
            execute_statistical_with_rerun(span, evaluator, evaluator_config, only_fields, check_trials, default_trials)
          else
            ::Rails.logger.info "📜 [EvaluationJob] Calling execute_statistical_with_historical"
            execute_statistical_with_historical(span, evaluator, evaluator_config, only_fields, check_trials,
                                                default_trials, agent_name)
          end
        end

        ##
        # Execute statistical evaluator by re-running the LLM call multiple times.
        # This provides more accurate consistency checks for unique data scenarios.
        # Uses SpanReplayer to directly replay the LLM API call from captured span data,
        # avoiding the need to re-instantiate agents with potentially problematic context.
        # @param span [SpanRecord] The current span being evaluated
        # @param evaluator [Object] The evaluator instance
        # @param evaluator_config [Hash] Evaluator configuration
        # @param only_fields [Array<Symbol>, nil] Fields to evaluate
        # @param check_trials [Hash] Per-field trial configuration
        # @param default_trials [Integer] Default number of trials
        # @return [Hash] Hash with :result (EvaluationResult) and :evaluation_metadata (Hash)
        def execute_statistical_with_rerun(span, evaluator, evaluator_config, only_fields, check_trials, default_trials)
          agent_name = extract_agent_name(span)
          ::Rails.logger.info "🔄 [EvaluationJob] execute_statistical_with_rerun START for #{agent_name}"

          # Use SpanReplayer to directly replay the LLM API call
          # This avoids re-instantiating agents with serialized context (which fails
          # when prompt classes try to call ActiveRecord methods on hash objects)
          replayer = RAAF::Eval::SpanReplayer.new(span)

          unless replayer.replayable?
            ::Rails.logger.warn "⚠️ [EvaluationJob] Span not replayable (missing messages or model), falling back to historical mode"
            return execute_statistical_with_historical(span, evaluator, evaluator_config, only_fields, check_trials, default_trials, agent_name,
                                                       fallback_reason: "span_not_replayable")
          end

          ::Rails.logger.info "🔄 [EvaluationJob] SpanReplayer ready - model: #{replayer.original_model}, messages: #{replayer.original_messages.size}"

          # Determine the MAXIMUM number of trials across all fields
          max_trials = default_trials
          only_fields&.each do |field_name|
            field_key = field_name.to_s
            field_trials = check_trials[field_key] || check_trials[field_name.to_sym] || default_trials
            max_trials = [max_trials, field_trials].max
          end

          RAAF.logger.info "[ContinuousEval] Replaying LLM call #{max_trials} times (max across #{only_fields&.size || 0} fields)"

          # Replay the LLM call max_trials times, keeping what the replays
          # themselves spent: each one repeats the agent's own model call, and
          # that spend appears in no tracing span, so this is its only record.
          run_results = []
          replay_usage = Hash.new(0)
          max_trials.times do |i|
            RAAF.logger.debug "[ContinuousEval] Replay #{i + 1}/#{max_trials} for #{agent_name}"
            replay_result = replayer.replay
            (replay_result[:usage] || {}).each { |key, value| replay_usage[key.to_sym] += value.to_i }
            if replay_result[:success] && replay_result[:content].present?
              # Parse the JSON response content
              parsed_result = parse_replay_content(replay_result[:content])
              run_results << parsed_result if parsed_result
              ::Rails.logger.info "🔄 [EvaluationJob] Replay #{i + 1} succeeded, parsed keys: #{parsed_result&.keys&.first(5)}"
            else
              ::Rails.logger.warn "🔄 [EvaluationJob] Replay #{i + 1} failed: #{replay_result[:error]}"
            end
          rescue StandardError => e
            RAAF.logger.warn "[ContinuousEval] Replay #{i + 1} failed: #{e.message}"
          end

          RAAF.logger.info "[ContinuousEval] Replay completed: #{run_results.size}/#{max_trials} successful runs"

          if run_results.size < 2
            RAAF.logger.warn "[ContinuousEval] Only #{run_results.size} successful replays (tried #{max_trials}), falling back to historical mode"
            return execute_statistical_with_historical(span, evaluator, evaluator_config, only_fields, check_trials, default_trials, agent_name,
                                                       fallback_reason: "replay_failed", attempted_reruns: max_trials, successful_reruns: run_results.size)
          end

          # Build span_data with replay values for ALL fields from the shared runs
          # Pass evaluator_config to enable transform_span_data and field selector lookup
          span_data = build_rerun_span_data(span, run_results, only_fields, check_trials, default_trials,
                                            evaluator_config: evaluator_config)
          ::Rails.logger.info "🔄 [EvaluationJob] span_data[:product_market_fit_score]: #{span_data[:product_market_fit_score].inspect}"
          ::Rails.logger.info "🔄 [EvaluationJob] span_data[:industry_score]: #{span_data[:industry_score].inspect}"

          RAAF.logger.info "[ContinuousEval] Consistency check using #{run_results.size} replays for #{only_fields&.size || 0} fields"

          # Execute evaluation and return with metadata
          evaluation_metadata = {
            mode: "replay",
            successful_reruns: run_results.size,
            replay_model: replayer.original_model,
            replay_usage: replay_usage,
            replay_cost_usd: price_replay_usage(replay_usage, replayer.original_model)
          }
          result = evaluator.evaluate(span_data, only_fields: only_fields)
          { result: result, evaluation_metadata: evaluation_metadata }
        end

        ##
        # What the replays cost, priced from their accumulated token usage.
        # The host application's cost model assumes an evaluation grades a span
        # that already happened; a replay breaks that assumption, so its spend
        # has to land on the stored results rather than on nobody's bill.
        #
        # @param usage [Hash] summed token usage across replays
        # @param model [String, nil] the replayed model
        # @return [Float] USD
        def price_replay_usage(usage, model)
          return 0.0 if usage.empty? || model.blank?

          priced = RAAF::Usage::CostCalculator.calculate_cost(usage, model: model)
          priced ? priced[:total_cost] : 0.0
        end

        ##
        # Parse the content from a replay result.
        # Handles JSON parsing with markdown code fence removal.
        # @param content [String] Raw content from replay
        # @return [Hash, nil] Parsed hash or nil
        def parse_replay_content(content)
          return nil if content.blank?

          # Strip markdown code fences if present
          clean_content = content
                          .gsub(/\A```(?:json)?\s*\n?/, "")
                          .gsub(/\n?```\s*\z/, "")
                          .strip

          parsed = JSON.parse(clean_content)
          deep_symbolize_keys(parsed)
        rescue JSON::ParserError => e
          ::Rails.logger.warn "🔄 [EvaluationJob] Failed to parse replay content: #{e.message}"
          nil
        end

        ##
        # Execute statistical evaluator using historical spans.
        # @param span [SpanRecord] The current span being evaluated
        # @param evaluator [Object] The evaluator instance
        # @param evaluator_config [Hash] Evaluator configuration
        # @param only_fields [Array<Symbol>, nil] Fields to evaluate
        # @param check_trials [Hash] Per-field trial configuration
        # @param default_trials [Integer] Default number of trials
        # @param agent_name [String] Agent name
        # @param fallback_reason [String, nil] Reason for fallback (if applicable)
        # @param attempted_reruns [Integer, nil] Number of reruns attempted (if fallback from rerun)
        # @param successful_reruns [Integer, nil] Number of successful reruns (if fallback from rerun)
        # @return [Hash] Hash with :result (EvaluationResult) and :evaluation_metadata (Hash)
        def execute_statistical_with_historical(span, evaluator, evaluator_config, only_fields, check_trials, default_trials, agent_name,
                                                fallback_reason: nil, attempted_reruns: nil, successful_reruns: nil)
          # Fetch historical spans that asked the same question, for consistency comparison
          historical_spans = fetch_historical_spans(agent_name, span, default_trials)

          # Build evaluation metadata including fallback information
          evaluation_metadata = {}
          if fallback_reason
            evaluation_metadata[:fallback_reason] = fallback_reason
            evaluation_metadata[:attempted_reruns] = attempted_reruns if attempted_reruns
            evaluation_metadata[:successful_reruns] = successful_reruns if successful_reruns
            evaluation_metadata[:fallback_mode] = "historical"
            evaluation_metadata[:note] =
              "Complex agents with incremental processing may not support re-run mode. Using historical spans instead."
          end

          # Refuse rather than grade what cannot be compared. Without a repeat
          # of the same input there is nothing to measure consistency against;
          # evaluating the single span anyway hands the consistency evaluator a
          # scalar, which it scores 0.0 — a confident wrong answer instead of an
          # honest missing one.
          if historical_spans.empty?
            reason = if span_input_digest(span).nil?
                       "The span records no input messages to key on"
                     else
                       "No recorded #{agent_name} span shares this span's input (scanned up to the " \
                         "#{HISTORICAL_SCAN_LIMIT} most recent)"
                     end
            raise RAAF::Eval::NoComparableSpansError,
                  "#{reason}. Historical consistency compares repeats of the same question; comparing spans " \
                  "with different inputs would report population variance as inconsistency, so it refuses instead."
          end

          RAAF.logger.info "[ContinuousEval] Found #{historical_spans.size} same-input historical spans for consistency comparison"

          # Build span_data with historical values for each field
          # For consistency evaluation, we need to merge values from multiple spans
          span_data = build_historical_span_data(span, historical_spans, only_fields, check_trials, default_trials,
                                                 evaluator_config: evaluator_config)
          evaluation_metadata = evaluation_metadata.merge(mode: "historical",
                                                          historical_spans_found: historical_spans.size)

          # Execute evaluation
          result = evaluator.evaluate(span_data, only_fields: only_fields)
          { result: result, evaluation_metadata: evaluation_metadata }
        end

        ##
        # Find the agent class by name.
        # Searches in common namespaces for RAAF DSL agents.
        # @param agent_name [String] Agent name (e.g., "Prospect::ScoringAgent")
        # @return [Class, nil] Agent class or nil if not found
        def find_agent_class(agent_name)
          return nil if agent_name.blank?

          # Try direct constantize first
          begin
            return agent_name.constantize if agent_name.constantize.respond_to?(:new)
          rescue NameError
            # Continue to try other namespaces
          end

          # Try common AI agent namespaces
          %w[Ai::Agents:: Agents:: ::].each do |namespace|
            full_name = "#{namespace}#{agent_name}"
            klass = full_name.constantize
            return klass if klass.respond_to?(:new)
          rescue NameError
            # Continue to next namespace
          end

          # Try converting agent_name from "DomainActionAgent" format to "Ai::Agents::Domain::Action"
          # e.g., "ProspectScoringAgent" → "Ai::Agents::Prospect::Scoring"
          if agent_name.end_with?("Agent")
            # Remove "Agent" suffix
            name_without_agent = agent_name.sub(/Agent$/, "")
            # Split on capital letters to get parts: "ProspectScoring" → ["Prospect", "Scoring"]
            parts = name_without_agent.scan(/[A-Z][a-z0-9]*/)
            if parts.size >= 2
              # Try Ai::Agents::Part1::Part2 (e.g., Ai::Agents::Prospect::Scoring)
              nested_name = "Ai::Agents::#{parts.join('::')}"
              begin
                klass = nested_name.constantize
                return klass if klass.respond_to?(:new)
              rescue NameError
                # Continue
              end
            end
          end

          nil
        end

        ##
        # Extract the original input message from a span.
        # @param span [SpanRecord] The span to extract input from
        # @return [String, nil] Original input or nil
        def extract_original_input(span)
          attrs = span.span_attributes || {}

          # Try various locations for input
          input = attrs["agent.input"] || attrs["input"]
          return input if input.present?

          # Try to extract from conversation messages
          messages_json = attrs["agent.conversation_messages"]
          return nil unless messages_json

          begin
            messages = messages_json.is_a?(String) ? JSON.parse(messages_json) : messages_json
            user_messages = messages.select { |m| m["role"] == "user" }
            user_messages.first&.dig("content")
          rescue JSON::ParserError
            nil
          end
        end

        ##
        # Extract original context/parameters from a span.
        # @param span [SpanRecord] The span to extract context from
        # @return [Hash] Context hash (may be empty)
        def extract_original_context(span)
          ::Rails.logger.info "🔧 [EvaluationJob] extract_original_context START"
          attrs = span.span_attributes || {}

          # Try to get context from span attributes first
          context_json = attrs["agent.context"] || attrs["context"]
          ::Rails.logger.info "🔧 [EvaluationJob] context_json from attrs: #{context_json.present? ? 'present' : 'nil'}"
          if context_json.present?
            begin
              context = context_json.is_a?(String) ? JSON.parse(context_json) : context_json
              ::Rails.logger.info "🔧 [EvaluationJob] Returning context from attrs with keys: #{context.keys.first(5)}"
              return deep_symbolize_keys(context)
            rescue JSON::ParserError => e
              ::Rails.logger.warn "🔧 [EvaluationJob] JSON parse failed for attrs context: #{e.message}"
              # Continue to try other methods
            end
          end

          # Try to extract context from input_data in the input (RAAF DSL agents often embed context in input)
          input = extract_original_input(span)
          ::Rails.logger.info "🔧 [EvaluationJob] input present: #{input.present?}, length: #{input&.length}"
          if input.present?
            begin
              # Strip markdown code fence if present (handle both ``` and ```json)
              ::Rails.logger.info "🔧 [EvaluationJob] Input first 100 chars: #{input.first(100).inspect}"
              clean_input = input.gsub(/\A```(?:json)?\s*\n?/, "").gsub(/\n?```\s*\z/, "")
              ::Rails.logger.info "🔧 [EvaluationJob] Clean input first 100 chars: #{clean_input.first(100).inspect}"
              parsed = JSON.parse(clean_input)
              ::Rails.logger.info "🔧 [EvaluationJob] Parsed JSON keys: #{parsed.keys.first(5)}"
              if parsed.is_a?(Hash) && parsed["input_data"].is_a?(Hash)
                ::Rails.logger.info "🔧 [EvaluationJob] ✅ Extracted context from input_data with keys: #{parsed['input_data'].keys.first(5)}"
                return deep_symbolize_keys(parsed["input_data"])
              else
                ::Rails.logger.info "🔧 [EvaluationJob] input_data not found or not a Hash"
              end
            rescue JSON::ParserError => e
              ::Rails.logger.warn "🔧 [EvaluationJob] JSON parse failed for input: #{e.message}"
              # Continue
            end
          end

          ::Rails.logger.info "🔧 [EvaluationJob] Returning empty context"
          {}
        end

        ##
        # Re-run an agent with the given input and context.
        # For RAAF DSL agents, the agent gets all data from context during initialization.
        # The `run` method is called without arguments.
        # @param agent_class [Class] The agent class to instantiate
        # @param input [String] The original input (for reference/logging, not passed to agent)
        # @param context [Hash] Context parameters including input_data
        # @return [Hash, nil] Result hash or nil on failure
        def rerun_agent(agent_class, input, context)
          ::Rails.logger.info "🏃 [EvaluationJob] rerun_agent called with class=#{agent_class}, input_size=#{input&.size}, context_keys=#{context&.keys}"

          # CRITICAL: Add force_reprocess: true for evaluation reruns
          # This bypasses skip_if callbacks in incremental processing agents
          # which may try to call AR methods on deserialized (hash) context objects.
          # For consistency evaluation, we want full reprocessing anyway.
          rerun_context = if context.present?
                            context.merge(force_reprocess: true)
                          else
                            { force_reprocess: true }
                          end

          # Instantiate the agent with context (RAAF DSL agents get all data from context)
          ::Rails.logger.info "🏃 [EvaluationJob] Instantiating agent with context (force_reprocess: true): #{rerun_context.keys}"
          agent = agent_class.new(**rerun_context)

          # Run the agent (RAAF DSL agents don't take input arguments - they use context)
          ::Rails.logger.info "🏃 [EvaluationJob] Calling agent.run (no input arg - RAAF DSL uses context)"
          result = agent.run
          ::Rails.logger.info "🏃 [EvaluationJob] Agent.run returned: #{result.class.name}"

          # Extract the result data
          if result.respond_to?(:to_h)
            ::Rails.logger.info "🏃 [EvaluationJob] Extracting via .to_h"
            result.to_h
          elsif result.respond_to?(:final_output)
            # Handle RAAF::Runner results
            ::Rails.logger.info "🏃 [EvaluationJob] Extracting via .final_output"
            parse_final_output(result.final_output)
          else
            ::Rails.logger.warn "🏃 [EvaluationJob] Could not extract result, returning nil"
            nil
          end
        rescue StandardError => e
          ::Rails.logger.error "🏃 [EvaluationJob] Agent re-run FAILED: #{e.class}: #{e.message}"
          ::Rails.logger.error "🏃 [EvaluationJob] Backtrace: #{e.backtrace.first(5).join("\n")}"
          nil
        end

        ##
        # Parse final output from agent run.
        # @param output [String, Hash] Output to parse
        # @return [Hash] Parsed output
        def parse_final_output(output)
          return output if output.is_a?(Hash)
          return {} if output.blank?

          begin
            JSON.parse(output, symbolize_names: true)
          rescue JSON::ParserError
            { output: output }
          end
        end

        ##
        # Build span_data with values from re-run results.
        # Respects per-field trial limits - if a field requests fewer trials than
        # we ran, only use that many values for that field.
        #
        # IMPORTANT: This method applies the evaluator's transform_span_data block
        # to each replay result before extracting field values. This is necessary
        # because field selection paths (e.g., 'prospect_evaluations.*.criterion_scores.industry.score')
        # may require transformed data structures.
        #
        # @param span [SpanRecord] Current span (for metadata)
        # @param run_results [Array<Hash>] Results from multiple agent runs
        # @param only_fields [Array<Symbol>, nil] Fields to evaluate
        # @param check_trials [Hash] Per-field trial configuration
        # @param default_trials [Integer] Default number of trials
        # @param evaluator_config [Hash] Evaluator configuration for transformation lookup
        # @return [Hash] Span data with arrays for consistency evaluation
        def build_rerun_span_data(span, run_results, only_fields, check_trials = {}, default_trials = 3,
                                  evaluator_config: nil)
          current_data = span_to_result_hash(span)
          ::Rails.logger.info "📦 [EvaluationJob] build_rerun_span_data called with #{run_results.size} results for fields: #{only_fields.inspect}"

          # Get the custom evaluator class for transformation
          evaluator_class = nil
          if evaluator_config
            evaluator_name = evaluator_config["name"] || evaluator_config[:name]
            evaluator_class = RAAF::Eval::Continuous::EvaluatorDiscovery.find_custom_evaluator_by_name(evaluator_name)
            ::Rails.logger.info "📦 [EvaluationJob] Found evaluator class: #{evaluator_class}" if evaluator_class
          end

          # Transform each replay result using the evaluator's span_transformer if available
          transformed_results = run_results.map do |result|
            if evaluator_class && evaluator_class.respond_to?(:span_transformer_block) && evaluator_class.span_transformer_block
              ::Rails.logger.info "📦 [EvaluationJob] Applying span_transformer_block to replay result"
              evaluator_class.span_transformer_block.call(result)
            else
              result
            end
          end

          # For each field, collect values from re-runs (respecting per-field limits)
          only_fields&.each do |field_name|
            field_key = field_name.to_s
            field_trials = check_trials[field_key] || check_trials[field_name.to_sym] || default_trials
            ::Rails.logger.info "📦 [EvaluationJob] Processing field '#{field_name}' with #{field_trials} trials"

            # Get field selections from the evaluator class to find field paths
            field_selections = evaluator_class.respond_to?(:field_selections) ? evaluator_class.field_selections : []
            ::Rails.logger.info "📦 [EvaluationJob] Field selections available: #{field_selections&.size || 0}"

            # Collect values, limiting to the number of trials requested for this field
            values = transformed_results.first(field_trials).filter_map do |result|
              val = extract_field_value_from_result(result, field_name, field_selections)
              ::Rails.logger.info "📦 [EvaluationJob] - Extracted #{field_name} = #{val.inspect}"
              val
            end

            ::Rails.logger.info "📦 [EvaluationJob] Collected #{values.size} values for '#{field_name}': #{values.inspect}"

            # For consistency evaluator, the field value should be an array
            if values.size > 1
              current_data[field_name] = values
              RAAF.logger.debug "[ContinuousEval] Field '#{field_name}' using #{values.size}/#{field_trials} re-run values for consistency"
            else
              ::Rails.logger.warn "📦 [EvaluationJob] Only #{values.size} values collected, NOT assigning to current_data (needs > 1)"
            end
          end

          current_data
        end

        ##
        # Extract a field value from a result, using field selections if available
        # @param result [Hash] The result hash (possibly transformed)
        # @param field_name [Symbol] The field alias (e.g., :industry_score)
        # @param field_selections [Array<Hash>] Array of { path: ..., as: ... } from evaluator
        # @return [Object, nil] The extracted value
        def extract_field_value_from_result(result, field_name, field_selections)
          # First try direct access (for simple field names)
          val = result[field_name] || result[field_name.to_s]
          return val if val.present?

          # If we have field selections, find the path for this alias
          if field_selections && field_selections.any?
            selection = field_selections.find { |s| s[:as]&.to_sym == field_name.to_sym }
            if selection && selection[:path]
              ::Rails.logger.info "📦 [EvaluationJob] Using field_selection path: #{selection[:path]} for alias: #{field_name}"
              if selection[:key] && selection[:path].split(".").include?("*")
                val = extract_keyed_values(result, selection[:path], selection[:key])
                return val if val.present?
              end
              val = extract_value_by_path(result, selection[:path])
              return val if val.present?
            end
          end

          # Fallback: try common nested patterns for scoring agents
          # Pattern: prospect_evaluations.*.criterion_scores.<criterion>.score
          # where <criterion> maps to field names like industry_score -> industry
          if field_name.to_s.end_with?("_score")
            criterion_code = field_name.to_s.sub(/_score$/, "")
            val = extract_criterion_score(result, criterion_code)
            return val if val.present?
          end

          nil
        end

        ##
        # Extract every item's value along a list path, keyed by the item it
        # belongs to: { "412" => 7, "413" => 3 }.
        #
        # A consistency check compares runs of the same call. Taking the first
        # item of each run compares whatever the model happened to list first,
        # which for a batch of events or nine readiness categories is not the
        # same item from one replay to the next. Keyed values let the check
        # line each item up with itself.
        #
        # @param data [Hash] The result hash
        # @param path [String] Dot-notation path with one list wildcard ("items.*.score")
        # @param key [String, Symbol, Array] The item field (or fallbacks) naming the item
        # @return [Hash, nil] Item key => value; nil when the path reaches no list
        def extract_keyed_values(data, path, key)
          parts = path.split(".")
          star = parts.index("*")
          items = extract_value_by_parts(data, parts.first(star))
          return nil unless items.is_a?(Array)

          key_fields = Array(key).map(&:to_s)
          items.each_with_object({}) do |item, keyed|
            next unless item.respond_to?(:key?)

            item_key = key_fields.lazy.map { |field| item[field] || item[field.to_sym] }.find(&:present?)
            value = extract_value_by_parts(item, parts.drop(star + 1))
            keyed[item_key.to_s] = value if item_key.present? && !value.nil?
          end.presence
        end

        ##
        # Extract a value from a hash using a dot-notation path
        # Supports wildcard (*) for array iteration
        # @param data [Hash] The data hash
        # @param path [String] Dot-notation path (e.g., "prospect_evaluations.*.criterion_scores.industry.score")
        # @return [Object, nil] The extracted value(s)
        def extract_value_by_path(data, path)
          parts = path.split(".")
          extract_value_by_parts(data, parts)
        end

        ##
        # Extract a value from a hash using path parts array
        # @param data [Object] Current data position
        # @param parts [Array<String>] Remaining path parts
        # @return [Object, nil] The extracted value
        def extract_value_by_parts(data, parts)
          return data if parts.empty?
          return nil if data.nil?

          current_part = parts.first
          remaining_parts = parts.drop(1)

          if current_part == "*"
            # Wildcard: data should be an array, iterate and continue with remaining path
            return nil unless data.is_a?(Array)

            return data if remaining_parts.empty?

            # Return the array itself if no remaining path

            # For simplicity, return the first match from the array
            data.each do |item|
              val = extract_value_by_parts(item, remaining_parts)
              return val if val.present?
            end
            nil

          elsif data.is_a?(Hash)
            next_data = data[current_part.to_sym] || data[current_part.to_s]
            extract_value_by_parts(next_data, remaining_parts)
          elsif data.is_a?(Array) && current_part.match?(/^\d+$/)
            next_data = data[current_part.to_i]
            extract_value_by_parts(next_data, remaining_parts)
          else
            nil
          end
        end

        ##
        # Extract a criterion score from prospect_evaluations structure
        # @param result [Hash] The result hash
        # @param criterion_code [String] The criterion code (e.g., "industry")
        # @return [Object, nil] The score value
        def extract_criterion_score(result, criterion_code)
          result = result.to_h.with_indifferent_access if result.respond_to?(:to_h)
          evaluations = result[:prospect_evaluations] || result["prospect_evaluations"] || []
          return nil if evaluations.empty?

          first_eval = evaluations.first
          criterion_scores = first_eval[:criterion_scores] || first_eval["criterion_scores"]
          return nil unless criterion_scores

          # Handle both array format (original) and hash format (transformed)
          if criterion_scores.is_a?(Hash)
            # Hash format: criterion_scores[criterion_code][:score]
            criterion = criterion_scores[criterion_code.to_sym] || criterion_scores[criterion_code.to_s]
            criterion[:score] || criterion["score"] if criterion
          elsif criterion_scores.is_a?(Array)
            # Array format: find by criterion_code
            cs = criterion_scores.find { |c| (c[:criterion_code] || c["criterion_code"]) == criterion_code }
            cs[:score] || cs["score"] if cs
          end
        end

        ##
        # Fetch historical spans that asked the agent the same question.
        #
        # Matching on agent name alone lined up company A's score against
        # company B's and reported the spread as inconsistency — different
        # inputs producing different answers is the agent working. The input
        # digest is what narrows the set to genuine repeats. It cannot be
        # filtered in SQL (nothing stores it), so a bounded window of recent
        # spans is scanned in Ruby.
        #
        # @param agent_name [String] Agent name to match
        # @param current_span [SpanRecord] Current span, excluded from the set
        # @param limit [Integer] Maximum number of historical spans to return
        # @return [Array<SpanRecord>] Historical spans sharing the input
        def fetch_historical_spans(agent_name, current_span, limit)
          digest = span_input_digest(current_span)
          return [] if digest.nil?

          RAAF::Rails::Tracing::SpanRecord
            .where("span_attributes->>'agent.name' = ?", agent_name)
            .where.not(span_id: current_span.span_id)
            .order(created_at: :desc)
            .limit(HISTORICAL_SCAN_LIMIT)
            .select { |candidate| span_input_digest(candidate) == digest }
            .first(limit)
        end

        ##
        # The identity of the question a span asked its model: a digest of the
        # recorded request messages, with the model's own turns excluded. Two
        # spans with the same digest are the same question asked again — the
        # only pair a consistency check may compare.
        #
        # @param span [SpanRecord]
        # @return [String, nil] digest, or nil when the span records no input
        def span_input_digest(span)
          attrs = span.span_attributes || {}
          messages_json = attrs["agent.conversation_messages"]
          return nil if messages_json.blank?

          messages = messages_json.is_a?(String) ? JSON.parse(messages_json) : messages_json
          input = messages.reject { |message| (message["role"] || message[:role]).to_s == "assistant" }
                          .map do |message|
            [message["role"] || message[:role],
             message["content"] || message[:content]]
          end
          return nil if input.empty?

          Digest::SHA256.hexdigest(JSON.generate(input))
        rescue JSON::ParserError
          nil
        end

        ##
        # Build span_data with historical values for consistency evaluation.
        # For each field, collects values from current + historical spans,
        # resolving evaluator field selections (aliases like :industry_score)
        # the same way the rerun path does — a field only reachable through a
        # selection path used to collect nothing here, so the "comparison"
        # silently graded the current span alone.
        # @param span [SpanRecord] Current span
        # @param historical_spans [Array<SpanRecord>] Historical spans
        # @param only_fields [Array<Symbol>, nil] Fields to evaluate
        # @param check_trials [Hash] Per-field trial configuration
        # @param default_trials [Integer] Default number of trials
        # @param evaluator_config [Hash, nil] Evaluator configuration for transformation lookup
        # @return [Hash] Span data with historical values
        def build_historical_span_data(span, historical_spans, only_fields, check_trials, default_trials,
                                       evaluator_config: nil)
          current_data = span_to_result_hash(span)

          evaluator_class = nil
          if evaluator_config
            evaluator_name = evaluator_config["name"] || evaluator_config[:name]
            evaluator_class = RAAF::Eval::Continuous::EvaluatorDiscovery.find_custom_evaluator_by_name(evaluator_name)
          end
          field_selections = evaluator_class.respond_to?(:field_selections) ? evaluator_class.field_selections : []

          transformed_current = apply_span_transformer(evaluator_class, current_data)
          transformed_historical = historical_spans.map do |hist_span|
            apply_span_transformer(evaluator_class, span_to_result_hash(hist_span))
          end

          # For each field, collect historical values
          only_fields&.each do |field_name|
            field_key = field_name.to_s
            trials = check_trials[field_key] || check_trials[field_name.to_sym] || default_trials

            # Collect values from current and historical spans (up to trials count)
            values = ([transformed_current] + transformed_historical.first(trials - 1)).filter_map do |data|
              extract_field_value_from_result(data, field_name, field_selections)
            end

            # For consistency evaluator, the field value should be an array
            # This allows the consistency evaluator to calculate std_dev, etc.
            if values.size > 1
              current_data[field_name] = values
              RAAF.logger.debug "[ContinuousEval] Field '#{field_name}' using #{values.size} historical values for consistency"
            end
          end

          current_data
        end

        ##
        # Apply the evaluator's span_transformer block to span data, if it has one.
        # @param evaluator_class [Class, nil]
        # @param data [Hash]
        # @return [Hash]
        def apply_span_transformer(evaluator_class, data)
          if evaluator_class && evaluator_class.respond_to?(:span_transformer_block) && evaluator_class.span_transformer_block
            evaluator_class.span_transformer_block.call(data)
          else
            data
          end
        end

        ##
        # Convert SpanRecord to span_data hash format expected by evaluators
        # The evaluator's DSL::Engine::Evaluator.evaluate method expects a Hash,
        # which it then uses to extract fields and create FieldContexts internally.
        # @param span [SpanRecord] The span record to convert
        # @return [Hash] Span data hash with all relevant fields
        def span_to_result_hash(span)
          result_hash = {
            agent_name: extract_agent_name(span),
            model: extract_model(span),
            input_messages: extract_messages(span, "user"),
            output: extract_output_text(span),
            output_text: extract_output_text(span),
            tool_calls: extract_tool_calls(span),
            metadata: extract_metadata(span),
            usage: extract_token_usage(span),
            latency_ms: calculate_latency(span),
            cost_usd: calculate_cost(span)
          }

          # Parse the agent's structured output and merge it into result_hash
          # This allows evaluators to access fields like `prospect_evaluations` directly
          parsed_response = parse_agent_response(span)
          result_hash.merge!(parsed_response) if parsed_response.is_a?(Hash)

          result_hash
        end

        ##
        # Store the result records for one evaluator's pass over a span.
        #
        # One row per check — that is, per `field:evaluator` — rather than one
        # row per field. A field graded by both a rule and an LLM judge used to
        # combine the two verdicts before writing, so neither survived: neither
        # could be scored, trended or compared on its own, the policy screen
        # drew two bars reporting one number, and turning one evaluator off
        # moved that number with no way to attribute the move.
        #
        # A field whose evaluators were not recorded separately still writes
        # one row, keyed by the field alone. That is what every row written
        # before this looks like, and the screens label such a figure as a
        # combined one rather than crediting it to an evaluator.
        #
        # @param span [SpanRecord] The span being evaluated
        # @param policy [EvaluationPolicy] The policy configuration
        # @param queue_item [EvaluationQueueItem] The queue item for this evaluation
        # @param evaluator_config [Hash] Configuration for this evaluator
        # @param result [EvaluationResult] The evaluation result with field_results
        # @param started_at [Time] When evaluation started
        # @param completed_at [Time] When evaluation completed
        # @param duration_ms [Integer] Total duration in milliseconds
        # @param only_fields [Array<Symbol>, nil] Fields that were evaluated (nil = all)
        # @param evaluation_metadata [Hash] How the evaluation ran: its mode, any
        #   fallback it took, and what its replays cost
        def store_per_field_results(span, policy, queue_item, evaluator_config, result, started_at, completed_at,
                                    duration_ms, only_fields, evaluation_metadata = {})
          # Get field results and individual evaluator results
          field_results = result.field_results
          evaluator_results = result.evaluator_results || {}

          # Filter to only the checked fields if specified
          fields_to_store = if only_fields.present?
                              field_results.select { |field_name, _| only_fields.include?(field_name.to_sym) }
                            else
                              field_results
                            end

          rows = fields_to_store.flat_map do |field_name, field_result|
            checks_of(field_name, field_result, evaluator_results)
          end
          return if rows.empty?

          # Duration and replay cost are the evaluator's, not any one check's.
          # Each row carries its share, so summing rows gives the true total
          # rather than the total multiplied by the number of checks.
          per_row_duration = duration_ms / rows.size
          per_row_replay_cost = evaluation_metadata[:replay_cost_usd].to_f / rows.size

          # Get span data for result formatting
          span_data = span_to_result_hash(span)

          rows.each do |row|
            store_check_result(span, policy, queue_item, evaluator_config, row,
                               started_at: started_at, completed_at: completed_at,
                               duration_ms: per_row_duration, replay_cost: per_row_replay_cost,
                               evaluation_metadata: evaluation_metadata, span_data: span_data)
          end
        end

        ##
        # One field's results, split into the checks that produced them.
        #
        # An evaluator that recorded no breakdown gives one row with no check
        # on it, keyed by the field as every row was before this. The column
        # then means one thing only -- this score is one named evaluator's
        # verdict -- and the row joins the combined ones, which is what it is:
        # a figure nobody can attribute to an evaluator.
        #
        # @return [Array<Hash>] :field, :key, :check_key, :alias, :result, :siblings
        def checks_of(field_name, field_result, evaluator_results)
          field_evaluators = evaluator_results[field_name] || evaluator_results[field_name.to_sym] || {}

          if field_evaluators.blank?
            return [{ field: field_name, key: field_name.to_s, check_key: nil, alias: nil,
                      result: field_result, siblings: {} }]
          end

          field_evaluators.map do |alias_name, check_result|
            key = "#{field_name}:#{alias_name}"

            { field: field_name,
              key: key,
              check_key: key,
              alias: alias_name.to_s,
              result: check_result.is_a?(Hash) ? check_result : field_result,
              siblings: field_evaluators }
          end
        end

        def store_check_result(span, policy, queue_item, evaluator_config, row, started_at:, completed_at:,
                               duration_ms:, replay_cost:, evaluation_metadata:, span_data:)
          evaluator_name = evaluator_config["name"] || evaluator_config[:name]
          field_name = row[:field]
          check_result = row[:result]

          # Extract reasoning from multiple possible locations
          # Evaluators may store it at top level or inside details
          reasoning = check_result[:reasoning] ||
                      check_result.dig(:details, :reasoning) ||
                      check_result.dig(:details, "reasoning") ||
                      check_result[:message] # Fallback to message if no reasoning

          # Generate formatted markdown result using per-field formatter, evaluator formatter, or built-in
          formatted_markdown = generate_formatted_result(evaluator_config, field_name, check_result, span_data)

          # `check_name` is the check, `field_name` the field it grades. They
          # were the same string while a row was a field.
          result_metadata = {
            field_name: field_name.to_s,
            check_name: row[:key],
            evaluator_alias: row[:alias],
            specific_evaluators: row[:siblings].keys.map(&:to_s)
          }.compact.merge(evaluation_metadata)

          # Priced from this check alone. The judge usage sits on the check
          # that made the call, so a rule beside a judge is billed nothing
          # rather than half of the judge's call.
          spend = evaluation_spend(check_result, {})
          spend[:evaluation_cost] = (spend[:evaluation_cost] + replay_cost).round(6) if replay_cost.positive?

          RAAF::Eval::Models::ContinuousEvaluationResult.create!(
            span_id: span.span_id,
            trace_id: span.trace_id,
            evaluation_policy_id: policy.id,
            **policy_provenance(policy),
            queue_item_id: queue_item.id,
            evaluation_type: "automated",
            evaluator_name: evaluator_name,
            evaluator_type: evaluator_config["type"] || evaluator_config[:type],
            evaluator_version: nil,
            agent_name: extract_agent_name(span),
            agent_version: extract_agent_version(span),
            model: extract_model(span),
            provider: extract_provider(span),
            environment: ::Rails.env,
            status: determine_field_status(check_result),
            score: field_score(check_result),
            scores: { row[:key] => field_score(check_result) },
            metrics: extract_metrics(span).merge(spend),
            reasoning: reasoning,
            **check_key_attribute(row[:check_key]),
            details: {
              field_name: field_name.to_s,
              check_key: row[:check_key],
              result: check_result,
              declared_checks: declared_checks_for(evaluator_name, field_name),
              formatted_markdown: formatted_markdown
            }.compact,
            evaluation_duration_ms: duration_ms,
            evaluation_started_at: started_at,
            evaluation_completed_at: completed_at,
            metadata: result_metadata
          )
        end

        # RAAF's migrations are copied into a host application by hand, so a
        # console can run ahead of its database. Writing the check into
        # `details` and `metadata` regardless means the row still says which
        # check it is about; the column is what makes that queryable, and what
        # tells a check's own verdict from a figure nobody can attribute.
        def check_key_attribute(check_key)
          return {} unless RAAF::Eval::Models::ContinuousEvaluationResult.check_key_stored?

          { check_key: check_key }
        end

        ##
        # The policy's name and retention, copied onto the row.
        #
        # evaluation_policy_id alone is not enough to carry either fact.
        # EvaluationPolicy declares +dependent: :nullify+, so deleting a policy
        # leaves its results in place with that column nulled -- anonymous, and
        # (because RetentionCleanupJob reads retention_days through the same
        # association) suddenly subject to the job's own default instead of the
        # period the policy declared. Writing both here makes the row answer for
        # itself.
        #
        # Empty on a database that predates the columns, like
        # check_key_attribute: a writer that insisted on them would stop grading
        # rather than grade without them.
        #
        # @param policy [RAAF::Eval::Models::EvaluationPolicy, nil]
        # @return [Hash]
        def policy_provenance(policy)
          return {} unless RAAF::Eval::Models::ContinuousEvaluationResult.policy_provenance_stored?

          { policy_name: policy&.name, retention_days: policy&.retention_days }
        end

        ##
        # What each evaluator behind a field decided, kept beside the merged
        # verdict.
        #
        # A field graded by several evaluators keeps only the combination in
        # `result`: the messages joined into one line, the measurements merged
        # into one hash, and nothing left saying which check contributed what.
        # A reader then sees four numbers and cannot tell which check they
        # belong to. So each check's own verdict is stored under its alias.
        #
        # A field with a single evaluator needs none of this — `result` already
        # is that evaluator's result, unmerged — and storing it twice would
        # double every judge transcript on the row.
        #
        # @param field_evaluators [Hash] evaluator results keyed by alias
        # @return [Hash, nil] per-check results, or nil for a single check
        def per_check_results(field_evaluators)
          return nil unless field_evaluators.is_a?(Hash) && field_evaluators.size > 1

          field_evaluators.each_with_object({}) do |(alias_name, check), checks|
            next unless check.is_a?(Hash)

            checks[alias_name.to_s] = check.slice(:passed, :score, :label, :error, :message, :details)
          end
        end

        ##
        # What the evaluator declares it is asking of this field, written onto
        # the row that answers it.
        #
        # The console used to reconstruct this when a result was read, by
        # looking the evaluator class up by name at render time. That answers
        # for today's evaluator rather than the one that did the scoring: a
        # renamed class dropped the explanation entirely, and a check whose
        # bounds were since widened claimed the verdict had been reached
        # against the new ones. Storing it here means a result keeps saying
        # what was asked of it and what it had to clear, however the evaluator
        # moves on afterwards.
        #
        # @param evaluator_name [String] the evaluator that graded the field
        # @param field_name [String, Symbol] the field this row is about
        # @return [Array<Hash>, nil] the checks declared for the field, or nil
        #   when the evaluator declares none the console can read
        def declared_checks_for(evaluator_name, field_name)
          checks = evaluator_declared_checks(evaluator_name)
          return nil if checks.blank?

          checks.select { |check| check[:field_name].to_s == field_name.to_s }.presence
        end

        # Read once per job: one evaluator writes a row per field, and the
        # class answers the same for all of them.
        def evaluator_declared_checks(evaluator_name)
          @evaluator_declared_checks ||= {}
          key = evaluator_name.to_s
          return @evaluator_declared_checks[key] if @evaluator_declared_checks.key?(key)

          @evaluator_declared_checks[key] = read_declared_checks(evaluator_name)
        end

        # An evaluator that cannot be found, or that declares no checks, leaves
        # the row without them rather than failing the evaluation it just did.
        def read_declared_checks(evaluator_name)
          klass = RAAF::Eval::Continuous::EvaluatorDiscovery.find_custom_evaluator_by_name(evaluator_name)
          return nil unless klass.respond_to?(:evaluated_checks)

          klass.evaluated_checks
        rescue StandardError => e
          ::Rails.logger.warn "[EvaluationJob] Could not read checks for '#{evaluator_name}': #{e.message}"
          nil
        end

        ##
        # Generate formatted markdown result using the following priority:
        # 1. Per-field result_format block (defined in evaluate_field do ... end)
        # 2. Evaluator-level result_format block (defined on the evaluator class)
        # 3. Built-in evaluator format_result class method (for standard evaluators)
        #
        # @param evaluator_config [Hash] Configuration containing evaluator name
        # @param field_name [Symbol, String] The field name being evaluated
        # @param field_result [Hash] The evaluation result for a field
        # @param span_data [Hash] The original span data being evaluated
        # @return [String, nil] Markdown-formatted result or nil if no formatter defined
        def generate_formatted_result(evaluator_config, field_name, field_result, span_data)
          # Get the evaluator name from config
          evaluator_name = evaluator_config["name"] || evaluator_config[:name]
          return nil unless evaluator_name

          # Find the evaluator class using EvaluatorDiscovery
          evaluator_class = RAAF::Eval::Continuous::EvaluatorDiscovery.find_custom_evaluator_by_name(evaluator_name)

          if evaluator_class
            # Priority 1: Per-field result_format block
            if evaluator_class.respond_to?(:field_result_formatter_for)
              field_formatter = evaluator_class.field_result_formatter_for(field_name)
              return field_formatter.call(field_result, span_data) if field_formatter
            end

            # Priority 2: Evaluator-level result_format block
            if evaluator_class.respond_to?(:result_formatter_block)
              evaluator_formatter = evaluator_class.result_formatter_block
              return evaluator_formatter.call(field_result, span_data) if evaluator_formatter
            end
          end

          # Priority 3: Built-in evaluator format_result class method
          # Try to get the specific evaluator class from the field result's details
          try_builtin_evaluator_format(field_result)
        rescue StandardError => e
          RAAF.logger.warn "[ContinuousEval] Failed to generate formatted result: #{e.message}"
          nil
        end

        ##
        # Try to format result using built-in evaluator's format_result class method.
        # Detects which evaluator produced the result based on details keys.
        # @param field_result [Hash] The evaluation result containing details
        # @return [String, nil] Formatted markdown or nil
        def try_builtin_evaluator_format(field_result)
          details = field_result[:details] || {}

          # Detect evaluator type from details and try built-in formatter
          builtin_class = detect_builtin_evaluator_class(details)
          return nil unless builtin_class

          return builtin_class.format_result(field_result) if builtin_class.respond_to?(:format_result)

          nil
        end

        ##
        # Detect which built-in evaluator class produced the result based on details keys.
        # @param details [Hash] The evaluation result details
        # @return [Class, nil] The evaluator class or nil
        def detect_builtin_evaluator_class(details)
          # Consistency evaluator: has coefficient_of_variation
          if (details[:coefficient_of_variation] || details["coefficient_of_variation"]) && defined?(RAAF::Eval::Evaluators::Statistical::Consistency)
            return RAAF::Eval::Evaluators::Statistical::Consistency
          end

          # NoRegression evaluator: has no_baseline, drop, or max_drop
          if (details[:no_baseline] || details["no_baseline"] ||
             details[:drop] || details["drop"] ||
             details[:max_drop] || details["max_drop"]) && defined?(RAAF::Eval::Evaluators::Regression::NoRegression)
            return RAAF::Eval::Evaluators::Regression::NoRegression
          end

          nil
        end

        ##
        # Determine status for a single field result.
        #
        # The rule itself lives in RAAF::Eval::FieldStatus, because a row
        # written before a fix has to be re-stamped by something other than
        # this job, and the two must not be able to disagree about what the
        # column holds.
        #
        # @param field_result [Hash] Result hash with :label, :score, :error
        # @return [String] Status: "good", "average", "bad", or "error"
        def determine_field_status(field_result)
          RAAF::Eval::FieldStatus.for(field_result)
        end

        ##
        # The score to store for a field. An errored check has none: the zero
        # it carries is combination arithmetic, not a measurement, and stored
        # as one it drags every average and trend line down with it.
        # @param field_result [Hash] Result hash with :score key
        # @return [Float, nil] The score, or nil when the check errored
        def field_score(field_result)
          field_result[:error] ? nil : field_result[:score]
        end

        # Keep legacy method for backwards compatibility
        def store_result(span, policy, queue_item, evaluator_config, result, started_at, completed_at, duration_ms)
          RAAF::Eval::Models::ContinuousEvaluationResult.create!(
            span_id: span.span_id,
            trace_id: span.trace_id,
            evaluation_policy_id: policy.id,
            **policy_provenance(policy),
            queue_item_id: queue_item.id,
            evaluation_type: "automated",
            evaluator_name: evaluator_config["name"] || evaluator_config[:name],
            evaluator_type: evaluator_config["type"] || evaluator_config[:type],
            evaluator_version: nil, # TODO: Add version tracking
            agent_name: extract_agent_name(span),
            agent_version: extract_agent_version(span),
            model: extract_model(span),
            provider: extract_provider(span),
            environment: ::Rails.env,
            status: determine_status(result),
            score: result.average_score,
            scores: extract_field_scores(result),
            metrics: extract_metrics(span),
            reasoning: extract_reasoning(result),
            details: result.to_h,
            evaluation_duration_ms: duration_ms,
            evaluation_started_at: started_at,
            evaluation_completed_at: completed_at,
            metadata: {}
          )
        end

        ##
        # Extract field scores from EvaluationResult
        # @return [Hash] Field names to scores mapping
        def extract_field_scores(result)
          result.field_results.transform_values { |r| r[:score] }
        end

        ##
        # Extract combined reasoning from EvaluationResult
        # @return [String, nil] Combined reasoning text or nil
        def extract_reasoning(result)
          reasonings = result.field_results.filter_map { |_field, r| r[:reasoning] }
          reasonings.empty? ? nil : reasonings.join("\n\n")
        end

        def determine_status(result)
          # EvaluationResult uses label-based quality: "good", "average", "bad"
          result.overall_quality
        end

        def extract_agent_name(span)
          attrs = span.span_attributes || {}
          attrs["agent.name"] || attrs["agent_name"] || "unknown"
        end

        def extract_agent_version(span)
          attrs = span.span_attributes || {}
          attrs["agent_version"]
        end

        def extract_model(span)
          attrs = span.span_attributes || {}
          attrs["agent.model"] || attrs["model"]
        end

        def extract_provider(span)
          attrs = span.span_attributes || {}
          attrs["provider"]
        end

        def extract_messages(span, role)
          attrs = span.span_attributes || {}
          messages_json = attrs["agent.conversation_messages"]
          return [] unless messages_json

          begin
            messages = messages_json.is_a?(String) ? JSON.parse(messages_json) : messages_json
            messages.select { |m| m["role"] == role }.map { |m| m["content"] }
          rescue JSON::ParserError
            []
          end
        end

        def extract_output_text(span)
          attrs = span.span_attributes || {}
          attrs["agent.final_agent_response"] || ""
        end

        ##
        # Parse agent's structured JSON response to make fields available for evaluation
        # @param span [SpanRecord] The span containing the response
        # @return [Hash, nil] Parsed response hash with symbolized keys, or nil if parsing fails
        def parse_agent_response(span)
          attrs = span.span_attributes || {}
          response_text = attrs["agent.final_agent_response"]
          return nil if response_text.blank?

          begin
            parsed = response_text.is_a?(String) ? JSON.parse(response_text) : response_text
            # Recursively symbolize keys for consistent access
            deep_symbolize_keys(parsed)
          rescue JSON::ParserError
            # Response is not JSON, return nil
            nil
          end
        end

        ##
        # Recursively symbolize keys in a hash
        # @param obj [Object] Hash, Array, or primitive value
        # @return [Object] Object with symbolized keys (for hashes)
        def deep_symbolize_keys(obj)
          case obj
          when Hash
            obj.each_with_object({}) do |(key, value), result|
              result[key.to_sym] = deep_symbolize_keys(value)
            end
          when Array
            obj.map { |item| deep_symbolize_keys(item) }
          else
            obj
          end
        end

        def extract_tool_calls(span)
          attrs = span.span_attributes || {}
          tool_executions = attrs["agent.tool_executions"]
          return [] unless tool_executions

          begin
            tool_executions.is_a?(String) ? JSON.parse(tool_executions) : tool_executions
          rescue JSON::ParserError
            []
          end
        end

        def extract_metadata(span)
          # Return span_attributes as metadata
          span.span_attributes || {}
        end

        def extract_metrics(span)
          {
            latency_ms: calculate_latency(span),
            tokens: extract_token_usage(span),
            cost: calculate_cost(span)
          }
        end

        ##
        # What this evaluation cost to produce, as opposed to what the span it
        # graded cost. LLM-judge evaluators call the judge model directly, so
        # their spend appears in no tracing span and in no cost report; the
        # usage rides out on the evaluator's own result details and is priced
        # here. Rule-based evaluators spend nothing and report zero, which is a
        # measurement rather than a gap.
        #
        # @param field_result [Hash] combined result for one field
        # @param field_evaluators [Hash] individual evaluator results for that field
        # @return [Hash] evaluation_cost, evaluation_usage and the judge models used
        def evaluation_spend(field_result, field_evaluators)
          usages = collect_judge_usages(field_result, field_evaluators)

          # inject rather than sum: host applications carrying
          # descriptive_statistics have a process-wide Enumerable#sum that reads
          # a Hash as its values, hands a two-argument block nil for the second
          # parameter, and returns nil for an empty Hash. A rule-based evaluator
          # spends nothing, so the empty case is the common one.
          cost = usages.inject(0.0) do |total, (model, usage)|
            priced = RAAF::Usage::CostCalculator.calculate_cost(usage, model: model)
            total + (priced ? priced[:total_cost] : 0.0)
          end

          {
            evaluation_cost: cost.round(6),
            evaluation_models: usages.keys,
            evaluation_usage: usages.values.each_with_object(Hash.new(0)) do |usage, totals|
              usage.each { |key, value| totals[key] += value }
            end
          }
        end

        ##
        # Sum judge token usage per model across a field's evaluators. The
        # combined field result and the individual evaluator results can both
        # carry it, so both are walked and identical entries are summed rather
        # than counted twice — an evaluator alias appears once in each place.
        #
        # @return [Hash{String => Hash}] usage totals keyed by judge model
        def collect_judge_usages(field_result, field_evaluators)
          candidates = [field_result] + Array(field_evaluators&.values)

          candidates.each_with_object({}) do |result, totals|
            details = result.is_a?(Hash) ? (result[:details] || result["details"]) : nil
            next unless details.is_a?(Hash)

            usage = details[:judge_usage] || details["judge_usage"]
            next unless usage.is_a?(Hash)

            model = (details[:judge_model] || details["judge_model"]).to_s
            next if model.empty?

            totals[model] ||= Hash.new(0)
            usage.each { |key, value| totals[model][key.to_sym] += value.to_i }
          end
        end

        def calculate_latency(span)
          # SpanRecord uses start_time and end_time, not started_at and ended_at
          return span.duration_ms if span.duration_ms
          return nil unless span.start_time && span.end_time

          ((span.end_time - span.start_time) * 1000).round
        end

        def extract_token_usage(span)
          attrs = span.span_attributes || {}
          {
            input_tokens: attrs["input_tokens"].to_i,
            output_tokens: attrs["output_tokens"].to_i,
            total_tokens: attrs["total_tokens"].to_i
          }
        end

        def calculate_cost(span)
          # TODO: Implement cost calculation based on model and token usage
          0.0
        end
      end
    end
  end
end
