# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe RAAF::DSL::AgentSkillsIntegration do
  around do |example|
    Dir.mktmpdir("skills") do |dir|
      @root = dir
      example.run
    end
  end

  attr_reader :root

  def write_skill(folder, description, files: {})
    dir = File.join(root, folder)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "SKILL.md"), "---\ndescription: #{description}\n---\nSteps for #{folder}.\n")
    files.each { |path, content| File.write(File.join(dir, path), content) }
  end

  def agent_class(&block)
    Class.new(RAAF::DSL::Agent) do
      agent_name "SkilledAgent"
      model "gpt-4o"
      static_instructions "You help."
      class_eval(&block)
    end
  end

  it "adds the skill tool and lists the skills in the instructions" do
    write_skill("brief", "Brief a prospect")
    path = root
    agent = agent_class { skills path }.new

    expect(agent.tools.map(&:name)).to eq(["skill"])
    expect(agent.build_instructions).to start_with("You help.\n\nSkills hold instructions")
    expect(agent.build_instructions).to include("<name>brief</name>")
  end

  it "adds read_skill_file when a skill has other files" do
    write_skill("brief", "Brief a prospect", files: { "notes.md" => "x" })
    path = root
    agent = agent_class { skills path }.new

    expect(agent.tools.map(&:name)).to eq(%w[skill read_skill_file])
  end

  it "keeps only the named skills" do
    write_skill("brief", "Brief a prospect")
    write_skill("tasks", "Work through tasks")
    path = root
    agent = agent_class { skills path, only: %w[tasks] }.new

    expect(agent.skill_library.map(&:name)).to eq(["tasks"])
  end

  it "evaluates a folder given as a Proc on the agent" do
    write_skill("brief", "Brief a prospect")
    path = root
    klass = agent_class { skills -> { skills_root } }
    klass.define_method(:skills_root) { path }

    expect(klass.new.skill_library.map(&:name)).to eq(["brief"])
  end

  it "takes a skill defined in code" do
    greet = RAAF::Skills::Skill.new(name: "greet", description: "Greets", instructions: "Say hi.")
    agent = agent_class { skill greet }.new

    expect(agent.tools.first.call(name: "greet")).to include("Say hi.")
  end

  it "leaves an agent without skills as it was" do
    agent = agent_class { nil }.new

    expect(agent.tools).to eq([])
    expect(agent.build_instructions).to eq("You help.")
  end
end
