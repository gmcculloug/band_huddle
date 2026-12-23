require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile sync deletions', type: :request do
  def fetch_delta(actor: user, band_id: band.id, since: 5.minutes.ago.iso8601)
    get '/api/mobile/sync/delta', { band_id: band_id, since: since }, jwt_headers(actor)
    JSON.parse(last_response.body)['data']
  end

  let(:user) { create(:user) }
  let(:other_owner) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let!(:other_band) { create(:band, owner: other_owner) }
  let(:auth_headers) { jwt_headers(user) }

  describe 'gigs' do
    let!(:gig) { create(:gig, band: band, name: 'Doomed Gig', performance_date: Date.current + 7) }

    it 'propagates a web-side gig delete as a tombstone' do
      login_as(user, band)
      delete "/gigs/#{gig.id}"

      expect(last_response.status).to eq(302)

      data = fetch_delta
      expect(data['deletions']).to include(
        hash_including('resource_type' => 'gig', 'resource_id' => gig.id)
      )
      expect(data['changes']['gigs'].map { |g| g['id'] }).not_to include(gig.id)
    end

    it 'propagates a mobile-side gig delete as a tombstone' do
      delete "/api/mobile/gigs/#{gig.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = fetch_delta
      expect(data['deletions']).to include(
        hash_including('resource_type' => 'gig', 'resource_id' => gig.id)
      )
    end
  end

  describe 'songs' do
    let!(:song) { create(:song, title: 'Doomed Song') }

    before do
      band.songs << song
      other_band.songs << song
    end

    it 'tombstones every band sharing the song on archive, and clears them on unarchive' do
      song.archive!

      data = fetch_delta
      expect(data['deletions']).to include(
        hash_including('resource_type' => 'song', 'resource_id' => song.id)
      )
      expect(data['changes']['songs'].map { |s| s['id'] }).not_to include(song.id)

      other_data = fetch_delta(actor: other_owner, band_id: other_band.id)
      expect(other_data['deletions']).to include(
        hash_including('resource_type' => 'song', 'resource_id' => song.id)
      )

      song.unarchive!

      data = fetch_delta
      expect(data['deletions']).to be_empty
      expect(data['changes']['songs'].map { |s| s['id'] }).to include(song.id)
    end

    it 'tombstones every sharing band on a web-side hard delete' do
      login_as(user, band)
      delete "/songs/#{song.id}"

      expect(last_response.status).to eq(302)

      expect(fetch_delta['deletions']).to include(
        hash_including('resource_type' => 'song', 'resource_id' => song.id)
      )
      expect(fetch_delta(actor: other_owner, band_id: other_band.id)['deletions']).to include(
        hash_including('resource_type' => 'song', 'resource_id' => song.id)
      )
    end

    it 'does not tombstone a song for a band that never had it' do
      foreign_song = create(:song, title: 'Their Song')
      other_band.songs << foreign_song
      foreign_song.archive!

      expect(fetch_delta['deletions']).to be_empty
    end
  end

  describe 'venues' do
    let!(:venue) { create(:venue, band: band) }

    it 'tombstones on archive, clears on unarchive' do
      venue.archive!

      data = fetch_delta
      expect(data['deletions']).to include(
        hash_including('resource_type' => 'venue', 'resource_id' => venue.id)
      )
      expect(data['changes']['venues'].map { |v| v['id'] }).not_to include(venue.id)

      venue.unarchive!

      data = fetch_delta
      expect(data['deletions']).to be_empty
      expect(data['changes']['venues'].map { |v| v['id'] }).to include(venue.id)
    end

    it 'tombstones on a web-side hard delete' do
      login_as(user, band)
      delete "/venues/#{venue.id}"

      expect(last_response.status).to eq(302)
      expect(fetch_delta['deletions']).to include(
        hash_including('resource_type' => 'venue', 'resource_id' => venue.id)
      )
    end
  end

  describe 'band scoping' do
    it 'keeps tombstones inside the requesting band' do
      their_venue = create(:venue, band: other_band)
      their_venue.destroy

      expect(fetch_delta['deletions']).to be_empty
    end
  end

  describe 'full_sync_required' do
    it 'is true when since predates the retention window, false otherwise' do
      expect(fetch_delta(since: 31.days.ago.iso8601)['full_sync_required']).to be true
      expect(fetch_delta(since: 1.hour.ago.iso8601)['full_sync_required']).to be false
    end
  end

  # ======================================================================
  # Truncation signaling (issue #38): each changes section is capped and
  # the response must tell the client when it was truncated so it takes
  # the purge + full resync path instead of advancing its anchor past
  # stranded records.
  # ======================================================================
  describe 'change caps and truncation' do
    it 'flags truncated + full_sync_required when songs exceed the cap' do
      create_list(:song, 101).each { |song| SongBand.create!(song: song, band: band) }

      data = fetch_delta

      expect(data['changes']['songs'].length).to eq(100)
      expect(data['truncated']).to be true
      expect(data['full_sync_required']).to be true
    end

    it 'flags truncated when gigs exceed the cap' do
      create_list(:gig, 101, band: band, performance_date: Date.current + 7)

      data = fetch_delta

      expect(data['changes']['gigs'].length).to eq(100)
      expect(data['truncated']).to be true
      expect(data['full_sync_required']).to be true
    end

    it 'flags truncated when venues exceed the cap' do
      create_list(:venue, 51, band: band)

      data = fetch_delta

      expect(data['changes']['venues'].length).to eq(50)
      expect(data['truncated']).to be true
      expect(data['full_sync_required']).to be true
    end

    it 'flags truncated when practices exceed the cap' do
      101.times do |i|
        create(:practice, band: band, created_by_user: user,
                          start_date: Date.current + i.days, end_date: Date.current + i.days)
      end

      data = fetch_delta

      expect(data['changes']['practices'].length).to eq(100)
      expect(data['truncated']).to be true
      expect(data['full_sync_required']).to be true
    end

    it 'does not flag truncation at exactly the cap' do
      create_list(:song, 100).each { |song| SongBand.create!(song: song, band: band) }

      data = fetch_delta

      expect(data['changes']['songs'].length).to eq(100)
      expect(data['truncated']).to be false
      expect(data['full_sync_required']).to be false
    end

    it 'never mixes truncation into the tombstone-floor signal' do
      # Old since: resync is required for tombstone reasons, but nothing
      # is truncated — the two causes stay distinguishable on the wire.
      data = fetch_delta(since: 31.days.ago.iso8601)

      expect(data['full_sync_required']).to be true
      expect(data['truncated']).to be false
    end
  end

  describe 'manifest' do
    it 'exposes pending deletion counts and active-only song/venue counts' do
      doomed_gig = create(:gig, band: band, performance_date: Date.current + 7)
      doomed_song = create(:song, title: 'Counted Out')
      band.songs << doomed_song
      create(:venue, band: band)
      doomed_gig.destroy
      doomed_song.archive!

      get '/api/mobile/sync/manifest', { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      counts = JSON.parse(last_response.body)['data']['counts']
      expect(counts['pending_deletions']).to eq(2)
      expect(counts['songs']).to eq(0)
      expect(counts['venues']).to eq(1)
      expect(counts['gigs']).to eq(0)
    end
  end

  describe 'pruning' do
    it 'drops tombstones past the retention window when the sweep fires' do
      allow(SyncDeletion).to receive(:rand).and_return(0.0)

      SyncDeletion.record!(band_id: band.id, resource_type: 'gig',
                           resource_id: 998, deleted_at: 31.days.ago)
      SyncDeletion.record!(band_id: band.id, resource_type: 'gig',
                           resource_id: 999, deleted_at: 1.hour.ago)

      expect(SyncDeletion.where(band_id: band.id).count).to eq(1)
      expect(SyncDeletion.where(band_id: band.id).first.resource_id).to eq(999)
    end
  end
end
