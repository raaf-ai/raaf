# frozen_string_literal: true

# Load ActiveRecord models if available
begin
  require_relative "../../../app/models/raaf/tracing/trace"
  require_relative "../../../app/models/raaf/tracing/span"
rescue LoadError
  # Models will be loaded by Rails engine
end

require "digest"
require "raaf/logging"
require_relative "tracing/base_processor"
require_relative "tracing/span_usage"

module RAAF

  module Tracing

    # Processor that saves spans and traces to a Rails database using ActiveRecord
    #
    # ActiveRecordProcessor integrates with the RAAF tracing system to
    # store traces and spans in your Rails application's database. This enables:
    #
    # - Local storage without external dependencies
    # - Integration with Rails database tooling
    # - Web interface for trace visualization
    # - Performance analytics and cost tracking
    # - Error monitoring and alerting
    #
    # ## Usage
    #
    # The processor is typically configured automatically via the Rails engine,
    # but can also be set up manually:
    #
    # @example Automatic configuration (via initializer)
    #   RAAF::Tracing.configure do |config|
    #     config.auto_configure = true
    #   end
    #
    # @example Manual configuration
    #   processor = RAAF::Tracing::ActiveRecordProcessor.new
    #   RAAF::tracer.add_processor(processor)
    #
    # @example With custom options
    #   processor = RAAF::Tracing::ActiveRecordProcessor.new(
    #     sampling_rate: 0.1,  # Sample 10% of traces
    #     batch_size: 100      # Batch 100 spans before saving
    #   )
    #
    # ## Database Requirements
    #
    # This processor requires the Rails database migration to be run:
    #
    #   rails generate raaf:tracing:install
    #   rails db:migrate
    #
    # ## Performance Considerations
    #
    # - Uses batch processing to reduce database load
    # - Supports sampling to limit data volume
    # - Optimized for high-throughput applications
    # - Background processing for non-blocking operation
    class ActiveRecordProcessor < BaseProcessor

      # The NUL character itself, spelled rather than typed: a literal one in a
      # source file is invisible to every reader of it.
      NUL_CHARACTER = 0.chr(Encoding::UTF_8)

      # Default sampling rate (capture all traces)
      DEFAULT_SAMPLING_RATE = 1.0

      # Default batch size for database operations
      DEFAULT_BATCH_SIZE = 50

      # @return [Float] Current sampling rate (0.0 to 1.0)
      attr_reader :sampling_rate

      # @return [Integer] Batch size for database operations
      attr_reader :batch_size

      # Creates a new ActiveRecord processor
      #
      # @param sampling_rate [Float] Rate of traces to capture (0.0 to 1.0)
      # @param batch_size [Integer] Number of spans to batch before saving
      # @param auto_cleanup [Boolean] Whether to enable automatic cleanup
      # @param cleanup_older_than [ActiveSupport::Duration] Age threshold for cleanup
      def initialize(sampling_rate: DEFAULT_SAMPLING_RATE, batch_size: DEFAULT_BATCH_SIZE,
                     auto_cleanup: false, cleanup_older_than: 30.days)
        # Initialize base processor with ActiveRecord-specific options
        super(batch_size: batch_size,
              sampling_rate: sampling_rate,
              auto_cleanup: auto_cleanup,
              cleanup_older_than: cleanup_older_than)
      end

      # Hook for ActiveRecord-specific initialization after BaseProcessor setup
      #
      # @param options [Hash] Options passed to initialize
      # @return [void]
      def post_initialize(options)
        @sampling_rate = options[:sampling_rate].clamp(0.0, 1.0)
        @auto_cleanup = options[:auto_cleanup]
        @cleanup_older_than = options[:cleanup_older_than]

        @trace_buffer = {}
        @last_cleanup = Time.current

        # Lazy validation flag
        @database_validated = false

        log_info("ActiveRecord processor initialized (v2-workflow-fix)",
                 sampling_rate_percent: (@sampling_rate * 100).round(1),
                 batch_size: @batch_size)
      end

      # Called when a span starts
      #
      # For ActiveRecord storage, we only process completed spans, so this
      # method creates or updates the trace record if needed.
      #
      # @param span [Span] The span that started
      # @return [void]
      def on_span_start(span)
        ensure_database_validated
        return unless should_sample?(span.trace_id)

        ensure_trace_exists(span)
      end

      # Called when a span ends
      #
      # BaseProcessor handles the main processing logic. This method just
      # performs ActiveRecord-specific cleanup tasks.
      #
      # @param span [Span] The span that ended
      # @return [void]
      def on_span_end(span)
        # Call parent class to handle buffering and batching
        super

        # Periodic cleanup if enabled
        perform_cleanup_if_needed
      end

      # Exports spans to the database (BatchTraceProcessor interface)
      #
      # This method provides the same functionality as export_batch but with the
      # interface expected by BatchTraceProcessor.
      #
      # @param spans [Array] Array of spans to save
      # @return [void]
      def export(spans)
        export_batch(spans)
      end

      # Extract token usage and model into the native indexed columns.
      #
      # Token usage and model are emitted inside the span attributes payload,
      # never as dedicated fields, and each emitter picks its own key shape.
      # {RAAF::Tracing::SpanUsage} owns that knowledge; this method only maps
      # what it resolves onto column names, so a reader and this writer can
      # never drift into disagreeing about where the tokens live.
      #
      # Copying the counts into columns lets cost queries aggregate with plain
      # SUM/GROUP BY instead of scanning the JSON blob.
      #
      # Returns a hash of only the columns that could be resolved, so callers
      # can merge it without clobbering existing values with nils.
      #
      # +total_tokens+ is carried because some providers bill more than
      # input + output: Gemini 2.5 reports thinking tokens only inside its
      # total, and a cost query that never sees the total cannot charge for
      # them. Storing it keeps that reconstruction possible after the JSON
      # payload has been aged out by a retention sweep.
      #
      # @param attributes [Hash, nil] Sanitized span attributes
      # @return [Hash] Subset of
      #   { input_tokens:, output_tokens:, total_tokens:, cached_input_tokens:,
      #     cache_read_input_tokens:, cache_creation_input_tokens:,
      #     agent_model:, call_fee_cents:, served_provider:, served_model:,
      #     served_region:, failover:, served_routes: }
      def self.token_columns_from(attributes)
        usage = ::RAAF::Tracing::SpanUsage.from_attributes(attributes)

        { input_tokens: usage[:input],
          output_tokens: usage[:output],
          total_tokens: usage[:total],
          cached_input_tokens: usage[:cached],
          cache_read_input_tokens: usage[:cache_read],
          cache_creation_input_tokens: usage[:cache_write],
          agent_model: usage[:requested_model] || usage[:model],
          call_fee_cents: ::RAAF::Tracing::SpanUsage.fee_cents_from(attributes) }
          .merge(served_columns_from(attributes, usage)).compact
      end

      # Who answered, for a span behind a FallbackProvider: the provider, the
      # model and the region that gave the answer, whether an earlier route
      # gave up first, and every route with its own usage when more than one
      # answered. +agent_model+ stays the model the agent asked for.
      #
      # @param attributes [Hash, nil] Sanitized span attributes
      # @param usage [Hash] What SpanUsage read from them
      # @return [Hash] Empty for a span no provider said this about
      def self.served_columns_from(attributes, usage)
        return {} unless attributes.is_a?(Hash) && usage[:provider]

        routes = attributes[::RAAF::Tracing::SpanUsage::SERVED_ROUTES_KEY]

        { served_provider: usage[:provider],
          served_model: usage[:model],
          served_region: usage[:region],
          failover: usage[:failover] == true,
          served_routes: (routes if usage[:routes]) }
      end

      # +token_columns_from+ narrowed to the columns the span table actually
      # has, so a host app running an older schema keeps its spans instead of
      # losing them to an unknown attribute.
      #
      # @param attributes [Hash, nil] Sanitized span attributes
      # @return [Hash] Resolvable columns that exist on raaf_tracing_spans
      def self.persistable_token_columns(attributes)
        columns = token_columns_from(attributes)
        known = ::RAAF::Tracing::SpanRecord.column_names
        columns.select { |column, _value| known.include?(column.to_s) }
      end

      protected

      # Determines if a span should be processed (BaseProcessor abstract method)
      #
      # @param span [Span] The span to evaluate
      # @return [Boolean] true if span should be processed
      def should_process?(span)
        return false unless ensure_database_validated

        # Extract trace_id in a way that works for both Span objects and sanitized hashes
        trace_id = span.is_a?(Hash) ? span[:trace_id] : span.trace_id
        should_sample?(trace_id)
      end

      # Transforms a span for database storage (BaseProcessor abstract method)
      #
      # @param span [Span, Hash] The span to transform (can be Span object or sanitized hash)
      # @return [Hash, nil] Transformed span data or nil to skip
      def process_span(span)
        # Extract values in a way that works for both Span objects and sanitized hashes
        span_id = span.is_a?(Hash) ? span[:span_id] : span.span_id
        trace_id = span.is_a?(Hash) ? span[:trace_id] : span.trace_id
        parent_id = span.is_a?(Hash) ? span[:parent_id] : span.parent_id
        name = span.is_a?(Hash) ? span[:name] : span.name
        kind = span.is_a?(Hash) ? span[:kind] : span.kind
        start_time = span.is_a?(Hash) ? span[:start_time] : span.start_time
        end_time = span.is_a?(Hash) ? span[:end_time] : span.end_time
        status = span.is_a?(Hash) ? span[:status] : span.status
        attributes = span.is_a?(Hash) ? (span[:attributes] || {}) : (span.attributes || {})
        events = span.is_a?(Hash) ? (span[:events] || []) : (span.events || [])

        log_debug_tracing("ActiveRecord process_span", span_kind: kind, span_name: name, span_id: span_id)

        ensure_trace_exists(span, trace_id)

        # Return sanitized span data to prevent circular reference issues
        # This is critical for BatchTraceProcessor flow where unsanitized spans
        # can cause stack overflow in HashWithIndifferentAccess
        sanitized_span_data = {
          span_id: span_id,
          trace_id: trace_id,
          parent_id: parent_id,
          name: name,
          kind: kind,
          start_time: start_time,
          end_time: end_time,
          status: status,
          attributes: sanitize_attributes(attributes),
          events: sanitize_events(events)
        }

        log_debug_tracing("ActiveRecord process_span returning sanitized data",
                          span_kind: sanitized_span_data[:kind],
                          span_name: sanitized_span_data[:name],
                          attributes_count: sanitized_span_data[:attributes]&.keys&.size || 0)

        sanitized_span_data
      end

      # Exports a batch of spans to the database (BaseProcessor abstract method)
      #
      # @param spans [Array] Array of spans to save
      # @return [void]
      def export_batch(spans)
        process_batch(spans)
      end

      private

      # Ensure database has been validated (lazy loading)
      def ensure_database_validated
        return true if @database_validated

        # NOTE: This method is called from within mutex-synchronized blocks
        # so additional synchronization is not needed here
        begin
          validate_database_setup
          @database_validated = true
          true
        rescue StandardError => e
          log_error("Database validation failed", error: e.message, error_class: e.class.name)
          false
        end
      end

      # Check if trace should be sampled based on sampling rate
      #
      # @param trace_id [String] The trace ID
      # @return [Boolean] Whether to process this trace
      def should_sample?(trace_id)
        return true if @sampling_rate >= 1.0
        return false if @sampling_rate <= 0.0

        # Use trace ID for consistent sampling decisions
        hash = Digest::MD5.hexdigest(trace_id).to_i(16)
        (hash % 10_000) < (@sampling_rate * 10_000)
      end

      # Ensure trace record exists in database
      #
      # @param span [Span] Span containing trace information
      # @return [void]
      def ensure_trace_exists(span, trace_id = nil)
        # NOTE: This method is called from within a mutex-synchronized block in process_span
        # so no additional synchronization is needed here

        # Extract trace_id - use parameter if provided, otherwise extract from span
        actual_trace_id = trace_id || (span.is_a?(Hash) ? span[:trace_id] : span.trace_id)

        log_debug_tracing("ActiveRecord ensure_trace_exists called", trace_id: actual_trace_id)

        if @trace_buffer[actual_trace_id]
          log_debug_tracing("ActiveRecord trace in buffer, verifying DB persistence", trace_id: actual_trace_id)

          # CRITICAL FIX: Verify trace actually exists in database, not just buffer
          # In nested job/agent execution with transactions, trace may be buffered but not committed yet
          if ::RAAF::Tracing::TraceRecord.exists?(trace_id: actual_trace_id)
            log_debug_tracing("ActiveRecord trace confirmed persisted in DB", trace_id: actual_trace_id)
            update_workflow_name_if_better(actual_trace_id, span)
            return
          else
            log_error("ActiveRecord trace in buffer but NOT in DB - transaction not committed yet",
                      trace_id: actual_trace_id)
            # Remove from buffer to force recreation/waiting for DB commit
            @trace_buffer.delete(actual_trace_id)
            # Fall through to DB check below to wait for or create trace
          end
        end

        # Check if trace already exists in database
        existing_trace = ::RAAF::Tracing::TraceRecord.find_by(trace_id: actual_trace_id)
        if existing_trace
          log_debug_tracing("ActiveRecord found existing trace in DB", trace_id: actual_trace_id)
          @trace_buffer[actual_trace_id] = existing_trace
          update_workflow_name_if_better(actual_trace_id, span)
          return
        end

        # Extract trace information from span attributes
        trace_attrs = extract_trace_attributes(span)
        log_debug_tracing("ActiveRecord creating new trace",
                          trace_id: actual_trace_id,
                          workflow_name: trace_attrs[:workflow_name])

        begin
          # Extract start_time for trace creation
          start_time = span.is_a?(Hash) ? span[:start_time] : span.start_time

          trace = ::RAAF::Tracing::TraceRecord.create!(
            trace_id: actual_trace_id,
            workflow_name: trace_attrs[:workflow_name] || "Unknown Workflow",
            group_id: trace_attrs[:group_id],
            metadata: trace_attrs[:metadata] || {},
            started_at: start_time,
            status: "running"
          )
          @trace_buffer[actual_trace_id] = trace
          log_debug_tracing("ActiveRecord successfully created trace",
                            trace_id: actual_trace_id,
                            trace_record_id: trace.id)
        rescue ActiveRecord::RecordInvalid => e
          log_error("ActiveRecord failed to create trace",
                    trace_id: actual_trace_id,
                    error: e.message,
                    error_class: e.class.name)
          # Don't put failed trace in buffer to allow retry
        rescue StandardError => e
          log_error("ActiveRecord unexpected error creating trace",
                    trace_id: actual_trace_id,
                    error: e.message,
                    error_class: e.class.name)
        end
      end

      # Extract trace attributes from span
      #
      # @param span [Span] The span containing trace data
      # @return [Hash] Trace attributes
      def extract_trace_attributes(span)
        # Extract attributes and name in a way that works for both Span objects and sanitized hashes
        attributes = span.is_a?(Hash) ? (span[:attributes] || {}) : (span.attributes || {})
        name = span.is_a?(Hash) ? span[:name] : span.name

        {
          workflow_name: attributes["trace.workflow_name"] ||
            attributes["agent.name"] ||
            name.to_s.split(".").first,
          group_id: attributes["trace.group_id"],
          metadata: attributes["trace.metadata"] || {}
        }
      end

      # Process a batch of spans
      #
      # @param spans [Array<Span>] Spans to process
      # @return [void]
      def process_batch(spans)
        return if spans.empty?

        affected_traces = Set.new
        failed_spans = []

        # Process each span in its own transaction to isolate failures
        spans.each do |span|
          ::RAAF::Tracing::SpanRecord.transaction do
            save_span_to_database(span)

            # Track which traces were affected for status updates
            trace_id = span.is_a?(Hash) ? span[:trace_id] : span.trace_id
            affected_traces.add(trace_id) if trace_id
          end
        rescue StandardError => e
          # Log error but continue with next span
          span_id = span.is_a?(Hash) ? span[:span_id] : span.span_id
          log_error("Failed to save span", span_id: span_id, error: e.message, error_class: e.class.name)
          failed_spans << { span_id: span_id, error: e.message }
          # Continue processing other spans
        end

        # Update trace statuses for all affected traces (only successful spans)
        affected_traces.each do |trace_id|
          update_trace_status_for_trace_id(trace_id)
        end

        # Log summary
        successful_count = spans.size - failed_spans.size
        log_debug_tracing("Saved batch of spans",
                          total_spans: spans.size,
                          successful: successful_count,
                          failed: failed_spans.size,
                          affected_traces: affected_traces.size)

        # Log failed spans if any
        return unless failed_spans.any?

        log_error("Some spans failed to save", failed_count: failed_spans.size)
      end

      # Save individual span to database
      #
      # @param span [Span, Hash] The span to save (can be Span object or sanitized hash from process_span)
      # @return [void]
      def save_span_to_database(span)
        # Handle both Span objects and sanitized hash data from process_span
        if span.is_a?(Hash)
          # Already sanitized data from process_span
          span_kind = span[:kind]
          span_name = span[:name]
          span_id = span[:span_id]
        else
          # Original Span object
          span_kind = span.kind
          span_name = span.name
          span_id = span.span_id
        end

        log_debug_tracing("ActiveRecord save_span_to_database", span_kind: span_kind, span_name: span_name,
                                                                span_id: span_id)

        # Ensure the trace record exists before saving the span
        ensure_trace_exists(span)

        # Handle trace-level spans by updating the TraceRecord AND saving the span
        if span_kind == :trace
          log_debug_tracing("ActiveRecord updating trace completion", span_kind: span_kind, span_name: span_name)
          update_trace_completion(span)
          # Continue to save the trace span as a span record too
        end

        if span.is_a?(Hash)
          # Use already sanitized data from process_span (prevents double sanitization)
          # Determine status - use agent.status if available, otherwise use span status
          display_status = span[:status].to_s
          display_status = span[:attributes]["agent.status"] if span[:attributes] && span[:attributes]["agent.status"]

          span_attributes = {
            span_id: span[:span_id],
            trace_id: span[:trace_id],
            parent_id: span[:parent_id],
            name: span[:name],
            kind: span[:kind].to_s,
            start_time: span[:start_time],
            end_time: span[:end_time],
            duration_ms: calculate_duration_from_times(span[:start_time], span[:end_time]),
            span_attributes: span[:attributes] || {},  # Already sanitized
            events: span[:events] || [],               # Already sanitized
            status: display_status
          }
        else
          # Process original Span object with sanitization
          # Determine status - use agent.status if available, otherwise use span status
          display_status = span.status.to_s
          display_status = span.attributes["agent.status"] if span.attributes && span.attributes["agent.status"]

          span_attributes = {
            span_id: span.span_id,
            trace_id: span.trace_id,
            parent_id: span.parent_id,
            name: span.name,
            kind: span.kind.to_s,
            start_time: span.start_time,
            end_time: span.end_time,
            duration_ms: calculate_duration_ms(span),
            span_attributes: sanitize_attributes(span.attributes),
            events: sanitize_events(span.events),
            status: display_status
          }
        end

        # Copy token usage + model out of the JSON payload into native columns
        # so cost aggregation can SUM/GROUP BY without scanning span_attributes.
        # Filtered against the live schema: total_tokens arrived later than the
        # other three, and writing a column an app has not migrated yet would
        # lose the whole span to UnknownAttributeError.
        span_attributes.merge!(self.class.persistable_token_columns(span_attributes[:span_attributes]))

        # Both JSON columns are `json`, not `jsonb`. jsonb refuses a NUL on the
        # way in; json takes it and only fails later, on every attempt to read
        # text back out of the row — and the partial indexes on this table test
        # `span_attributes ->> ...` in their predicate, so one such row aborts an
        # index build, and once an index exists the row cannot be inserted at
        # all. Scraped bytes from search results are how they arrive, and the
        # branches above deliberately pass prompt and response strings through
        # untouched, so this is the one place that sees all of them.
        span_attributes[:span_attributes] = without_nul_characters(span_attributes[:span_attributes])
        span_attributes[:events] = without_nul_characters(span_attributes[:events])

        log_debug_tracing("ActiveRecord creating span record", span_kind: span_attributes[:kind],
                                                               span_name: span_attributes[:name], span_id: span_attributes[:span_id])

        ::RAAF::Tracing::SpanRecord.create!(span_attributes)
      rescue ActiveRecord::RecordInvalid => e
        span_id_value = span.is_a?(Hash) ? span[:span_id] : span.span_id
        log_warn("Failed to save span", span_id: span_id_value, error: e.message, error_class: e.class.name)
      rescue StandardError => e
        span_id_value = if span.is_a?(Hash)
                          span[:span_id]
                        else
                          (span.respond_to?(:span_id) ? span.span_id : "unknown")
                        end
        log_error("Unexpected error saving span", span_id: span_id_value, error: e.message, error_class: e.class.name)
      end

      # Calculate duration in milliseconds
      #
      # @param span [Span] The span
      # @return [Float, nil] Duration in milliseconds
      def calculate_duration_ms(span)
        return nil unless span.start_time && span.end_time

        start_time = parse_time(span.start_time)
        end_time = parse_time(span.end_time)
        return nil unless start_time && end_time

        ((end_time - start_time) * 1000).round(2)
      end

      # Calculate duration from separate start and end times
      #
      # @param start_time [Time, String] Start time
      # @param end_time [Time, String] End time
      # @return [Float, nil] Duration in milliseconds
      def calculate_duration_from_times(start_time, end_time)
        return nil unless start_time && end_time

        start_time = parse_time(start_time)
        end_time = parse_time(end_time)
        return nil unless start_time && end_time

        ((end_time - start_time) * 1000).round(2)
      end

      # Parse time from either Time object or ISO8601 string
      #
      # @param time_value [Time, String] Time value
      # @return [Time, nil] Parsed Time object or nil if invalid
      def parse_time(time_value)
        case time_value
        when Time
          time_value
        when String
          begin
            Time.parse(time_value)
          rescue StandardError
            nil
          end
        end
      end

      # Remove NUL characters from every string in a sanitized payload
      #
      # Walks the parsed structure rather than its JSON text, so a backslash in
      # scraped content that merely resembles an escape is never touched.
      #
      # @param value [Object] Any part of a sanitized attribute or event payload
      # @return [Object] The same structure with NUL characters removed
      def without_nul_characters(value)
        case value
        when String then value.delete(NUL_CHARACTER)
        when Array then value.map { |element| without_nul_characters(element) }
        when Hash then value.to_h { |key, nested| [without_nul_characters(key), without_nul_characters(nested)] }
        else value
        end
      end

      # Sanitize span attributes for database storage
      #
      # Sanitization handles several concerns:
      # 1. **Circular references**: Prevents stack overflow from circular object graphs
      # 2. **General large values**: Truncates at 10,000 chars to prevent bloated database rows
      # 3. **Array limits**: Limits arrays to 100 items for reasonable database performance
      # 4. **Message content EXCEPTION**: LLM request messages are preserved in full because:
      #    - They are essential for debugging AI interactions
      #    - User prompts can be naturally long (specifications, requirements documents, etc.)
      #    - Truncation loses critical context that explains LLM behavior
      #    - Message content is NOT subject to arbitrary size limits
      #
      # @param attributes [Hash] Raw attributes
      # @return [Hash] Sanitized attributes
      def sanitize_attributes(attributes)
        return {} unless attributes.is_a?(Hash)

        # Remove or truncate large values to prevent database issues
        sanitized = {}
        visited = Set.new
        attributes.each do |key, value|
          key_str = key.to_s
          # Special handling for LLM request messages - preserve full content without truncation
          # These are critical for debugging and should never be truncated
          sanitized[key_str] = if key_str.include?("llm.request.messages") && value.is_a?(Array)
                                 # Preserve all messages without truncation (do not limit to 100 items)
                                 # Sanitize each message's content to handle circular references
                                 value.map { |msg| sanitize_message_for_storage(msg, visited.dup) }
                               # Conversation messages, prompts and responses go
                               # in whole. Truncating them would cost the very
                               # thing a reader, RAAF Eval and replay come for,
                               # and for the messages it would also break the
                               # JSON structure.
                               elsif value.is_a?(String) &&
                                     (key_str.include?("conversation_messages") ||
                                      prompt_attribute?(key_str) ||
                                      response_attribute?(key_str))
                                 value
                               else
                                 sanitize_value(value, visited)
                               end
        end
        sanitized
      end

      # Sanitize a single LLM message for storage without truncating content
      #
      # Preserves the full message content (role, content, tool_calls) without
      # applying the 10,000 character string truncation limit. Message content is
      # critical for debugging and analysis.
      #
      # @param message [Hash] Message object with role, content, etc.
      # @param visited [Set] Set of visited object IDs for circular reference tracking
      # @return [Hash] Sanitized message
      def sanitize_message_for_storage(message, visited = Set.new)
        return message unless message.is_a?(Hash)

        sanitized = {}
        message.each do |key, value|
          sanitized[key.to_s] = case value
                                when String
                                  # CRITICAL: Do NOT truncate message content - preserve full text
                                  # Message content is essential for debugging AI interactions
                                  value
                                when Hash, Array
                                  # Recursively sanitize but don't apply string length limits to message fields
                                  sanitize_value_without_string_limit(value, visited)
                                else
                                  value
                                end
        end
        sanitized
      end

      # Sanitize value without applying string length limits
      #
      # Used for critical data like LLM message content where full text is needed.
      # Handles circular references but does NOT truncate strings.
      #
      # @param value [Object] Value to sanitize
      # @param visited [Set] Set of visited object IDs
      # @return [Object] Sanitized value
      def sanitize_value_without_string_limit(value, visited = Set.new)
        object_id = value.object_id
        return "[CIRCULAR_REFERENCE]" if visited.include?(object_id)

        visited = visited.dup.add(object_id) if value.is_a?(Hash) || value.is_a?(Array)

        case value
        # Strings included: this path exists precisely so message content is
        # never truncated.
        when String, Numeric, TrueClass, FalseClass, NilClass
          value
        when Hash
          sanitized = {}
          begin
            value.each do |k, v|
              sanitized[k.to_s] = sanitize_value_without_string_limit(v, visited)
            end
          rescue SystemStackError, StandardError => e
            "[SANITIZATION_ERROR: #{e.class}]"
          end
          sanitized
        when Array
          # Preserve all array items for message content
          begin
            value.map { |v| sanitize_value_without_string_limit(v, visited) }
          rescue SystemStackError, StandardError => e
            ["[SANITIZATION_ERROR: #{e.class}]"]
          end
        else
          # For other types, convert to string without truncation
          begin
            value.respond_to?(:to_s) ? value.to_s : "[UNSERIALIZABLE:#{value.class}]"
          rescue StandardError => e
            "[SANITIZATION_ERROR: #{e.class}]"
          end
        end
      end

      # Check if attribute key is a prompt-related attribute that should not be truncated
      #
      # Prompt content is critical for debugging, RAAF Eval analysis, and replay functionality.
      # These attributes contain the full system/user prompt text sent to the LLM.
      #
      # @param key [String] The attribute key to check
      # @return [Boolean] True if this is a prompt attribute that should be preserved
      def prompt_attribute?(key)
        # List of prompt-related attribute key patterns that should never be truncated
        prompt_patterns = %w[
          user_prompt
          initial_user_prompt
          system_prompt
          system_instructions
          agent.initial_user_prompt
          agent.system_instructions
        ]

        prompt_patterns.any? { |pattern| key.include?(pattern) }
      end

      # Check if attribute key is a response-related attribute that should not be truncated
      #
      # Response content is critical for debugging, RAAF Eval analysis, and replay comparison.
      # These attributes contain the full AI response output from the LLM.
      #
      # @param key [String] The attribute key to check
      # @return [Boolean] True if this is a response attribute that should be preserved
      def response_attribute?(key)
        # List of response-related attribute key patterns that should never be truncated
        response_patterns = %w[
          final_agent_response
          agent.final_agent_response
          llm.response.content
          llm.response.output
          agent_response
          response_content
        ]

        response_patterns.any? { |pattern| key.include?(pattern) }
      end

      # Sanitize span events for database storage
      #
      # @param events [Array] Raw events
      # @return [Array] Sanitized events
      def sanitize_events(events)
        return [] unless events.is_a?(Array)

        events.map do |event|
          next unless event.is_a?(Hash)

          {
            "name" => event["name"]&.to_s,
            "timestamp" => event["timestamp"],
            "attributes" => sanitize_attributes(event["attributes"] || {})
          }
        end.compact
      end

      # Sanitize individual value
      #
      # @param value [Object] Value to sanitize
      # @param visited [Set] Set of visited object IDs to prevent circular references
      # @return [Object] Sanitized value
      def sanitize_value(value, visited = Set.new)
        # Prevent circular references by tracking visited objects
        # Track ALL objects, not just Hash/Array, as Rails objects can have complex circular refs
        object_id = value.object_id
        return "[CIRCULAR_REFERENCE]" if visited.include?(object_id)

        # For complex objects, always track them to prevent infinite recursion
        visited = visited.dup.add(object_id) if value.is_a?(Hash) || value.is_a?(Array) || value.respond_to?(:as_json)

        case value
        when defined?(ActiveRecord::Base) && ActiveRecord::Base
          # Use Rails' built-in serializable_hash for ActiveRecord objects
          sanitize_value(value.serializable_hash, visited)
        when String
          # Truncate very long strings
          value.length > 10_000 ? "#{value[0..9997]}..." : value
        when Numeric, TrueClass, FalseClass, NilClass
          # Safe primitive values
          value
        when Hash
          # Convert HashWithIndifferentAccess to regular hash and sanitize recursively
          # Use each_pair to avoid triggering to_hash/as_json which can cause stack overflow
          sanitized = {}
          begin
            if value.is_a?(ActiveSupport::HashWithIndifferentAccess)
              # Access keys/values directly without calling to_h which can trigger recursion
              value.each_pair do |k, v|
                sanitized[k.to_s] = sanitize_value(v, visited)
              end
            else
              value.each do |k, v|
                sanitized[k.to_s] = sanitize_value(v, visited)
              end
            end
          rescue SystemStackError, StandardError => e
            return "[SANITIZATION_ERROR: #{e.class}]"
          end
          sanitized
        when Array
          # Limit array size and sanitize elements with circular reference protection
          begin
            limited_array = value.first(100)
            limited_array.map { |v| sanitize_value(v, visited) }
          rescue SystemStackError, StandardError => e
            ["[SANITIZATION_ERROR: #{e.class}]"]
          end
        else
          # For any other object type, convert to string to prevent serialization issues
          begin
            value.respond_to?(:to_s) ? value.to_s.slice(0, 1000) : "[UNSERIALIZABLE:#{value.class}]"
          rescue SystemStackError, StandardError => e
            "[SANITIZATION_ERROR: #{e.class}]"
          end
        end
      end

      # Perform cleanup if needed
      #
      # @return [void]
      def perform_cleanup_if_needed
        return unless @auto_cleanup
        return if Time.current - @last_cleanup < 1.hour

        Thread.new do
          deleted_count = ::RAAF::Tracing::TraceRecord.cleanup_old_traces(older_than: @cleanup_older_than)
          log_info("Cleaned up old traces", deleted_count: deleted_count) if deleted_count > 0
        rescue StandardError => e
          log_error("Cleanup error", error: e.message, error_class: e.class.name)
        ensure
          @last_cleanup = Time.current
        end
      end

      # Performs processor-specific shutdown logic (BaseProcessor hook)
      #
      # @return [void]
      def perform_shutdown
        # Stop background thread if it exists
        @background_thread&.kill
        log_debug("#{self.class.name} shut down", processor: self.class.name)
      end

      # Updates the TraceRecord when a trace span completes
      #
      # @param span [Span, Hash] The trace span that ended
      # @return [void]
      def update_trace_completion(span)
        # Extract trace information
        if span.is_a?(Hash)
          trace_id = span[:trace_id]
          end_time = span[:end_time]
          span[:start_time]
        else
          trace_id = span.trace_id
          end_time = span.end_time
          span.start_time
        end

        return unless trace_id && end_time

        # Find and update the TraceRecord
        trace_record = ::RAAF::Tracing::TraceRecord.find_by(trace_id: trace_id)
        if trace_record
          trace_record.update!(ended_at: end_time)

          log_debug_tracing("ActiveRecord updated trace completion",
                            trace_id: trace_id,
                            ended_at: end_time)
        else
          log_debug_tracing("ActiveRecord trace not found for completion update",
                            trace_id: trace_id)
        end
      rescue StandardError => e
        log_error("Failed to update trace completion: #{e.message}",
                  trace_id: trace_id, error_class: e.class.name)
      end

      # Updates the status of a trace based on its spans
      #
      # @param trace_id [String] The trace ID to update
      # @return [void]
      def update_trace_status_for_trace_id(trace_id)
        trace_record = ::RAAF::Rails::Tracing::TraceRecord.find_by(trace_id: trace_id)
        return unless trace_record

        # Call the trace record's built-in status update method
        trace_record.update_trace_status

        log_debug_tracing("Updated trace status",
                          trace_id: trace_id,
                          new_status: trace_record.reload.status)
      rescue StandardError => e
        log_warn("Failed to update trace status",
                 trace_id: trace_id,
                 error: e.message)
      end

      # Update trace workflow_name when span carries an explicit "trace.workflow_name" attribute
      # and the trace was initially created with a generic name (e.g. "run").
      # This handles the case where search/component spans are flushed before the parent
      # job span, causing the trace to be created under the component name.
      #
      # @param trace_id [String] The trace ID
      # @param span [Span, Hash] The incoming span that may carry a better workflow_name
      def update_workflow_name_if_better(trace_id, span)
        span_kind = span.is_a?(Hash) ? span[:kind] : span.kind
        attributes = span.is_a?(Hash) ? (span[:attributes] || {}) : (span.attributes || {})

        log_debug_tracing("ActiveRecord update_workflow_name_if_better called",
                          trace_id: trace_id,
                          span_kind: span_kind,
                          has_workflow_attr: attributes.key?("trace.workflow_name"),
                          attr_keys: attributes.keys.select { |k| k.to_s.include?("trace.") }.join(", "))

        new_name = attributes["trace.workflow_name"]
        unless new_name.present?
          log_debug_tracing("ActiveRecord update_workflow_name_if_better: no trace.workflow_name in span",
                            trace_id: trace_id, span_kind: span_kind)
          return
        end

        trace_record = @trace_buffer[trace_id]
        unless trace_record
          log_debug_tracing("ActiveRecord update_workflow_name_if_better: trace not in buffer",
                            trace_id: trace_id)
          return
        end

        if trace_record.workflow_name == new_name
          log_debug_tracing("ActiveRecord update_workflow_name_if_better: workflow_name already correct",
                            trace_id: trace_id, workflow_name: new_name)
          return
        end

        log_info("ActiveRecord updating trace workflow_name",
                 trace_id: trace_id,
                 old_name: trace_record.workflow_name,
                 new_name: new_name)

        trace_record.update!(workflow_name: new_name)
      rescue StandardError => e
        log_warn("Failed to update trace workflow_name",
                 trace_id: trace_id,
                 error: e.message,
                 error_class: e.class.name)
      end

      # Validate that database tables exist
      #
      # @raise [StandardError] If tables don't exist
      def validate_database_setup
        unless ::RAAF::Tracing::TraceRecord.table_exists?
          raise "RAAF tracing tables not found. " \
                "Run: rails generate raaf:tracing:install && rails db:migrate"
        end

        return if ::RAAF::Tracing::SpanRecord.table_exists?

        raise "RAAF tracing tables not found. " \
              "Run: rails generate raaf:tracing:install && rails db:migrate"
      end

    end

  end

end
