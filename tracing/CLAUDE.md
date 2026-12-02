# RAAF Tracing - Claude Code Guide

This gem provides comprehensive tracing and monitoring for RAAF agents, with **exact Python SDK compatibility**.

## Quick Start

```ruby
require 'raaf-tracing'

# Create tracer
tracer = RAAF::Tracing::SpanTracer.new
tracer.add_processor(RAAF::Tracing::OpenAIProcessor.new)

# Add to runner
runner = RAAF::Runner.new(agent: agent, tracer: tracer)
result = runner.run("Hello!")
```

## Core Components

- **SpanTracer** - Main tracing coordinator
- **OpenAIProcessor** - Sends traces to OpenAI dashboard (Python format)
- **ConsoleProcessor** - Debug output to console
- **FileProcessor** - Save traces to file
- **ActiveRecordProcessor** - Rails database integration

## Trace Structure (Python-Compatible)

```json
{
  "trace": {
    "run_id": "run_abc123",
    "workflow": { "name": "Assistant", "version": "1.0.0" }
  },
  "spans": [
    {
      "span_id": "span_123",
      "parent_id": null,
      "name": "run.workflow.agent",
      "type": "agent",
      "error": null,
      "start_time": "2024-01-01T00:00:00.000000+00:00",
      "end_time": "2024-01-01T00:00:01.500000+00:00"
    }
  ]
}
```

## Processors

### OpenAI Dashboard
```ruby
tracer.add_processor(RAAF::Tracing::OpenAIProcessor.new)
```

### Console Debug
```ruby
tracer.add_processor(RAAF::Tracing::ConsoleProcessor.new)
```

### File Storage
```ruby
tracer.add_processor(RAAF::Tracing::FileProcessor.new("traces.json"))
```

### Custom Processor
```ruby
class CustomProcessor
  def process(span)
    MyMonitoringService.send_span(span.to_h)
  end
end

tracer.add_processor(CustomProcessor.new)
```

## Rails Integration

```ruby
# In Rails application
class AgentController < ApplicationController
  def create
    tracer = RAAF::Tracing::SpanTracer.new
    tracer.add_processor(RAAF::Tracing::ActiveRecordProcessor.new)
    
    runner = RAAF::Runner.new(agent: agent, tracer: tracer)
    result = runner.run(params[:message])
  end
end
```

## Usage and Cost on a Span

`RAAF::Tracing::SpanUsage` is the one reader of token usage and cost on a
span; ask it instead of digging into `span_attributes`.

```ruby
usage = RAAF::Tracing::SpanUsage.for_span(span)
# => { input: 200, output: 10, total: 210, model: "claude-sonnet-5",
#      cache_read: 9000, cache_write: 1200 }
RAAF::Tracing::SpanUsage.cost_breakdown(usage, span.start_time)
```

Keys beyond `input`, `output`, `total` and `model` appear only when the span
recorded them:

- `cached:` input the provider read from its cache and counts **inside**
  `input` (OpenAI, Gemini, OpenAI-compatible hosts). Column
  `cached_input_tokens`.
- `cache_read:` / `cache_write:` input Anthropic counts **beside** `input`.
  Columns `cache_read_input_tokens` and `cache_creation_input_tokens`
  (raaf-rails migration 009). Each is charged at its own price.

- `provider:`, `region:`, `requested_model:`, `failover: true`, `routes:` for a
  span behind a `FallbackProvider`. `model:` is then the model that answered
  (`served_by.model`), not `agent.model`, and that is the one the cost is
  counted with. `routes:` is there when the span's turns were answered by more
  than one route; `cost_breakdown` prices each route's usage at its own model
  and returns nil if one of them has no price. Columns `served_provider`,
  `served_model`, `served_region`, `failover`, `served_routes` (raaf-rails
  migration 010); `agent_model` stays the model the agent asked for.

`ActiveRecordProcessor.token_columns_from` copies what `SpanUsage` resolves
into the native columns, and only into columns the host's table has.

## Debug Categories

```bash
export RAAF_DEBUG_CATEGORIES="tracing,api"
```

Available categories:
- `tracing` - Span lifecycle, trace processing
- `api` - API calls and responses
- `tools` - Tool execution
- `handoff` - Agent handoffs
- `context` - Context management

## Comprehensive Documentation

**RAAF Tracing** includes extensive documentation for the coherent tracing system:

- **[Coherent Tracing Guide](COHERENT_TRACING_GUIDE.md)** - Complete guide with examples and integration patterns
- **[Troubleshooting Guide](TROUBLESHOOTING_TRACING.md)** - Debug common tracing issues and problems
- **[Performance Guide](PERFORMANCE_GUIDE.md)** - Optimization strategies for production environments
- **[Working Examples](examples/coherent_tracing_examples.rb)** - Real-world span hierarchy examples
- **[Integration Tests](spec/raaf/tracing/coherent_tracing_integration_spec.rb)** - Comprehensive test coverage

The coherent tracing system provides automatic span lifecycle management, proper hierarchy creation, duplicate prevention, and thread safety for production AI agent workflows.