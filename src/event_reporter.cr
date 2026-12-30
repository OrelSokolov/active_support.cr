# ActiveSupport::EventReporter — port of Rails 8.1 structured event
# reporting (activesupport/lib/active_support/event_reporter.rb).
#
# `Rails.event.notify("user.signup", user_id: 123)` — the event is
# delivered synchronously, in-process, to every registered subscriber.
# It is a REPORTER, not a topic bus: subscribers see every event unless
# `subscribe(sub) { |event| ... }` filters by name (the filter sees only
# the name, as in Rails). Pluggable backends ARE subscribers — a log
# subscriber, a JSON exporter, a Rabbit/Redis bridge — and the test
# double is a recording subscriber. The interface is one method: `#emit`.
#
# Event — `ActiveSupport::Event`: typed struct instead of Ruby's frozen
# Hash (name / payload / tags / context / timestamp / source_location).
# Tags and context are FIBER-LOCAL (they hang off Fiber.current, same
# idiom as CurrentAttributes) so request fibers never see each other's
# tags; the framework clears the context before each request.
# timestamp — unix nanoseconds. source_location — parsed from `caller`
# and computed ONLY when a receiving subscriber needs it
# (`needs_source_location?`; true by default as in Rails, a bus bridge
# returns false — the stack walk is not free).
#
# Deviations from Rails (Crystal constraints):
# - payload / tags / context are `Hash(String, Any)` — Ruby symbol keys
#   become strings (same as the Notifications port); `notify(name, **payload)`
#   keyword form is supported.
# - ParameterFilter on payloads is not ported (no filter_parameters in
#   the port); event OBJECTS as payload are not ported — pass a Hash.
# - subscriber exceptions go to `error_handler` (default: Log
#   "ActiveSupport::EventReporter"), not to Rails.error — there is no
#   error_reporter in the port. `raise_on_error = true` re-raises.
# - unsubscribe matches by identity or by class (Rails `===`).
require "log"

