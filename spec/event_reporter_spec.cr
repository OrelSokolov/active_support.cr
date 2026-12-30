# Specs for ActiveSupport::EventReporter (Rails 8.1 structured event
# reporting port — behavioral, no oracle: activesupport's own
# event_reporter_test.rb exercises Ruby frozen-hash/symbol semantics the
# port maps onto a typed struct). Plus the Notifications bridge
# (StructuredEventSubscriber) and the "*.namespace" wildcard it needs.

require "spec"
require "../src/active_support_cr"

class RecordingSubscriber
  include ActiveSupport::EventSubscriber
  property events : Array(ActiveSupport::Event) = [] of ActiveSupport::Event

  def emit(event : ActiveSupport::Event) : Nil
    @events << event
  end
end

class NoLocationSubscriber < RecordingSubscriber
  def needs_source_location? : Bool
    false
  end
end

# Only consumes names at least as long as the threshold (log-level analog).
class PickySubscriber < RecordingSubscriber
  def initialize(@threshold : Int32)
  end

  def consumes?(name : String) : Bool
    name.size >= @threshold
  end
end

class BoomSubscriber
  include ActiveSupport::EventSubscriber
  getter raised : Array(String) = [] of String

  def emit(event : ActiveSupport::Event) : Nil
    @raised << event.name
    raise "boom in #{event.name}"
  end
end

# Notifications payloads must be typed Hash(String, Any) — a literal is
# typed Hash(String, Int32) and the port's Event stores it as-is.
private def payload_of(hash : Hash(String, V)) : Hash(String, ActiveSupport::Any) forall V
  out = {} of String => ActiveSupport::Any
  hash.each { |key, value| out[key] = value }
  out
end

# A named frame so source_location has a label to point at.
private def emit_from_helper(reporter : ActiveSupport::EventReporter, name : String) : Nil
  reporter.notify(name, {"a" => 1})
end

# Bridge subclass that reshapes: renames, drops, augments the payload.
class RenamingBridge < ActiveSupport::StructuredEventSubscriber
  def shape(event : ActiveSupport::Notifications::Event) : {String?, Hash(String, ActiveSupport::Any)}
    return {nil, {} of String => ActiveSupport::Any} if event.name.starts_with?("skip.")
    merged = {} of String => ActiveSupport::Any
    event.payload.each { |key, value| merged[key] = value }
    merged["extra"] = true
    {"shaped.#{event.name}", merged}
  end
end

