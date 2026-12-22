class Venue < ActiveRecord::Base
  include Archivable
  include HttpUrlValidation
  include StripsWhitespace
  validates_http_url :website, :map_url
  belongs_to :band, optional: true
  has_many :gigs

  validates :name, presence: true
  validates :location, presence: true
  validates :contact_name, presence: true
  validates :phone_number, presence: true

  # Delta-sync tombstones (docs/api-contracts-guidelines.md section 7).
  # Venues belong to a single band, so archive and destroy each write one
  # tombstone; unarchive clears it.
  def archive!
    super
    SyncDeletion.record!(band_id: band_id, resource_type: 'venue', resource_id: id) if band_id
  end

  def unarchive!
    super
    SyncDeletion.clear_tombstones!(resource_type: 'venue', resource_id: id)
  end

  after_destroy :record_sync_tombstone

  private

  def record_sync_tombstone
    SyncDeletion.record!(band_id: band_id, resource_type: 'venue', resource_id: id) if band_id
  end
end
