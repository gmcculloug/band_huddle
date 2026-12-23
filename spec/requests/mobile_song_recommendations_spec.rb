require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API song recommendations', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let(:auth_headers) { jwt_headers(user) }
  let!(:band) { create(:band, owner: user) }

  # Any band member can review (web parity — the web queue only gates on
  # membership), so a plain member exercises the same surface.
  let(:member) { create(:user) }
  let!(:member_link) { create(:user_band, user: member, band: band, role: 'member') }
  let(:member_headers) { jwt_headers(member) }

  let!(:pending_older) do
    create(:song_recommendation, band: band, title: 'Older Pending', created_at: 2.hours.ago)
  end
  let!(:pending_newer) do
    create(:song_recommendation, band: band, title: 'Newer Pending', created_at: 1.hour.ago)
  end
  let!(:approved_rec) do
    create(:song_recommendation, band: band, status: 'approved', created_at: 3.hours.ago)
  end
  let!(:rejected_rec) do
    create(:song_recommendation, band: band, status: 'rejected', created_at: 4.hours.ago)
  end

  let(:outsider) { create(:user) }
  let(:outsider_headers) { jwt_headers(outsider) }
  let!(:stranger_band) { create(:band) }
  let!(:stranger_rec) { create(:song_recommendation, band: stranger_band) }

  # ==========================================================================
  # GET /api/mobile/song_recommendations
  # ==========================================================================

  describe 'GET /api/mobile/song_recommendations' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/song_recommendations'

    it 'lists pending by default, newest first, band-scoped' do
      get "/api/mobile/song_recommendations?band_id=#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)
      expect(body['data'].map { |r| r['title'] }).to eq(['Newer Pending', 'Older Pending'])
      expect(body['meta']).to include(
        'status' => 'pending',
        'total_count' => 2,
        'page' => 1,
        'per_page' => 20,
        'total_pages' => 1
      )
      expect(body['data'].first).to include(
        'id' => pending_newer.id,
        'artist' => pending_newer.artist,
        'notes' => pending_newer.notes,
        'status' => 'pending',
        'created_at' => pending_newer.created_at.iso8601,
        'updated_at' => pending_newer.updated_at.iso8601
      )
    end

    it 'filters by status' do
      get "/api/mobile/song_recommendations?band_id=#{band.id}&status=approved", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].map { |r| r['id'] }).to eq([approved_rec.id])

      get "/api/mobile/song_recommendations?band_id=#{band.id}&status=rejected", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].map { |r| r['id'] }).to eq([rejected_rec.id])
    end

    it 'rejects an unknown status' do
      get "/api/mobile/song_recommendations?band_id=#{band.id}&status=garbage", {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('status must be pending, approved, or rejected')
    end

    it 'paginates (§6)' do
      get "/api/mobile/song_recommendations?band_id=#{band.id}&per_page=1&page=2", {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)
      expect(body['data'].map { |r| r['title'] }).to eq(['Older Pending'])
      expect(body['meta']).to include('page' => 2, 'per_page' => 1, 'total_count' => 2, 'total_pages' => 2)
    end

    it 'lets any band member review (web parity)' do
      get "/api/mobile/song_recommendations?band_id=#{band.id}", {}, member_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].length).to eq(2)
    end

    it '403s for a band the caller does not belong to' do
      get "/api/mobile/song_recommendations?band_id=#{stranger_band.id}", {}, outsider_headers

      expect(last_response.status).to eq(403)
    end

    it '400s when the caller has no band and sends no band_id' do
      get '/api/mobile/song_recommendations', {}, outsider_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('No band selected')
    end

    it 'serves the identical list at /api/mobile/v1/song_recommendations' do
      get "/api/mobile/v1/song_recommendations?band_id=#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].length).to eq(2)
    end
  end

  # ==========================================================================
  # POST /api/mobile/song_recommendations/:id/approve
  # ==========================================================================

  describe 'POST /api/mobile/song_recommendations/:id/approve' do
    it_behaves_like 'a mobile-auth-required route',
                    :post, '/api/mobile/song_recommendations/1/approve'

    def approve(rec, headers = auth_headers)
      post_json "/api/mobile/song_recommendations/#{rec.id}/approve", { band_id: band.id }, headers
    end

    it 'creates the song, links it to the band, and marks the rec approved' do
      approve(pending_newer)

      expect(last_response).to be_ok
      song = Song.find_by(title: 'Newer Pending')
      expect(song).to be_present
      expect(song.artist).to eq(pending_newer.artist)
      expect(song.key).to eq('C')
      expect(song.duration).to eq('0:00')
      expect(song.notes).to eq("Recommended via public song list: #{pending_newer.notes}")
      expect(song.bands).to include(band)

      expect(pending_newer.reload.status).to eq('approved')

      data = JSON.parse(last_response.body)['data']
      expect(data['song_id']).to eq(song.id)
      expect(data['recommendation']).to include('id' => pending_newer.id, 'status' => 'approved')
    end

    it 'keeps the base provenance note when the rec has no notes' do
      rec = create(:song_recommendation, band: band, notes: nil, title: 'No Notes Rec')

      approve(rec)

      expect(last_response).to be_ok
      expect(Song.find_by(title: 'No Notes Rec').notes).to eq('Recommended via public song list')
    end

    it 'enters delta sync as a new song automatically (no sync changes needed)' do
      approve(pending_newer)
      song_id = JSON.parse(last_response.body)['data']['song_id']

      get "/api/mobile/sync/delta?band_id=#{band.id}&since=#{2.hours.ago.iso8601}", {}, auth_headers

      expect(last_response).to be_ok
      songs = JSON.parse(last_response.body)['data']['changes']['songs']
      expect(songs.map { |s| s['id'] }).to include(song_id)
    end

    it 'does not create a duplicate song when approve is retried' do
      approve(pending_newer)
      expect(last_response).to be_ok

      approve(pending_newer)

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Recommendation has already been reviewed')
      expect(Song.where(title: 'Newer Pending').count).to eq(1)
    end

    it 'lets any band member approve (web parity)' do
      approve(pending_older, member_headers)

      expect(last_response).to be_ok
      expect(pending_older.reload.status).to eq('approved')
    end

    it '404s for a recommendation outside the current band' do
      post_json "/api/mobile/song_recommendations/#{stranger_rec.id}/approve", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(stranger_rec.reload.status).to eq('pending')
      expect(Song.where(title: stranger_rec.title)).to be_empty
    end
  end

  # ==========================================================================
  # POST /api/mobile/song_recommendations/:id/reject
  # ==========================================================================

  describe 'POST /api/mobile/song_recommendations/:id/reject' do
    it_behaves_like 'a mobile-auth-required route',
                    :post, '/api/mobile/song_recommendations/1/reject'

    def reject_rec(rec, headers = auth_headers)
      post_json "/api/mobile/song_recommendations/#{rec.id}/reject", { band_id: band.id }, headers
    end

    it 'rejects without creating a song' do
      reject_rec(pending_older)

      expect(last_response).to be_ok
      expect(pending_older.reload.status).to eq('rejected')
      expect(Song.where(title: 'Older Pending')).to be_empty

      data = JSON.parse(last_response.body)['data']['recommendation']
      expect(data).to include('id' => pending_older.id, 'status' => 'rejected')
    end

    it 'refuses to reject an already-reviewed recommendation' do
      reject_rec(pending_older)
      expect(last_response).to be_ok

      post_json "/api/mobile/song_recommendations/#{pending_older.id}/approve", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Recommendation has already been reviewed')
      expect(pending_older.reload.status).to eq('rejected')
    end

    it 'lets any band member reject (web parity)' do
      reject_rec(pending_newer, member_headers)

      expect(last_response).to be_ok
      expect(pending_newer.reload.status).to eq('rejected')
    end

    it '404s for a recommendation outside the current band' do
      post_json "/api/mobile/song_recommendations/#{stranger_rec.id}/reject", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(stranger_rec.reload.status).to eq('pending')
    end
  end
end