describe ActiveSupport::EventReporter do
  it "delivers to every subscriber with name, payload and timestamp" do
    reporter = ActiveSupport::EventReporter.new
    a = RecordingSubscriber.new
    b = RecordingSubscriber.new
    reporter.subscribe(a)
    reporter.subscribe(b)
    reporter.notify("user.signup", {"user_id" => 123})
    a.events.size.should eq(1)
    a.events.first.name.should eq("user.signup")
    a.events.first.payload["user_id"].should eq(123)
    a.events.first.timestamp.should be > 0
    b.events.size.should eq(1)
  end

  it "accepts a keyword payload" do
    reporter = ActiveSupport::EventReporter.new
    s = RecordingSubscriber.new
    reporter.subscribe(s)
    reporter.notify("user.signup", user_id: 123, email: "u@example.com")
    s.events.size.should eq(1)
    s.events.first.payload.size.should eq(2)
    s.events.first.payload["user_id"].should eq(123)
    s.events.first.payload["email"].should eq("u@example.com")
  end

  it "filters by name with a block (the filter sees only the name)" do
    reporter = ActiveSupport::EventReporter.new
    s = RecordingSubscriber.new
    reporter.subscribe(s) { |event| event.name.starts_with?("user.") }
    reporter.notify("user.signup")
    reporter.notify("admin.signup")
    s.events.map(&.name).should eq(["user.signup"])
  end

  it "unsubscribes by identity and by class" do
    reporter = ActiveSupport::EventReporter.new
    a = RecordingSubscriber.new
    b = NoLocationSubscriber.new
    reporter.subscribe(a)
    reporter.subscribe(b)
    reporter.unsubscribe(a)
    reporter.notify("x.one")
    a.events.should be_empty
    b.events.size.should eq(1)
    reporter.unsubscribe(NoLocationSubscriber)
    reporter.notify("x.two")
    b.events.size.should eq(1)
  end

  it "emitting? honors filters and consumes?" do
    reporter = ActiveSupport::EventReporter.new
    reporter.emitting?("anything").should be_false
    s = RecordingSubscriber.new
    reporter.subscribe(s) { |event| event.name.starts_with?("user.") }
    reporter.emitting?("user.signup").should be_true
    reporter.emitting?("admin.signup").should be_false
    picky = PickySubscriber.new(threshold: 50)
    reporter.subscribe(picky)
    reporter.unsubscribe(s)
    reporter.emitting?("user.signup").should be_false
  end

  it "tags accumulate inside tagged blocks and are restored after" do
    reporter = ActiveSupport::EventReporter.new
    s = RecordingSubscriber.new
    reporter.subscribe(s)
    reporter.tagged("graphql") do
      reporter.tagged(section: "admin") { reporter.notify("x.inside") }
    end
    reporter.notify("x.outside")
    s.events[0].tags["graphql"].should be_true
    s.events[0].tags["section"].should eq("admin")
    s.events[1].tags.should be_empty
  end

  it "context merges, is fiber-local and clears" do
    reporter = ActiveSupport::EventReporter.new
    s = RecordingSubscriber.new
    reporter.subscribe(s)
    reporter.set_context(request_id: "abc")
    reporter.set_context({"shop_id" => 456})
    reporter.notify("x.ctx")
    s.events.first.context["request_id"].should eq("abc")
    s.events.first.context["shop_id"].should eq(456)

    other = Channel(String).new
    spawn do
      reporter.notify("x.otherfiber")
      other.send(s.events.last.context.empty?.to_s)
    end
    other.receive.should eq("true")

    reporter.clear_context
    reporter.notify("x.cleared")
    s.events.last.context.should be_empty
  end

  it "debug events only in debug mode" do
    reporter = ActiveSupport::EventReporter.new
    s = RecordingSubscriber.new
    reporter.subscribe(s)
    reporter.debug_mode = false
    reporter.debug("sql.query")
    s.events.should be_empty
    reporter.with_debug { reporter.debug("sql.query") }
    s.events.size.should eq(1)
    reporter.debug("sql.query")
    s.events.size.should eq(1)
    reporter.debug_mode = true
    reporter.debug("sql.query")
    s.events.size.should eq(2)
  end

  it "source_location points at the emitter, only when needed" do
    reporter = ActiveSupport::EventReporter.new
    with_loc = RecordingSubscriber.new
    without_loc = NoLocationSubscriber.new
    reporter.subscribe(with_loc)
    reporter.subscribe(without_loc)
    emit_from_helper(reporter, "loc.test")
    with_loc.events.first.source_location.should_not be_nil
    # The label depends on inlining (a tiny helper may be inlined in a
    # full-suite binary), so the assertion is on the emitting FILE and a
    # real line — the stack walk reached the caller of notify.
    with_loc.events.first.source_location.not_nil!.filepath.should contain("event_reporter_spec")
    with_loc.events.first.source_location.not_nil!.lineno.should be > 0
    without_loc.events.first.source_location.should_not be_nil # same event goes to both

    only = NoLocationSubscriber.new
    reporter.unsubscribe(with_loc)
    reporter.unsubscribe(without_loc)
    reporter.subscribe(only)
    emit_from_helper(reporter, "loc.test2")
    only.events.first.source_location.should be_nil
  end

  it "reports a subscriber error and keeps delivering; raise_on_error re-raises" do
    reporter = ActiveSupport::EventReporter.new
    boom = BoomSubscriber.new
    ok = RecordingSubscriber.new
    reporter.subscribe(boom)
    reporter.subscribe(ok)
    reported = [] of {String, String}
    prior = ActiveSupport::EventReporter.error_handler
    begin
      ActiveSupport::EventReporter.error_handler = ->(error : Exception, name : String) do
        reported << {name, error.message.to_s}
      end
      reporter.notify("bad.event")
      boom.raised.should eq(["bad.event"])
      ok.events.size.should eq(1)
      reported.map(&.[0]).should eq(["bad.event"])
      reporter.raise_on_error = true
      expect_raises(Exception, "boom in bad.event") { reporter.notify("bad.event") }
    ensure
      ActiveSupport::EventReporter.error_handler = prior
    end
  end

  it "subscribes an ad-hoc block" do
    reporter = ActiveSupport::EventReporter.new
    seen = [] of String
    reporter.subscribe { |event| seen << event.name }
    reporter.notify("block.event")
    seen.should eq(["block.event"])
  end

  it "ActiveSupport.event_reporter is the shared reporter and is replaceable" do
    prior = ActiveSupport.event_reporter
    begin
      ActiveSupport.event_reporter.should be_a(ActiveSupport::EventReporter)
      custom = ActiveSupport::EventReporter.new
      ActiveSupport.event_reporter = custom
      ActiveSupport.event_reporter.should be(custom)
    ensure
      ActiveSupport.event_reporter = prior
    end
  end

  it "skips building the event when nobody consumes it" do
    reporter = ActiveSupport::EventReporter.new
    picky = PickySubscriber.new(threshold: 50)
    reporter.subscribe(picky)
    reporter.notify("short")
    picky.events.should be_empty
  end
