# frozen_string_literal: true

RSpec.describe RCon::Client::Connection do
  let(:tcp_server) { TCPServer.new("127.0.0.1", 0) }
  let(:port) { tcp_server.addr[1] }

  after do
    tcp_server.close
  rescue IOError
    nil
  end

  describe "#open" do
    it "returns self on success" do
      connection = RCon::Client::Connection.new("127.0.0.1", port)
      result = connection.open
      connection.close
      expect(result).to be(connection)
    end

    it "raises ConnectionError when connection is refused" do
      closed_port = tcp_server.addr[1]
      tcp_server.close
      expect {
        RCon::Client::Connection.new("127.0.0.1", closed_port).open
      }.to raise_error(RCon::Client::ConnectionError)
    end
  end

  describe "#open with a timeout" do
    let(:packet) { RCon::Client::Packet.new(id: 1, type: 2, body: "x" * 511) }
    let(:connection) { RCon::Client::Connection.new("127.0.0.1", port) }

    after { connection.close }

    it "raises TimeoutError when the TCP connection is not established in time" do
      # Created before the stub, which TCPServer would otherwise inherit
      connection
      allow(TCPSocket).to receive(:new).and_raise(IO::TimeoutError)
      expect { connection.open(timeout: 0.1) }.to raise_error(RCon::Client::TimeoutError)
    end

    it "raises TimeoutError when a read in the block stays blocked" do
      expect { connection.open(timeout: 0.1, &:receive_packet) }.to raise_error(RCon::Client::TimeoutError)
    end

    it "raises TimeoutError when a write in the block stays blocked" do
      # The server never reads, so the send buffer fills up. The timeout is long enough
      # to fill it, so that the deadline expires inside a write rather than between two.
      expect {
        connection.open(timeout: 0.5) {|opening| loop { opening.send_packet(packet) } }
      }.to raise_error(RCon::Client::TimeoutError)
    end

    it "raises TimeoutError when the time is already used up" do
      expect {
        connection.open(timeout: 0.1) do |opening|
          sleep 0.15
          opening.send_packet(packet)
        end
      }.to raise_error(RCon::Client::TimeoutError, "connect timed out")
    end

    it "closes the connection when the block raises" do
      expect { connection.open { raise ArgumentError, "boom" } }.to raise_error(ArgumentError)
      expect { connection.send_packet(packet) }.to raise_error(RCon::Client::ConnectionError)
    end

    it "removes the limit once it returns" do
      connection.open(timeout: 0.1)
      socket = tcp_server.accept
      writer = Thread.new do
        sleep 0.2
        socket.write(packet.encode)
      end
      expect(connection.receive_packet.id).to eq(1)
      writer.join
      socket.close
    end
  end

  describe "#close" do
    it "is a no-op when not opened" do
      connection = RCon::Client::Connection.new("127.0.0.1", port)
      expect { connection.close }.not_to raise_error
    end
  end

  describe "#send_packet / #receive_packet" do
    it "raises ConnectionError when the server closes before sending any data" do
      thread = Thread.new do
        socket = tcp_server.accept
        socket.close
      end

      connection = RCon::Client::Connection.new("127.0.0.1", port).open
      thread.join
      expect { connection.receive_packet }.to raise_error(RCon::Client::ConnectionError, "connection closed by server")
      connection.close
    end

    it "raises ConnectionError when the server closes after sending the size field" do
      thread = Thread.new do
        socket = tcp_server.accept
        socket.write([10].pack("l<")) # valid size, but no body follows
        socket.close
      end

      connection = RCon::Client::Connection.new("127.0.0.1", port).open
      thread.join
      expect { connection.receive_packet }.to raise_error(RCon::Client::ConnectionError, "connection closed by server")
      connection.close
    end

    it "raises ConnectionError when sending after the server has reset the connection" do
      connection = RCon::Client::Connection.new("127.0.0.1", port).open
      socket = tcp_server.accept
      # SO_LINGER=0 makes close send RST instead of FIN
      socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
      socket.close
      sleep 0.05

      packet = RCon::Client::Packet.new(id: 1, type: 2, body: "")
      expect { connection.send_packet(packet) }.to raise_error(RCon::Client::ConnectionError)
      connection.close
    end

    it "raises ConnectionError when sending on a closed connection" do
      connection = RCon::Client::Connection.new("127.0.0.1", port).open
      connection.close

      packet = RCon::Client::Packet.new(id: 1, type: 2, body: "")
      expect { connection.send_packet(packet) }.to raise_error(RCon::Client::ConnectionError)
    end

    it "round-trips a packet through a loopback server" do
      thread = Thread.new do
        socket = tcp_server.accept
        raw_size = socket.read(4)
        size = raw_size.unpack1("l<")
        socket.write(raw_size + socket.read(size))
        socket.close
      end

      packet = RCon::Client::Packet.new(id: 7, type: 3, body: "hello")
      connection = RCon::Client::Connection.new("127.0.0.1", port).open
      connection.send_packet(packet)
      received = connection.receive_packet
      connection.close
      thread.join

      expect(received.id).to eq(7)
      expect(received.type).to eq(3)
      expect(received.body).to eq("hello".b)
    end
  end
end
