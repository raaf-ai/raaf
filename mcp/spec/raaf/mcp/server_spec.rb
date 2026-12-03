# frozen_string_literal: true

RSpec.describe RAAF::MCP::Server do
  shared_examples "a connected MCP server" do
    after { server.close }

    it "offers each server tool as a function tool" do
      expect(server.tools.map(&:name)).to contain_exactly("test_echo", "test_add", "test_failing", "test_json_text")
    end

    it "passes the server's instructions on" do
      expect(server.instructions).to eq(TestServer::INSTRUCTIONS)
    end

    it "runs a tool on the server" do
      echo = server.tools.find { |tool| tool.name == "test_echo" }

      expect(echo.call(message: "hi", shout: true)).to eq("HI")
    end

    it "returns structured content" do
      add = server.tools.find { |tool| tool.name == "test_add" }

      expect(add.call(a: 2, b: 3)).to eq("sum" => 5)
    end

    it "reports a failed tool as a tool error the agent can read" do
      failing = server.tools.find { |tool| tool.name == "test_failing" }

      expect { failing.call }.to raise_error(RAAF::ToolError, /the database is down/)
    end
  end

  context "with a server reached over Streamable HTTP" do
    let(:server) { http_server }

    it_behaves_like "a connected MCP server"
  end

  context "with a server started as a subprocess" do
    let(:server) { stdio_server }

    it_behaves_like "a connected MCP server"

    it "starts a new subprocess after being closed" do
      echo = server.tools.find { |tool| tool.name == "test_echo" }
      server.close

      expect(server.connected?).to be(false)
      expect(echo.call(message: "again")).to eq("again")
    end
  end

  describe "configuration" do
    it "offers only the allowed tools" do
      server = http_server(allowed_tools: %w[echo])

      expect(server.tools.map(&:name)).to eq(["test_echo"])
    end

    it "uses a prefix of your own" do
      expect(http_server(prefix: "x_").tools.map(&:name)).to include("x_echo")
    end

    it "uses the server's names when the prefix is off" do
      expect(http_server(prefix: false).tools.map(&:name)).to include("echo")
    end

    it "needs a url or a command" do
      expect { described_class.new(name: "x") }.to raise_error(ArgumentError, /url: or command:/)
    end

    it "refuses both a url and a command" do
      expect { described_class.new(name: "x", url: "http://a", command: "b") }
        .to raise_error(ArgumentError, /not both/)
    end
  end

  describe "the listing cache" do
    let(:store_class) do
      Class.new do
        attr_reader :entries

        def initialize
          @entries = {}
        end

        def fetch(key, expires_in:)
          @entries[key] ||= { value: yield, expires_in: expires_in }
          @entries[key][:value]
        end
      end
    end
    let(:store) { store_class.new }

    it "keeps the listing in the cache, under a key without the headers in it" do
      http_server(cache: store, cache_ttl: 60, headers: { "Authorization" => "Bearer secret" }).tools

      key, entry = store.entries.first
      expect(key).to start_with("raaf/mcp/listing/").and(satisfy { |k| !k.include?("secret") })
      expect(entry[:expires_in]).to eq(60)
      expect(entry[:value]["tools"].map { |tool| tool["name"] }).to include("echo")
    end

    it "builds the tools from the cache without connecting" do
      http_server(cache: store).tools
      fresh = http_server(cache: store)

      expect(fresh.tools.size).to eq(4)
      expect(fresh.connected?).to be(false)
    end

    it "connects on the first call when the tools came from the cache" do
      http_server(cache: store).tools
      fresh = http_server(cache: store)
      echo = fresh.tools.find { |tool| tool.name == "test_echo" }

      expect(echo.call(message: "late")).to eq("late")
    end
  end

  describe "connection failures" do
    it "raises a connection error when the server cannot be reached" do
      server = described_class.new(name: "down", command: RbConfig.ruby, args: ["-e", "exit 1"], timeout: 2)

      expect { server.tools }.to raise_error(RAAF::MCP::ConnectionError, /MCP server down failed/)
    end
  end

  describe "RAAF::MCP.server" do
    it "shares one server per configuration" do
      first = RAAF::MCP.server(name: "a", url: "http://localhost/mcp")

      expect(RAAF::MCP.server(name: "a", url: "http://localhost/mcp")).to be(first)
      expect(RAAF::MCP.server(name: "b", url: "http://localhost/mcp")).not_to be(first)
    end
  end
end
