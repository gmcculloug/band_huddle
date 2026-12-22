require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API setlist management', type: :request do
  def jwt_headers(user)
    tokens = JwtService.generate_tokens(user, {})
    { 'HTTP_AUTHORIZATION' => "Bearer #{tokens[:access_token]}" }
  end

  def post_json(path, body, headers = {})
    post path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def patch_json(path, body, headers = {})
    patch path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def setlist_titles(data, set_number)
    data['sets'][set_number.to_s]['songs'].map { |s| s['title'] }
  end

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let!(:other_band) { create(:band) }
  let!(:gig) do
    create(:gig, band: band, name: 'Setlist Gig', performance_date: Date.new(2026, 8, 15))
  end
  let!(:foreign_gig) do
    create(:gig, band: other_band, name: 'Their gig', performance_date: Date.new(2026, 8, 15))
  end
  let(:auth_headers) { jwt_headers(user) }

  describe 'POST /api/mobile/gigs/:id/songs' do
    it 'appends at the end of set 1 by default' do
      first = create(:song, title: 'First')
      second = create(:song, title: 'Second')
      band.songs << first
      band.songs << second
      create(:gig_song, gig: gig, song: first, set_number: 1, position: 1)

      post_json "/api/mobile/gigs/#{gig.id}/songs", { song_id: second.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 1)).to eq(['First', 'Second'])
      expect(data['sets']['1']['songs'].last['position']).to eq(2)
      expect(data['total_songs']).to eq(2)
      expect(gig.gig_songs.reload.count).to eq(2)
    end

    it 'inserts at an explicit position and shifts later rows down' do
      first = create(:song, title: 'First')
      second = create(:song, title: 'Second')
      third = create(:song, title: 'Third')
      [first, second, third].each { |s| band.songs << s }
      create(:gig_song, gig: gig, song: first, set_number: 1, position: 1)
      create(:gig_song, gig: gig, song: second, set_number: 1, position: 2)

      post_json "/api/mobile/gigs/#{gig.id}/songs",
                { song_id: third.id, position: 1, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 1)).to eq(['Third', 'First', 'Second'])
      expect(data['sets']['1']['songs'].map { |s| s['position'] }).to eq([1, 2, 3])
    end

    it 'honors an explicit set_number' do
      song_one = create(:song, title: 'Set One Song')
      song_two = create(:song, title: 'Set Two Song')
      band.songs << song_one
      band.songs << song_two
      create(:gig_song, gig: gig, song: song_one, set_number: 1, position: 1)

      post_json "/api/mobile/gigs/#{gig.id}/songs",
                { song_id: song_two.id, set_number: 2, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 2)).to eq(['Set Two Song'])
      expect(data['sets_count']).to eq(2)
    end

    it 'returns gig_song_ids the client can address rows by' do
      song = create(:song, title: 'Addressable')
      band.songs << song

      post_json "/api/mobile/gigs/#{gig.id}/songs", { song_id: song.id, band_id: band.id }, auth_headers

      entry = JSON.parse(last_response.body)['data']['sets']['1']['songs'].first
      expect(entry['gig_song_id']).to eq(gig.gig_songs.reload.first.id)
      expect(entry['id']).to eq(song.id)
    end

    it 'touches the gig so delta sync picks it up' do
      song = create(:song, title: 'Touch Song')
      band.songs << song
      original_updated_at = gig.updated_at

      Timecop.travel(Time.current + 1.hour) do
        post_json "/api/mobile/gigs/#{gig.id}/songs", { song_id: song.id, band_id: band.id }, auth_headers
      end

      expect(last_response.status).to eq(200)
      expect(gig.reload.updated_at).to be > original_updated_at
    end

    it 'serves on the v1 path' do
      song = create(:song, title: 'V1 Song')
      band.songs << song

      post_json "/api/mobile/v1/gigs/#{gig.id}/songs", { song_id: song.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(setlist_titles(JSON.parse(last_response.body)['data'], 1)).to eq(['V1 Song'])
    end

    it "404s on another band's gig" do
      song = create(:song)
      band.songs << song

      post_json "/api/mobile/gigs/#{foreign_gig.id}/songs", { song_id: song.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig or song not found')
    end

    it "404s when the song is not in the current band" do
      song = create(:song, title: 'Not Ours')

      post_json "/api/mobile/gigs/#{gig.id}/songs", { song_id: song.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(gig.gig_songs.reload).to be_empty
    end

    it '400s without song_id' do
      post_json "/api/mobile/gigs/#{gig.id}/songs", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('song_id is required')
    end

    it '422s for an out-of-range set_number' do
      song = create(:song)
      band.songs << song

      post_json "/api/mobile/gigs/#{gig.id}/songs",
                { song_id: song.id, set_number: 4, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include('Set number must be less than or equal to 3')
    end

    it '422s for an out-of-range position' do
      song = create(:song)
      band.songs << song

      post_json "/api/mobile/gigs/#{gig.id}/songs",
                { song_id: song.id, position: 5, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('position must be between 1 and 1')
    end
  end

  describe 'DELETE /api/mobile/gigs/:id/songs/:gig_song_id' do
    it 'removes the row and compacts positions within the set' do
      songs = ['One', 'Two', 'Three'].map { |title| create(:song, title: title) }
      songs.each { |s| band.songs << s }
      rows = songs.each_with_index.map do |song, index|
        create(:gig_song, gig: gig, song: song, set_number: 1, position: index + 1)
      end

      delete "/api/mobile/gigs/#{gig.id}/songs/#{rows[1].id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 1)).to eq(['One', 'Three'])
      expect(data['sets']['1']['songs'].map { |s| s['position'] }).to eq([1, 2])
      expect(gig.gig_songs.reload.order(:position).map(&:position)).to eq([1, 2])
    end

    it "404s when the gig belongs to another band" do
      song = create(:song)
      band.songs << song
      row = create(:gig_song, gig: gig, song: song, set_number: 1, position: 1)

      delete "/api/mobile/gigs/#{foreign_gig.id}/songs/#{row.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(gig.gig_songs.reload.count).to eq(1)
    end

    it '404s for an unknown gig_song_id' do
      delete "/api/mobile/gigs/#{gig.id}/songs/99999999", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig or setlist entry not found')
    end
  end

  describe 'POST /api/mobile/gigs/:id/songs/reorder' do
    let!(:song_a) { create(:song, title: 'A') }
    let!(:song_b) { create(:song, title: 'B') }
    let!(:song_c) { create(:song, title: 'C') }
    let!(:row_a) { create(:gig_song, gig: gig, song: song_a, set_number: 1, position: 1) }
    let!(:row_b) do
      create(:gig_song, gig: gig, song: song_b, set_number: 1, position: 2,
             has_transition: true, transition_type: 'Key change', transition_timing: 4)
    end
    let!(:row_c) { create(:gig_song, gig: gig, song: song_c, set_number: 2, position: 1) }

    before do
      [song_a, song_b, song_c].each { |s| band.songs << s }
    end

    it 'replaces the full setlist, carrying transitions across sets' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder",
                { band_id: band.id,
                  items: [
                    { gig_song_id: row_c.id, set_number: 1, position: 1 },
                    { gig_song_id: row_b.id, set_number: 1, position: 2 },
                    { gig_song_id: row_a.id, set_number: 3, position: 1 }
                  ] }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 1)).to eq(%w[C B])
      expect(setlist_titles(data, 3)).to eq(%w[A])
      expect(data['total_songs']).to eq(3)
      expect(data['sets_count']).to eq(3)
      expect(data['sets']).not_to have_key('2')

      # Transition carried over to the recreated row
      b_entry = data['sets']['1']['songs'].find { |s| s['title'] == 'B' }
      expect(b_entry['has_transition']).to be true
      expect(b_entry['transition_type']).to eq('Key change')
      expect(b_entry['transition_timing']).to eq(4)

      # Recreated rows get new gig_song_ids; the response carries the new ones
      expect(b_entry['gig_song_id']).to eq(gig.gig_songs.reload.find_by(song_id: song_b.id).id)
    end

    it 'drops rows omitted from items (full replacement)' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder",
                { band_id: band.id,
                  items: [{ gig_song_id: row_a.id, set_number: 1 }] }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 1)).to eq(['A'])
      expect(data['total_songs']).to eq(1)
      expect(gig.gig_songs.reload.count).to eq(1)
    end

    it 'empties the setlist when items is an empty array (full replacement)' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder", { band_id: band.id, items: [] }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['sets']).to eq({})
      expect(data['total_songs']).to eq(0)
      expect(gig.gig_songs.reload).to be_empty
    end

    it '400s without items' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('items must be an array')
    end

    it '422s when items reference a row not in this gig' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder",
                { band_id: band.id,
                  items: [{ gig_song_id: 99_999_999, set_number: 1 }] }, auth_headers

      expect(last_response.status).to eq(422)
      expect(gig.gig_songs.reload.count).to eq(3)
    end

    it 'rolls the setlist back when an item fails validation mid-replacement' do
      post_json "/api/mobile/gigs/#{gig.id}/songs/reorder",
                { band_id: band.id,
                  items: [
                    { gig_song_id: row_a.id, set_number: 1 },
                    { gig_song_id: row_b.id, set_number: 4 }
                  ] }, auth_headers

      expect(last_response.status).to eq(422)
      rows = gig.gig_songs.reload.order(:set_number, :position)
      expect(rows.map(&:id)).to contain_exactly(row_a.id, row_b.id, row_c.id)
      expect(rows.map(&:position)).to eq([1, 2, 1])
    end
  end

  describe 'PATCH /api/mobile/gigs/:id/songs/:gig_song_id/transition' do
    let!(:song_a) { create(:song, title: 'A') }
    let!(:song_b) { create(:song, title: 'B') }
    let!(:row_a) { create(:gig_song, gig: gig, song: song_a, set_number: 1, position: 1) }
    let!(:row_b) { create(:gig_song, gig: gig, song: song_b, set_number: 1, position: 2) }

    before do
      band.songs << song_a
      band.songs << song_b
    end

    it 'sets transition fields on a non-last song' do
      patch_json "/api/mobile/gigs/#{gig.id}/songs/#{row_a.id}/transition",
                 { has_transition: true, transition_type: 'Key change',
                   transition_notes: 'Watch the drummer', transition_timing: 4,
                   band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      row_a.reload
      expect(row_a.has_transition).to be true
      expect(row_a.transition_type).to eq('Key change')
      expect(row_a.transition_notes).to eq('Watch the drummer')
      expect(row_a.transition_timing).to eq(4)

      entry = JSON.parse(last_response.body)['data']['sets']['1']['songs']
                                        .find { |s| s['gig_song_id'] == row_a.id }
      expect(entry['has_transition']).to be true
    end

    it 'leaves absent fields untouched and clears explicitly blank ones' do
      row_a.update!(has_transition: true, transition_type: 'Key change')

      patch_json "/api/mobile/gigs/#{gig.id}/songs/#{row_a.id}/transition",
                 { has_transition: true, band_id: band.id }, auth_headers
      expect(row_a.reload.transition_type).to eq('Key change')

      patch_json "/api/mobile/gigs/#{gig.id}/songs/#{row_a.id}/transition",
                 { has_transition: true, transition_type: '', band_id: band.id }, auth_headers
      expect(row_a.reload.transition_type).to be_nil
    end

    it 'forces has_transition off for the last song in a set' do
      patch_json "/api/mobile/gigs/#{gig.id}/songs/#{row_b.id}/transition",
                 { has_transition: true, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(row_b.reload.has_transition).to be false
      entry = JSON.parse(last_response.body)['data']['sets']['1']['songs']
                                        .find { |s| s['gig_song_id'] == row_b.id }
      expect(entry['has_transition']).to be false
    end

    it '400s without has_transition' do
      patch_json "/api/mobile/gigs/#{gig.id}/songs/#{row_a.id}/transition",
                 { transition_type: 'Key change', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('has_transition is required')
    end

    it "404s on another band's gig" do
      patch_json "/api/mobile/gigs/#{foreign_gig.id}/songs/#{row_a.id}/transition",
                 { has_transition: true, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/gigs/:id/setlist/copy_from' do
    let!(:source_gig) do
      create(:gig, band: band, name: 'Source Gig', performance_date: Date.new(2026, 9, 1))
    end

    it 'copies the source setlist onto an empty gig' do
      song = create(:song, title: 'Copied Song')
      band.songs << song
      create(:gig_song, gig: source_gig, song: song, set_number: 2, position: 1)

      post_json "/api/mobile/gigs/#{gig.id}/setlist/copy_from",
                { source_gig_id: source_gig.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(setlist_titles(data, 2)).to eq(['Copied Song'])
      copied = gig.gig_songs.reload
      expect(copied.count).to eq(1)
      expect(copied.first.set_number).to eq(2)
      expect(copied.first.position).to eq(1)
      # The source is untouched
      expect(source_gig.gig_songs.reload.count).to eq(1)
    end

    it "404s when the source gig belongs to another band" do
      post_json "/api/mobile/gigs/#{gig.id}/setlist/copy_from",
                { source_gig_id: foreign_gig.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(gig.gig_songs.reload).to be_empty
    end

    it '422s when the target gig already has songs' do
      song = create(:song)
      band.songs << song
      create(:gig_song, gig: gig, song: song, set_number: 1, position: 1)

      post_json "/api/mobile/gigs/#{gig.id}/setlist/copy_from",
                { source_gig_id: source_gig.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Gig already has songs assigned')
    end

    it '422s on self-copy' do
      post_json "/api/mobile/gigs/#{gig.id}/setlist/copy_from",
                { source_gig_id: gig.id, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Cannot copy a setlist onto itself')
    end

    it '400s without source_gig_id' do
      post_json "/api/mobile/gigs/#{gig.id}/setlist/copy_from", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('source_gig_id is required')
    end
  end

  describe 'authentication' do
    it 'returns a JSON 401 without a token' do
      post_json "/api/mobile/gigs/#{gig.id}/songs", { song_id: 1, band_id: band.id }

      expect(last_response.status).to eq(401)
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end
  end
end
