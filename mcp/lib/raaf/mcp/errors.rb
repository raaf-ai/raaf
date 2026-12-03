# frozen_string_literal: true

module RAAF

  module MCP

    # Base class for every error this gem raises.
    class Error < StandardError; end

    # The server could not be reached, refused the handshake, or failed to list its tools.
    class ConnectionError < Error; end

    # The server ran the tool and reported that it failed (`isError: true`).
    # The agent sees the message as the tool's result and can try again.
    class ToolCallError < Error; end

  end

end
