require 'spec_helper'

RSpec.describe 'Song Catalogs', type: :request do
  let(:user) { create(:user) }
  let(:band) { create(:band, owner: user) }
  let(:other_band) { create(:band, owner: user) }

  # ==========================================================================
  # PLURAL ROUTES
  # ==========================================================================

  describe 'GET /song_catalogs' do
    it_behaves_like 'a login-required route', :get, '/song_catalogs'

    it 'lists active catalog entries' do
      login_as(user, band)
      create(:song_catalog, title: 'Active Catalog Song', artist: 'Active Artist')
      create(:song_catalog, title: 'Hidden Archived Song', archived: true)

      get '/song_catalogs'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Active Catalog Song')
      expect(last_response.body).not_to include('Hidden Archived Song')
    end

    it 'shows archived entries when show_archived is true' do
      login_as(user, band)
      active = create(:song_catalog, title: 'Still Active Song')
      archived = create(:song_catalog, title: 'Archived Catalog Song', archived: true, archived_at: Time.current)

      get '/song_catalogs', show_archived: 'true'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Archived Catalog Song')
      expect(last_response.body).not_to include('Still Active Song')
    end

    it 'filters entries by search term' do
      login_as(user, band)
      create(:song_catalog, title: 'Hotel California', artist: 'Eagles')
      create(:song_catalog, title: 'Wonderwall', artist: 'Oasis')

      get '/song_catalogs', search: 'hotel'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Hotel California')
      expect(last_response.body).not_to include('Wonderwall')
    end
  end

  describe 'GET /song_catalog/new' do
    it 'displays the new song catalog form' do
      login_as(user, band)

      get '/song_catalog/new'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Add New Song Catalog')
      expect(last_response.body).to include('song_catalog[title]')
    end
  end

  describe 'GET /song_catalogs/new' do
    it_behaves_like 'a login-required route', :get, '/song_catalogs/new'

    it 'displays the new song catalog form' do
      login_as(user, band)

      get '/song_catalogs/new'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Add New Song Catalog')
      expect(last_response.body).to include('song_catalog[title]')
    end
  end

  describe 'POST /song_catalogs' do
    it_behaves_like 'a login-required route', :post, '/song_catalogs'

    it 'creates a catalog entry and automatically adds a copy to the current band' do
      login_as(user, band)
      catalog_params = { title: 'New Catalog Song', artist: 'New Artist', key: 'G', duration: '4:00', tempo: '120' }

      expect {
        post '/song_catalogs', song_catalog: catalog_params
      }.to change(SongCatalog, :count).by(1).and change(Song, :count).by(1)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/songs')

      song = Song.last
      expect(song.title).to eq('New Catalog Song')
      expect(song.song_catalog_id).to eq(SongCatalog.last.id)
      expect(song.bands).to include(band)
    end

    it 'creates a catalog entry without a band copy when no band is selected' do
      login_as(user) # user has no bands
      catalog_params = { title: 'No Band Song', artist: 'No Band Artist', key: 'C', duration: '3:00' }

      expect {
        post '/song_catalogs', song_catalog: catalog_params
      }.to change(SongCatalog, :count).by(1)

      expect(Song.count).to eq(0)
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/song_catalogs')
    end

    it 'redisplays the form with errors for invalid attributes' do
      login_as(user, band)
      catalog_params = { title: '', artist: '', key: '', duration: '' }

      expect {
        post '/song_catalogs', song_catalog: catalog_params
      }.not_to change(SongCatalog, :count)

      expect(last_response).to be_ok
      expect(last_response.body).to include("can't be blank")
    end
  end

  describe 'GET /song_catalogs/:id' do
    it_behaves_like 'a login-required route', :get, '/song_catalogs/999'

    it 'displays a catalog entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Show Me', artist: 'Show Artist', key: 'D', duration: '5:00', tempo: 140)

      get "/song_catalogs/#{song_catalog.id}"

      expect(last_response).to be_ok
      expect(last_response.body).to include('Show Me')
      expect(last_response.body).to include('Show Artist')
      expect(last_response.body).to include('140 BPM')
    end

    it 'raises RecordNotFound for a non-existent entry' do
      login_as(user, band)

      expect { get '/song_catalogs/999999' }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  describe 'GET /song_catalogs/:id/edit' do
    it 'displays the edit form' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Edit Me', artist: 'Edit Artist', key: 'A', duration: '2:30')

      get "/song_catalogs/#{song_catalog.id}/edit"

      expect(last_response).to be_ok
      expect(last_response.body).to include('Edit Song Catalog')
      expect(last_response.body).to include('value="Edit Me"')
      expect(last_response.body).to include('_method" value="PUT"')
    end
  end

  describe 'PUT /song_catalogs/:id' do
    it_behaves_like 'a login-required route', :put, '/song_catalogs/999'

    it 'updates a catalog entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Old Title', artist: 'Old Artist', key: 'C', duration: '3:30')

      put "/song_catalogs/#{song_catalog.id}", song_catalog: { title: 'New Title', artist: 'New Artist', key: 'G', duration: '4:40' }

      expect(song_catalog.reload.title).to eq('New Title')
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with("/song_catalogs/#{song_catalog.id}")
      follow_redirect!
      expect(last_response.body).to include('New Title')
    end

    it 'redisplays the form with errors for invalid attributes' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Valid Title', artist: 'Valid Artist', key: 'C', duration: '3:30')

      put "/song_catalogs/#{song_catalog.id}", song_catalog: { title: '' }

      expect(song_catalog.reload.title).to eq('Valid Title')
      expect(last_response).to be_ok
      expect(last_response.body).to include("can't be blank")
    end

    it 'raises RecordNotFound for a non-existent entry' do
      login_as(user, band)

      expect { put '/song_catalogs/999999', song_catalog: { title: 'New Title' } }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  describe 'POST /song_catalogs/:id/archive' do
    it_behaves_like 'a login-required route', :post, '/song_catalogs/999/archive'

    it 'archives the entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Archive Me')

      post "/song_catalogs/#{song_catalog.id}/archive"

      expect(song_catalog.reload.archived).to be true
      expect(song_catalog.archived_at).to be_present
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/song_catalogs')
    end
  end

  describe 'POST /song_catalogs/:id/unarchive' do
    it 'unarchives the entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Unarchive Me', archived: true, archived_at: Time.current)

      post "/song_catalogs/#{song_catalog.id}/unarchive"

      expect(song_catalog.reload.archived).to be false
      expect(song_catalog.archived_at).to be_nil
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/song_catalogs')
    end
  end

  describe 'archive/unarchive cycle through the index' do
    it 'hides an archived entry until it is unarchived' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Cycle Song')

      post "/song_catalogs/#{song_catalog.id}/archive"
      get '/song_catalogs'
      expect(last_response.body).not_to include('Cycle Song')

      get '/song_catalogs', show_archived: 'true'
      expect(last_response.body).to include('Cycle Song')

      post "/song_catalogs/#{song_catalog.id}/unarchive"
      get '/song_catalogs'
      expect(last_response.body).to include('Cycle Song')
    end
  end

  # ==========================================================================
  # SINGULAR-ALIAS ROUTES (separate Sinatra handlers, one smoke test each)
  # ==========================================================================

  describe 'GET /song_catalog' do
    it_behaves_like 'a login-required route', :get, '/song_catalog'

    it 'renders the catalog index (singular alias shares the plural template)' do
      login_as(user, band)
      create(:song_catalog, title: 'Alias Index Entry')

      get '/song_catalog'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Alias Index Entry')
    end
  end

  describe 'POST /song_catalog' do
    it 'creates a catalog entry and a band copy, redirecting to /songs' do
      login_as(user, band)
      catalog_params = { title: 'Singular Create', artist: 'Singular Artist', key: 'C', duration: '3:00' }

      expect {
        post '/song_catalog', song_catalog: catalog_params
      }.to change(SongCatalog, :count).by(1).and change(Song, :count).by(1)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/songs')
    end

    it 'redisplays the form with errors for invalid attributes' do
      login_as(user, band)

      expect {
        post '/song_catalog', song_catalog: { title: '' }
      }.not_to change(SongCatalog, :count)

      expect(last_response).to be_ok
      expect(last_response.body).to include("can't be blank")
    end
  end

  describe 'GET /song_catalog/:id' do
    it 'displays a catalog entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Singular Show')

      get "/song_catalog/#{song_catalog.id}"

      expect(last_response).to be_ok
      expect(last_response.body).to include('Singular Show')
    end
  end

  describe 'GET /song_catalog/:id/edit' do
    it 'displays the edit form' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Singular Edit')

      get "/song_catalog/#{song_catalog.id}/edit"

      expect(last_response).to be_ok
      expect(last_response.body).to include('Edit Song Catalog')
      expect(last_response.body).to include('value="Singular Edit"')
    end
  end

  describe 'PUT /song_catalog/:id' do
    it 'updates the entry and redirects to the singular show route' do
      login_as(user, band)
      song_catalog = create(:song_catalog, title: 'Singular Before')

      put "/song_catalog/#{song_catalog.id}", song_catalog: { title: 'Singular After' }

      expect(song_catalog.reload.title).to eq('Singular After')
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with("/song_catalog/#{song_catalog.id}")
    end
  end

  describe 'POST /song_catalog/:id/archive' do
    it 'archives the entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog)

      post "/song_catalog/#{song_catalog.id}/archive"

      expect(song_catalog.reload.archived).to be true
      expect(last_response).to be_redirect
      # NOTE: redirect target '/song_catalog' is itself broken (missing
      # template); only the 302 itself is asserted here.
      expect(last_response.location).to end_with('/song_catalog')
    end
  end

  describe 'POST /song_catalog/:id/unarchive' do
    it 'unarchives the entry' do
      login_as(user, band)
      song_catalog = create(:song_catalog, archived: true, archived_at: Time.current)

      post "/song_catalog/#{song_catalog.id}/unarchive"

      expect(song_catalog.reload.archived).to be false
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/song_catalog')
    end
  end

  # ==========================================================================
  # COPY-FROM-CATALOG FLOWS
  # ==========================================================================

  describe 'GET /songs/copy_from_catalog' do
    it_behaves_like 'a login-required route', :get, '/songs/copy_from_catalog'

    it 'lists catalog songs not already in the current band' do
      login_as(user, band)
      available = create(:song_catalog, title: 'Available Catalog Song')
      taken = create(:song_catalog, title: 'Taken Catalog Song')
      create(:song, title: 'Band Copy', song_catalog: taken, bands: [band])

      get '/songs/copy_from_catalog'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Available Catalog Song')
      expect(last_response.body).not_to include('Taken Catalog Song')
    end

    it 'filters catalog songs by search term' do
      login_as(user, band)
      create(:song_catalog, title: 'Hotel California')
      create(:song_catalog, title: 'Wonderwall')

      get '/songs/copy_from_catalog', search: 'hotel'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Hotel California')
      expect(last_response.body).not_to include('Wonderwall')
    end
  end

  describe 'POST /songs/copy_from_catalog' do
    it 'copies selected catalog songs into the current band' do
      login_as(user, band)
      catalog_song = create(
        :song_catalog,
        title: 'Copy Me', artist: 'Copy Artist', key: 'E',
        duration: '3:33', tempo: 99, url: 'https://example.com/stream'
      )

      expect {
        post '/songs/copy_from_catalog', song_catalog_ids: [catalog_song.id.to_s]
      }.to change(Song, :count).by(1)

      song = band.songs.find_by(song_catalog_id: catalog_song.id)
      expect(song.title).to eq('Copy Me')
      expect(song.artist).to eq('Copy Artist')
      expect(song.key).to eq('E')
      expect(song.duration).to eq('3:33')
      expect(song.tempo).to eq(99)
      expect(song.url).to eq('https://example.com/stream')

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/songs?copied=1')
    end

    it 'skips catalog songs already in the band' do
      login_as(user, band)
      existing = create(:song_catalog, title: 'Already Have It')
      create(:song, song_catalog: existing, bands: [band])
      fresh = create(:song_catalog, title: 'New One')

      expect {
        post '/songs/copy_from_catalog', song_catalog_ids: [existing.id.to_s, fresh.id.to_s]
      }.to change(Song, :count).by(1)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/songs?copied=1')
    end
  end

  describe 'POST /songs/copy_single_from_catalog' do
    it 'copies a single catalog song into the current band' do
      login_as(user, band)
      catalog_song = create(:song_catalog, title: 'Single Copy')

      expect {
        post '/songs/copy_single_from_catalog', song_catalog_id: catalog_song.id.to_s, search: 'single'
      }.to change(Song, :count).by(1)

      expect(band.songs.find_by(song_catalog_id: catalog_song.id)).to be_present
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/songs?search=single&copied=1')
    end

    it 'redirects with an error when the song is already in the band' do
      login_as(user, band)
      catalog_song = create(:song_catalog, title: 'Duplicate Copy')
      create(:song, song_catalog: catalog_song, bands: [band])

      expect {
        post '/songs/copy_single_from_catalog', song_catalog_id: catalog_song.id.to_s
      }.not_to change(Song, :count)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('error=already_exists')
    end

    it 'redirects with an error for a non-existent catalog song' do
      login_as(user, band)

      expect {
        post '/songs/copy_single_from_catalog', song_catalog_id: '999999'
      }.not_to change(Song, :count)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('error=not_found')
    end
  end

  describe 'GET /bands/:band_id/copy_songs' do
    # require_login runs before the record lookup, so a placeholder id
    # exercises this route's guard
    it_behaves_like 'a login-required route', :get, '/bands/999/copy_songs'

    it 'renders the copy form for a band the user belongs to' do
      login_as(user, band)
      create(:song_catalog)

      get "/bands/#{band.id}/copy_songs"

      expect(last_response).to be_ok
      expect(last_response.body).to include("action=\"/bands/#{band.id}/copy_songs\"")
    end

    it 'raises RecordNotFound for a band the user is not a member of' do
      login_as(user, band)
      stranger_band = create(:band)

      expect { get "/bands/#{stranger_band.id}/copy_songs" }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  describe 'POST /bands/:band_id/copy_songs' do
    # require_login runs before the record lookup, so a placeholder id
    # exercises this route's guard
    it_behaves_like 'a login-required route', :post, '/bands/999/copy_songs'

    it 'copies selected catalog songs to another band the user belongs to' do
      login_as(user, band)
      catalog_song = create(:song_catalog, title: 'Cross Band Copy')
      other_band # user owns this band, so it is in user_bands

      expect {
        post "/bands/#{other_band.id}/copy_songs", song_catalog_ids: [catalog_song.id.to_s]
      }.to change(Song, :count).by(1)

      copied = other_band.songs.find_by(song_catalog_id: catalog_song.id)
      expect(copied).to be_present
      expect(copied.title).to eq('Cross Band Copy')
      expect(band.songs.find_by(song_catalog_id: catalog_song.id)).to be_nil
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with("/bands/#{other_band.id}?copied=1")
    end

    it 'redirects back to the song catalog page when from_song_catalog is set' do
      login_as(user, band)
      catalog_song = create(:song_catalog, title: 'From Page Copy')

      post "/bands/#{band.id}/copy_songs",
           song_catalog_ids: [catalog_song.id.to_s],
           from_song_catalog: catalog_song.id.to_s

      expect(band.songs.find_by(song_catalog_id: catalog_song.id)).to be_present
      expect(last_response).to be_redirect
      expect(last_response.location).to end_with("/song_catalog/#{catalog_song.id}?copied=1")
    end

    it 'raises RecordNotFound for a band the user is not a member of' do
      login_as(user, band)
      stranger_band = create(:band)
      catalog_song = create(:song_catalog)

      expect {
        post "/bands/#{stranger_band.id}/copy_songs", song_catalog_ids: [catalog_song.id.to_s]
      }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
