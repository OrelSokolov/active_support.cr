# ActiveSupport::Notifications — synchronous instrument/subscribe port.
#
# P0 semantics (mirrors the vendored oracle/rails-tests/notifications_test.rb
# where sync): instrument runs the block, publishes the event to every
# subscriber matching the name — exact, trailing "sql.*" and leading
# "*.namespace" patterns (the form StructuredEventSubscriber attaches with).

module ActiveSupport
  module Notifications
    class Event
      attr_reader name : String
      attr_reader payload : Hash(String, ActiveSupport::Any)
      attr_reader time : Time
      attr_reader end : Time?
      attr_accessor transaction_id : String?

      def initialize(@name : String, payload : Hash(String, ActiveSupport::Any) = {} of String => ActiveSupport::Any)
        @payload = payload
        @time = Time.local
      end

      def end!
        @end = Time.local
      end

      def duration : Float64
        (@end || Time.local) - @time > Time::Span.zero ? ((@end || Time.local) - @time).total_milliseconds : 0.0
      end

      def payload_with(*extra : Tuple(String, ActiveSupport::Any)) : Hash(String, ActiveSupport::Any)
        @payload.merge(extra.to_h)
      end
    end

    @@subscribers = [] of Tuple(String?, Proc(Event, Nil))
    # Stable ids aligned with @@subscribers (subscribe → unsubscribe).
    @@ids = [] of String

    def self.instrument(name : String, payload : Hash(String, ActiveSupport::Any) = {} of String => ActiveSupport::Any)
      event = Event.new(name, payload)
      begin
        result = yield event
        publish(event)
        result
      rescue ex : Exception
        # Rails semantics: an exception escaping the instrumented block is
        # recorded on the payload, the event is still published, then the
        # exception is re-raised (rate_limit relies on this).
        event.payload["exception"] = "#{ex.class.name}: #{ex.message}"
        publish(event)
        raise ex
      end
    end

    def self.instrument(name : String)
      event = Event.new(name, {} of String => ActiveSupport::Any)
      publish(event)
      nil
    end

    def self.publish(event : Event)
      event.end!
      @@subscribers.each do |pattern, callback|
        next if pattern && !match?(pattern, event.name)
        callback.call(event)
      end
    end

    # subscribe("sql.query") { |event| ... }, subscribe("*.rails") { ... }
    # (leading wildcard) or subscribe { |event| ... } (all events).
    # Returns the subscriber id for unsubscribe.
    def self.subscribe(pattern : String | Nil = nil, &callback : Event -> _) : String
      wrapper = ->(event : Event) { callback.call(event); nil }
      @@subscribers << {pattern.as(String?), wrapper}
      id = "subscriber:#{pattern.inspect}:#{@@subscribers.size}"
      @@ids << id
      id
    end

    def self.unsubscribe(subscriber : String)
      if (index = @@ids.index(subscriber))
        @@subscribers.delete_at(index)
        @@ids.delete_at(index)
      end
      nil
    end

    def self.subscribers : Array(Tuple(String?, Proc(Event, Nil)))
      @@subscribers
    end

    def self.clear
      @@subscribers.clear
      @@ids.clear
    end

    # Rails patterns: exact name, trailing ".*" ("sql.*") and leading
    # "*." ("*.rails") — the form ActiveSupport::Subscriber attaches with.
    private def self.match?(pattern : String, name : String) : Bool
      return true if pattern == name
      if pattern.ends_with?(".*")
        prefix = pattern.rchop(".*")
        name.starts_with?(prefix + ".")
      elsif pattern.starts_with?("*.")
        suffix = pattern.lchop("*.")
        name.ends_with?(".#{suffix}")
      else
        false
      end
    end
  end
end
