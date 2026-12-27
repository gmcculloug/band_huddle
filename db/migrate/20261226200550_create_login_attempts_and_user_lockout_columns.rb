# Reconciles drift introduced in 27a3e5d: that commit's `rake db:migrate`
# regenerated db/schema.rb from a local database that already contained the
# login_attempts table and the users lockout columns (leftovers of an
# abandoned hard-lockout experiment), sweeping them into the committed schema
# with no migration ever creating them.
#
# Dev and test databases are schema-loaded from db/schema.rb, so they have
# this structure. Production migrates instead (docker-compose db-migrate
# service), so it never got it -- which surfaced as PG::UndefinedTable on
# POST /login once the LoginAttempt model shipped (b46dfd1).
#
# Everything is guarded so this is a no-op on databases that already match
# db/schema.rb, and creates the missing structure on production.
class CreateLoginAttemptsAndUserLockoutColumns < ActiveRecord::Migration[7.0]
  def change
    unless table_exists?(:login_attempts)
      # Column order mirrors the schema-loaded dump (alphabetical) so the
      # migration-built table is byte-identical in a regenerated schema.rb.
      create_table :login_attempts do |t|
        t.datetime :attempted_at, precision: nil, default: -> { "CURRENT_TIMESTAMP" }, null: false
        t.datetime :created_at, null: false
        t.string :ip_address
        t.boolean :successful, default: false
        t.datetime :updated_at, null: false
        t.text :user_agent
        t.string :username, null: false
      end

      add_index :login_attempts, :attempted_at
      add_index :login_attempts, [:ip_address, :attempted_at]
      add_index :login_attempts, [:username, :attempted_at]
    end

    unless column_exists?(:users, :failed_attempts_count)
      add_column :users, :failed_attempts_count, :integer, default: 0, null: false
    end
    unless column_exists?(:users, :last_failed_attempt_at)
      add_column :users, :last_failed_attempt_at, :datetime, precision: nil
    end
    unless column_exists?(:users, :locked_at)
      add_column :users, :locked_at, :datetime, precision: nil
    end

    add_index :users, :locked_at unless index_exists?(:users, :locked_at)
    add_index :users, [:username, :locked_at] unless index_exists?(:users, [:username, :locked_at])
  end
end
