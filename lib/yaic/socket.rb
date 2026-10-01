# frozen_string_literal: true

require "socket"
require "openssl"
require "io/wait"

module Yaic
  class Socket
    CONNECTION_ERRORS = [IOError, SystemCallError, OpenSSL::SSL::SSLError].freeze
    DEFAULT_WRITE_TIMEOUT = 5

    def state
      @monitor.synchronize { @state }
    end

    def initialize(host, port, ssl: false, verify_ssl: true, connect_timeout: 30, write_timeout: DEFAULT_WRITE_TIMEOUT)
      @host = host
      @port = port
      @ssl = ssl
      @verify_mode = verify_ssl ? OpenSSL::SSL::VERIFY_PEER : OpenSSL::SSL::VERIFY_NONE
      @connect_timeout = connect_timeout
      @write_timeout = write_timeout

      @socket = nil
      @read_buffer = String.new(encoding: Encoding::ASCII_8BIT)
      @state = :disconnected
      @monitor = Monitor.new
    end

    def connect
      tcp_socket = TCPSocket.new(@host, @port, connect_timeout: @connect_timeout)
      tcp_socket.setsockopt(::Socket::SOL_SOCKET, ::Socket::SO_KEEPALIVE, true)

      @monitor.synchronize do
        @socket = @ssl ? wrap_ssl(tcp_socket) : tcp_socket
        @state = :connecting
      end
    rescue Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ECONNREFUSED, IO::TimeoutError, SocketError => e
      raise Yaic::ConnectionError, e.message
    end

    def disconnect
      @monitor.synchronize do
        return if @state == :disconnected

        begin
          @socket&.close
        rescue
          nil
        end
        @socket = nil
        @read_buffer.clear
        @state = :disconnected
      end
    end

    def read
      @monitor.synchronize do
        return nil if @socket.nil?

        begin
          data = @socket.read_nonblock(4096)
          buffer_data(data)
          extract_message
        rescue IO::WaitReadable, IO::WaitWritable
          extract_message
        rescue *CONNECTION_ERRORS => e
          extract_message || raise(ConnectionError, describe(e))
        end
      end
    end

    def wait_readable(timeout)
      io = @monitor.synchronize do
        return true if @socket.nil? || @read_buffer.include?("\n")
        return true if @socket.respond_to?(:pending) && @socket.pending.positive?

        @socket.to_io
      end

      !!io.wait_readable(timeout)
    rescue IOError
      true
    end

    def write(message)
      @monitor.synchronize do
        raise ConnectionError, "Not connected" if @socket.nil?

        data = message.to_s.b
        data << "\r\n" unless data.end_with?("\r\n", "\n")
        write_fully(data)
      end
    end

    private

    def wrap_ssl(tcp_socket)
      context = OpenSSL::SSL::SSLContext.new
      context.verify_mode = @verify_mode

      ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, context)
      ssl_socket.hostname = @host
      ssl_socket.sync = true
      ssl_socket.connect
      ssl_socket
    end

    def write_fully(data)
      deadline = monotonic_now + @write_timeout
      until data.empty?
        begin
          written = @socket.write_nonblock(data)
          data = data.byteslice(written..)
        rescue IO::WaitWritable
          wait_until_ready(:wait_writable, deadline)
        rescue IO::WaitReadable
          wait_until_ready(:wait_readable, deadline)
        end
      end
    rescue *CONNECTION_ERRORS => e
      raise ConnectionError, describe(e)
    end

    def wait_until_ready(method, deadline)
      remaining = deadline - monotonic_now
      return if remaining.positive? && @socket.to_io.public_send(method, remaining)

      raise ConnectionError, "Write timed out after #{@write_timeout} seconds"
    end

    def describe(error)
      return "Connection closed by server" if error.is_a?(EOFError)

      "#{error.class}: #{error.message}"
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def buffer_data(data)
      @read_buffer << data
    end

    def extract_message
      if (idx = @read_buffer.index("\n"))
        @read_buffer.slice!(0..idx)
      end
    end
  end
end
