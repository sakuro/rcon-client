# frozen_string_literal: true

require "socket"

module RCon
  class Client
    # Wraps a TCP socket for sending and receiving RCON packets.
    class Connection
      def initialize(host, port)
        @host = host
        @port = port
        @write_mutex = Mutex.new
      end

      # Opens the TCP connection.
      #
      # @param connect_timeout [Numeric, nil]
      # @return [self]
      # @raise [ConnectionError]
      # @raise [TimeoutError]
      def open(connect_timeout: nil)
        @socket = TCPSocket.new(@host, @port, connect_timeout:)
        self
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT, SocketError => e
        raise ConnectionError, e.message
      end

      # Limits each following read and write. nil removes the limit.
      #
      # @param seconds [Numeric, nil]
      def timeout=(seconds)
        @socket.timeout = seconds
      end

      # Closes the connection.
      def close
        @socket&.close
      end

      # @param packet [Packet]
      # @raise [ConnectionError] if the packet cannot be written
      def send_packet(packet)
        @write_mutex.synchronize { @socket.write(packet.encode) }
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue IOError, SystemCallError => e
        raise ConnectionError, e.message
      end

      # @return [Packet]
      # @raise [ConnectionError] if the server closes the connection
      def receive_packet
        raw_size = @socket.read(4)
        raise ConnectionError, "connection closed by server" unless raw_size&.bytesize == 4

        size = raw_size.unpack1("l<")
        raw_body = @socket.read(size)
        raise ConnectionError, "connection closed by server" unless raw_body&.bytesize == size

        Packet.decode(raw_size + raw_body)
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue Errno::ECONNRESET => e
        raise ConnectionError, e.message
      end
    end
  end
end
