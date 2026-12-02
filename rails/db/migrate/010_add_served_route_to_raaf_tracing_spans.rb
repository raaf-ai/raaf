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
  def change
    add_column :raaf_tracing_spans, :served_provider, :string, limit: 100
    add_column :raaf_tracing_spans, :served_model, :string, limit: 100
    add_column :raaf_tracing_spans, :served_region, :string, limit: 100
    add_column :raaf_tracing_spans, :failover, :boolean, default: false, null: false
    # json, not jsonb, like the table's other JSON columns.
    add_column :raaf_tracing_spans, :served_routes, :json

    # A failover is rare and is what someone goes looking for.
    add_index :raaf_tracing_spans, :start_time,
              name: "idx_raaf_tracing_spans_failover",
              where: "failover"
  end
end
