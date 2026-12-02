# frozen_string_literal: true

require "test_helper"
require "socket"
require "openssl"

class ConnectionLossTest < Minitest::Test
  include UniqueTestIdentifiers

  def test_server_closing_connection_disconnects_client
    with_connected_client do |client, server, disconnects|
      server.drop

      assert wait_until(timeout: 2) { client.state == :disconnected }
      assert wait_until(timeout: 2) { disconnects.size == 1 }
      refute_nil disconnects.first.reason
    end
  end

  def test_ssl_server_closing_connection_disconnects_client
    with_connected_client(ssl: true) do |client, server, disconnects|
      server.drop

      assert wait_until(timeout: 2) { client.state == :disconnected }
      assert wait_until(timeout: 2) { disconnects.size == 1 }
      refute_nil disconnects.first.reason
    end
  end

  def test_server_error_message_disconnects_client_with_reason
    with_connected_client do |client, server, disconnects|
      server.send_line("ERROR :Closing Link: tester (Ping timeout: 240 seconds)")

      assert wait_until(timeout: 2) { client.state == :disconnected }
      assert wait_until(timeout: 2) { disconnects.size == 1 }
      assert_includes disconnects.first.reason, "Ping timeout: 240 seconds"
    end
  end

  def test_privmsg_on_lost_connection_raises_connection_error
    with_connected_client do |client, server, disconnects|
      server.drop
      wait_until(timeout: 2) { client.state == :disconnected }
      wait_until(timeout: 2) { disconnects.size == 1 }

      assert_raises(Yaic::ConnectionError) { client.privmsg("#ruby", "hello") }
      assert_equal 1, disconnects.size
    end
  end

  def test_pending_operation_fails_fast_when_connection_is_lost
    with_connected_client do |client, server, _disconnects|
      server.on_line(/\AISON/) { server.drop }

      started = Time.now
      assert_raises(Yaic::ConnectionError) { client.ison("someone") }
      assert_operator Time.now - started, :<, 2
    end
  end

  def test_quit_after_connection_lost_does_not_raise
    with_connected_client do |client, server, disconnects|
      server.drop
      wait_until(timeout: 2) { client.state == :disconnected }
      wait_until(timeout: 2) { disconnects.size == 1 }

      client.quit

      assert_equal :disconnected, client.state
      assert_equal 1, disconnects.size
    end
  end

  def test_quit_emits_disconnect_once
    with_connected_client do |client, _server, disconnects|
      client.quit("bye")

      assert_equal :disconnected, client.state
      assert_equal 1, disconnects.size
    end
  end

  def test_idle_connection_sends_ping_and_stays_connected_when_answered
    with_connected_client(stale_timeout: 0.6) do |client, server, disconnects|
      server.on_line(/\APING/) { |line| server.send_line("PONG #{line.split(" ", 2).last}") }

      assert server.wait_for_line(/\APING/, timeout: 2)
      sleep 1

      assert_equal :connected, client.state
      assert_empty disconnects
    end
  end

  def test_unresponsive_server_disconnects_client
    with_connected_client(stale_timeout: 0.6) do |client, _server, disconnects|
      assert wait_until(timeout: 3) { client.state == :disconnected }
      assert wait_until(timeout: 2) { disconnects.size == 1 }
      assert_match(/timeout/i, disconnects.first.reason)
    end
  end

  def test_disconnect_reason_is_available_after_connection_loss
    with_connected_client do |client, server, _disconnects|
      server.send_line("ERROR :Closing Link: tester (Killed)")

      assert wait_until(timeout: 2) { client.state == :disconnected }
      assert_includes client.disconnect_reason, "Killed"
    end
  end

  def test_quit_keeps_its_own_reason
    with_connected_client do |client, server, disconnects|
      server.on_line(/\AQUIT/) do
        server.send_line("ERROR :Closing Link: tester (Quit: bye)")
        server.drop
      end

      client.quit("bye")

      assert_equal 1, disconnects.size
      assert_equal "bye", disconnects.first.reason
      assert_equal "bye", client.disconnect_reason
    end
  end

  def test_pong_waiting_behind_a_slow_handler_is_not_a_ping_timeout
    with_connected_client(stale_timeout: 0.6) do |client, server, disconnects|
      client.on(:message) { sleep 0.5 }
      server.on_line(/\APING/) do |line|
        server.send_line(":someone!u@h PRIVMSG tester :hello")
        server.send_line("PONG #{line.split(" ", 2).last}")
      end

      assert server.wait_for_line(/\APING/, timeout: 2)
      sleep 0.8

      assert_equal :connected, client.state
      assert_empty disconnects
    end
  end

  def test_connect_fails_fast_when_server_rejects_registration
    server = FakeIrcServer.new(welcome: false)
    server.start
    server.on_line(/\AUSER/) do
      server.send_line("ERROR :Closing Link: tester (Bad password)")
      server.drop
    end
    client = Yaic::Client.new(server: "127.0.0.1", port: server.port, nickname: "tester")

    started = Time.now
    error = assert_raises(Yaic::ConnectionError) { client.connect(timeout: 5) }

    assert_includes error.message, "Bad password"
    assert_operator Time.now - started, :<, 2
  ensure
    server&.close
  end

  def test_write_to_a_peer_that_stops_reading_times_out
    server = FakeIrcServer.new(read: false)
    server.start
    socket = Yaic::Socket.new("127.0.0.1", server.port, write_timeout: 0.3)
    socket.connect
    line = "PRIVMSG #ruby :#{"x" * 400}"

    assert_raises(Yaic::ConnectionError) do
      10_000.times { socket.write(line) }
    end
  ensure
    socket&.disconnect
    server&.close
  end

  def test_large_writes_are_delivered_completely
    server = FakeIrcServer.new(welcome: false)
    server.start
    socket = Yaic::Socket.new("127.0.0.1", server.port)
    socket.connect
    lines = Array.new(2_000) { |i| "PRIVMSG #ruby :#{i} #{"x" * 400}" }

    lines.each { |line| socket.write(line) }

    lines.each do |line|
      assert_equal line, server.wait_for_line(/\APRIVMSG/, timeout: 5)
    end
  ensure
    socket&.disconnect
    server&.close
  end

  private

  def with_connected_client(ssl: false, **options)
    server = FakeIrcServer.new(ssl: ssl)
    server.start
    client = Yaic::Client.new(server: "127.0.0.1", port: server.port, nickname: "tester", ssl: ssl, verify_ssl: false, **options)
    disconnects = []
    client.on(:disconnect) { |event| disconnects << event }
    client.connect(timeout: 5)

    yield client, server, disconnects
  ensure
    begin
      client&.quit
    rescue Yaic::Error
      nil
    end
    server&.close
  end

  class FakeIrcServer
    CERT_DIR = File.expand_path("../fixtures/ssl", __dir__)

    def initialize(ssl: false, welcome: true, read: true)
      @tcp_server = TCPServer.new("127.0.0.1", 0)
      @ssl = ssl
      @welcome = welcome
      @read = read
      @lines = Queue.new
      @line_handlers = []
      @connection = nil
      @raw_connection = nil
    end

    def port
      @tcp_server.addr[1]
    end

    def start
      @thread = Thread.new do
        @raw_connection = @tcp_server.accept
        @connection = @ssl ? wrap_ssl(@raw_connection) : @raw_connection
        read_lines if @read
      end
    end

    def send_line(line)
      @connection.write("#{line}\r\n")
    end

    def on_line(pattern, &block)
      @line_handlers << [pattern, block]
    end

    def wait_for_line(pattern, timeout:)
      deadline = Time.now + timeout
      while Time.now < deadline
        line = @lines.pop(timeout: 0.05)
        return line if line&.match?(pattern)
      end
      nil
    end

    def drop
      @raw_connection.close
    end

    def close
      @raw_connection&.close unless @raw_connection&.closed?
      @tcp_server.close
      @thread&.kill
    end

    private

    def read_lines
      while (line = @connection.gets)
        line = line.chomp
        @lines << line
        respond_to_registration(line)
        @line_handlers.each { |pattern, block| block.call(line) if line.match?(pattern) }
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    def respond_to_registration(line)
      send_line(":fake.server 001 tester :Welcome") if @welcome && line.start_with?("USER ")
    end

    def wrap_ssl(tcp)
      context = OpenSSL::SSL::SSLContext.new
      context.cert = OpenSSL::X509::Certificate.new(File.read(File.join(CERT_DIR, "cert.pem")))
      context.key = OpenSSL::PKey.read(File.read(File.join(CERT_DIR, "key.pem")))
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
      ssl.sync_close = true
      ssl.accept
      ssl
    end
  end
end