end

describe ActiveSupport::StructuredEventSubscriber do
  it "republishes *.namespace notifications as structured events" do
    recorder = RecordingSubscriber.new
    ActiveSupport.event_reporter.subscribe(recorder)
    bridge = ActiveSupport::StructuredEventSubscriber.attach_to(:spec_ns)
    begin
      ActiveSupport::Notifications.instrument("thing.spec_ns", payload_of({"a" => 1})) { }
      ActiveSupport::Notifications.instrument("thing.other_ns")
      recorder.events.map(&.name).should eq(["thing.spec_ns"])
      recorder.events.first.payload["a"].should eq(1)
    ensure
      bridge.detach
      ActiveSupport.event_reporter.unsubscribe(recorder)
    end
  end

  it "detach stops the bridge" do
    recorder = RecordingSubscriber.new
    ActiveSupport.event_reporter.subscribe(recorder)
    bridge = ActiveSupport::StructuredEventSubscriber.attach_to(:spec_detach)
    bridge.detach
    begin
      ActiveSupport::Notifications.instrument("thing.spec_detach")
      recorder.events.should be_empty
    ensure
      ActiveSupport.event_reporter.unsubscribe(recorder)
    end
  end

  it "shape can rename and drop notifications" do
    recorder = RecordingSubscriber.new
    ActiveSupport.event_reporter.subscribe(recorder)
    bridge = RenamingBridge.attach_to(:shape_ns)
    begin
      ActiveSupport::Notifications.instrument("thing.shape_ns", payload_of({"a" => 1})) { }
      ActiveSupport::Notifications.instrument("skip.shape_ns")
      recorder.events.map(&.name).should eq(["shaped.thing.shape_ns"])
      recorder.events.first.payload["extra"].should be_true
    ensure
      bridge.detach
      ActiveSupport.event_reporter.unsubscribe(recorder)
    end
  end
end

describe "ActiveSupport::Notifications leading wildcard" do
  it "*.rails matches deprecation.rails but not deprecation.other" do
    seen = [] of String
    id = ActiveSupport::Notifications.subscribe("*.rails") { |event| seen << event.name }
    begin
      ActiveSupport::Notifications.instrument("deprecation.rails")
      ActiveSupport::Notifications.instrument("deprecation.other")
      seen.should eq(["deprecation.rails"])
    ensure
      ActiveSupport::Notifications.unsubscribe(id)
    end
  end

  it "unsubscribe removes exactly that subscriber" do
    seen = [] of String
    keep = ActiveSupport::Notifications.subscribe("x.wild") { |_event| seen << "keep" }
    drop = ActiveSupport::Notifications.subscribe("x.wild") { |_event| seen << "drop" }
    ActiveSupport::Notifications.unsubscribe(drop)
    begin
      ActiveSupport::Notifications.instrument("x.wild")
      seen.should eq(["keep"])
    ensure
      ActiveSupport::Notifications.unsubscribe(keep)
    end
  end
end
