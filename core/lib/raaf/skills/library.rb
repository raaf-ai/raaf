# frozen_string_literal: true

module RAAF

  module Skills

    ##
    # The skills one agent may use, and what the agent needs to use them: a
    # list for its instructions and the tools that load a skill.
    #
    # The agent sees only each skill's name and description. When a task
    # matches one, it calls the `skill` tool and gets the instructions. If any
    # skill has other files, a `read_skill_file` tool reads them; it reads only
    # inside the skill's own folder.
    #
    # @example A plain agent
    #   library = RAAF::Skills::Library.load("app/ai/skills")
    #   agent = RAAF::Agent.new(
    #     name: "Assistant", model: "gpt-4o",
    #     instructions: ["You help sales reps.", library.instructions].compact.join("\n\n"),
    #     tools: library.tools
    #   )
    class Library

      SKILL_TOOL = "skill"
      READ_TOOL = "read_skill_file"

      # Most files named when a skill is loaded; the rest are left out of the list.
      FILE_LIST_LIMIT = 30

      # Largest file read_skill_file returns.
      MAX_FILE_BYTES = 100_000

      include Enumerable

      ##
      # Reads every skill in the given folders: each subfolder with a SKILL.md
      # is a skill.
      #
      # @param directories [Array<String>] folders that hold skill folders
      # @param only [Array<String>, nil] keep only the skills with these names
      # @param except [Array<String>, nil] leave out the skills with these names
      # @return [Library]
      # @raise [ArgumentError] when a folder does not exist, or `only:` names a skill none of them has
      def self.load(*directories, only: nil, except: nil)
        skills = directories.flatten.flat_map do |directory|
          raise ArgumentError, "skills folder #{directory} does not exist" unless File.directory?(directory)

          Dir.glob(File.join(directory, "*", Skill::MANIFEST)).map { |path| Skill.load(File.dirname(path)) }
        end
        new(skills).select_names(only: only, except: except)
      end

      # @param skills [Array<Skill>]
      # @raise [ArgumentError] when two skills share a name
      def initialize(skills)
        @skills = skills.to_h { |skill| [skill.name, skill] }
        duplicates = skills.map(&:name).tally.select { |_, count| count > 1 }.keys
        raise ArgumentError, "more than one skill is named #{duplicates.join(", ")}" if duplicates.any?
      end

      def each(&) = @skills.each_value(&)

      def [](name) = @skills[name.to_s]

      def empty? = @skills.empty?

      # @return [Library] the skills these filters keep
      def select_names(only: nil, except: nil)
        if only
          missing = only.map(&:to_s) - @skills.keys
          raise ArgumentError, "no skill is named #{missing.join(", ")}" if missing.any?
        end

        kept = @skills.values.select do |skill|
          (only.nil? || only.map(&:to_s).include?(skill.name)) &&
            (except.nil? || !except.map(&:to_s).include?(skill.name))
        end
        self.class.new(kept)
      end

      # @return [String, nil] the `<available_skills>` block for the agent's
      #   instructions, or nil when no skill is offered
      def instructions
        offered = select(&:offered?).sort_by(&:name)
        return if offered.empty?

        entries = offered.map do |skill|
          "  <skill>\n    <name>#{escape_xml(skill.name)}</name>\n    " \
            "<description>#{escape_xml(skill.description)}</description>\n  </skill>"
        end
        <<~TEXT.chomp
          Skills hold instructions for specific tasks. When a task matches a skill's description, call the #{SKILL_TOOL} tool with its name before you start, and follow what it returns.
          <available_skills>
          #{entries.join("\n")}
          </available_skills>
        TEXT
      end

      # @return [Array<RAAF::FunctionTool>] the `skill` tool, and `read_skill_file`
      #   when a skill has other files; none for an empty library
      def tools
        return [] if empty?

        tools = [skill_tool]
        tools << read_tool if any? { |skill| skill.files.any? }
        tools
      end

      # What the `skill` tool returns: the instructions, and the files that can be read.
      def load_skill(name)
        skill = fetch(name)
        parts = [%(<skill_content name="#{escape_xml(skill.name)}">), skill.instructions]
        files = skill.files
        if files.any?
          parts << "Files in this skill, to read with #{READ_TOOL} when the instructions need them:"
          parts.concat(files.first(FILE_LIST_LIMIT).map { |path| "- #{path}" })
          parts << "(#{files.size - FILE_LIST_LIMIT} more not listed)" if files.size > FILE_LIST_LIMIT
        end
        parts << "</skill_content>"
        parts.join("\n")
      end

      # What the `read_skill_file` tool returns: one file of a skill.
      def read_file(name, path)
        skill = fetch(name)
        full_path = resolve(skill, path)
        raise RAAF::ToolError, "#{path} is not a file of skill #{skill.name}" unless full_path && File.file?(full_path)
        raise RAAF::ToolError, "#{path} is larger than #{MAX_FILE_BYTES} bytes" if File.size(full_path) > MAX_FILE_BYTES

        content = File.read(full_path)
        raise RAAF::ToolError, "#{path} is not a text file" unless text?(content)

        content
      end

      private

      def fetch(name)
        @skills[name.to_s] || raise(RAAF::ToolError,
                                    "There is no skill named #{name}. Skills: #{@skills.keys.sort.join(", ")}")
      end

      # The file's real path, when it lies inside the skill's folder; nil otherwise.
      # Symlinks are followed before the check, so a link cannot lead out of the folder.
      def resolve(skill, path)
        return unless skill.directory && safe_relative?(path.to_s)

        root = File.realpath(skill.directory)
        full_path = File.realpath(File.join(root, path))
        full_path if full_path.start_with?("#{root}/")
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      end

      def safe_relative?(path)
        !path.empty? && !path.include?("\0") && !path.include?("\\") &&
          !path.start_with?("/") && !path.split("/").intersect?([".", ".."])
      end

      # Names and descriptions go inside XML tags, so a `<` or `&` in them must not end one.
      def escape_xml(text)
        text.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
      end

      def text?(content)
        content.force_encoding(Encoding::UTF_8).valid_encoding? && !content.include?("\0")
      end

      def skill_tool
        RAAF::FunctionTool.new(
          ->(name:) { load_skill(name) },
          name: SKILL_TOOL,
          description: "Loads a skill's instructions. Call it when a task matches the description " \
                       "of one of the available skills, or when the user names a skill.",
          parameters: {
            type: "object",
            properties: { name: { type: "string", description: "The skill's name" } },
            required: ["name"],
            additionalProperties: false
          }
        )
      end

      def read_tool
        RAAF::FunctionTool.new(
          ->(skill:, path:) { read_file(skill, path) },
          name: READ_TOOL,
          description: "Reads a file of a loaded skill, by its path as the skill lists it.",
          parameters: {
            type: "object",
            properties: {
              skill: { type: "string", description: "The skill's name" },
              path: { type: "string", description: "The file's path inside the skill, such as references/pricing.md" }
            },
            required: %w[skill path],
            additionalProperties: false
          }
        )
      end

    end

  end

end
