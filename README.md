# RailsMicroEventSourcing

[![CI](https://github.com/dbackowski/rails_micro_event_sourcing/actions/workflows/ci.yml/badge.svg)](https://github.com/dbackowski/rails_micro_event_sourcing/actions/workflows/ci.yml)

The smallest event sourcing you can get away with in Rails: **the event _is_ the model.**

You write one ActiveRecord class per event. It declares which model it changes
(`aggregate_class`), what it carries (`event_attributes`), and its own validations.
Creating it validates the event, applies the change to the model, and stores the event,
all in one transaction.

There are no commands, handlers, registry, event bus, snapshots, schema versioning or web
UI. The model row is the current state; events are an append-only **audit log**, never
replayed. For those features, use the fuller-featured sibling,
[rails_simple_event_sourcing](https://github.com/dbackowski/rails_simple_event_sourcing).

## How it works

```mermaid
flowchart TD
    A["CustomerCreated.create(first_name: ...)"]

    subgraph TX["one transaction"]
        direction TB
        D["Load the model, locked<br/>(find existing or build new)"] --> E["apply payload onto the model"]
        E --> B{"Event and model valid?"}
        B -- "yes" --> F["save the model row<br/>(= current state)"]
        F --> G["insert the event row<br/>(immutable audit log)"]
    end

    A --> D
    B -- "no" --> C["Rolled back, nothing written<br/>event.errors is set"]
    G --> H["event.aggregate → the persisted model"]
```

The model is loaded under a row lock and changed *during* validation, so its own
validations run on the changed record and their failures land in `event.errors` next to
the event's. If anything is invalid, nothing is written.

## How it compares

| | `rails_simple_event_sourcing` | `rails_micro_event_sourcing` |
|---|---|---|
| Write path | Command → Handler → Event | **Event only** |
| Validation | on Commands | **on Events** (`ActiveModel::Errors`) |
| Reconstruction | replays events (+ snapshots) | **model row is the state** (no replay) |
| Event bus / subscribers | ✅ | ❌ (use `after_commit`) |
| Snapshots / schema versioning | ✅ | ❌ |
| Events viewer (web UI) | ✅ | ❌ |
| Read-only aggregates | always on | **opt-in per model** |
| Metadata tracking | ✅ | ✅ |

## Requirements

- Ruby >= 3.3
- Rails >= 8.1
- PostgreSQL (`jsonb` payload and metadata)

## Installation

```ruby
# Gemfile
gem "rails_micro_event_sourcing"
```

```bash
bundle install
bin/rails rails_micro_event_sourcing:install:migrations
bin/rails db:migrate
```

This creates the `rails_micro_event_sourcing_events` table. Your own tables get no new
columns.

### UUID primary keys

`eventable_id`, the column linking an event to its record, is a `bigint`. If your models
use other keys, set its type in the copied migration before running it:

```ruby
t.references :eventable, polymorphic: true, index: false, type: :uuid
```

Use `type: :string` if some models have integer keys and others UUIDs; `event.aggregate_id`
then returns strings (`"5"`, not `5`). On a table that already exists, change the column in
a new migration. Converting to `:string` keeps the integer ids already stored:

```ruby
change_column :rails_micro_event_sourcing_events, :eventable_id, :string
```

Writing an event for a record whose key doesn't fit the column raises `ArgumentError`,
rather than storing the UUID's leading digits (or `0`) and linking the event to nothing or
to another record's history. The check covers `aggregate_id:`, `eventable:`,
`customer.events` and `backfill!`; a raw `eventable_id:` is not checked.

## Usage

### 1. Make a model an aggregate

```ruby
class Customer < ApplicationRecord
  include RailsMicroEventSourcing::Eventable
  enforce_events_only! # optional: direct writes now raise ActiveRecord::ReadOnlyRecord
end
```

`Eventable` adds `customer.events`. Without `enforce_events_only!` the model still accepts
direct writes, so you can adopt the gem gradually. With it, events become the only way to
change the model through ordinary ActiveRecord calls; see
[what the guard does and doesn't cover](#what-the-guard-does-and-doesnt-cover).

### 2. Write an event

One class is the whole vertical slice: what changes, the rules, and the data.

```ruby
class Customer
  module Events
    class CustomerCreated < RailsMicroEventSourcing::Event
      aggregate_class Customer                          # which model it changes
      event_attributes :first_name, :last_name, :email  # what it carries

      validates :first_name, :last_name, :email, presence: true # its own rules
      validates :aggregate_id, absence: true, on: :create # creates only, never updates (see Updates)
    end
  end
end
```

Every `event_attributes` value is copied onto the model through its setter, so each name
**must** match one. A name with no setter raises `ArgumentError` naming it, so a mistyped or
renamed attribute fails loudly instead of leaving a column blank.

### 3. Create it

```ruby
event = Customer::Events::CustomerCreated.create(
  first_name: "Jane", last_name: "Doe", email: "jane@example.com"
)

event.persisted?  # => true when valid
event.aggregate   # => the persisted Customer
event.errors      # => standard ActiveModel::Errors when invalid
```

`create`, `create!` and `new` + `save` all work. Valid: the `Customer` is saved **and** the
event row is written. Invalid: nothing is written and the model is never touched. The
model's own validations count too; their failures land in `event.errors`, so `save` returns
`false` rather than raising. A database constraint with no matching validation, such as a
bare unique index, still raises (`ActiveRecord::RecordNotUnique`) as in plain Rails.

Because both sets of validations run, a rule declared on the event *and* on the model
reports its message twice ("First name can't be blank" two times). Declare each rule once:
on the model if it must hold for every write, on the event if it is specific to that change.

```ruby
def create
  event = Customer::Events::CustomerCreated.new(customer_params)

  if event.save
    render json: event.aggregate, status: :created
  else
    render json: { errors: event.errors }, status: :unprocessable_entity
  end
end
```

### Updates

Pass `aggregate_id` to name the existing record. Only the attributes present in the
payload change; the rest of the row is left as is.

```ruby
class Customer
  module Events
    class CustomerUpdated < RailsMicroEventSourcing::Event
      aggregate_class Customer
      event_attributes :first_name, :last_name, :email
      validates :aggregate_id, presence: true
    end
  end
end

event = Customer::Events::CustomerUpdated.create!(aggregate_id: customer.id, email: "new@example.com")

event.aggregate.email  # => "new@example.com"
customer.email         # => the old value, until customer.reload
```

The event loads the record itself, under a lock, so a `customer` object you already hold is
not updated. Use `event.aggregate` from there on, or call `customer.reload`.

Whether an event creates or updates is decided by `aggregate_id` alone: blank builds a new
record, present loads that one. So declare a validation on it in every event:

- **Update events: `validates :aggregate_id, presence: true`.** Without it,
  `CustomerUpdated.create(aggregate_id: params[:id], …)` with a missing id creates a new
  `Customer` instead of updating one: silently with a full payload, or with a `NOT NULL`
  error from the database with a partial one.
- **Creation events: `validates :aggregate_id, absence: true, on: :create`.** Without it,
  a creation event given an id loads that record and overwrites it, and the log gains a
  second "created" event for a record that already existed. The id can arrive through a
  permit list shared with the update action (`permit(:aggregate_id, …)`, which also lets a
  client pick whose record to overwrite), an import row, or a call meant to record the
  creation of an existing row, which is what [`backfill!`](#backfilling-existing-records)
  is for. Keep `on: :create`: once saved, `aggregate_id` returns the id of the record the
  event created, so without it every saved creation event would fail `valid?`.

With the validation, `save` returns `false` and nothing is written.

`aggregate_id` is not a column. As input it names the record to load; as output it mirrors
the linked id. It is the *only* way to point an event that has an `aggregate_class` at a
record: passing `eventable:` or `eventable_id:`, or building through `customer.events`,
raises `ArgumentError`.
The rule in one line: **events that change a record take `aggregate_id:`; facts about a
record take `eventable:`.**

### Custom `apply`

Override `apply(aggregate)` when a straight copy isn't the whole change. To derive a value
the payload doesn't carry, call `super` to copy the payload, then set the rest:

```ruby
event_attributes :first_name, :last_name, :email

def apply(aggregate)
  super
  aggregate.email_domain = email.to_s.split("@").last # given an email_domain column
end
```

When an attribute isn't a column at all, such as an amount to add, skip `super` and apply
it yourself. Skipping `super` also skips the setter check, so the override has to handle
every attribute:

```ruby
class AccountCredited < RailsMicroEventSourcing::Event
  aggregate_class Account
  event_attributes :amount
  validates :aggregate_id, presence: true
  validates :amount, numericality: { greater_than: 0 }

  def apply(account)
    account.balance += amount.to_d # no super: Account has no amount= setter
  end
end
```

Three rules for `apply`:

- **Cast payload values.** The payload is JSON, so decimals, dates and times arrive as
  strings, and values from `params` stay strings. `super` is fine, because the model's
  setters cast them, but your own arithmetic and comparisons need a cast first, like the
  `to_d` above: `"10" * 2` is `"1010"`, and `"0"` is truthy.
- **Don't raise on bad input.** `apply` runs *before* the event's own validations, and an
  exception there escapes `save` instead of returning `false`. `to_d` turns `"abc"` or
  `nil` into 0, the validation then rejects the event, and nothing is written. That is
  also why the first example calls `email.to_s`.
- **Don't normalize.** `apply` never writes back to the payload, so the log would keep the
  raw value while the model gets the cleaned one, and searching the log for the value the
  model holds finds nothing. Normalize in `before_validation`
  (see [Side effects](#side-effects)).

Data that is neither applied nor needed to compute the change, such as request context or
an audit flag, belongs in [`metadata`](#metadata), not in `event_attributes`.

### Events without an aggregate

Omit `aggregate_class` to record a fact that doesn't change any model, such as an audit
entry or a failed attempt:

```ruby
class Customer
  module Events
    class CustomerLoginFailed < RailsMicroEventSourcing::Event
      event_attributes :email
    end
  end
end

Customer::Events::CustomerLoginFailed.create!(email: "jane@example.com")
```

To attach it to a record's history without changing the record, pass `eventable:`:

```ruby
Customer::Events::CustomerLoginFailed.create!(eventable: customer, email: customer.email)

customer.events  # => [..., #<Customer::Events::CustomerLoginFailed>]
```

Pass a *persisted* record. `belongs_to` autosaves an unsaved one, so the record would be
created with this fact as its first event and no creation event (on an
`enforce_events_only!` model it raises `ReadOnlyRecord` instead). `aggregate_id:` raises
`ArgumentError` here: with no `aggregate_class` there is nothing to resolve it against.

### Side effects

Keep validations and `apply` pure. Put side effects (emails, webhooks, external APIs) in
the controller after a successful save, or in an `after_commit` on the event:

```ruby
class CustomerCreated < RailsMicroEventSourcing::Event
  after_commit :send_welcome_email, on: :create

  private

  def send_welcome_email
    WelcomeMailer.with(email: email).deliver_later
  end
end
```

Callbacks that *change the event's data* go in `before_validation`. The model is built
and validated from the payload during validation, so the payload and `aggregate_id` are
fixed from then on:

```ruby
class CustomerCreated < RailsMicroEventSourcing::Event
  before_validation { self.email = email&.strip&.downcase }
end
```

The same change in `before_save` or `before_create` raises `ArgumentError`; otherwise the
log would store the edited value while the model kept the original.

### Metadata

Each event has a `metadata` JSON column. Set `CurrentRequest.metadata` and every event
created during that unit of work picks it up:

```ruby
class ApplicationController < ActionController::Base
  before_action do
    RailsMicroEventSourcing::CurrentRequest.metadata = {
      request_id: request.uuid,
      request_ip: request.ip,
      current_user_id: current_user&.id
    }
  end
end
```

`CurrentRequest` is `ActiveSupport::CurrentAttributes`, so it resets between requests and
jobs. A job does not inherit it from the request that enqueued it: set it in the job (in
an `around_perform`, say) if you want job events stamped.

Metadata passed to an event is stored as is, and `CurrentRequest` is *not* consulted.
Merge yourself if you want both:

```ruby
Customer::Events::CustomerCreated.create!(
  **attrs, metadata: { reason: "csv import" }
)                                       # => { "reason" => "csv import" }

Customer::Events::CustomerCreated.create!(
  **attrs, metadata: RailsMicroEventSourcing::CurrentRequest.metadata.to_h.merge(reason: "csv import")
)                                       # => { "request_id" => "…", "reason" => "csv import" }
                                        # (.to_h: metadata is nil outside a request)
```

`nil` and `{}` differ. `nil` (or nothing) falls back to `CurrentRequest`; `{}` stores an
empty hash and opts the event out of the request context, which is useful for a job you
don't want stamped with whatever request is in flight. An unset `CurrentRequest` stores
`NULL`, so `{}` in the column means "explicitly nothing" and `NULL` means "nothing was
set".

### Querying the audit log

```ruby
customer.events                                  # this aggregate's history, oldest first
customer.events.last.payload                     # the stored attributes
RailsMicroEventSourcing::Event.where(type: "Customer::Events::CustomerCreated")
```

Both are indexed: the migration ships an index on `type` and one on
`(eventable_type, eventable_id, created_at, id)`. Searching inside the payload, or a time
range across all aggregates, is not indexed and stays a sequential scan as the log grows:

```ruby
RailsMicroEventSourcing::Event.where("payload @> ?", { email: "jane@example.com" }.to_json)
RailsMicroEventSourcing::Event.where(created_at: 1.day.ago..)
```

Those indexes don't ship because each costs write throughput on every event, and most
apps only read an aggregate's own history. Add them if you run those queries:

```ruby
add_index :rails_micro_event_sourcing_events, :payload, using: :gin
add_index :rails_micro_event_sourcing_events, :created_at
```

## Backfilling existing records

When you adopt the gem on a table that already has rows, those records have no history.
`backfill!` seeds one genesis event per record: a snapshot of its current state, stamped
with the row's original `created_at`. It only appends the audit row. It doesn't apply
onto the record, so there is no `updated_at` bump and no validation.

```ruby
Customer.find_each do |customer|
  Customer::Events::CustomerCreated.backfill!(customer, metadata: { backfilled: true })
end
```

Run it *before* your app emits events for those existing records. `backfill!` skips a record
that already has any event, so a single update event, or a login failure linked with
`eventable:`, leaves that record without a genesis event for good: the log then never shows
the state it started from.

Each backfilled event:

- **stores a full snapshot** of the row in `payload`: every column, including
  `created_at`/`updated_at`, not just the declared `event_attributes`. It is read from the
  database, not from the object you pass, so unsaved changes on that object are not
  captured. Secret and encrypted columns are included in plaintext (see
  [Sensitive data in the log](#sensitive-data-in-the-log)); pass `payload:` to choose the
  columns yourself.
- **is backdated** to the record's `created_at`, so it sorts ahead of every later event.
- is **idempotent**: if the record already has *any* event (a previous backfill, a real
  creation event, anything), it returns `nil` and writes nothing. Re-run it as often as
  you like, even two runs at once: each backfill takes the same row lock an event takes,
  so the second run finds the first one's row. When it does write, it returns a truthy
  value but not the event (the row is inserted directly), so `if backfill!(…)` works;
  read the row back through `customer.events` if you need it.

Tag backfills (`metadata: { backfilled: true }`) so synthetic events stay distinguishable
from real ones. Pass metadata by hand: `backfill!` skips callbacks, so it never picks up
`CurrentRequest.metadata`. The snapshot and timestamp can be overridden:

```ruby
Customer::Events::CustomerCreated.backfill!(
  customer,
  payload: { first_name: customer.first_name, email: customer.email }, # custom snapshot
  created_at: customer.created_at,
  metadata: { backfilled: true }
)
```

A table with a `binary` column needs that override, because raw bytes can't be stored in the
payload; see [Binary data](#binary-data).

`backfill!` raises `ArgumentError`, writing nothing, when:

- the event class has no `aggregate_class`;
- the record isn't an instance of that class (a genesis row can't be taken back, and a
  wrong one would block the right backfill for good);
- the `aggregate_class` doesn't include `RailsMicroEventSourcing::Eventable`;
- the record isn't persisted;
- the model uses another database connection (see [Multiple databases](#multiple-databases));
- its key doesn't fit `eventable_id` (see [UUID primary keys](#uuid-primary-keys)).

Records hidden by a `default_scope` (discard, acts_as_paranoid) can be backfilled: pass
them in, e.g. from `Customer.unscoped.find_each`.

## Deleting an aggregate

A deletion is a fact worth recording, so the recommended way to remove a record is an
ordinary update event that sets a timestamp column you add to your table:

```ruby
class Customer
  module Events
    class CustomerDeleted < RailsMicroEventSourcing::Event
      aggregate_class Customer
      event_attributes :deleted_at
      validates :aggregate_id, presence: true
    end
  end
end

Customer::Events::CustomerDeleted.create!(aggregate_id: customer.id, deleted_at: Time.current)
```

The row and its history stay, and the deletion is in the log with its
[metadata](#metadata): who did it and when. Hiding deleted rows from queries is up to you,
e.g. a `where(deleted_at: nil)` scope.

If that scope is a `default_scope`, events can't reach deleted rows: an event finds its
record through the model's `default_scope`, so a hidden row counts as missing and `save`
returns `false` with "does not reference an existing record". To restore or fix a deleted
record, run the event inside `unscoped`:

```ruby
Customer.unscoped do
  Customer::Events::CustomerRestored.create!(aggregate_id: customer.id, deleted_at: nil)
end
```

The scoped lookup is deliberate. With a tenant scope such as
`default_scope { where(account_id: Current.account_id) }`, it is what stops an
`aggregate_id` from another tenant updating that tenant's record. Only wrap events in
`unscoped` where reaching hidden rows is what you mean.

On an `enforce_events_only!` model this is the *only* route: `destroy` raises
`ActiveRecord::ReadOnlyRecord` like any other direct write. `customer.delete` still goes
through, but leaves no event.

### Hard deletes

On a model without `enforce_events_only!`, `destroy` works as in plain Rails and never
touches the record's events. The `events` association has no `dependent:` option, so the
audit rows keep the `eventable_type`/`eventable_id` they were stored with:

```ruby
customer.destroy

event = RailsMicroEventSourcing::Event.find_by(eventable_type: "Customer", eventable_id: customer.id)
event.eventable     # => nil — the record is gone
event.aggregate_id  # => the id it had, so its history is still queryable
```

There is no foreign key on the events table, so nothing blocks the delete, and the
[insert-only grant](#what-the-guard-does-and-doesnt-cover) keeps working: the gem never
issues an `UPDATE` or `DELETE` against the log.

## Renaming or removing an event class

Each event row stores its class name in `type`, and loading the row turns the name back
into the class. Rename an event class, move it to another namespace or delete it, and
every row written under the old name raises `ActiveRecord::SubclassNotFound` when loaded.
One such row breaks `customer.events` for that record's whole history. Writes keep
working, so it usually surfaces later, on an audit page.

The rows can't be fixed in place: the log is append-only, and the
[insert-only grant](#what-the-guard-does-and-doesnt-cover) refuses an `UPDATE` of `type`.
Keep the old name loadable instead. To rename, keep the old name as an empty subclass of
the new one; it inherits `aggregate_class` and `event_attributes`, so old rows load with
their readers intact:

```ruby
class Customer
  module Events
    class CustomerRegistered < RailsMicroEventSourcing::Event
      aggregate_class Customer
      event_attributes :first_name, :last_name, :email
    end

    # Rows written before the rename. Do not delete.
    class CustomerSignedUp < CustomerRegistered; end
  end
end
```

Put each class in its own file as usual (`customer_signed_up.rb` here) so autoloading finds
it. To retire an event type, stop emitting it but keep its class.

With lazy loading (development, and tests without eager loading), Rails only knows the
subclasses it has loaded. Until the old class is loaded, `CustomerRegistered.where(…)`
leaves out rows stored under the old name; `customer.events` doesn't filter by type, so
it is unaffected.

## Removing the gem

State lives in your own columns, so removal is clean: drop the `include`, delete your event
classes and drop the events table. Your models keep working as plain ActiveRecord. Delete
the classes only together with the table: while the log is kept, every class with rows in
it must stay (see [Renaming or removing an event class](#renaming-or-removing-an-event-class)).

## Things to know

### What the guard does and doesn't cover

`enforce_events_only!` guards against accidental writes through ordinary ActiveRecord
calls; it is not a security boundary. It works through `readonly?`, so it stops:

- `create` / `create!` / `save` / `update` / `update!`
- `update_attribute` / `update_column` / `update_columns` / `toggle!` / `touch`
- `destroy` / `destroy!` / `destroy_all` / `destroy_by`

Anything that doesn't consult `readonly?` is not covered:

- relation-level SQL (`update_all`, `insert_all`, `upsert_all`, `delete_all`, `delete_by`,
  `touch_all`): a data migration doing `Customer.where(…).update_all(…)` rewrites state
  with no event and no error
- counter updates (`increment!`, `decrement!`, `update_counters`, counter caches)
- `customer.delete`
- another model class mapped to the same table
- raw SQL

`enable_write_access!` lifts the guard on one record, for data repairs. Writes through it
leave no event.

One ordinary pattern stops working: a child with `belongs_to :customer, touch: true`.
Rails touches the parent when the child's transaction commits, the touch is refused, and
the child is not saved. Remove `touch: true` from associations that point at an enforced
model. To remove an enforced record, see [Deleting an aggregate](#deleting-an-aggregate).

The gem deliberately doesn't chase the rest: every way Ruby can reach a table means
fighting ActiveRecord, and it still wouldn't stop a `psql` session. For a real guarantee,
use the database. The events table is insert-only by design, so grants can say exactly that:

```sql
GRANT INSERT, SELECT ON rails_micro_event_sourcing_events TO your_app_role;
GRANT USAGE ON SEQUENCE rails_micro_event_sourcing_events_id_seq TO your_app_role;
-- no UPDATE, no DELETE: the audit log is append-only at the database level
```

This only restricts a role that doesn't own the table. PostgreSQL gives the owner every
privilege, and the owner is whichever role ran the migration, so run migrations as a
different role from the one your app connects with. If the app role already holds wider
privileges on the table, `REVOKE` them first.

Your own tables get no equivalent, because the gem has to `UPDATE` them when applying an
event.

### Sensitive data in the log

The payload holds the same values as your model, in plaintext: whatever an event carries,
and for a [backfill](#backfilling-existing-records) every column, including password
digests, tokens and the *decrypted* values of `encrypts` columns. Encrypting a model column
does not encrypt its copies in the log.

Treat the events table as at least as sensitive as your most sensitive model. It is also
harder to clean: under the [insert-only grant](#what-the-guard-does-and-doesnt-cover) its
rows can't be deleted, so a request to erase personal data can't be met for values already
in payloads. Keep anything you may have to erase out of `event_attributes`.

Rails' `filter_attributes` (fed by `filter_parameters`) filters by column name, so `:ssn`
in the list hides it in `person.inspect` but not inside `event.inspect`, where it sits in
the `payload` column. To keep payloads out of logs and error reports, filter that column
on the event class:

```ruby
# config/initializers/rails_micro_event_sourcing.rb
Rails.application.config.to_prepare do
  RailsMicroEventSourcing::Event.filter_attributes += [:payload]
end
```

`event.payload` still returns the data; only `inspect` hides it. Don't add `:payload` to
`filter_parameters` instead: that also filters every request parameter whose name contains
"payload".

### Concurrency

Updates to the same aggregate are serialized with `SELECT ... FOR UPDATE` while the event
is created, so concurrent writers to one aggregate are applied in order.

`customer.events` lists events by `created_at`, which comes from the clock of the app
server that wrote each event, not from the database. With several servers, two writes to
one record that land closer together than the servers' clocks differ can be listed in the
wrong order: the row holds the later write while the log shows it first, and
`customer.events.last` returns the earlier one. NTP-synced servers usually differ by
milliseconds, so this takes writes to one record almost at the same moment.

For the exact order, sort by `id`:

```ruby
customer.events.reorder(:id)
```

The id is assigned under the same row lock, so it follows the order in which the record
was actually changed. This holds for events that change the record; facts attached with
`eventable:` don't take the lock, so their place is only as good as their insert time.
Sorted by `id`, a [backfilled](#backfilling-existing-records) genesis event can also land
after a fact written while the backfill ran; the default order leads with `created_at`,
backdated on a backfill, to keep it first.

### Multiple databases

An event and the model it changes are saved in one transaction, so they must share a
database connection. The events table uses your app's primary one. If a model connects
elsewhere, through `connects_to` on its base class, an event with that `aggregate_class`
raises `ArgumentError` and writes nothing: the model would otherwise be saved on its own,
and an event that failed afterwards would leave a change with no record of it.

`connects_to` on your `ApplicationRecord` (for read replicas, say) is fine: that *is* the
primary connection. So are facts linked with `eventable:`, which write only the event.

### Binary data

The payload is JSON, which can't hold raw bytes. An event carrying an image or other binary
value, or a [backfill](#backfilling-existing-records) of a row that has one, raises (usually
`JSON::GeneratorError`) and writes nothing. It depends on the value, not the column: empty
columns and plain text pass, so a backfill can work on one database and stop at a single
row on another. Leave the column out of the snapshot:

```ruby
Document::Events::DocumentCreated.backfill!(document, payload: document.attributes.except("data"))
```

An event that has to carry bytes can take them Base64-encoded and decode them in
[`apply`](#custom-apply). They stay in the log for good, so for anything large, record a
checksum or a storage key instead.

### Event attribute names

Don't name an event attribute after a column of the events table (`metadata`, `payload`,
`type`, `created_at`). `event_attributes :metadata` defines a `metadata` reader that
returns the *payload* value while the column keeps being stamped as usual: two live values,
no error.

Names the event itself depends on raise `ArgumentError` when the class loads: `id`,
`apply`, `aggregate`, `aggregate_id`, `eventable`, and ActiveRecord's own methods, such as
`errors`, `changes` or `transaction`. To choose the new record's id yourself, carry it under
another name and set it in [`apply`](#custom-apply):

```ruby
event_attributes :customer_id, :first_name

def apply(customer)
  customer.id = customer_id
  customer.first_name = first_name
end
```

## License

[MIT](MIT-LICENSE).
