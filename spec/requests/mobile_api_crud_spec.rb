require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API CRUD', type: :request do
  def jwt_headers(user)
    tokens = JwtService.generate_tokens(user, {})
    { 'HTTP_AUTHORIZATION' => "Bearer #{tokens[:access_token]}" }
  end

  def post_json(path, body, headers = {})
    post path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def put_json(path, body, headers = {})
    put path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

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
      expect(manifest['counts']).to eq({ 'gigs' => 1, 'songs' => 1, 'venues' => 0 })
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
