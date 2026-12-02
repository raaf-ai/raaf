# frozen_string_literal: true

# Gives the cached input Anthropic counts beside the input two columns.
#
# Most providers count cached input inside +input_tokens+; migration 008 gave
# that part a column. Anthropic counts it beside the input instead: what it
# read from its prompt cache (a tenth of the input price) and what it wrote
# there (a quarter more than the input price). Neither is in +input_tokens+,
# so a cost query that does not see them charges nothing for them.
#
# A host that already has a column keeps it, so this can run on a table the
# application extended itself. Nullable and without a backfill: a span written before this recorded
# neither count, and is priced as it always was.
class AddCacheReadAndWriteTokensToRAAFTracingSpans < ActiveRecord::Migration[7.0]
  COLUMNS = %i[cache_read_input_tokens cache_creation_input_tokens].freeze

  def up
    COLUMNS.each do |column|
      add_column :raaf_tracing_spans, column, :integer unless column_exists?(:raaf_tracing_spans, column)
    end
  end

  def down
    COLUMNS.each do |column|
      remove_column :raaf_tracing_spans, column if column_exists?(:raaf_tracing_spans, column)
    end
  end
end
