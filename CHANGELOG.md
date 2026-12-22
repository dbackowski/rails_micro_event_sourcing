# Changelog

## 1.0.0 (unreleased)

Initial release.

- One ActiveRecord class per event: it validates itself and, on create, applies its
  payload to the aggregate and stores the audit row in one transaction.
- `Eventable` adds `events` to a model; `enforce_events_only!` makes events the only
  way to change it.
- `backfill!` seeds a genesis event for records that predate the gem.
- Metadata from `RailsMicroEventSourcing::CurrentRequest` is stamped on every event.
