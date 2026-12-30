# CLAUDE.md

Guidance for working in this repo. See [README.md](README.md) for the user-facing docs.

## What this is

`rails_micro_event_sourcing` — a Rails engine gem. Minimal event sourcing where
**the event *is* the model**: one `ActiveRecord` subclass per event, which validates
itself and, on create, applies its payload to the aggregate and stores the audit row
in a single transaction. No commands, handlers, bus, snapshots, replay, or web UI.

The aggregate row is the current state. Events are an append-only audit log that is
never replayed.

## Commands

Tests need PostgreSQL on port 5435 (see [docker-compose.yml](docker-compose.yml)):

```bash
docker compose up -d postgres
bundle exec rake app:db:prepare   # runs against test/dummy (engine tasks are app:-prefixed)
bundle exec rake test         # all tests
bundle exec ruby -Itest test/models/event_test.rb   # one file
bundle exec rubocop
```

`bin/rails` is the engine's Rails CLI; it boots `test/dummy` as the host app. It has no
`db:` commands (`bin/rails db:prepare` is "Unrecognized command") — database tasks are
the `rake app:db:*` ones, as above and in [CI](.github/workflows/ci.yml).

## Layout

| Path | What |
|---|---|
| [app/models/rails_micro_event_sourcing/event.rb](app/models/rails_micro_event_sourcing/event.rb) | The whole write path. Everything of substance lives here. |
| [app/models/concerns/rails_micro_event_sourcing/eventable.rb](app/models/concerns/rails_micro_event_sourcing/eventable.rb) | `include` on an aggregate: adds `events`, `enforce_events_only!` and the write guard — `readonly?` unless write access is explicitly opened |
| [app/models/rails_micro_event_sourcing/current_request.rb](app/models/rails_micro_event_sourcing/current_request.rb) | `ActiveSupport::CurrentAttributes` holding `metadata` |
| [app/models/rails_micro_event_sourcing/application_record.rb](app/models/rails_micro_event_sourcing/application_record.rb) | Engine-owned abstract base — keeps `Event` off the host's `ApplicationRecord` |
| [db/migrate/](db/migrate/) | The single `rails_micro_event_sourcing_events` table |
| [lib/](lib/) | Engine boilerplate + version only |
| [test/dummy/](test/dummy/) | Host app: models in `app/models`, event classes in `app/domain/<Model>/events/` |

`Event` is deliberately the centre of gravity — `.rubocop.yml` raises
`Metrics/ClassLength` for it rather than splitting it. Don't "fix" that by extracting
service objects.

## The write path

`Event.create` on a class with an `aggregate_class`, in callback order:

1. `before_validation` — clear the memoized aggregate.
2. `validate :aggregate_must_be_valid` — build/load the aggregate, `apply` the payload,
   run its validations; failures are merged into `event.errors`.
3. `before_create :capture_metadata` — copies `CurrentRequest.metadata` if unset.
4. `before_create :apply_to_aggregate` — raises if the payload or `aggregate_id` changed
   since step 2, then saves the aggregate with `validate: false` (step 2 already
   validated this exact object), links `eventable`.
5. `before_create :ensure_eventable_id_intact` — raises if the linked record's id was
   changed by the cast to `eventable_id`. Runs for aggregate-less events too.

Before any of that, `save`/`save!` raise `ArgumentError` on an event with no `type`
(the base class, or `events.create!` without `type:`; Rails sets `type` on subclasses
only, so the `NOT NULL` column would otherwise reject it with a bare database error —
see [untyped_event_test.rb](test/models/untyped_event_test.rb)), then clear the
memoized aggregate, so nothing built outside this save is reused.

