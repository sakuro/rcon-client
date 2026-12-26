# frozen_string_literal: true

require "concurrent"
require "zeitwerk"
require_relative "client/version"

module RCon
  # TCP client for the Source RCON protocol.
  class Client
    class Error < StandardError; end
    class AuthenticationError < Error; end
    class ConnectionError < Error; end
    class TimeoutError < Error; end

    loader = Zeitwerk::Loader.new
    loader.push_dir("#{__dir__}/client", namespace: self)
    loader.ignore("#{__dir__}/client/version.rb")
    loader.setup

    DEFAULT_PORT = 27015
    public_constant :DEFAULT_PORT

    DEFAULT_TIMEOUT = 10
    public_constant :DEFAULT_TIMEOUT

    Session = Data.define(:connection, :requests, :reader_thread)
    private_constant :Session

    # Opens a connection, authenticates, and optionally yields the client.
    #
    # @param host [String]
    # @param port [Integer]
    # @param password [String]
    # @param timeout [Numeric, nil] see {#initialize}
    # @yieldparam client [RCon::Client]
    # @return [RCon::Client]
    def self.open(host, port=DEFAULT_PORT, password:, sentinel_command: "", timeout: DEFAULT_TIMEOUT)
      client = new(host, port, password:, sentinel_command:, timeout:)
      client.connect
      return client unless block_given?

      begin
        yield client
      ensure
        client.close
      end
    end

    # @param timeout [Numeric, nil] seconds allowed for #connect as a whole, and for each
    #   response awaited by #execute. nil waits indefinitely.
    def initialize(host, port=DEFAULT_PORT, password:, sentinel_command: "", timeout: DEFAULT_TIMEOUT)
      @host = host
      @port = port
      @password = password
      @sentinel_command = sentinel_command
      @timeout = timeout
      @id_counter = Concurrent::AtomicFixnum.new(0)
      @session = nil
    end

    # Establishes a TCP connection and authenticates.
    #
    # @return [self]
    # @raise [ConnectionError]
    # @raise [AuthenticationError]
    # @raise [TimeoutError]
    def connect
      deadline = @timeout && (monotonic_now + @timeout)
      connection = Connection.new(@host, @port).open(connect_timeout: @timeout)
      authenticate(connection, deadline)
      connection.timeout = nil
      requests = PendingRequests.new
      # Passed as arguments because close may clear @session before the thread starts.
      reader_thread = Thread.new(connection, requests) {|*args| reader_loop(*args) }
      @session = Session.new(connection:, requests:, reader_thread:)
      self
    rescue
      connection&.close
      raise
    end

    # Sends a command and returns the server response.
    #
    # @param command [String]
    # @return [String]
    # @raise [Error] if body exceeds 511 bytes
    # @raise [ConnectionError] if not connected, or the connection is lost before the response
    # @raise [TimeoutError] if the response does not arrive in time; the connection stays open
    def execute(command)
      session = @session
      raise ConnectionError, "not connected" unless session

      cmd_id = next_id
      sentinel_id = next_id
      future = session.requests.register(cmd_id, sentinel_id)

      session.connection.send_packet(Packet.new(id: cmd_id, type: PacketType::EXECCOMMAND, body: command))
      session.connection.send_packet(Packet.new(id: sentinel_id, type: PacketType::EXECCOMMAND, body: @sentinel_command))

      unless future.wait(@timeout)
        session.requests.discard(cmd_id)
        raise TimeoutError, "no response within #{@timeout} seconds"
      end

      future.value!
    end

    # Closes the connection.
    def close
      session = @session
      return unless session

      @session = nil
      session.connection.close
      session.reader_thread.join
    end

    # @return [Boolean]
    def connected? = !@session.nil?

    private def next_id = @id_counter.increment

    private def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Limits the next socket operation to the time left until the deadline.
    private def apply_deadline(connection, deadline)
      return unless deadline

      remaining = deadline - monotonic_now
      raise TimeoutError, "connect timed out" unless remaining.positive?

      connection.timeout = remaining
    end

    private def authenticate(connection, deadline)
      auth_id = next_id
      apply_deadline(connection, deadline)
      connection.send_packet(Packet.new(id: auth_id, type: PacketType::AUTH, body: @password))
      # Standard RCON sends an empty RESPONSE_VALUE before AUTH_RESPONSE; some
      # implementations (e.g. Factorio) omit it and send AUTH_RESPONSE directly.
      loop do
        apply_deadline(connection, deadline)
        response = connection.receive_packet
        next if response.type == PacketType::RESPONSE_VALUE
        raise AuthenticationError, "authentication failed" if response.id == -1

        break
      end
    end

    private def reader_loop(connection, requests)
      loop { dispatch(connection.receive_packet, requests) }
    rescue ConnectionError, IOError => e
      error = ConnectionError.new(e.message)
    ensure
      # However the thread ends, nothing can resolve the waiting requests afterwards.
      requests.fail_all(error || ConnectionError.new("connection closed"))
    end

    private def dispatch(packet, requests)
      requests.receive(packet.id, packet.body) if packet.type == PacketType::RESPONSE_VALUE
    end
  end
end
