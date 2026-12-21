# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_06_05_000000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "accounts", force: :cascade do |t|
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "customers", force: :cascade do |t|
    t.string "first_name", null: false
    t.string "last_name", null: false
    t.string "email", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_customers_on_email", unique: true
  end

  create_table "rails_micro_event_sourcing_events", force: :cascade do |t|
    t.string "type", null: false
    t.string "eventable_type"
    t.bigint "eventable_id"
    t.jsonb "payload", default: {}, null: false
    t.jsonb "metadata"
    t.datetime "created_at", null: false
    t.index ["eventable_type", "eventable_id", "created_at", "id"], name: "index_rmes_events_on_eventable_and_created_at"
    t.index ["type"], name: "index_rails_micro_event_sourcing_events_on_type"
  end
end
