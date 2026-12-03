# Changelog

All notable changes to raaf-mcp are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- `RAAF::MCP::Server`: a server reached over Streamable HTTP (`url:`) or started as a
  subprocess speaking stdio (`command:`). Its tools become `RAAF::FunctionTool`s, filtered
  with `allowed_tools:` and named `<server>_<tool>`.
- `RAAF::MCP.server`: one shared server per configuration per process, closed at exit.
- An optional cache for the tool list and instructions (`cache:`, `cache_ttl:`).
- `mcp_server` in `RAAF::DSL::Agent`, which also adds the server's instructions to the
  agent's instructions.

### Changed
- Built on the official MCP Ruby SDK (the `mcp` gem) instead of a protocol implementation
  of its own.

### Removed
- The earlier `RAAF::MCP::MCPClient`, `MCPToolAdapter` and `RAAF::Tools::MCPTool`. They
  could not be loaded, and supported neither HTTP nor a current protocol version.
