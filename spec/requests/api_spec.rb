require 'spec_helper'

RSpec.describe 'API Endpoints', type: :request do
  describe 'GET /api/songs' do
    it 'returns songs as JSON' do
      user = create(:user)
      band = create(:band, owner: user)
      song1 = create(:song, title: 'Song 1', artist: 'Artist 1', bands: [band])
      song2 = create(:song, title: 'Song 2', artist: 'Artist 2', bands: [band])
      
      login_as(user, band)
      get '/api/songs'
      
      expect(last_response).to be_ok
      expect(last_response.content_type).to include('application/json')
      
      songs = JSON.parse(last_response.body)
      expect(songs.length).to eq(2)
      expect(songs.first['title']).to eq('Song 1')
      expect(songs.first['artist']).to eq('Artist 1')
    end

    it 'filters songs by band when band_id is provided' do
      user = create(:user)
      band1 = create(:band, name: 'Band 1', owner: user)
      band2 = create(:band, name: 'Band 2', owner: user)
      
      song1 = create(:song, title: 'Song 1', artist: 'Artist 1', bands: [band1])
      song2 = create(:song, title: 'Song 2', artist: 'Artist 2', bands: [band2])
      
      login_as(user, band1)
      get '/api/songs', band_id: band1.id
      
      expect(last_response).to be_ok
      songs = JSON.parse(last_response.body)
      expect(songs.length).to eq(1)
      expect(songs.first['title']).to eq('Song 1')
    end

    it 'returns empty array when no songs match band filter' do
      user = create(:user)
      band = create(:band, owner: user)
      
      login_as(user, band)
      get '/api/songs', band_id: band.id
      
      expect(last_response).to be_ok
      songs = JSON.parse(last_response.body)
      expect(songs).to eq([])
    end

    it 'returns all songs when band_id is not provided' do
      user = create(:user)
      band = create(:band, owner: user)
      song1 = create(:song, title: 'Song 1', bands: [band])
      song2 = create(:song, title: 'Song 2', bands: [band])
      
      login_as(user, band)
      get '/api/songs'
      
      expect(last_response).to be_ok
      songs = JSON.parse(last_response.body)
      expect(songs.length).to eq(2)
    end
  end


  describe 'GET /api/lookup_song' do
    let(:user) { create(:user) }
    let(:band) { create(:band, owner: user) }
    let(:candidate) do
      {
        title: 'Billie Jean',
        artist: 'Michael Jackson',
        album: 'Thriller',
        year: 1982,
        genre: 'Pop',
        duration: '4:53',
        tempo: 117,
        key: nil,
        sources: %w[itunes deezer],
        score: 80
      }
    end

    before do
      login_as(user, band)
      SongMetadataService.clear_cache!
    end

    it 'returns candidates when the lookup succeeds' do
      allow_any_instance_of(SongMetadataService).to receive(:search)
        .and_return(candidates: [candidate], failures: [])

      get '/api/lookup_song', title: 'Billie Jean', artist: 'Michael Jackson'

      expect(last_response).to be_ok
      expect(last_response.content_type).to include('application/json')
      body = JSON.parse(last_response.body)
      expect(body['candidates'].first).to include('tempo' => 117, 'duration' => '4:53', 'album' => 'Thriller')
    end

    it 'returns 400 when the title is missing' do
      get '/api/lookup_song', artist: 'Michael Jackson'

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to match(/title/i)
    end

    it 'returns 404 when nothing matches' do
      allow_any_instance_of(SongMetadataService).to receive(:search)
        .and_return(candidates: [], failures: [])

      get '/api/lookup_song', title: 'Nonexistent Song'

      expect(last_response.status).to eq(404)
    end

    it 'returns 502 when a provider fails and nothing is found' do
      allow_any_instance_of(SongMetadataService).to receive(:search)
        .and_return(candidates: [], failures: ['deezer', 'itunes'])

      get '/api/lookup_song', title: 'Billie Jean'

      expect(last_response.status).to eq(502)
    end

    it 'requires login' do
      clear_cookies
      get '/api/lookup_song', title: 'Billie Jean'

      expect(last_response).to be_redirect
    end
  end

  describe 'GET /' do
    it 'redirects to create first band when no bands exist' do
      user = create(:user)
      Band.destroy_all
      
      login_as(user)
      get '/'
      
      expect(last_response).to be_redirect
      expect(last_response.location).to include('/bands/new')
      expect(last_response.location).to include('first_band=true')
    end

    it 'redirects to gigs when bands exist' do
      user = create(:user)
      band = create(:band, owner: user)
      song = create(:song, bands: [band])
      set_list = create(:gig, band: band)
      
      login_as(user, band)
      get '/'
      
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/gigs')
    end
  end
end 