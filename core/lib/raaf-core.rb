# frozen_string_literal: true

require "active_support/core_ext/hash/indifferent_access"
require "active_support/core_ext/object/blank"
require "active_support/core_ext/module/delegation"
require "active_support/core_ext/enumerable"
require_relative "raaf/version"
require_relative "raaf/utils"
require_relative "raaf/logging"
require_relative "raaf/errors"
require_relative "raaf/error_handler"
require_relative "raaf/guardrails"
require_relative "raaf/configuration"
require_relative "raaf/usage"
require_relative "raaf/http_client"
require_relative "raaf/tool_use_behavior"
require_relative "raaf/rate_limiter"

# Try to require raaf-tracing if available, provide no-op if not BEFORE loading function_tool
tracing_path = File.expand_path("../../../tracing/lib/raaf-tracing", __dir__)
if File.exist?(tracing_path)
  require tracing_path
elsif !defined?(RAAF::Tracing::Traceable)
  # Tracing not available, define empty module with no-op methods.
  # Guarded so that a raaf-tracing already loaded by the host keeps its real
  # implementation instead of having it reopened and replaced by these no-ops.
  module RAAF

    module Tracing

      module Traceable

        def self.included(base)
          base.extend(ClassMethods) if defined?(ClassMethods)
        end

        module ClassMethods

          # No-op trace_as when tracing not available
          def trace_as(component_type)
            @trace_component_type = component_type
          end

          # No-op trace_component_type when tracing not available
          def trace_component_type
            @trace_component_type || :component
          end

        end

        # No-op traced_run - just executes the block
        def traced_run(*_args, **_kwargs, &)
          yield if block_given?
        end

        # No-op with_tracing - just executes the block
        def with_tracing(_method_name = nil, **_kwargs, &)
          yield if block_given?
        end

        # Provide current_span accessor (returns nil when no tracing)
        def current_span
          nil
        end

        # No-op traced? check
        def traced?
          false
        end

      end

    end

  end
end

require_relative "raaf/function_tool"
require_relative "raaf/handoff_tool"
require_relative "raaf/skills"
require_relative "raaf/retry_handler"
require_relative "raaf/models/interface"
require_relative "raaf/models/responses_provider"
require_relative "raaf/models/openai_provider"
require_relative "raaf/models/fallback_provider"
require_relative "raaf/provider_registry"
require_relative "raaf/models/decision_interface"
require_relative "raaf/models/decision/llm_backed_provider"
require_relative "raaf/decision_registry"
require_relative "raaf/structured_output"
require_relative "raaf/result"
require_relative "raaf/handoffs"
require_relative "raaf/context_interface"
require_relative "raaf/context_manager"
require_relative "raaf/context_config"
require_relative "raaf/execution_config"
require_relative "raaf/run_context"
require_relative "raaf/api_strategies"
require_relative "raaf/step_errors"
require_relative "raaf/items"
require_relative "raaf/processed_response"
require_relative "raaf/response_processor"
require_relative "raaf/handoff_context"
require_relative "raaf/agent_orchestrator"
require_relative "raaf/conversation_manager"
require_relative "raaf/run_executor"

require_relative "raaf/unified_step_executor"
require_relative "raaf/json_repair"
require_relative "raaf/schema_validator"
require_relative "raaf/agent"

# Try to load retry provider functionality if available
begin
  require "raaf-providers"
rescue LoadError
  # raaf-providers gem not available - will use basic provider without retry
end

require_relative "raaf/runner"

# Streaming functionality
require_relative "raaf/streaming"
require_relative "raaf/run_result_streaming"

##
# RAAF Core - Essential agent runtime with default OpenAI provider and streaming support
#
# This is the core module of the Ruby AI Agents Factory (RAAF), providing
# the essential components needed to create and run AI agents. It includes
# the default OpenAI provider support and basic functionality.
#
# == Core Components
#
# * Agent - Main agent class for creating AI agents
# * Runner - Execution engine for agent conversations
# * FunctionTool - Tool integration framework
# * Result - Response handling and formatting
# * Default providers (OpenAI ResponsesProvider and OpenAIProvider)
#
# == Quick Start
#
#   require 'raaf-core'
#
#   # Create an agent with default OpenAI provider
#   agent = RAAF::Agent.new(
#     name: "Assistant",
#     instructions: "You are a helpful assistant",
#     model: "gpt-4o"
#   )
#
#   # Run the agent
#   runner = RAAF::Runner.new(agent: agent)
#   result = runner.run("Hello, how can you help me?")
#   puts result.messages.last[:content]
#
# == Adding Tools
#
#   # Define a simple tool
#   def get_weather(city)
#     "The weather in #{city} is sunny and 22°C"
#   end
#
#   # Add to agent
#   agent.add_tool(method(:get_weather))
#
# == Provider Support
#
# RAAF Core includes two OpenAI providers by default:
# * ResponsesProvider - Modern OpenAI Responses API (recommended)
# * OpenAIProvider - Legacy Chat Completions API (for compatibility)
#
# Additional providers are available in the raaf-providers gem.
#
# @author Ruby AI Agents Factory Team
# @since 1.0.0
module RAAF

  # Core gem version
  CORE_VERSION = "0.1.0"

  # Aliases for easier access to common classes
  ErrorHandler = Execution::ErrorHandler
  RecoveryStrategy = Execution::ErrorHandler::RecoveryStrategy

  # RAAF.logger lives in raaf/logging.rb, next to the mixin that calls it.

end

# Load tool-related files after logger is defined (they use RAAF.logger during class definition)
require_relative "raaf/tool_registry"
require_relative "raaf/tool/api"
require_relative "raaf/tool/function"
require_relative "raaf/tool/native"
require_relative "raaf/tool"
require_relative "raaf/tool_compatibility"
