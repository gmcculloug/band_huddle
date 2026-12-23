# Tombstones for the mobile delta-sync feed (docs/api-contracts-guidelines.md
# section 7). When a gig is destroyed, or a song/venue is archived or destroyed,
# a tombstone records the (band, resource) death so replicating clients can
# purge their local copy. The delta endpoint drains them via its `deletions`
# array; unarchiving removes them (the record re-enters via `changes`).
#
# resource_id intentionally carries no foreign key — the referenced row is
# already gone (hard delete) or archived, and a FK would cascade the tombstone
# away. Tombstones older than RETENTION are pruned; delta responses set
# full_sync_required: true for clients whose `since` predates that window,
# because pruned tombstones can no longer be delivered.
class SyncDeletion < ActiveRecord::Base
  RETENTION = 30.days
  RESOURCE_TYPES = %w[gig song venue practice].freeze

  belongs_to :band

  validates :resource_type, inclusion: { in: RESOURCE_TYPES }
  validates :resource_id, presence: true, numericality: { only_integer: true, greater_than: 0 }

  # Record one tombstone per (band, resource). Replaces any existing row so
  # archive/unarchive/archive cycles don't produce duplicate deletions.
  def self.record!(band_id:, resource_type:, resource_id:, deleted_at: Time.current)
    return if band_id.blank?

    clear_tombstones!(band_id: band_id, resource_type: resource_type, resource_id: resource_id)
    create!(band_id: band_id, resource_type: resource_type.to_s,
            resource_id: resource_id, deleted_at: deleted_at)
    prune_stale_rows!
  end

  # A resurrected record (unarchive) pulls its tombstones. band_id nil clears
  # every band's tombstone for the resource — song archive is global, and the
  # tombstones mirror that quirk (see Song#archive!).
  def self.clear_tombstones!(band_id: nil, resource_type:, resource_id:)
    scope = where(resource_type: resource_type.to_s, resource_id: resource_id)
    scope = scope.where(band_id: band_id) if band_id
    scope.delete_all
  end

  def self.for_band_since(band, since)
    where(band_id: band.id).where(deleted_at: since..).order(:deleted_at)
  end

  def self.pending_count(band)
    where(band_id: band.id).count
  end

  # Clients whose `since` predates the retention floor may have missed
  # tombstones that were already pruned; they must do a full resync instead.
  def self.retention_floor
    RETENTION.ago
  end

  # Tombstones are low-volume; a probabilistic sweep keeps the table bounded
  # without a background job (mirrors LoginAttempt.prune_stale_rows!).
  def self.prune_stale_rows!
    where(deleted_at: ...RETENTION.ago).delete_all if rand < 0.05
  end
end