module ActiveSupport
  # A structured event delivered to subscribers (`EventSubscriber#emit`).
  struct Event
    record SourceLocation, filepath : String, lineno : Int32, label : String

    getter name : String
    getter payload : Hash(String, Any)
    getter tags : Hash(String, Any)
    getter context : Hash(String, Any)
    getter timestamp : Int64 # unix ns
    getter source_location : SourceLocation?

    def initialize(@name : String, @payload : Hash(String, Any) = {} of String => Any,
                   @tags : Hash(String, Any) = {} of String => Any,
                   @context : Hash(String, Any) = {} of String => Any,
                   @timestamp : Int64 = 0_i64, @source_location : SourceLocation? = nil)
    end

    # `[name] k=v k=v at file:line` — the shape of the LogSubscriber
    # example in the Rails docs.
    def to_s : String
      line = "[#{name}]"
      unless payload.empty?
        line += " " + payload.map { |k, v| "#{k}=#{v}" }.join(" ")
      end
      if (loc = source_location)
        line += " at #{loc.filepath}:#{loc.lineno}"
      end
      line
    end
  end

  # Subscriber interface: ONE method. `consumes?` and
  # `needs_source_location?` are optional hooks (Rails semantics).
  module EventSubscriber
    abstract def emit(event : Event) : Nil

    # Would this subscriber consume an event with the given name? A log
    # subscriber whose logger level silences the event returns false.
    def consumes?(name : String) : Bool
      true
    end

    # Whether the event must carry `source_location` for this subscriber.
    def needs_source_location? : Bool
      true
    end
  end

  # Ad-hoc subscriber from a block (`subscribe { |event| ... }`).
  class ProcSubscriber
    include EventSubscriber

    def initialize(&block : Event -> Nil)
      @handler = block
    end

    def emit(event : Event) : Nil
      @handler.call(event)
    end
  end

  # Fiber-local tag stack (Rails ActiveSupport::TagStack): `tagged` merges
  # the given tags into the current fiber's tags for the block, then
  # restores the previous set.
  module EventTags
    EMPTY = {} of String => Any

    def self.tags : Hash(String, Any)
      Fiber.current.__event_tags? || EMPTY
    end

    def self.with_tags(names : Array(String), extra : Hash(String, Any), &block)
      existing = tags
      merged = existing.dup
      names.each { |n| merged[n] = true }
      extra.each { |k, v| merged[k] = v }
      begin
        Fiber.current.__event_tags = merged
        yield
      ensure
        Fiber.current.__event_tags = existing.empty? ? nil : existing
      end
    end

    # Exactly the given tags (Live action fiber: copy the request's tags).
    def self.with_exact_tags(tags : Hash(String, Any), &block)
      existing = self.tags
      begin
        Fiber.current.__event_tags = tags.empty? ? nil : tags.dup
        yield
      ensure
        Fiber.current.__event_tags = existing.empty? ? nil : existing
      end
    end
  end

  # Fiber-local event context (Rails EventContext): request/job scoped
  # metadata attached to every event; `set_context` merges, `clear`
  # resets — the framework clears it before each request.
  module EventContext
    EMPTY = {} of String => Any

    def self.context : Hash(String, Any)
      Fiber.current.__event_context? || EMPTY
    end

    def self.set_context(extra : Hash(String, Any)) : Nil
      merged = context.dup
      extra.each { |k, v| merged[k] = v }
      Fiber.current.__event_context = merged
      nil
    end

    def self.clear : Nil
      Fiber.current.__event_context = nil
      nil
    end
  end

  class EventReporter
    record Entry, subscriber : EventSubscriber, filter : Proc(Event, Bool) | Nil

    EMPTY_PAYLOAD = {} of String => Any

    getter subscribers : Array(Entry)

    # Re-raise subscriber exceptions instead of reporting them.
    property? raise_on_error : Bool = false
    # Whether `debug` events are emitted (`with_debug` turns them on per
    # block; the framework enables the mode in local environments).
    property debug_mode : Bool = true

    # Where subscriber exceptions go (name of the event included). The
    # default logs; railties may re-route to the app logger.
    class_property error_handler : Proc(Exception, String, Nil) =
      ->(error : Exception, name : String) {
        Log.for("ActiveSupport::EventReporter").error(exception: error) do
          "subscriber raised on event #{name}"
        end
      }

    def initialize(*subscribers : EventSubscriber, raise_on_error : Bool = false)
      @subscribers = [] of Entry
      subscribers.each { |subscriber| subscribe(subscriber) }
      @raise_on_error = raise_on_error
      @debug_mode = true
    end

    # Zero-argument form (a bare splat needs at least one value).
    def initialize(raise_on_error : Bool = false)
      @subscribers = [] of Entry
      @raise_on_error = raise_on_error
      @debug_mode = true
    end

    # Register a subscriber; the block is a name-only filter, as in Rails:
    # `subscribe(sub) { |event| event.name.starts_with?("user.") }`.
    def subscribe(subscriber : EventSubscriber, &filter : Event -> Bool) : Nil
      @subscribers << Entry.new(subscriber, filter)
      nil
    end

    def subscribe(subscriber : EventSubscriber) : Nil
      @subscribers << Entry.new(subscriber, nil)
    end

    # Ad-hoc handler from a block (Crystal convenience; returns nothing —
    # keep a ProcSubscriber instance if you need to unsubscribe).
    def subscribe(&handler : Event -> Nil) : Nil
      @subscribers << Entry.new(ProcSubscriber.new(&handler), nil)
    end

    def unsubscribe(subscriber : EventSubscriber) : Nil
      @subscribers.reject! { |entry| entry.subscriber.same?(subscriber) }
      nil
    end

    # Unregister every subscriber of the given class (Rails `===`).
    def unsubscribe(type : EventSubscriber.class) : Nil
      @subscribers.reject! { |entry| entry.subscriber.class == type }
      nil
    end

    # Whether any subscriber would consume an event with this name —
    # lets emitters skip building payloads that go nowhere.
    def emitting?(name : String) : Bool
      probe = Event.new(name, EMPTY_PAYLOAD)
      @subscribers.any? do |entry|
        filter = entry.filter
        (!filter || filter.call(probe)) && entry.subscriber.consumes?(name)
      end
    end

    # Report an event to every matching subscriber. `caller_depth` is the
    # stack depth of the emitter for source_location (1 = the caller of
    # notify, as in Rails).
    def notify(name : String, payload : Hash(String, V), caller_depth : Int32 = 1) : Nil forall V
      # A literal `{"id" => 1}` arrives as Hash(String, Int32) — normalize
      # into the union-valued payload (the struct's ivar type).
      normalized = {} of String => Any
      payload.each { |key, value| normalized[key] = value }
      probe = Event.new(name, EMPTY_PAYLOAD)
      targets = [] of EventSubscriber
      consumed = false
      needs_source_location = false
      @subscribers.each do |entry|
        filter = entry.filter
        next if filter && !filter.call(probe)
        targets << entry.subscriber
        consumed ||= entry.subscriber.consumes?(name)
        needs_source_location ||= entry.subscriber.needs_source_location?
      end
      # Nothing would consume it — don't build the event.
      return nil unless consumed

      event = Event.new(name, normalized, EventTags.tags, EventContext.context,
        Time.utc.to_unix_ns.to_i64,
        needs_source_location ? source_location(caller_depth) : nil)
      targets.each do |subscriber|
        begin
          subscriber.emit(event)
        rescue error : Exception
          raise error if raise_on_error?
          EventReporter.error_handler.call(error, name)
        end
      end
      nil
    end

    # `notify("user.signup", user_id: 123)` — keyword payload.
    def notify(name : String, **payload) : Nil
      merged = {} of String => Any
      payload.each { |key, value| merged[key.to_s] = value }
      notify(name, merged)
    end

    # No payload at all.
    def notify(name : String) : Nil
      notify(name, {} of String => Any)
    end

    # Report only in debug mode (see `with_debug`, `debug_mode=`).
    def debug(name : String, payload : Hash(String, V),
              caller_depth : Int32 = 1) : Nil forall V
      notify(name, payload, caller_depth + 1) if debug_mode?
    end

    def debug(name : String, **payload) : Nil
      merged = {} of String => Any
      payload.each { |key, value| merged[key.to_s] = value }
      debug(name, merged)
    end

    def debug(name : String) : Nil
      debug(name, {} of String => Any)
    end

    # Turn debug mode on for the block (fiber-local, nested blocks keep
    # the outer state).
    def with_debug(&block) : Nil
      prior = Fiber.current.__event_debug_mode? || false
      Fiber.current.__event_debug_mode = true
      yield
    ensure
      Fiber.current.__event_debug_mode = prior
    end

    def debug_mode? : Bool
      debug_mode || (Fiber.current.__event_debug_mode? || false)
    end

    # Add tags to every event reported inside the block: `tagged("graphql")`
    # → tags {"graphql" => true}, `tagged(section: "admin")` → {"section" =>
    # "admin"}; nested blocks accumulate. Two overloads: a bare splat needs
    # at least one positional, kwargs may come alone.
    def tagged(*names : String | Symbol, **tags, &block)
      extra = {} of String => Any
      tags.each { |key, value| extra[key.to_s] = value }
      EventTags.with_tags(names.to_a.map(&.to_s), extra) { yield }
    end

    def tagged(**tags, &block)
      extra = {} of String => Any
      tags.each { |key, value| extra[key.to_s] = value }
      EventTags.with_tags([] of String, extra) { yield }
    end

    # Merge context into every event of this request/job.
    def set_context(**context) : Nil
      merged = {} of String => Any
      context.each { |key, value| merged[key.to_s] = value }
      EventContext.set_context(merged)
    end

    def set_context(context : Hash(String, Any)) : Nil
      EventContext.set_context(context)
    end

    def clear_context : Nil
      EventContext.clear
    end

    def context : Hash(String, Any)
      EventContext.context
    end

    # Live action fiber: copy the request's context and tags into the new
    # fiber for the block (a fresh fiber starts with both empty).
    def with_context_and_tags(context : Hash(String, Any), tags : Hash(String, Any), &block)
      EventContext.clear
      EventContext.set_context(context)
      EventTags.with_exact_tags(tags) { yield }
    ensure
      EventContext.clear
    end

    private def source_location(depth : Int32) : Event::SourceLocation?
      # caller[0] is this method, [1] is notify, [1 + depth] the emitter.
      frames = caller
      frame = frames[1 + depth]? || return nil
      # A frame is "file:line:column in 'label'" — except on Windows, where
      # CallStack's DbgHelp decoder has no column (it is always 0 and
      # format_backtrace_frame omits it): "file:line in 'label'".
      if (m = frame.match(/\A(.+?):(\d+)(?::\d+)? in '(.+)'\z/))
        Event::SourceLocation.new(m[1], m[2].to_i, m[3])
      end
    end
  end
