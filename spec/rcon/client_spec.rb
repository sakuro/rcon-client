# frozen_string_literal: true

require "socket"

# Minimal RCON server for testing. Implements auth and EXECCOMMAND handling.
#
# inject_unexpected: send a type=2 packet before the real response to exercise
#                    the `next unless type == RESPONSE_VALUE` branch.
# inject_stale:      send a RESPONSE_VALUE with an unrelated id before the real
#                    response to exercise the `if response.id == cmd_id` branch.
# half_close:        send FIN after auth but keep reading, so client writes still succeed.
# commands:          Queue that receives each command body; no response is sent.
# mute_auth:         read the auth packet and never answer.
# delays:            seconds to wait before answering a given command.
class FakeRCONServer
  LINGER_RST = [1, 0].pack("ii").freeze
  private_constant :LINGER_RST

  def initialize(password:, responses: {}, inject_unexpected: false, inject_stale: false, disconnect_on_command: false, half_close: false, commands: nil, mute_auth: false, delays: {})
    @server = TCPServer.new("127.0.0.1", 0)
    @password = password
    @responses = responses
    @inject_unexpected = inject_unexpected
    @inject_stale = inject_stale
    @disconnect_on_command = disconnect_on_command
    @half_close = half_close
    @commands = commands
    @mute_auth = mute_auth
    @delays = delays
    @client_socket = nil
    @thread = nil
  end

  def port = @server.addr[1]

  def start
    @thread = Thread.new { run }
    self
  end

  def stop
    [@client_socket, @server].each do |socket|
      socket&.close
    rescue IOError
      nil
    end
    @thread&.join(1)
  end

  private def run
    @client_socket = @server.accept
    handle_client(@client_socket)
  rescue IOError, Errno::EBADF
    nil
  end

  private def handle_client(socket)
    auth = read_packet(socket)
    return unless auth
    return sleep if @mute_auth

    write_packet(socket, RCon::Client::Packet.new(id: auth.id, type: RCon::Client::PacketType::RESPONSE_VALUE, body: ""))

    if auth.body.b == @password.b
      write_packet(socket, RCon::Client::Packet.new(id: auth.id, type: 2, body: ""))
      socket.close_write if @half_close
      handle_commands(socket)
    else
      write_packet(socket, RCon::Client::Packet.new(id: -1, type: 2, body: ""))
    end
  end

  private def handle_commands(socket)
    loop do
      packet = read_packet(socket)
      return unless packet
      next if @half_close

      if @commands
        @commands << packet.body
        next
      end

      if @disconnect_on_command
        # SO_LINGER=0 forces RST (not FIN) so the client reliably gets Errno::ECONNRESET
        socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, LINGER_RST)
        socket.close
        return
      end

      inject_unexpected_packet(socket, packet.id) if @inject_unexpected
      inject_stale_packet(socket, packet.id) if @inject_stale

      command = packet.body.force_encoding("UTF-8")
      sleep @delays.fetch(command, 0)
      Array(@responses[command]).each do |part|
        write_packet(socket, RCon::Client::Packet.new(id: packet.id, type: RCon::Client::PacketType::RESPONSE_VALUE, body: part))
      end
      # Always echo back an empty RESPONSE_VALUE so any sentinel command gets a response
      write_packet(socket, RCon::Client::Packet.new(id: packet.id, type: RCon::Client::PacketType::RESPONSE_VALUE, body: ""))
    end
  end

  private def inject_unexpected_packet(socket, _cmd_id)
    # type=2 is not RESPONSE_VALUE(0); client should skip it
    write_packet(socket, RCon::Client::Packet.new(id: 999, type: 2, body: ""))
    @inject_unexpected = false
  end

  private def inject_stale_packet(socket, cmd_id)
    # id differs from cmd_id and sentinel_id; client should ignore it
    write_packet(socket, RCon::Client::Packet.new(id: cmd_id + 1000, type: RCon::Client::PacketType::RESPONSE_VALUE, body: "stale"))
    @inject_stale = false
  end

  private def read_packet(socket)
    raw_size = socket.read(4)
    return nil unless raw_size&.bytesize == 4

    size = raw_size.unpack1("l<")
    raw_body = socket.read(size)
    return nil unless raw_body&.bytesize == size

    RCon::Client::Packet.decode(raw_size + raw_body)
  end

  private def write_packet(socket, packet)
    socket.write(packet.encode)
  end
