# frozen_string_literal: true

# Gives the input a provider read from its prompt cache a column of its own.
#
# Cached input is part of +input_tokens+ and is billed at a fraction of the
# input price. The count reaches a span as the +cached_input_tokens+
# attribute; a column keeps it past a payload retention sweep and lets a cost
# query sum it beside the other token columns.
#
# Nullable and without a backfill: a span written before this recorded no
# cached input, and is priced as it always was.
class AddCachedInputTokensToRAAFTracingSpans < ActiveRecord::Migration[7.0]
  def change
    return if column_exists?(:raaf_tracing_spans, :cached_input_tokens)

    add_column :raaf_tracing_spans, :cached_input_tokens, :integer
  end
end
