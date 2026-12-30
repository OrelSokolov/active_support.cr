# active_support.cr

[![CI](https://github.com/OrelSokolov/active_support.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/OrelSokolov/active_support.cr/actions/workflows/ci.yml)

A Crystal port of Rails **ActiveSupport 8.1.4** — core extensions
(`blank?`, Duration, date math, Inflector, deep hash ops), Concern,
delegate, Notifications, structured event reporting (`Rails.event`,
Rails 8.1), cache stores, I18n, number helpers, message
verification/encryption and time zones. Namespace `ActiveSupport`
mirrors the original 1:1; the goal is that Ruby snippets from the Rails
docs work unchanged. Estimated parity ~85%. Core extensions are
implemented by reopening Crystal stdlib types (adding methods is allowed;
overriding existing ones is not) and by macros in place of
`define_method`.

> ⚠️ EXPERIMENTAL FRAMEWORK, DO NOT USE IN PRODUCTION YET.

## Installation

```yaml
dependencies:
  active_support_cr:
    github: OrelSokolov/active_support.cr
```

```sh
shards install
```

Requires Crystal >= 1.21.0. `pg` and `redis` are needed only for the
optional `adapters/*` cache stores.

## Usage

```crystal
require "active_support_cr"

2.days.ago
%w[a b c].to_sentence            # => "a, b, and c"
"post".pluralize                  # => "posts"
hash.deep_merge(other)
"42".present?                     # => true
Time.use_zone("Europe/Berlin") { Time.current }
```

### Ruby-compat aliases

Ruby's `attr_*` macros live in the zero-dependency
[attr_reader.cr](https://github.com/OrelSokolov/attr_reader.cr) shard and are
re-exported here (delegating to the idiomatic Crystal
`getter`/`setter`/`property`):

```crystal
class Entry
  attr_reader :body, :content_type        # Ruby symbol style
  attr_accessor hits : Int32 = 0          # typed declarations work too
end
```

### Structured events — `ActiveSupport::EventReporter` (Rails 8.1 `Rails.event`)

Port of Rails 8.1's structured event reporting: one application-wide
reporter (`ActiveSupport.event_reporter`, exposed as `CRails.event` by
railties.cr) delivers events synchronously, in-process, to subscribers.
A subscriber is any object with `#emit(event)` — that one method is the
plug-in interface: a log subscriber, a JSON exporter, a Rabbit/Redis
bridge, and a recording subscriber as the test double.

```crystal
# A subscriber (app/subscribers/log_subscriber.cr — any object with #emit).
class LogSubscriber
  include ActiveSupport::EventSubscriber
  def needs_source_location? : Bool  # the stack walk is not free
    false
  end

  def emit(event : ActiveSupport::Event) : Nil
    Log.info { event.to_s } # "[user.signup] user_id=123 at file:line"
  end
end

ActiveSupport.event_reporter.subscribe(LogSubscriber.new)
ActiveSupport.event_reporter.subscribe(other) { |event| event.name.starts_with?("user.") } # name-only filter

ActiveSupport.event_reporter.notify("user.signup", user_id: 123)      # keyword or Hash payload
ActiveSupport.event_reporter.notify("queue.changed", {"user_id" => 1})
ActiveSupport.event_reporter.tagged("graphql") { notify("query.run") } # tags: {"graphql" => true}
ActiveSupport.event_reporter.set_context(request_id: request_id)      # fiber-local, cleared per request by railties.cr
ActiveSupport.event_reporter.debug("sql.query")                       # only in debug mode / with_debug { }
ActiveSupport.event_reporter.emitting?("user.signup")                 # anyone listening? skip building payloads
```

The event (`ActiveSupport::Event`) carries `name`, `payload`, `tags`,
`context`, `timestamp` (unix ns) and `source_location` (only when a
receiving subscriber needs it). Tags and context are fiber-local, like
`CurrentAttributes`. Subscriber exceptions are reported to
`EventReporter.error_handler` (a logger by default) and never break the
emitter unless `raise_on_error = true`.

`ActiveSupport::StructuredEventSubscriber.attach_to(:namespace)` bridges
`ActiveSupport::Notifications` (`"*.namespace"`) into the reporter —
each notification is republished as a structured event (override `shape`
to rename/reshape).

In an application the Rails 8.1 conventions apply unchanged: subscribers
live in `app/subscribers/`, `config/initializers/event_subscribers.rb`
registers them, models/controllers/services emit with
`CRails.event.notify(...)`.


## Feature comparison vs activesupport 8.1.4

### Core extensions

| Feature | Original (activesupport) | Port (active_support.cr) | Status |
|---|---|---|---|
| `Object`: `blank?, present?, presence, in?, presence_in, deep_dup, to_param` | ✅ | Same | ✅ |
| `NilClass`: `blank?, present?, try` | ✅ | Same | ✅ |
| `String`: `squish, truncate, truncate_bytes, at/from/to, first/last, starts_with?/ends_with?, exclude?, remove, indent, strip_heredoc` | ✅ | Same | ✅ |
| Inflector: `pluralize, camelize, underscore, tableize, classify, humanize, titleize, parameterize, demodulize, foreign_key, ordinalize` | ✅ | Same | ✅ |
| `Hash`: `symbolize_keys, deep_symbolize_keys, stringify_keys, except, slice, reverse_merge, with_defaults, deep_merge, deep_transform_keys/values, compact_blank, assert_valid_keys` | ✅ | Same | ✅ |
| `Array`: `in_groups_of, in_groups, split, extract!, to_sentence, second..fifth, second_to_last, wrap, excluding, including` | ✅ | Same | ✅ |
| `Enumerable`: `index_by, index_with, many?, exclude?, pluck, pick, sole, in_order_of, compact_blank` | ✅ | Same | ✅ |
| `Int/Numeric`: `seconds..years, bytes..exabytes, multiple_of?, in_milliseconds` (Duration mechanics) | ✅ | Duration is a fixed `Time::Span` (see deviations) | 🔶 |
| `Date/Time` math: `beginning/end_of_*`, `all_day/...`, `ago/since`, `advance`, `change`, `yesterday/tomorrow`, `next_week/prev_*`, `months_ago/...`, `next_occurring`, `past?/future?/today?`, `to_fs(:db/:short/:long/:iso8601)`, `Time#to_f`, `ActiveSupport::TimeFormats.register` (resolved by `Time`/`TimeWithZone` `to_fs`, shadows builtins) | ✅ | Same (`to_f` → `to_unix_f`; registered procs return `String`, take `Time`) | ✅ |
| `String#inquiry` / `ActiveSupport::StringInquirer` | ✅ | Wrapper struct (Crystal `String` can't be subclassed); `name?` predicates via compile-time `method_missing` | ✅ |
| `constantize` / `String#constantize` | ✅ | Not portable — dependent shards use compile-time registries | ❌ (equivalent: compile-time class registry) |

### Time zones

| Feature | Original | Port | Status |
|---|---|---|---|
| `Time.zone`, `TimeWithZone`, `in_time_zone`, `utc/localtime`, `formatted_offset` | ✅ | TimeZone built on `Time::Location`; TWZ arithmetic, `<=>`/`==` by UTC instant, zoned `strftime`, `to_fs` | ✅ |
| Per-user timezone: `Time.use_zone(zone, &)` | ✅ | Fiber-local override registry + ensure-restore | ✅ |
| `Time.current`, `TimeZone#now`, `I18n.l` with TWZ | ✅ | Same | ✅ |
| DST-aware calendar Duration arithmetic across TWZ | ✅ | Duration is a fixed span — `twz + 1.day` always shifts 24 h | ❌ (equivalent: shift via `Time#shift` calendar math) |

### Infrastructure

| Feature | Original | Port | Status |
|---|---|---|---|
| `ActiveSupport::Concern` (`included do` / `class_methods do`) | ✅ | Crystal `included` hook + macros | ✅ |
| `attr_reader / attr_writer / attr_accessor` | ✅ | Re-exported from the [attr_reader.cr](https://github.com/OrelSokolov/attr_reader.cr) shard; Ruby symbol args (`:foo`) and typed declarations accepted | ✅ |
| `delegate :x, to: :y, prefix:, allow_nil:` / `delegate_missing_to` | ✅ | Macros | ✅ |
| `mattr_accessor/cattr_accessor, class_attribute, thread_mattr_*` | ✅ | Macros over `@@`/fiber-locals | ✅ |
| `ActiveSupport::Notifications` (`instrument/subscribe/publish`) | ✅ | Same (patterns: exact, `sql.*`, `*.namespace`) | ✅ |
| `ActiveSupport::EventReporter` (Rails 8.1 `Rails.event`: `notify/debug/tagged/set_context/subscribe(+filter)/unsubscribe/emitting?`) | ✅ | Same; typed `ActiveSupport::Event` struct, fiber-local tags/context, `error_handler` in place of `Rails.error`; no ParameterFilter | 🔶 |
| `ActiveSupport::StructuredEventSubscriber` (Notifications → event bridge) | ✅ | Republishes notifications as-is, `shape` to rename/reshape (no per-event method dispatch — no runtime `send` in Crystal) | 🔶 |
| `ActiveSupport::Cache`: `MemoryStore, NullStore, FileStore`; `fetch/read/write/exist?/delete, expires_in:, race_condition_ttl:` | ✅ | Same Store API | ✅ |
| `RedisCacheStore` | ✅ | `adapters/redis_cache.cr` (SET/GET EX, INCRBY counters, namespace); stores raw strings — INCR on a `write`-stored integer succeeds (Rails wraps values in a coder and returns nil) | 🔶 |
| `SolidCache` (PG table) | separate gem | `adapters/pg_cache.cr`: `solid_cache_entries(key, value, expires_at)` + atomic SQL counters + `delete_expired` | 🔶 |
| I18n: `t(key, scope:, default:, count:)`, yml locales, pluralization, `l`, `available_locales`, fallbacks | ✅ | Same | ✅ |
| `NumberHelper` family | ✅ | Same (locale data) | ✅ |
| `MessageVerifier` / `MessageEncryptor` (signed/encrypted cookies) | ✅ | SHA1/SHA256 digests, KeyGenerator-derived keys, legacy `{"_rails":...}` envelope read/write (wire format of actionpack 8.1 cookies) | ✅ |
| `SecureRandom.base58/base36`, `Digest::UUID` | ✅ | Same | ✅ |
| `ActiveSupport::CurrentAttributes` | ✅ | `class Current < AS::CurrentAttributes`, typed `attribute user: User?` (nilable), class-level accessors, `reset`/`reset_all`; reset wired into request dispatch by railties.cr | 🔶 (process-global class vars, not fiber-isolated; no instance/`set{}`/callbacks API) |
| `TaggedLogging`, `Deprecation`, `BacktraceCleaner` | ✅ | Same | ✅ |
| `HashWithIndifferentAccess` | ✅ | Approximation used by params: Symbol\|String keys | 🔶 |

## Deviations & Crystal-specific notes

- Core extensions reopen stdlib types (`struct Int`, `class String`);
  overriding existing stdlib methods is forbidden, so those keep Crystal
  semantics.
- `Duration` is a fixed `Time::Span`: calendar `months/years` have
  variable length, and TWZ arithmetic does not cross DST boundaries the
  way Rails durations do.
- The fiber-local zone registry is not cleaned up if a fiber dies inside
  a `use_zone` block; `Time.zone` without a fiber override is
  process-global (like Rails' `Time.zone=`).
- FileStore writes timestamps with sub-second precision (expiry < 1 s).
- Cache stores keep raw string values (see RedisCacheStore row).
- Event payloads/tags/context are `Hash(String, Any)` with string keys
  (Ruby symbol keys become strings, as in Notifications); a `**kwargs`
  payload is accepted. Notifications payloads must already be typed
  `Hash(String, Any)` — a literal `{"a" => 1}` is `Hash(String, Int32)`
  and is rejected by the port's `Event`.
- Event reporter: a bare splat/`**kwargs` overload needs at least one
  argument in Crystal, so `tagged(section: "x") { }` (no positional
  names) and `notify("name")` (no payload) are separate overloads.

## Testing

```sh
crystal spec
```

Suite: 357 examples (event reporter: 18 behavioral, no oracle —
activesupport's own `event_reporter_test.rb` exercises Ruby
frozen-hash/symbol semantics). Oracle specs (`oracle/cases.rb` → `expected.yml`,
including 19 `tz_*` timezone cases) are recorded with the real
activesupport 8.1.4 and replayed unchanged; cache stores are additionally
verified against a real redis-server (`oracle/cache_stores_cases.rb`)
and a shared contract spec runs across all four stores.

GitHub Actions (`.github/workflows/ci.yml`) runs on every push/PR:
type-checks shard + specs for linux/macOS/Windows x86_64 & aarch64 targets,
runs the suite natively on Linux, macOS and Windows (Crystal latest, plus
the minimum 1.21 on Linux), and runs the Redis/PG store specs against real
`redis`/`postgres` service containers.
