# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Skills in the Agent Skills format (`RAAF::Skills`): an agent sees each skill's
  name and description, and loads its instructions with the `skill` tool and its
  other files with `read_skill_file`. DSL agents declare them with `skills` and `skill`.
- `raaf-mcp`: the tools of an MCP server for any agent, and `mcp_server` in the DSL.

### Fixed
- Two threads can grade two spans through one evaluator class. The evaluator a
  class builds is shared, and it kept the fields, progress and events of a run
  on itself: a run that ended while another was going pushed that one past 100%
  (`InvalidProgressError`, "got: 190.0"), and a run that started replaced the
  fields the other had been asked to grade. Each run now works on its own copy.
- `RAAF::Eval::SpanReplayer` replays a span on the route that answered it: the
  span's `served_provider`, `served_model` and `served_region`, so a call that
  failed over to Mistral EU replays there under Mistral's model id. Without
  them it takes the agent's configured `provider:`, then what the model id
  says. A span no provider can be found for fails the replay instead of going
  to OpenAI, so continuous evaluation falls back to historical mode. A
  replayed span records the route its replay ran on.

## [0.1.0] - 2025-06-20

### Added
- Initial release of RAAF (Ruby AI Agents Factory) gem
- Core Agent class with tool and handoff support
- Runner class for managing agent execution
- FunctionTool wrapper for custom functions
- Streaming support via StreamingRunner and StreamingClient
- Comprehensive tracing and debugging capabilities
- Multi-agent workflows with handoff mechanisms
- Async execution support
- Provider-agnostic design
- Basic test suite and examples
- Documentation and README

### Features
- Agent configuration with instructions, tools, and handoffs
- Tool integration for custom functions
- Agent-to-agent handoffs during conversations
- Real-time streaming of responses
- Configurable tracing with multiple processors
- Support for OpenAI API and custom endpoints
- Error handling and validation
- Ruby 3.0+ compatibility

<!-- [Unreleased]: https://github.com/enterprisemodules/raaf/compare/v0.1.0...HEAD -->
<!-- [0.1.0]: https://github.com/enterprisemodules/raaf/releases/tag/v0.1.0 -->