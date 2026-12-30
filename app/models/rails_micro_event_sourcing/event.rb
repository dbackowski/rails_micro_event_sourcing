# frozen_string_literal: true

module RailsMicroEventSourcing
  class Event < ApplicationRecord
    # Names event_attributes must refuse that dangerous_attribute_method? misses:
    # Rails allows `id` as a column, and the rest are this class's own API.
    RESERVED_ATTRIBUTE_NAMES = %w[id apply aggregate aggregate_id eventable].freeze

    belongs_to :eventable, polymorphic: true, optional: true
    alias aggregate eventable

    # Not `on: :create`: `save(context: :import)` replaces that context, and the
    # aggregate would then be saved unvalidated.
    before_validation :reset_aggregate_record, if: :new_record?
    validate :aggregate_must_be_valid, if: -> { new_record? && aggregate_class }
    before_create :capture_metadata
    before_create :apply_to_aggregate, if: :aggregate_class
    before_create :ensure_eventable_id_intact

    class << self
      def aggregate_class(klass = nil)
        return @aggregate_class = klass if klass
        return @aggregate_class if defined?(@aggregate_class) && @aggregate_class

        superclass.respond_to?(:aggregate_class) ? superclass.aggregate_class : nil
      end

      def event_attributes(*names)
        names.each do |name|
          key = name.to_s
          ensure_attribute_name_free!(key)
          define_method(name) { (self[:payload] || {})[key] }
          define_method("#{name}=") { |value| self[:payload] = (self[:payload] || {}).merge(key => value) }
        end
        own_event_attribute_names.concat(names.map(&:to_s))
      end

      def event_attribute_names
        inherited = superclass.respond_to?(:event_attribute_names) ? superclass.event_attribute_names : []
        (inherited + own_event_attribute_names).uniq
      end

      def backfill!(aggregate, payload: nil, created_at: nil, metadata: nil)
        ensure_backfillable!(aggregate)
        ensure_shared_connection!
        ensure_eventable_id_fits!(aggregate, type_for_attribute('eventable_id').cast(aggregate.id))

        # The row lock an event takes, so overlapping backfills — and events —
        # go in turn and the second sees the first's row. The snapshot is read
        # under it from the database, not from the caller's object; unscoped,
        # so a default_scope does not hide the record being backfilled.
        transaction do
          current = aggregate.class.unscoped.lock.find(aggregate.id)
          next nil if Event.exists?(eventable: current)

          insert_genesis(current, payload:, created_at:, metadata:)
        end
      end

      # eventable_id is a bigint unless the host's migration says otherwise, and
      # a UUID cast into one is cut to its leading digits: the event would point
      # at nothing, or at another record's history. Array: a composite key is
      # linked by its `id` member.
      def ensure_eventable_id_fits!(record, stored) # :nodoc:
        return if Array(record.id).map(&:to_s).include?(stored.to_s)

        raise ArgumentError,
              "#{record.class} id #{record.id.inspect} does not fit #{table_name}.eventable_id, which would " \
              "store #{stored.inspect} — change the column's type to :uuid, or to :string if your models mix key types."
      end

      # One transaction and one row lock cannot span two connections: the
      # aggregate would commit on its own, even when the event then fails.
      def ensure_shared_connection! # :nodoc:
        return if aggregate_class.connection_pool == connection_pool

        raise ArgumentError,
              "#{aggregate_class} and #{name} use different database connections, so they cannot be saved in " \
              'one transaction — the events table must share the connection of the models its events change.'
      end

      private

      # The generated accessors would replace the event's own methods: with
      # `:id`, event.id returned the payload value instead of the row's id.
      def ensure_attribute_name_free!(key)
        return unless RESERVED_ATTRIBUTE_NAMES.include?(key) || dangerous_attribute_method?(key)

        raise ArgumentError,
              "#{name} cannot declare `event_attributes :#{key}` — the event itself already uses ##{key}. " \
              'Pick another name and override `apply` to set it on the aggregate.'
      end

      def ensure_backfillable!(aggregate)
        raise ArgumentError, "#{name} has no aggregate_class" unless aggregate_class
        unless aggregate.is_a?(aggregate_class)
          raise ArgumentError, "#{name} backfills #{aggregate_class}, not #{aggregate.class}"
        end
        unless aggregate_class.include?(Eventable)
          raise ArgumentError, "#{aggregate_class} does not include RailsMicroEventSourcing::Eventable"
        end
        raise ArgumentError, "#{aggregate.class} must be persisted to be backfilled" unless aggregate.persisted?
      end

      def insert_genesis(aggregate, payload:, created_at:, metadata:)
        insert!( # rubocop:disable Rails/SkipsModelValidations
          {
            type: name,
            eventable_type: aggregate.class.polymorphic_name,
            eventable_id: aggregate.id,
            payload: payload || aggregate.attributes,
            metadata: metadata,
            created_at: created_at || aggregate[:created_at] || Time.current
          },
          returning: false
        )
      end

      def own_event_attribute_names
        @own_event_attribute_names ||= []
      end
    end

    # An aggregate-less event has nothing to resolve an id against, so a value
    # here would be dropped silently. Raise at assignment, where the caller's
    # intent is still visible, and point at what they almost certainly meant.
    def aggregate_id=(value)
      if value.present? && !aggregate_class
        raise ArgumentError,
              "#{self.class} has no aggregate_class, so aggregate_id would be dropped — " \
              'pass eventable: record to link the event without changing it.'
      end

      @aggregate_id = value
    end

    def aggregate_id
      self[:eventable_id] || @aggregate_id
    end

    # The log is append-only: an event is writable while being created and
    # immutable the moment it lands. Deriving that from `persisted?` keeps it
    # true on paths that skip validation, e.g. `save(validate: false)`.
    def readonly?
      super || persisted?
    end

    # The aggregate lives for one save and no longer. One left over from an
    # earlier `valid?` or a failed save was built from the inputs of that
    # moment and read under a lock since released; `save(validate: false)`
    # never re-validates, so nothing else would clear it. Not a callback: none
    # runs before validation on a save that skips validation.
    def save(...) # rubocop:disable Rails/ActiveRecordOverride
      ensure_typed!
      reset_aggregate_record
      super
    end

    def save!(...)
      ensure_typed!
      reset_aggregate_record
      super
    end

    def apply(aggregate)
      self.class.event_attribute_names.each do |key|
        next unless self[:payload]&.key?(key)

        unless aggregate.respond_to?("#{key}=")
          raise ArgumentError,
                "#{self.class} declares `event_attributes :#{key}` but its aggregate " \
                "#{aggregate.class} has no ##{key}= setter — check the attribute name " \
                'matches a column.'
        end

        aggregate.public_send("#{key}=", self[:payload][key])
      end
    end

    private

    def aggregate_class
      self.class.aggregate_class
    end

    # Rails fills `type` for subclasses only, so the base class (or building
    # through `events` without `type:`) has none, and the NOT NULL column
    # rejected it with a bare database error. Say what was meant instead.
    def ensure_typed!
      return if self[:type].present?

      raise ArgumentError,
            "#{self.class} is the base class and records no event — create a subclass, " \
            'or pass type: when building through `events`.'
    end

    def capture_metadata
      self[:metadata] ||= CurrentRequest.metadata.presence
    end

    # Only a missing aggregate is a validation error. The rescue also covers
    # `apply` and the aggregate's own validations, whose failed lookups are
    # bugs: re-raised with their own message, not blamed on aggregate_id.
    # `exists?` gets a hash because it runs a bare array as SQL conditions, and
    # aggregate_id may come straight from request params.
    def aggregate_must_be_valid
      errors.merge!(aggregate_record.errors) unless aggregate_record.valid?
    rescue ActiveRecord::RecordNotFound
      raise if @aggregate_id.blank? || aggregate_class.exists?(aggregate_class.primary_key => @aggregate_id)

      errors.add(:aggregate_id, 'does not reference an existing record')
    end

    def apply_to_aggregate
      ensure_aggregate_is_eventable!
      ensure_aggregate_inputs_unchanged!
      opened = aggregate_record.tap(&:enable_write_access!)
      # aggregate_must_be_valid already validated this exact object, in this
      # transaction, under this lock — validating again only re-runs the
      # aggregate's validation callbacks, which need not be idempotent.
      opened.save!(validate: false)
      self.eventable = opened
    ensure
      # Closed even when the save raises: the aggregate's after_rollback still
      # runs on this object, after the transaction, and must not write past the
      # guard. Only what was opened — after an earlier raise `opened` is nil.
      opened&.disable_write_access!
    end

    # `target` is the record as linked — by apply_to_aggregate, eventable: or
    # `events` — and unlike `eventable` never loads one by the stored id. Stale
    # means eventable_id was reassigned since, so it is not what gets stored.
    def ensure_eventable_id_intact
      link = association(:eventable)
      return if link.target.nil? || link.stale_target?

      self.class.ensure_eventable_id_fits!(link.target, self[:eventable_id])
    end

    def ensure_aggregate_is_eventable!
      return if aggregate_class.include?(Eventable)

      raise ArgumentError,
            "#{self.class} declares `aggregate_class #{aggregate_class}` but " \
            "#{aggregate_class} does not include RailsMicroEventSourcing::Eventable — " \
            'add the include so the aggregate gets its `events` association and write guard.'
    end

    # The aggregate was built and validated from the payload as it stood during
    # validation. A before_save/before_create on the event that edits it
    # afterwards would store one value in the log and another on the record.
    # Rebuilding here instead would save an aggregate that never ran its own
    # validations or before_validation callbacks, so fail and say where to move it.
    def ensure_aggregate_inputs_unchanged!
      return if @aggregate_record.nil? || @aggregate_inputs == aggregate_inputs

      raise ArgumentError,
            "#{self.class} changed its payload or aggregate_id after validation, so the " \
            "#{aggregate_class} was validated with different values than the event stores — " \
            'make the change in before_validation instead of before_save/before_create.'
    end

    # A rollback leaves the link apply_to_aggregate set on an event that is new
    # again, and find_or_build_aggregate would refuse it as the caller's. Only
    # the gem's own is dropped: the target is the very object it built.
    def reset_aggregate_record
      own_link = @aggregate_record && association(:eventable).target.equal?(@aggregate_record)
      self.eventable = nil if new_record? && own_link
      @aggregate_record = nil
    end

    def aggregate_record
      @aggregate_record ||= begin
        @aggregate_inputs = aggregate_inputs
        find_or_build_aggregate.tap { |record| apply(record) }
      end
    end

    def aggregate_inputs
      [@aggregate_id, self[:payload].deep_dup]
    end

    # The lookup reads only aggregate_id, and apply_to_aggregate overwrites
    # eventable afterwards — so an eventable set by the caller (eventable:,
    # or building through `events`) would be silently replaced by a freshly
    # built record. Every such path sets eventable_type or, given raw,
    # eventable_id before save; the documented aggregate_id path sets neither.
    def find_or_build_aggregate
      self.class.ensure_shared_connection!
      if self[:eventable_type].present? || self[:eventable_id].present?
        raise ArgumentError,
              "#{self.class} finds its #{aggregate_class} by aggregate_id: — " \
              'eventable:, eventable_id: and building through `events` are for aggregate-less events.'
      end

      return aggregate_class.new if @aggregate_id.blank?

      aggregate_class.lock.find(@aggregate_id)
    end
  end
end
