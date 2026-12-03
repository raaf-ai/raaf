# frozen_string_literal: true

module RAAF
  module DSL
    # Gives a DSL agent skills: folders with a SKILL.md it loads when a task
    # calls for them (see RAAF::Skills::Library).
    #
    #   class AssistantAgent < RAAF::DSL::Agent
    #     agent_name "Assistant"
    #     model "gpt-4o"
    #
    #     skills "app/ai/skills", only: %w[prospect-brief daily-briefing]
    #   end
    #
    # The agent's instructions get the list of skills, and its tools get
    # `skill` (and `read_skill_file` when a skill has other files).
    module AgentSkillsIntegration
      def self.included(base)
        base.extend(ClassMethods)
      end

      module ClassMethods
        # Gives the agent the skills in these folders. Call it more than once
        # to combine folders.
        #
        # @param directories [Array<String, Proc>] folders that hold skill
        #   folders; a relative path is read from the working directory, and a
        #   Proc runs on the agent instance
        # @param only [Array<String>, nil] keep only the skills with these names
        # @param except [Array<String>, nil] leave out the skills with these names
        def skills(*directories, only: nil, except: nil)
          _skills_config << { directories: directories, only: only, except: except }
        end

        # Gives the agent one skill defined in code.
        #
        # @param skill [RAAF::Skills::Skill]
        def skill(skill)
          _skills_config << { skill: skill }
        end

        def _skills_config
          @_skills_config ||= Concurrent::Array.new
        end
      end

      # The agent's own tools, followed by the skill tools.
      def build_tools_from_config
        super + skill_library.tools
      end

      # The `<available_skills>` block for the agent's instructions, or nil.
      def skills_instructions
        skill_library.instructions
      end

      # @return [RAAF::Skills::Library] the agent's skills
      def skill_library
        @skill_library ||= RAAF::Skills::Library.new(self.class._skills_config.flat_map { |entry| skills_of(entry) })
      end

      private

      def skills_of(entry)
        return [entry[:skill]] if entry[:skill]

        directories = entry[:directories].map { |dir| dir.is_a?(Proc) ? instance_exec(&dir) : dir }
        RAAF::Skills::Library.load(*directories, only: entry[:only], except: entry[:except]).to_a
      end
    end
  end
end
