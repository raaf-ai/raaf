# frozen_string_literal: true

require "yaml"
require "psych"
require "pathname"
require "active_support/core_ext/hash/indifferent_access"
require "active_support/core_ext/string/inflections"

# AI Agent DSL Configuration Management
#
# A comprehensive configuration system for AI agents that supports:
# - Environment-specific configurations (development, test, production)
# - Agent-specific overrides and settings
# - Global defaults with inheritance
# - Cost optimization through environment-aware model selection
# - Graceful fallbacks and error handling
# - Rails integration with automatic path detection
#
# The configuration system loads YAML files and provides a hierarchical
# configuration resolution:
# 1. Global defaults (applies to all agents)
# 2. Environment-specific global settings
# 3. Agent-specific overrides
#
# @example Basic configuration file (config/ai_agents.yml)
#   defaults:
#     global:
#       model: "gpt-4o"
#       max_turns: 3
#       temperature: 0.7
#
#   development:
#     global:
#       model: "gpt-4o-mini"  # Cheaper model for development
#       max_turns: 2
#     agents:
#       market_research_agent:
#         max_turns: 1       # Even fewer turns for this specific agent
#
#   production:
#     global:
#       model: "gpt-4o"
#       max_turns: 5
#       timeout: 180
#
# @example Using configuration in agents
#   class MarketResearchAgent < RAAF::DSL::Agents::Base
#     include RAAF::DSL::AgentDsl
#
#     # Configuration is automatically loaded based on agent name
#     agent_name "market_research_agent"
#   end
#
# @example Manual configuration access
#   # Get configuration for specific agent
#   config = RAAF::DSL::Config.for_agent("market_research_agent")
#
#   # Get model for agent in current environment
#   model = RAAF::DSL::Config.model_for("market_research_agent")
#
#   # Get global configuration
#   global_config = RAAF::DSL::Config.global
#
# @see RAAF::DSL::AgentDsl For automatic configuration integration
# @since 0.1.0
#
module RAAF
  module DSL
    class Config
      class << self
        # Get configuration for a specific agent
        def for_agent(agent_name, environment: current_environment)
          agent_key = normalize_agent_name(agent_name)

          # Try agent-specific config first, fall back to global
          agent_config = environment_config(environment).dig("agents", agent_key) || {}
          global_config = environment_config(environment)["global"] || {}

          # Merge global defaults with agent-specific overrides
          global_config.merge(agent_config).with_indifferent_access
        end

        # Get global configuration for current environment
        def global(environment: current_environment)
          environment_config(environment)["global"] || {}
        end

        # Get max_turns for a specific agent
        def max_turns_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["max_turns"] ||
            RAAF::DSL.configuration.default_max_turns
        end

        # Get model for a specific agent
        def model_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["model"] ||
            RAAF::DSL.configuration.default_model
        end

        # Get the provider for a specific agent
        #
        # Names the provider when the model id does not: a gateway such as
        # Hetzner or Mistral serves models whose ids no pattern recognises.
        #
        # @example YAML configuration
        #   agents:
        #     entity_classifier:
        #       model: "zai-org/GLM-5.3-Flash"
        #       provider: hetzner
        #
        # @return [Symbol, nil] The provider's short name, or nil if not configured
        def provider_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["provider"]&.to_sym
        end

        # Get the fallback routes for a specific agent
        #
        # Where a request goes when the agent's own provider gives up, in
        # order. Each names a provider and the id the model has there.
        #
        # @example YAML configuration
        #   agents:
        #     entity_classifier:
        #       model: "zai-org/GLM-5.3-Flash"
        #       provider: hetzner
        #       fallbacks:
        #         - provider: mistral
        #           model: "zai-glm-5-3-flash"
        #
        # @return [Array<Hash>] Routes with :provider (Symbol), :model (String,
        #   or nil for the agent's own model id) and :options (Hash)
        def fallbacks_for(agent_name, environment: current_environment)
          Array(for_agent(agent_name, environment: environment)["fallbacks"]).filter_map do |entry|
            entry = entry.to_h.transform_keys(&:to_s)
            next if entry["provider"].to_s.empty?

            {
              provider: entry["provider"].to_sym,
              model: entry["model"],
              options: (entry["options"] || {}).to_h.transform_keys(&:to_sym)
            }
          end
        end

        # Get temperature for a specific agent
        def temperature_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["temperature"] ||
            RAAF::DSL.configuration.default_temperature
        end

        # Get timeout for a specific agent
        def timeout_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["timeout"] || 120
        end

        # Get max_tokens for a specific agent
        def max_tokens_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["max_tokens"]
        end

        # Get tool choice for a specific agent
        #
        # Returns the configured tool choice behavior for the specified agent.
        # Tool choice controls how the AI model selects and uses tools during execution.
        #
        # @param agent_name [String] The name of the agent
        # @param environment [String] The environment to check (defaults to current)
        # @return [String, Hash, nil] The tool choice configuration, or nil if not configured
        #
        # @example YAML configuration
        #   # config/ai_agents.yml
        #   production:
        #     global:
        #       tool_choice: "auto"
        #     agents:
        #       research_agent:
        #         tool_choice: "required"
        #       analysis_agent:
        #         tool_choice: { type: "function", function: { name: "web_search" } }
        #
        def tool_choice_for(agent_name, environment: current_environment)
          for_agent(agent_name, environment: environment)["tool_choice"]
        end

        # Get all agent configurations for current environment
        def all_agents(environment: current_environment)
          environment_config(environment)["agents"] || {}
        end

        # Check if agent is configured
        def agent_configured?(agent_name, environment: current_environment)
          agent_key = normalize_agent_name(agent_name)
          all_agents(environment: environment).key?(agent_key)
        end

        # Reload configuration (useful for development)
        def reload!
          @config = nil
          @environment_configs = {}
          @raw_config = nil
          load_config
        end

        # Get raw configuration hash
        def raw_config
          @raw_config ||= load_config
        end

        # Get current environment (Rails-aware but works without Rails)
        def current_environment
          if defined?(Rails) && Rails.respond_to?(:env)
            Rails.env
          else
            ENV["RAILS_ENV"] || ENV["RACK_ENV"] || "development"
          end
        end

        private

        # Load configuration from YAML file
        def load_config
          config_path = if defined?(Rails) && Rails.respond_to?(:root) && Rails.root
                          Rails.root.join("config/ai_agents.yml")
                        else
                          config_file = RAAF::DSL.configuration.config_file
                          # If config_file is already an absolute path, use it as-is
                          # Otherwise, join it with the current working directory
                          Pathname.new(config_file).absolute? ? config_file : File.join(Dir.pwd, config_file)
                        end

          return {} unless File.exist?(config_path)

          begin
            YAML.load_file(config_path, aliases: true) || {}
          rescue Psych::SyntaxError
            {}
          rescue StandardError
            {}
          end
        end

        # Get configuration for specific environment
        def environment_config(environment)
          env_key = environment.to_s

          # Simple caching without thread safety
          @environment_configs ||= {}
          @environment_configs[env_key] ||= begin
            raw = raw_config
            env_config = raw[env_key] || {}
            defaults = raw["defaults"] || {}

            # Always merge defaults first, then layer environment-specific config on top
            if env_config.empty?
              defaults
            else
              defaults.deep_merge(env_config)
            end
          end
        end

        # Normalize agent name for YAML lookup
        # E.g., "MarketResearchAgent" -> "market_research_agent"
        # E.g., "ProspectDiscoveryOrchestrator" -> "prospect_discovery_orchestrator"
        def normalize_agent_name(agent_name)
          agent_name.to_s.underscore
        end
      end

      # Instance methods for backward compatibility
      def initialize(environment: self.class.send(:current_environment))
        @environment = environment
      end

      def for_agent(agent_name)
        self.class.for_agent(agent_name, environment: @environment)
      end

      def global
        self.class.global(environment: @environment)
      end

      def max_turns_for(agent_name)
        self.class.max_turns_for(agent_name, environment: @environment)
      end

      def model_for(agent_name)
        self.class.model_for(agent_name, environment: @environment)
      end

      def temperature_for(agent_name)
        self.class.temperature_for(agent_name, environment: @environment)
      end

      def max_tokens_for(agent_name)
        self.class.max_tokens_for(agent_name, environment: @environment)
      end

      def tool_choice_for(agent_name)
        self.class.tool_choice_for(agent_name, environment: @environment)
      end

      private

      attr_reader :environment
    end
  end
end
