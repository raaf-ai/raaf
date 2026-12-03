# frozen_string_literal: true

require "yaml"

module RAAF

  module Skills

    # A SKILL.md whose frontmatter is not valid YAML, or not a mapping.
    class InvalidSkill < RAAF::Error; end

    ##
    # One skill: a set of instructions an agent loads when a task matches its
    # description, in the Agent Skills format.
    #
    # A skill on disk is a folder with a SKILL.md: YAML frontmatter with at
    # least a `description`, followed by the instructions. Other files in the
    # folder (references, templates, examples) can be read by the agent once
    # the skill is loaded.
    #
    #   ---
    #   name: prospect-brief
    #   description: One-page brief on a prospect before a call or first outreach.
    #   ---
    #   # Prospect brief
    #   ...
    #
    # Only the frontmatter is read up front. The instructions are read the first
    # time the agent asks for them. A SKILL.md without frontmatter is all
    # instructions: it has no description, so it is not offered, but it can
    # still be loaded by name.
    class Skill

      MANIFEST = "SKILL.md"

      # Where a SKILL.md's frontmatter ends and its instructions begin.
      FRONTMATTER = /\A---\s*\n(.*?)\n---[ \t]*(?:\n|\z)/m

      attr_reader :name, :description, :directory

      ##
      # Reads a skill from its folder.
      #
      # @param directory [String] the folder that holds SKILL.md
      # @return [Skill]
      # @raise [InvalidSkill] when the frontmatter is not valid YAML
      def self.load(directory)
        path = File.join(directory, MANIFEST)
        meta, = parse(File.read(path), path)
        new(name: meta["name"] || File.basename(directory),
            description: meta["description"],
            autoinvoke: meta.fetch("autoinvoke", true),
            directory: directory)
      end

      # @return [Array(Hash, String)] the frontmatter and the instructions
      def self.parse(text, path)
        match = FRONTMATTER.match(text)
        return [{}, text] unless match

        meta = YAML.safe_load(match[1]) || {}
        raise InvalidSkill, "#{path}: the frontmatter is not a mapping" unless meta.is_a?(Hash)

        [meta, match.post_match]
      rescue Psych::Exception => e
        raise InvalidSkill, "#{path}: the frontmatter is not valid YAML (#{e.message})"
      end

      ##
      # @param name [String] how the agent asks for the skill
      # @param description [String, nil] when to use it; a skill without one
      #   is not offered, though it can still be loaded by name
      # @param instructions [String, nil] the instructions, for a skill defined
      #   in code; a skill on disk reads them from SKILL.md
      # @param autoinvoke [Boolean] false leaves the skill out of the list the
      #   agent sees, so it is used only when someone names it
      # @param directory [String, nil] the skill's folder on disk
      def initialize(name:, description: nil, instructions: nil, autoinvoke: true, directory: nil)
        raise ArgumentError, "a skill needs instructions: or a directory:" if instructions.nil? && directory.nil?

        @name = name.to_s
        @description = description.to_s.strip.empty? ? nil : description.to_s.strip
        @instructions = instructions
        @autoinvoke = autoinvoke != false
        @directory = directory && File.expand_path(directory)
      end

      # Whether the skill appears in the list the agent sees.
      def offered?
        @autoinvoke && !@description.nil?
      end

      # @return [String] the instructions, without the frontmatter
      def instructions
        @instructions ||= begin
          path = File.join(@directory, MANIFEST)
          self.class.parse(File.read(path), path).last.strip
        end
      end

      # @return [Array<String>] the skill's other files, as paths relative to its folder
      def files
        return [] unless @directory

        @files ||= Dir.glob("**/*", File::FNM_DOTMATCH, base: @directory)
                      .reject { |path| path == MANIFEST || File.basename(path).start_with?(".") }
                      .select { |path| File.file?(File.join(@directory, path)) }
                      .sort
      end

    end

  end

end