The event's own immutability is not a callback: `Event#readonly?` is `super ||
persisted?`, so it is writable while being created and locked the instant it lands —
true on paths that skip validation too, e.g. `save(validate: false)`.

Existing aggregates are loaded with `aggregate_class.lock.find` (`SELECT … FOR UPDATE`),
so concurrent writers to one aggregate serialize.

## Invariants — break these and it fails silently

- **The aggregate is memoized per save attempt, not per event object.** `reset_aggregate_record`
  must clear it on every validation pass, or a payload edited after a failed `save` or
  an explicit `valid?` never reaches the model. Covered by
  [event_revalidation_test.rb](test/models/event_revalidation_test.rb).
- **It must also be cleared at the top of `save`/`save!`, which is why both are
  overridden.** `save(validate: false)` runs no validation pass, so the callback above
  never fires: an aggregate left by an earlier `valid?` or failed save was reused —
  built from old inputs (edited payload in the log, old value on the row; a changed
  `aggregate_id` wrote the *previous* record) and read under a lock since released
  (a state-derived `apply` lost a concurrent update). No callback can do this; none
  runs before validation on a save that skips it. See
  [event_stale_aggregate_test.rb](test/models/event_stale_aggregate_test.rb).
- **`reset_aggregate_record` also drops the link the gem set.** A rollback makes the event
  new again but leaves `eventable` on it, and `find_or_build_aggregate` then refused the
  gem's own link as the caller's, so a retry after a deadlock raised a misleading
  `ArgumentError`. It must compare by identity with `@aggregate_record`, so a caller-set
  `eventable` still raises, and only on a new record, so a saved event keeps its link. See
  [event_retry_test.rb](test/models/event_retry_test.rb).
- **The payload and `aggregate_id` are frozen once validated.**
  `ensure_aggregate_inputs_unchanged!` raises if a `before_save`/`before_create` on the
  event edits them after the aggregate was built — otherwise the log stores the edited
  value and the row the original. Don't "fix" it by rebuilding the aggregate there: the
  rebuilt object would be saved without its own validations or `before_validation`
  callbacks. Event-side normalization belongs in `before_validation`.
- **The aggregate is validated exactly once per write.** `apply_to_aggregate` saves with
  `validate: false` because `aggregate_must_be_valid` already checked the same object.
  A plain `save!` re-runs every aggregate validation callback: query-backed validations
  double, and a non-idempotent `before_validation` corrupts data (`"Doe"` stored as
  `"Doe**"` where a direct save gives `"Doe*"`). Don't instead drop the validate-phase
  check — `save!` raising inside `before_create` would make `event.save` raise rather
  than return `false` with `event.errors`. Covered in
  [event_test.rb](test/models/event_test.rb).
- **The aggregate check is conditioned on `new_record?`, not `on: :create`.**
  `save(context: :import)` replaces the `:create` context, so the check was skipped while
  `apply_to_aggregate` still saved with `validate: false`: an invalid aggregate was stored
  and `save` returned `true`. See
  [event_validation_context_test.rb](test/models/event_validation_context_test.rb).
- **The aggregate must share the event's connection pool.** With `connects_to` on the
  aggregate's base, each of its statements committed alone: a failed event left its change
  on the row with no log entry, and the row lock ended with the read, losing concurrent
  updates. `ensure_shared_connection!` runs before the lookup and in `backfill!`. It
  compares pools, not database configs: two pools on one database split the transaction
  just the same. See [separate_connection_test.rb](test/models/separate_connection_test.rb).
- **Write access is closed in `ensure`, not on the line after the save.** If the
  aggregate's `save!` raises, a trailing `disable_write_access!` never runs, and the
  aggregate's `after_rollback` — which Rails runs on that same object, after the
  transaction — could write to an `enforce_events_only!` model with no event. It closes
  the local `opened`, not `@aggregate_record`: the memo exists from validation even when
  an earlier check raised, and a non-`Eventable` aggregate has no
  `disable_write_access!`, so the `ensure` would mask the real error. See
  [aggregate_write_access_test.rb](test/models/aggregate_write_access_test.rb).
- **Only a missing aggregate becomes the `aggregate_id` validation error.** The
  `RecordNotFound` rescue in `aggregate_must_be_valid` also wraps `apply` and the
  aggregate's validations, so it re-raises unless `aggregate_id` is present and
  `exists?` is false. Without that, any failed lookup in there — a seed row, a related
  record — returned `false` with "does not reference an existing record", on a valid id
  or on a create event with none, and the bug never reached an error tracker. Don't
  narrow it by `e.model`: a lookup of another record of the aggregate's own class
  passes that check. `exists?` must get a hash, never the bare id: it runs an array as
  SQL conditions, so an unfiltered `?id[]=…` param was an SQL injection. See
  [aggregate_not_found_test.rb](test/models/aggregate_not_found_test.rb).
- **`event_attributes` defines methods on the event class**, so a declared name matching
  a real column (`metadata`, `payload`, `type`, `created_at`) shadows that column's
  accessor. Internals must use `self[:payload]` / `read_attribute` — never the public
  reader. See [attribute_shadowing_test.rb](test/models/attribute_shadowing_test.rb).
  Names the event can't work without raise at declaration instead: `id` made `event.id`
  return the payload value. `RESERVED_ATTRIBUTE_NAMES` holds only what Rails'
  `dangerous_attribute_method?` misses; column names stay allowed on purpose. See
  [reserved_attribute_names_test.rb](test/models/reserved_attribute_names_test.rb).
- **`aggregate_class` and `event_attributes` both inherit** through subclasses. Walking
  `superclass` in the class methods is load-bearing; without it a subclass degrades into
  an aggregate-less audit row. See [event_inheritance_test.rb](test/models/event_inheritance_test.rb).
- **`enforce_events_only!` inherits too** (`class_attribute`), so declaring it on an
  abstract base carries to concrete models (`AuditedRecord` → `Ledger`).
- **`apply` raises `ArgumentError` on a missing setter** rather than dropping the value.
  Keep it loud — a renamed column must fail, not blank a field.
- **`aggregate_id` is virtual, not a column.** As input it names the record to load; as
  output it mirrors `eventable_id`. On an aggregate-less event the writer raises
  `ArgumentError` for any present value — there's no class to resolve it against, and
  dropping it silently loses the caller's intended link. Linking a fact without
  changing the record is `eventable:`. See
  [no_aggregate_event_test.rb](test/models/no_aggregate_event_test.rb).
- **The aggregate lookup reads only `aggregate_id`, so a caller-set `eventable` must be
  rejected, not ignored.** `find_or_build_aggregate` raises when `eventable_type` or
  `eventable_id` is already present on an aggregate-backed event (a raw `eventable_id:`
  sets no type, yet satisfies `validates :aggregate_id, presence: true` through the
  reader). Without that, `eventable:` or building through `events` saw no
  `aggregate_id`, built a brand-new record, applied the update to it, and
  `apply_to_aggregate` overwrote `eventable` to point there — the intended record
  untouched, nothing raised. The mirror of the `aggregate_id` rule above:
  aggregate events take `aggregate_id:`, facts take `eventable:`. See
  [aggregate_lookup_test.rb](test/models/aggregate_lookup_test.rb).
- **The aggregate lookup honours the model's `default_scope`; don't make it `unscoped`.**
  A soft-delete scope then hides deleted rows from events, but a tenant scope is what
  stops a forged `aggregate_id` updating another tenant's record, and the gem can't
  tell the two apart. Callers opt out with `Model.unscoped { … }` (README, Deleting an
  aggregate). `backfill!` is unscoped because it only inserts a log row. See
  [aggregate_default_scope_test.rb](test/models/aggregate_default_scope_test.rb).
- **A linked record's id must survive the cast to `eventable_id`.** The column is a
  `bigint` by default and Rails casts a UUID into it with `to_i` (`550e8400-…` → 550,
  `aaaaaaaa-…` → 0), so events pointed nowhere or shared another record's history, with
  nothing raised. `ensure_eventable_id_intact` must stay after `apply_to_aggregate`,
  which sets the link, and must read the association's `target`, not `eventable`, which
  would load by the already-cast id. In `backfill!` the check must precede `exists?`: a
  cut id matches another record's event there and returns `nil`. See
  [uuid_aggregate_test.rb](test/models/uuid_aggregate_test.rb).
- **`backfill!` does not apply onto the aggregate** — it only inserts a backdated audit
  row (full-attribute snapshot, `created_at` from the record), and returns `nil` if the
  aggregate already has *any* event. Idempotent by design. The guard is on the base
  `Event` scope, not `self`: scoped per-type it let a second, differently-typed
  backfill insert another genesis snapshot sorting ahead of real history. The guard
  runs under `aggregate.class.unscoped.lock.find` inside a transaction — without the row
  lock, two overlapping runs both passed the check and both inserted — and the snapshot
  comes from that locked row, not the caller's object, which may hold unsaved edits.
  `ensure_backfillable!` rejects a record of another class and a non-`Eventable` class:
  a genesis row can't be removed under an insert-only grant, and a wrong one makes the
  right backfill skip forever. See [backfill_guard_test.rb](test/models/backfill_guard_test.rb).
- **The `events` association has no `dependent:` option, and must not get one.**
  `dependent: :nullify` made every aggregate `destroy` run an `UPDATE` blanking
  `eventable_id`/`eventable_type`: the gem rewrote its own append-only log, a deleted
  record's history became unfindable by id, and under the README's `GRANT INSERT, SELECT`
  the destroy of any `Eventable` model failed with `PG::InsufficientPrivilege`, events or
  not. The rubocop disable on that line is deliberate. See
  [aggregate_destroy_test.rb](test/models/aggregate_destroy_test.rb).
- **`Event` inherits the engine's own `ApplicationRecord`**, not the host app's.
  `class Event < ApplicationRecord` resolves by lexical nesting, so deleting
  [app/models/rails_micro_event_sourcing/application_record.rb](app/models/rails_micro_event_sourcing/application_record.rb)
  silently reparents it onto the host's — where a `default_scope` (discard,
  acts_as_paranoid) would filter the append-only log with nothing raised. `test/dummy`
  defines `ApplicationRecord`, so only
  [base_class_test.rb](test/models/base_class_test.rb) catches this.

## Conventions

- Ruby >= 3.3, Rails >= 8.1, PostgreSQL only (`jsonb` payload/metadata).
- `# frozen_string_literal: true` on every gem file; rubocop excludes `test/dummy`,
  `bin`, and `db/migrate`.
- Tests are Minitest under `test/models/`, one file per behaviour area, each with a
  class-level comment explaining *why* the behaviour matters. Match that style: new
  behaviour gets a test file whose comment states the failure mode it guards.
- Keep the gem additive — including `Eventable` must not change a model's behaviour
  until `enforce_events_only!` is called.