end

class Fiber
  # Fiber-local storage of ActiveSupport::EventReporter — tags, context
  # and the per-block debug flag. Not a public API.
  @__event_tags : Hash(String, ActiveSupport::Any)?
  @__event_context : Hash(String, ActiveSupport::Any)?
  @__event_debug_mode : Bool?

  def __event_tags : Hash(String, ActiveSupport::Any)
    @__event_tags ||= {} of String => ActiveSupport::Any
  end

  def __event_tags?
    @__event_tags
  end

  def __event_tags=(value : Hash(String, ActiveSupport::Any)?)
    @__event_tags = value
  end

  def __event_context : Hash(String, ActiveSupport::Any)
    @__event_context ||= {} of String => ActiveSupport::Any
  end

  def __event_context?
    @__event_context
  end

  def __event_context=(value : Hash(String, ActiveSupport::Any)?)
    @__event_context = value
  end

  def __event_debug_mode? : Bool?
    @__event_debug_mode
  end

  def __event_debug_mode=(value : Bool?)
    @__event_debug_mode = value
  end
end

# Bridge: ActiveSupport::Notifications → EventReporter (Rails
# ActiveSupport::StructuredEventSubscriber). Rails dispatches each
# notification to a subscriber method named after the event's first
# segment and reshapes the payload per method; Crystal has no runtime
# `send`, so the port REPUBLISHES the notification as-is — name
# "event.namespace", payload copied — and a subclass that needs shaping
# overrides `shape`. `attach_to :namespace` subscribes to "*.namespace".
class ActiveSupport::StructuredEventSubscriber
  getter namespace : String
  @subscription : String? = nil

  def self.attach_to(namespace : Symbol | String) : self
    new(namespace.to_s).attach
  end

  def initialize(@namespace : String)
  end

  def attach : self
    @subscription ||= ActiveSupport::Notifications.subscribe("*.#{namespace}") do |event|
      call(event)
    end
    self
  end

  def detach : Nil
    if (id = @subscription)
      ActiveSupport::Notifications.unsubscribe(id)
      @subscription = nil
    end
  end

  def call(event : ActiveSupport::Notifications::Event) : Nil
    name, payload = shape(event)
    emit_event(name, payload) if name
  rescue error : Exception
    ActiveSupport::EventReporter.error_handler.call(error, event.name)
  end

  # Override to rename/reshape a notification before it is republished;
  # return `{nil, payload}` to drop it.
  def shape(event : ActiveSupport::Notifications::Event) : {String?, Hash(String, ActiveSupport::Any)}
    {event.name, event.payload.dup}
  end

  protected def emit_event(name : String, payload : Hash(String, ActiveSupport::Any)) : Nil
    ActiveSupport.event_reporter.notify(name, payload)
  end

  # Whether any event subscriber would consume this event.
  def emitting?(name : String) : Bool
    ActiveSupport.event_reporter.emitting?(name)
  end
end
