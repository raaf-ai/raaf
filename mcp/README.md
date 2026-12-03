# raaf-mcp

Lets a RAAF agent use the tools of a [Model Context Protocol](https://modelcontextprotocol.io)
server. Each tool the server lists becomes a `RAAF::FunctionTool`, so it works with every
provider RAAF supports, and with servers that are not reachable from the internet.

The official MCP Ruby SDK (the `mcp` gem) handles the protocol itself: the handshake and
version negotiation, pagination, and both transports. This gem adds what an agent needs on
top: turning tools into agent tools, connecting on first use, retrying where that is safe,
caching the tool list, and sharing one connection per server per process.

## In a DSL agent

```ruby
class SupportAgent < RAAF::DSL::Agent
  agent_name "Support"
  model "gpt-4o"
  static_instructions "You answer support questions."

  mcp_server :docs,
             url: "https://mcp.example.com/mcp",
             headers: -> { { "Authorization" => "Bearer #{docs_token}" } },
             allowed_tools: %w[search fetch],
             cache: Rails.cache
end
```

The agent gets the tools `docs_search` and `docs_fetch` next to its own. If the server
sends instructions during its handshake, they are added to the agent's instructions in a
`<mcp_instructions>` block.

| Option | Meaning |
|---|---|
| `url:` | Streamable HTTP endpoint of a remote server |
| `headers:` | HTTP headers for every request, such as `Authorization` |
| `command:`, `args:`, `env:` | Start a local server as a subprocess that speaks stdio |
| `allowed_tools:` | Server tool names to offer. Leave it out to offer every tool. |
| `prefix:` | `true` (the default) names tools `<server>_<tool>`. A String sets your own prefix, and `false` keeps the server's names. |
| `timeout:` | Seconds a request may take (default 30) |
| `cache:`, `cache_ttl:` | A cache store such as `Rails.cache`, and how long the tool list stays in it (default 3600 s) |
| `optional:` | `true` lets the agent run without this server when it cannot be reached. The failure is logged. |
| `instructions:` | `false` leaves the server's instructions out of the agent's instructions |

An option given as a Proc runs on the agent instance, so it can read context, such as a
token per tenant. Leave `optional:` off for a server the agent cannot do its work without:
an agent that quietly loses its tools gives poor answers that nobody notices.

The gem is loaded on the first `mcp_server`, so add it to your Gemfile:

```ruby
gem "raaf-mcp"
```

## With a plain agent

```ruby
require "raaf-mcp"

server = RAAF::MCP.server(name: "files", command: "npx",
                          args: ["-y", "@modelcontextprotocol/server-filesystem", "/srv/data"])

agent = RAAF::Agent.new(name: "Librarian", instructions: "...", model: "gpt-4o", tools: server.tools)
RAAF::Runner.new(agent: agent).run("Which files mention invoices?")
```

`server.instructions` returns the server's own instructions, or nil.

## How it behaves

**Connections.** A server connects the first time it is needed: to list its tools, or to
call one when the list came from the cache. `RAAF::MCP.server` shares one server per
configuration in each process, and so one HTTP session or one subprocess. Every shared
server is closed at exit. After forking, call `RAAF::MCP.close_all` in the child. If you
want a server of your own, use `RAAF::MCP::Server.new`, and close it yourself with `close`.

Requests to one server run one at a time, so a server is safe to share between threads.

**Retries.** A failed connect is retried once on a new connection, and so is a failed
listing. A tool call is retried only when the server says its session has expired. A
call that fails in transit is not retried, because the server may already have run it.
When retrying does not help, the error is raised as `RAAF::MCP::ConnectionError`.

**Tool results.** Structured content is passed on when the server sends it. Otherwise the
text parts are joined, and text that holds JSON is parsed if the tool declares no output
schema. Images and other content the model cannot read are named, not passed on. A result
the server marks as an error goes back to the model as a failed tool call, so it can try
again.

**Schemas.** A tool's input schema is used as the server wrote it, and the tool is sent
with `strict: false`. Strict mode would make every optional parameter required.

**The cache.** The cache key is a hash of the URL or command, the headers and the
environment, so a token in the headers never appears in the key. A server whose tools
change sooner than `cache_ttl` shows the new tools only once the entry expires.

## Not supported yet

- OAuth sign-in. Pass a token in `headers:` instead.
- Resources, prompts and sampling. Only tools are offered.
- Hosted MCP, where the provider calls the server itself (the OpenAI Responses API's
  `mcp` tool type).

## Tests

```bash
cd mcp && bundle exec rspec
```

The specs start a real MCP server built with the same SDK. They reach it once as a
subprocess over stdio, and once over Streamable HTTP as a Rack app inside the test process.
