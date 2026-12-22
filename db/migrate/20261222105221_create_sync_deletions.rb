class CreateSyncDeletions < ActiveRecord::Migration[7.0]
  def change
    # Tombstones for the mobile delta-sync feed
    # (docs/api-contracts-guidelines.md section 7). resource_id carries no
    # foreign key on purpose: the referenced row is already gone (hard
    # delete) or archived, and a FK would cascade the tombstone away.
    create_table :sync_deletions do |t|
      t.references :band, null: false, foreign_key: true
      t.string :resource_type, null: false
      t.bigint :resource_id, null: false
      t.datetime :deleted_at, null: false

      t.timestamps
    end
    add_index :sync_deletions, [:band_id, :deleted_at]
  end
end
