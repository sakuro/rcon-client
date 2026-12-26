# frozen_string_literal: true

module RCon
  class Client
    # Thread-safe registry of the requests awaiting a response on one connection.
    class PendingRequests
      Request = Data.define(:sentinel_id, :parts, :future)
      private_constant :Request

      def initialize
        @mutex = Mutex.new
        @requests = {}
        @command_ids = {}
        @error = nil
      end

      # @param command_id [Integer]
      # @param sentinel_id [Integer]
      # @return [Concurrent::Promises::ResolvableFuture] resolves to the response body
      # @raise [ConnectionError] if fail_all has already been called
      def register(command_id, sentinel_id)
        @mutex.synchronize do
          raise @error if @error

          future = Concurrent::Promises.resolvable_future
          @requests[command_id] = Request.new(sentinel_id:, parts: [], future:)
          @command_ids[sentinel_id] = command_id
          future
        end
      end

      # Collects a response part, or completes the request when the id is its sentinel.
      #
      # @param id [Integer]
      # @param body [String]
      def receive(id, body)
        @mutex.synchronize do
          if (command_id = @command_ids.delete(id))
            request = @requests.delete(command_id)
            request.future.fulfill(request.parts.join)
          else
            @requests[id]&.parts&.push(body)
          end
        end
      end

      # Forgets a request whose response is no longer awaited.
      #
      # @param command_id [Integer]
      def discard(command_id)
        @mutex.synchronize do
          request = @requests.delete(command_id)
          @command_ids.delete(request.sentinel_id) if request
        end
      end

      # Rejects all waiting requests, and any registered from now on.
      #
      # @param error [ConnectionError]
      def fail_all(error)
        @mutex.synchronize do
          @error = error
          @requests.each_value {|request| request.future.reject(error) }
          @requests.clear
          @command_ids.clear
        end
      end
    end
  end
end