end

RSpec.describe RCon::Client do
  let(:password) { "secret" }
  let(:responses) { {} }
  let(:fake_server) { FakeRCONServer.new(password:, responses:).start }

  after { fake_server.stop }

  describe "#connect" do
    it "returns self on success" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
      expect(client.connect).to be(client)
      client.close
    end

    it "raises AuthenticationError on wrong password" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password: "wrong")
      expect { client.connect }.to raise_error(RCon::Client::AuthenticationError, "authentication failed")
    end

    it "raises TimeoutError when the server does not answer authentication" do
      server = FakeRCONServer.new(password:, mute_auth: true).start
      client = RCon::Client.new("127.0.0.1", server.port, password:, timeout: 0.1)
      thread = Thread.new do
        Thread.current.report_on_exception = false
        client.connect
      end
      expect { thread.join(3) || raise(RuntimeError, "connect did not return") }.to raise_error(RCon::Client::TimeoutError)
      expect(client.connected?).to be(false)
      thread.kill
      server.stop
    end

    it "raises TimeoutError when the TCP connection uses up the whole timeout" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:, timeout: 0.1)
      allow(RCon::Client::Connection).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap do |connection|
          allow(connection).to receive(:open).and_wrap_original do |open, **options|
            open.call(**options).tap { sleep 0.15 }
          end
        end
      end
      expect { client.connect }.to raise_error(RCon::Client::TimeoutError, "connect timed out")
    end

    it "raises ConnectionError when server is not listening" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.addr[1]
      server.close

      client = RCon::Client.new("127.0.0.1", port, password:)
      expect { client.connect }.to raise_error(RCon::Client::ConnectionError)
    end
  end

  describe "#execute" do
    let(:responses) { {"status" => "hostname: example"} }
    let(:client) { RCon::Client.new("127.0.0.1", fake_server.port, password:).tap(&:connect) }

    after do
      client.close
    rescue RCon::Client::Error, IOError
      nil
    end

    it "returns the server response" do
      expect(client.execute("status")).to eq("hostname: example".b)
    end

    it "returns empty string when the command produces no output" do
      expect(client.execute("unknown")).to eq("".b)
    end

    context "when a non-RESPONSE_VALUE packet arrives before the response" do
      # type=2 (AUTH_RESPONSE) can appear unexpectedly; execute should skip it.
      let(:responses) { {"ping" => "pong"} }
      let(:fake_server) { FakeRCONServer.new(password:, responses:, inject_unexpected: true).start }

      it "ignores the unexpected packet and returns the correct response" do
        expect(client.execute("ping")).to eq("pong".b)
      end
    end

    context "when a RESPONSE_VALUE with an unrelated id arrives" do
      # Stale response from a previous command; execute should ignore it.
      let(:responses) { {"info" => "data"} }
      let(:fake_server) { FakeRCONServer.new(password:, responses:, inject_stale: true).start }

      it "ignores the stale packet and returns the correct response" do
        expect(client.execute("info")).to eq("data".b)
      end
    end

    context "when response is split across multiple packets" do
      let(:responses) { {"cvarlist" => %w[alpha beta gamma]} }

      it "concatenates all parts" do
        expect(client.execute("cvarlist")).to eq("alphabetagamma".b)
      end
    end

    context "when the server disconnects unexpectedly" do
      let(:fake_server) { FakeRCONServer.new(password:, disconnect_on_command: true).start }

      it "raises ConnectionError" do
        expect { client.execute("anything") }.to raise_error(RCon::Client::ConnectionError)
      end
    end

    # Runs execute in a thread so that a hang fails the example instead of blocking the suite.
    def execute_with_timeout(client)
      thread = Thread.new do
        Thread.current.report_on_exception = false
        client.execute("status")
      end
      raise RuntimeError, "execute did not return" unless thread.join(3)

      thread.value
    ensure
      thread&.kill
    end

    context "when the server has already closed the connection" do
      let(:fake_server) { FakeRCONServer.new(password:, half_close: true).start }

      it "raises ConnectionError" do
        client
        sleep 0.05
        expect { execute_with_timeout(client) }.to raise_error(RCon::Client::ConnectionError)
      end
    end

    context "when the client is closed while waiting for a response" do
      let(:commands) { Thread::Queue.new }
      let(:fake_server) { FakeRCONServer.new(password:, commands:).start }

      it "raises ConnectionError" do
        client
        closer = Thread.new do
          commands.pop
          client.close
        end
        expect { execute_with_timeout(client) }.to raise_error(RCon::Client::ConnectionError)
        closer.join
      end
    end

    context "when the client has been closed" do
      it "raises ConnectionError" do
        client.close
        expect { client.execute("status") }.to raise_error(RCon::Client::ConnectionError, "not connected")
      end
    end

    context "when the server does not answer in time" do
      let(:fake_server) { FakeRCONServer.new(password:, commands: Thread::Queue.new).start }
      let(:client) { RCon::Client.new("127.0.0.1", fake_server.port, password:, timeout: 0.1).tap(&:connect) }

      it "raises TimeoutError and stays connected" do
        expect { execute_with_timeout(client) }.to raise_error(RCon::Client::TimeoutError)
        expect(client.connected?).to be(true)
      end
    end

    context "when a response arrives after its command has timed out" do
      let(:fake_server) { FakeRCONServer.new(password:, responses: {"slow" => "late", "status" => "ok"}, delays: {"slow" => 0.3}).start }
      let(:client) { RCon::Client.new("127.0.0.1", fake_server.port, password:, timeout: 0.1).tap(&:connect) }

      it "does not mix it into the next response" do
        expect { client.execute("slow") }.to raise_error(RCon::Client::TimeoutError)
        sleep 0.4
        expect(client.execute("status")).to eq("ok".b)
      end
    end

    context "when the timeout is nil" do
      let(:client) { RCon::Client.new("127.0.0.1", fake_server.port, password:, timeout: nil).tap(&:connect) }

      it "waits for the response" do
        expect(client.execute("status")).to eq("hostname: example".b)
      end
    end

    context "when called concurrently from multiple threads" do
      let(:responses) { {"cmd1" => "res1", "cmd2" => "res2", "cmd3" => "res3"} }

      it "returns the correct response for each thread" do
        results = {}
        threads = %w[cmd1 cmd2 cmd3].map {|cmd| Thread.new { results[cmd] = client.execute(cmd) } }
        threads.each(&:join)
        expect(results["cmd1"]).to eq("res1".b)
        expect(results["cmd2"]).to eq("res2".b)
        expect(results["cmd3"]).to eq("res3".b)
      end
    end
  end

  describe "#close" do
    it "is a no-op when not connected" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
      expect { client.close }.not_to raise_error
    end

    context "when the reader thread has not started running yet" do
      it "does not raise" do
        client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
        allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
          original.call(*args) do |*thread_args|
            sleep 0.05
            block.call(*thread_args)
          end
        end
        client.connect
        expect { client.close }.not_to raise_error
      end
    end
  end

  describe "#connected?" do
    it "is false before connect" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
      expect(client.connected?).to be(false)
    end

    it "is true after connect" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
      client.connect
      expect(client.connected?).to be(true)
      client.close
    end

    it "is false after close" do
      client = RCon::Client.new("127.0.0.1", fake_server.port, password:)
      client.connect
      client.close
      expect(client.connected?).to be(false)
    end
  end

  describe ".open" do
    context "with a block" do
      it "yields the connected client and disconnects after the block" do
        yielded = nil
        RCon::Client.open("127.0.0.1", fake_server.port, password:) do |client|
          yielded = client
          expect(client.connected?).to be(true)
        end
        expect(yielded.connected?).to be(false)
      end
    end

    context "without a block" do
      it "returns the connected client" do
        client = RCon::Client.open("127.0.0.1", fake_server.port, password:)
        expect(client.connected?).to be(true)
        client.close
      end
    end
  end
end
