# frozen_string_literal: true

require_relative "skills/skill"
require_relative "skills/library"

module RAAF

  ##
  # Skills in the Agent Skills format: folders with a SKILL.md that an agent
  # loads when a task calls for them. See {Skills::Library}.
  module Skills

    # @see Library.load
    def self.load(*directories, **filters)
      Library.load(*directories, **filters)
    end

  end

end
