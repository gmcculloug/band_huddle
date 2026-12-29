require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API CRUD', type: :request do
  describe 'gigs' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let!(:other_band) { create(:band) }
    let!(:gig) do
      create(:gig, band: band, name: 'Release Party',
                   performance_date: Date.new(2026, 8, 15))
    end
    let!(:foreign_gig) { create(:gig, band: other_band, name: 'Their gig') }
    let(:auth_headers) { jwt_headers(user) }

    it 'returns gig detail with sets and venue' do
      song = create(:song, title: 'Detail Song')
      band.songs << song
      create(:gig_song, gig: gig, song: song, set_number: 1, position: 1)

      get "/api/mobile/gigs/#{gig.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['name']).to eq('Release Party')
      expect(data['performance_date']).to eq('2026-08-15')
      expect(data['venue']['id']).to eq(gig.venue_id)
      expect(data['sets']['1']['songs'].first['title']).to eq('Detail Song')
      expect(data['total_songs']).to eq(1)
    end

    it "404s on another band's gig" do
      get "/api/mobile/gigs/#{foreign_gig.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig not found')
    end

    it 'updates a gig' do
      put_json "/api/mobile/gigs/#{gig.id}", { name: 'Renamed Gig', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(gig.reload.name).to eq('Renamed Gig')
      expect(JSON.parse(last_response.body)['data']['name']).to eq('Renamed Gig')
    end

    it "404s when updating another band's gig" do
      put_json "/api/mobile/gigs/#{foreign_gig.id}", { name: 'Hijack', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(foreign_gig.reload.name).to eq('Their gig')
    end

    it 'deletes a gig' do
      delete "/api/mobile/gigs/#{gig.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(Gig.exists?(gig.id)).to be false
    end

    it "404s when deleting another band's gig" do
      delete "/api/mobile/gigs/#{foreign_gig.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(Gig.exists?(foreign_gig.id)).to be true
    end

    it 'returns 422 with validation errors for an invalid gig' do
      post_json '/api/mobile/gigs', { name: 'No Date Gig', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include("Performance date can't be blank")
    end
  end

  describe 'gig mode' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let!(:other_band) { create(:band) }
    let!(:gig) do
      create(:gig, band: band, name: 'Gig Mode Gig',
                   performance_date: Date.new(2026, 8, 15),
                   start_time: Time.utc(2026, 8, 15, 23, 30))
    end
    let!(:foreign_gig) { create(:gig, band: other_band, name: 'Their gig') }
    let!(:song) { create(:song, title: 'Practice Song', key: 'E', tempo: 120, duration: '3:30') }
    let(:auth_headers) { jwt_headers(user) }

    before do
      band.songs << song
      create(:gig_song, gig: gig, song: song, set_number: 1, position: 1)
    end

    it 'returns gig mode data with practice states and display helpers' do
      get "/api/mobile/gigs/#{gig.id}/gig_mode", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['name']).to eq('Gig Mode Gig')
      expect(data['start_time_utc']).to eq('2026-08-15T23:30:00Z')
      expect(data['band']).to include('id' => band.id, 'name' => band.name)
      entry = data['sets']['1']['songs'].first
      expect(entry['title']).to eq('Practice Song')
      expect(entry['practice_state']).to be false
      expect(entry['display_key']).to eq('E')
      expect(entry['tempo_display']).to eq('120 BPM')
      expect(entry['duration_seconds']).to eq(210)
    end

    it "404s on another band's gig" do
      get "/api/mobile/gigs/#{foreign_gig.id}/gig_mode", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig not found')
    end

    it 'toggles practice state for a song in the current band' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/#{song.id}/practice_state",
                { practice_state: true, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true
      expect(body['data']).to include('song_id' => song.id, 'practice_state' => true)
      expect(body['data']['practice_state_updated_at']).to be_present

      # Refetch rather than reload: SongBand has no primary key, reload cannot work
      song_band = SongBand.find_by(song_id: song.id, band_id: band.id)
      expect(song_band.practice_state).to be true
      expect(song_band.practice_state_updated_at).to be_present

      # The gig mode feed reflects the toggled state
      get "/api/mobile/gigs/#{gig.id}/gig_mode", { band_id: band.id }, auth_headers
      entry = JSON.parse(last_response.body)['data']['sets']['1']['songs'].first
      expect(entry['practice_state']).to be true
      expect(entry['practice_state_updated_at']).to be_present
    end

    it 'returns 400 when the song is not in the gig' do
      other_song = create(:song, title: 'Not In Setlist')
      band.songs << other_song

      post_json "/api/mobile/gigs/#{gig.id}/songs/#{other_song.id}/practice_state",
                { practice_state: true, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Song is not in this gig')
    end

    it "404s when toggling practice state on another band's gig" do
      post_json "/api/mobile/gigs/#{foreign_gig.id}/songs/#{song.id}/practice_state",
                { practice_state: true, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig or song not found')
    end

    it 'returns live updates for recent practice-state changes' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/#{song.id}/practice_state",
                { practice_state: true, band_id: band.id }, auth_headers
      expect(last_response.status).to eq(200)

      get "/api/mobile/gigs/#{gig.id}/live_updates", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['gig_id']).to eq(gig.id)
      expect(data['updates'].length).to eq(1)
      expect(data['updates'].first).to include('song_id' => song.id, 'practice_state' => true)

      # A cursor past the update returns nothing
      updated_at = data['updates'].first['practice_state_updated_at']
      get "/api/mobile/gigs/#{gig.id}/live_updates",
          { band_id: band.id, since: Time.parse(updated_at) + 1.second }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['updates']).to be_empty
    end

    it 'returns 400 for an invalid since timestamp on live updates' do
      get "/api/mobile/gigs/#{gig.id}/live_updates",
          { band_id: band.id, since: 'not-a-timestamp' }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid timestamp format')
    end

    it "404s on another band's gig for live updates and navigation" do
      get "/api/mobile/gigs/#{foreign_gig.id}/live_updates", { band_id: band.id }, auth_headers
      expect(last_response.status).to eq(404)

      get "/api/mobile/gigs/#{foreign_gig.id}/navigation", { band_id: band.id }, auth_headers
      expect(last_response.status).to eq(404)
    end

    it 'returns navigation data with overall positions' do
      second_song = create(:song, title: 'Second Song')
      band.songs << second_song
      create(:gig_song, gig: gig, song: second_song, set_number: 1, position: 2)

      get "/api/mobile/gigs/#{gig.id}/navigation", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['gig_id']).to eq(gig.id)
      expect(data['total_sets']).to eq(1)
      expect(data['total_songs']).to eq(2)
      set_one = data['sets']['1']
      expect(set_one['start_position']).to eq(1)
      expect(set_one['end_position']).to eq(2)
      expect(set_one['songs'].map { |s| s['overall_position'] }).to eq([1, 2])
      expect(set_one['songs'].map { |s| s['title'] }).to eq(['Practice Song', 'Second Song'])
    end

    it 'returns 403 JSON when band_id is outside membership' do
      get "/api/mobile/gigs/#{gig.id}/gig_mode", { band_id: other_band.id }, auth_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Access denied to this band')
    end

    it 'returns JSON 401s without credentials (no HTML redirect)' do
      [
        "/api/mobile/gigs/#{gig.id}/gig_mode",
        "/api/mobile/gigs/#{gig.id}/live_updates",
        "/api/mobile/gigs/#{gig.id}/navigation"
      ].each do |path|
        get path

        expect(last_response.status).to eq(401), "expected 401 for #{path}"
        expect(last_response.headers['Content-Type']).to include('application/json')
        expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
      end

      post "/api/mobile/gigs/#{gig.id}/songs/#{song.id}/practice_state", { practice_state: true }

      expect(last_response.status).to eq(401)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end
  end

  describe 'songs' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let!(:other_band) { create(:band) }
    let(:auth_headers) { jwt_headers(user) }

    it 'searches titles and excludes archived songs by default' do
      visible = create(:song, title: 'Alpha Anthem')
      hidden = create(:song, title: 'Beta Ballad', archived: true)
      band.songs << visible
      band.songs << hidden

      get '/api/mobile/songs', { band_id: band.id, search: 'alpha' }, auth_headers

      expect(last_response.status).to eq(200)
      titles = JSON.parse(last_response.body)['data'].map { |s| s['title'] }
      expect(titles).to eq(['Alpha Anthem'])

      get '/api/mobile/songs', { band_id: band.id, include_archived: 'true' }, auth_headers

      titles = JSON.parse(last_response.body)['data'].map { |s| s['title'] }
      expect(titles).to contain_exactly('Alpha Anthem', 'Beta Ballad')
    end

    it 'returns song detail with lyrics' do
      song = create(:song, title: 'Detail Song', lyrics: 'La la la')
      band.songs << song

      get "/api/mobile/songs/#{song.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['title']).to eq('Detail Song')
      expect(data['lyrics']).to eq('La la la')
      expect(data['archived']).to be false
    end

    it 'returns the whole library with lyrics for offline caching' do
      first = create(:song, title: 'Alpha Anthem', lyrics: 'A lyrics')
      second = create(:song, title: 'Beta Ballad', lyrics: 'B lyrics')
      archived = create(:song, title: 'Gamma Ghost', archived: true)
      theirs = create(:song, title: 'Their song', lyrics: 'Not ours')
      band.songs << first
      band.songs << second
      band.songs << archived
      other_band.songs << theirs

      get '/api/mobile/songs/library', { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['data'].map { |s| s['title'] }).to eq(['Alpha Anthem', 'Beta Ballad'])
      expect(body['data'].map { |s| s['lyrics'] }).to eq(['A lyrics', 'B lyrics'])
      expect(body['data'].map { |s| s['id'] }).not_to include(theirs.id)
      expect(body['meta']['total_count']).to eq(2)
      expect(body['meta']['last_modified']).to be_present
    end

    it "404s on another band's song" do
      theirs = create(:song, title: 'Their song')
      other_band.songs << theirs

      get "/api/mobile/songs/#{theirs.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Song not found')
    end

    it 'creates a song associated with the band' do
      post_json '/api/mobile/songs',
                { title: 'New Song', artist: 'New Artist', key: 'C', duration: '3:30', band_id: band.id },
                auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['success']).to be true
      expect(Song.find_by(title: 'New Song').bands).to include(band)
    end

    it 'returns 422 with validation errors for an invalid song' do
      post_json '/api/mobile/songs', { title: 'Incomplete', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include("Artist can't be blank")
    end

    it 'updates a song' do
      song = create(:song, title: 'Old Title')
      band.songs << song

      put_json "/api/mobile/songs/#{song.id}", { title: 'New Title', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(song.reload.title).to eq('New Title')
    end

    it "404s when updating another band's song" do
      theirs = create(:song, title: 'Locked')
      other_band.songs << theirs

      put_json "/api/mobile/songs/#{theirs.id}", { title: 'Stolen', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(theirs.reload.title).to eq('Locked')
    end
  end

  describe 'venues' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let!(:other_band) { create(:band) }
    let(:auth_headers) { jwt_headers(user) }

    it "lists only the current band's venues" do
      create(:venue, band: band, name: 'Our Venue')
      create(:venue, band: other_band, name: 'Their Venue')

      get '/api/mobile/venues', { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      names = JSON.parse(last_response.body)['data'].map { |v| v['name'] }
      expect(names).to eq(['Our Venue'])
    end

    it 'returns venue detail' do
      ours = create(:venue, band: band, name: 'Detail Venue')

      get "/api/mobile/venues/#{ours.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['name']).to eq('Detail Venue')
    end

    it "404s on another band's venue" do
      theirs = create(:venue, band: other_band)

      get "/api/mobile/venues/#{theirs.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Venue not found')
    end
  end

  describe 'sync endpoints' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let(:auth_headers) { jwt_headers(user) }

    it 'returns a band-scoped manifest' do
      create(:gig, band: band)
      band.songs << create(:song)

      get '/api/mobile/sync/manifest', { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      manifest = JSON.parse(last_response.body)['data']
      expect(manifest['band_id']).to eq(band.id)
      expect(manifest['counts']).to eq(
        'gigs' => 1, 'songs' => 1, 'venues' => 0, 'practices' => 0, 'pending_deletions' => 0
      )
      expect(manifest['last_modified']['gigs']).to be_present
      expect(manifest['generated_at']).to be_present
    end

    it 'rejects an invalid since timestamp on delta' do
      get '/api/mobile/sync/delta', { band_id: band.id, since: 'not-a-timestamp' }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid timestamp format')
    end
  end

  describe 'pagination edge cases' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let(:auth_headers) { jwt_headers(user) }

    it 'treats page 0 and negative pages as page 1' do
      3.times { |n| create(:gig, band: band, name: "Gig #{n}") }

      get '/api/mobile/gigs', { band_id: band.id, page: 0 }, auth_headers
      expect(last_response.status).to eq(200)
      page_zero_ids = JSON.parse(last_response.body)['data'].map { |g| g['id'] }
      expect(page_zero_ids.size).to eq(3)

      get '/api/mobile/gigs', { band_id: band.id, page: -2 }, auth_headers
      expect(last_response.status).to eq(200)
      negative_page_ids = JSON.parse(last_response.body)['data'].map { |g| g['id'] }
      expect(negative_page_ids).to eq(page_zero_ids)

      get '/api/mobile/songs', { band_id: band.id, page: 0 }, auth_headers
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['meta']['page']).to eq(1)
    end

    it 'clamps per_page between 1 and 50' do
      create(:gig, band: band)

      get '/api/mobile/gigs', { band_id: band.id, per_page: 100 }, auth_headers
      expect(JSON.parse(last_response.body)['meta']['per_page']).to eq(50)

      get '/api/mobile/gigs', { band_id: band.id, per_page: 0 }, auth_headers
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['meta']['per_page']).to eq(1)
    end
  end
end
