# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe RAAF::Skills::Library do
  around do |example|
    Dir.mktmpdir("skills") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  def write_skill(folder, frontmatter, body = "Do the thing.", files: {})
    dir = File.join(root, folder)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "SKILL.md"), "---\n#{frontmatter}\n---\n#{body}\n")
    files.each do |path, content|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.binwrite(File.join(dir, path), content)
    end
    dir
  end

  def library(**filters)
    described_class.load(root, **filters)
  end

  describe ".load" do
    it "reads each folder with a SKILL.md as a skill" do
      write_skill("brief", "name: prospect-brief\ndescription: Brief a prospect")
      write_skill("tasks", "description: Work through tasks")
      FileUtils.mkdir_p(File.join(root, "not-a-skill"))

      expect(library.map(&:name)).to contain_exactly("prospect-brief", "tasks")
    end

    it "reads only the frontmatter until the instructions are asked for" do
      write_skill("brief", "description: Brief a prospect", "# Brief\nStep one.")

      skill = library["brief"]
      expect(skill.description).to eq("Brief a prospect")
      expect(skill.instructions).to eq("# Brief\nStep one.")
    end

    it "keeps only the named skills" do
      write_skill("a", "description: A")
      write_skill("b", "description: B")

      expect(library(only: %w[a]).map(&:name)).to eq(["a"])
      expect(library(except: %w[a]).map(&:name)).to eq(["b"])
    end

    it "refuses a name in only: that no skill has" do
      write_skill("a", "description: A")

      expect { library(only: %w[a zz]) }.to raise_error(ArgumentError, /no skill is named zz/)
    end

    it "refuses a folder that does not exist" do
      expect { described_class.load(File.join(root, "missing")) }.to raise_error(ArgumentError, /does not exist/)
    end

    it "refuses two skills with the same name" do
      write_skill("a", "name: same\ndescription: A")
      write_skill("b", "name: same\ndescription: B")

      expect { library }.to raise_error(ArgumentError, /more than one skill is named same/)
    end

    it "reads a SKILL.md without frontmatter as a skill that is not offered" do
      FileUtils.mkdir_p(File.join(root, "plain"))
      File.write(File.join(root, "plain", "SKILL.md"), "# Plain\nJust steps.")

      skill = library["plain"]
      expect(skill.offered?).to be(false)
      expect(skill.instructions).to eq("# Plain\nJust steps.")
    end

    it "refuses frontmatter that is not valid YAML" do
      write_skill("bad", "description: [unclosed")

      expect { library }.to raise_error(RAAF::Skills::InvalidSkill, /not valid YAML/)
    end
  end

  describe "#instructions" do
    it "lists the offered skills by name and description" do
      write_skill("b", "description: Second")
      write_skill("a", "description: First")

      expect(library.instructions).to eq(<<~TEXT.chomp)
        Skills hold instructions for specific tasks. When a task matches a skill's description, call the skill tool with its name before you start, and follow what it returns.
        <available_skills>
          <skill>
            <name>a</name>
            <description>First</description>
          </skill>
          <skill>
            <name>b</name>
            <description>Second</description>
          </skill>
        </available_skills>
      TEXT
    end

    it "leaves out skills without a description and skills that are not autoinvoked" do
      write_skill("listed", "description: Listed")
      write_skill("silent", "description: Silent\nautoinvoke: false")
      write_skill("bare", "name: bare")

      expect(library.instructions).to include("listed").and(satisfy { |text| !text.include?("silent") })
      expect(library.instructions).not_to include("bare")
    end

    it "escapes a description that holds XML characters" do
      write_skill("a", "description: 'Compare <old> & new'")

      expect(library.instructions).to include("<description>Compare &lt;old&gt; &amp; new</description>")
    end

    it "is nil when no skill is offered" do
      write_skill("silent", "description: Silent\nautoinvoke: false")

      expect(library.instructions).to be_nil
    end
  end

  describe "#tools" do
    it "is only the skill tool when no skill has other files" do
      write_skill("a", "description: A")

      expect(library.tools.map(&:name)).to eq(["skill"])
    end

    it "adds read_skill_file when a skill has other files" do
      write_skill("a", "description: A", files: { "references/prices.md" => "€10" })

      expect(library.tools.map(&:name)).to eq(%w[skill read_skill_file])
    end

    it "is empty for a library without skills" do
      expect(described_class.new([]).tools).to eq([])
    end

    it "loads a skill through the skill tool" do
      write_skill("a", "description: A", "Follow these steps.", files: { "references/prices.md" => "€10" })
      tool = library.tools.find { |t| t.name == "skill" }

      expect(tool.call(name: "a")).to eq(<<~TEXT.chomp)
        <skill_content name="a">
        Follow these steps.
        Files in this skill, to read with read_skill_file when the instructions need them:
        - references/prices.md
        </skill_content>
      TEXT
    end

    it "names the available skills when asked for one that does not exist" do
      write_skill("a", "description: A")
      tool = library.tools.find { |t| t.name == "skill" }

      expect { tool.call(name: "zz") }.to raise_error(RAAF::ToolError, /no skill named zz. Skills: a/)
    end
  end

  describe "#read_file" do
    before do
      write_skill("a", "description: A",
                  files: { "references/prices.md" => "€10", "logo.png" => "\x89PNG\x00\x01" })
      File.write(File.join(root, "secret.txt"), "outside")
      File.symlink(File.join(root, "secret.txt"), File.join(root, "a", "link.txt"))
    end

    it "reads a file of the skill" do
      expect(library.read_file("a", "references/prices.md")).to eq("€10")
    end

    it "refuses a path out of the skill's folder" do
      expect { library.read_file("a", "../secret.txt") }.to raise_error(RAAF::ToolError, /not a file of skill a/)
    end

    it "refuses an absolute path" do
      expect { library.read_file("a", File.join(root, "secret.txt")) }.to raise_error(RAAF::ToolError)
    end

    it "refuses a symlink that leads out of the skill's folder" do
      expect { library.read_file("a", "link.txt") }.to raise_error(RAAF::ToolError, /not a file of skill a/)
    end

    it "refuses a file that does not exist" do
      expect { library.read_file("a", "references/none.md") }.to raise_error(RAAF::ToolError)
    end

    it "refuses a binary file" do
      expect { library.read_file("a", "logo.png") }.to raise_error(RAAF::ToolError, /not a text file/)
    end

    it "refuses a file that is too large" do
      File.write(File.join(root, "a", "big.md"), "x" * (described_class::MAX_FILE_BYTES + 1))

      expect { library.read_file("a", "big.md") }.to raise_error(RAAF::ToolError, /larger than/)
    end
  end

  describe "a skill defined in code" do
    let(:skill) { RAAF::Skills::Skill.new(name: "greet", description: "Greets", instructions: "Say hi.") }

    it "is offered and loaded like one on disk" do
      lib = described_class.new([skill])

      expect(lib.instructions).to include("<name>greet</name>")
      expect(lib.load_skill("greet")).to eq(%(<skill_content name="greet">\nSay hi.\n</skill_content>))
      expect(lib.tools.map(&:name)).to eq(["skill"])
    end
  end

  describe "an agent run that loads a skill" do
    let(:provider_class) do
      Class.new(RAAF::Models::ResponsesProvider) do
        attr_reader :calls

        def initialize
          super(api_key: "test")
          @calls = []
        end

        def responses_completion(**kwargs)
          @calls << kwargs
          output = case @calls.size
                   when 1 then [call("skill", '{"name":"brief"}')]
                   when 2 then [call("read_skill_file", '{"skill":"brief","path":"references/questions.md"}')]
                   else [{ type: "message", role: "assistant", content: [{ type: "output_text", text: "Done" }] }]
                   end
          { id: "resp_#{@calls.size}", output: output, usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 } }
        end

        def call(name, arguments)
          { type: "function_call", name: name, call_id: "call_#{@calls.size}", arguments: arguments }
        end
      end
    end

    it "gives the model the skill's instructions and then its file" do
      write_skill("brief", "description: Brief a prospect", "Ask the questions in the reference.",
                  files: { "references/questions.md" => "What changed this quarter?" })
      lib = library
      agent = RAAF::Agent.new(name: "Assistant", model: "gpt-4o", tools: lib.tools,
                              instructions: ["You help.", lib.instructions].join("\n\n"))
      provider = provider_class.new

      RAAF::Runner.new(agent: agent, provider: provider).run("Brief me on Acme")

      expect(provider.calls.size).to eq(3)
      expect(provider.calls[1].to_s).to include("Ask the questions in the reference.")
      expect(provider.calls[2].to_s).to include("What changed this quarter?")
    end
  end
end
