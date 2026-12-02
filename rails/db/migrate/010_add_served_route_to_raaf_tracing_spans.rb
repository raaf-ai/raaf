# frozen_string_literal: true

# Records who answered a span, beside the model the agent asked for.
#
# +agent_model+ is the model the agent was configured with. Behind a
# RAAF::Models::FallbackProvider another provider may answer, under another
# model id and at another price, and a cost counted with +agent_model+ is then
# the cost of a call that was not made.
#
# - +served_provider+, +served_model+, +served_region+: the route that
#   answered. With turns answered by more than one route, the one that used
#   the most tokens.
# - +failover+: whether any turn was answered after an earlier route gave up.
#   False for every span written before this, which is what they were.
# - +served_routes+: every route with its own token counts, only for a span
#   whose turns were answered by more than one route. Such a span cannot be
#   priced from one model; RAAF::Tracing::SpanUsage prices it route by route.
#
# The served columns are nullable and there is no backfill: a span written
# before this did not record who answered, and is priced by +agent_model+ as
# it always was. A cost query groups by COALESCE(served_model, agent_model).
class AddServedRouteToRAAFTracingSpans < ActiveRecord::Migration[7.0]
  INDEX = "idx_raaf_tracing_spans_failover"

  # json, not jsonb, for +served_routes+: like the table's other JSON columns.
  COLUMNS = {
    served_provider: [:string, { limit: 100 }],
    served_model: [:string, { limit: 100 }],
    served_region: [:string, { limit: 100 }],
    failover: [:boolean, { default: false, null: false }],
    served_routes: [:json, {}]
  }.freeze

  # A host that already has a column keeps it, so this can run on a table the
  # application extended itself.
  def up
    COLUMNS.each do |column, (type, options)|
      add_column :raaf_tracing_spans, column, type, **options unless column_exists?(:raaf_tracing_spans, column)
    end

    # A failover is rare and is what someone goes looking for.
    return if index_exists?(:raaf_tracing_spans, :start_time, name: INDEX)

    add_index :raaf_tracing_spans, :start_time, name: INDEX, where: "failover"
  end

  def down
    remove_index :raaf_tracing_spans, name: INDEX if index_exists?(:raaf_tracing_spans, :start_time, name: INDEX)

    COLUMNS.each_key do |column|
      remove_column :raaf_tracing_spans, column if column_exists?(:raaf_tracing_spans, column)
    end
  end
end
