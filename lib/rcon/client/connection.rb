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

      # Opens the TCP connection, then yields itself for any handshake.
      # The timeout covers both and no longer applies once this method returns.
      #
      # @param timeout [Numeric, nil]
      # @yieldparam connection [Connection]
      # @return [self]
      # @raise [ConnectionError]
      # @raise [TimeoutError]
      def open(timeout: nil)
        @deadline = timeout && (monotonic_now + timeout)
        @socket = connect_socket(timeout)
        opened = false
        begin
          yield self if block_given?
          opened = true
        ensure
          close unless opened
        end
        @deadline = nil
        @socket.timeout = nil
        self
      end

      # Closes the connection.
      def close
        @socket&.close
      end

      # @param packet [Packet]
      # @raise [ConnectionError] if the packet cannot be written
      def send_packet(packet)
        @write_mutex.synchronize do
          apply_deadline
          @socket.write(packet.encode)
        end
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue IOError, SystemCallError => e
        raise ConnectionError, e.message
      end

      # @return [Packet]
      # @raise [ConnectionError] if the server closes the connection
      def receive_packet
        apply_deadline
        raw_size = @socket.read(4)
        raise ConnectionError, "connection closed by server" unless raw_size&.bytesize == 4

        size = raw_size.unpack1("l<")
        apply_deadline
        raw_body = @socket.read(size)
        raise ConnectionError, "connection closed by server" unless raw_body&.bytesize == size

        Packet.decode(raw_size + raw_body)
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue Errno::ECONNRESET => e
        raise ConnectionError, e.message
      end

      private def connect_socket(timeout)
        TCPSocket.new(@host, @port, connect_timeout: timeout)
      rescue IO::TimeoutError => e
        raise TimeoutError, e.message
      rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT, SocketError => e
        raise ConnectionError, e.message
      end

      # Limits the next socket operation to the time left until the deadline.
      private def apply_deadline
        return unless @deadline

        remaining = @deadline - monotonic_now
        raise TimeoutError, "connect timed out" unless remaining.positive?

        @socket.timeout = remaining
      end

      private def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
