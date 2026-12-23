require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API band management', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let(:member) { create(:user) }
  let!(:member_link) { create(:user_band, user: member, band: band, role: 'member') }
  let(:auth_headers) { jwt_headers(user) }
  let(:member_headers) { jwt_headers(member) }

  let(:outsider) { create(:user) }
  let(:outsider_headers) { jwt_headers(outsider) }
  let!(:stranger_band) { create(:band) } # user is not a member

  # ==========================================================================
  # GET /api/mobile/bands
  # ==========================================================================
  describe 'GET /api/mobile/bands' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/bands'

    it "lists the user's bands with role, counts, and updated_at" do
      get '/api/mobile/bands', {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)

      expect(body['meta']['total_count']).to eq(1)
      entry = body['data'].find { |b| b['id'] == band.id }
      expect(entry['name']).to eq(band.name)
      expect(entry['slug']).to eq(band.slug)
      expect(entry['role']).to eq('owner')
      expect(entry['updated_at']).to eq(band.updated_at.iso8601)
      expect(entry['counts']).to eq(
        'members' => 2, 'gigs' => 0, 'songs' => 0, 'venues' => 0, 'practices' => 0
      )
      expect(entry).not_to have_key('members')
    end

    it 'reports the caller role per band (member of the second band)' do
      other = create(:band)
      create(:user_band, user: user, band: other, role: 'member')

      get '/api/mobile/bands', {}, auth_headers

      roles = JSON.parse(last_response.body)['data'].index_by { |b| b['id'] }
      expect(roles[other.id]['role']).to eq('member')
    end

    it "excludes bands the user does not belong to" do
      get '/api/mobile/bands', {}, auth_headers

      ids = JSON.parse(last_response.body)['data'].map { |b| b['id'] }
      expect(ids).not_to include(stranger_band.id)
    end

    it 'serves the identical payload at /api/mobile/v1/bands' do
      get '/api/mobile/bands', {}, auth_headers
      unversioned = last_response.body

      get '/api/mobile/v1/bands', {}, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(JSON.parse(unversioned))
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands
  # ==========================================================================
  describe 'POST /api/mobile/bands' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands'

    it 'creates the band with an owner membership and returns the detail payload' do
      post_json '/api/mobile/bands', { name: 'New Mobile Band', notes: 'From iOS' }, auth_headers

      expect(last_response.status).to eq(201)
      data = JSON.parse(last_response.body)['data']

      new_band = Band.find_by(name: 'New Mobile Band')
      expect(new_band).to be_present
      expect(new_band.owner_id).to eq(user.id)
      expect(new_band.notes).to eq('From iOS')
      expect(user.owner_of?(new_band)).to be true

      expect(data['id']).to eq(new_band.id)
      expect(data['role']).to eq('owner')
      expect(data['counts']['members']).to eq(1)
      expect(data['members'].map { |m| m['id'] }).to eq([user.id])
      expect(data['members'].first['role']).to eq('owner')
    end

    it 'records slug and timestamps on the payload' do
      post_json '/api/mobile/bands', { name: 'Slug Source Band' }, auth_headers

      data = JSON.parse(last_response.body)['data']
      expect(data['slug']).to eq('slug-source-band')
      expect(data['created_at']).to be_present
      expect(data['updated_at']).to be_present
    end

    it "sets last_selected_band_id for the user's first band" do
      fresh_user = create(:user)
      fresh_headers = jwt_headers(fresh_user)

      expect(fresh_user.bands.count).to eq(0)
      post_json '/api/mobile/bands', { name: 'First Band' }, fresh_headers

      expect(last_response.status).to eq(201)
      expect(fresh_user.reload.last_selected_band_id).to eq(
        JSON.parse(last_response.body)['data']['id']
      )
    end

    it 'leaves last_selected_band_id alone when the user already has a band' do
      user.update!(last_selected_band_id: band.id)

      post_json '/api/mobile/bands', { name: 'Second Band' }, auth_headers

      expect(last_response.status).to eq(201)
      expect(user.reload.last_selected_band_id).to eq(band.id)
    end

    it 'returns 422 with details for a blank name' do
      post_json '/api/mobile/bands', { name: '' }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include("Name can't be blank")
    end

    it 'returns 422 for a duplicate band name (global uniqueness)' do
      post_json '/api/mobile/bands', { name: band.name }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Name has already been taken')
    end
  end

  # ==========================================================================
  # GET /api/mobile/bands/:id
  # ==========================================================================
  describe 'GET /api/mobile/bands/:id' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/bands/1'

    it 'returns the band with members and their roles' do
      get "/api/mobile/bands/#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)

      expect(body['data']['id']).to eq(band.id)
      expect(body['meta']['band_id']).to eq(band.id)

      members = body['data']['members'].index_by { |m| m['id'] }
      expect(members[user.id]['username']).to eq(user.username)
      expect(members[user.id]['role']).to eq('owner')
      expect(members[member.id]['role']).to eq('member')
      expect(members[member.id]['email']).to eq(member.email)
      expect(members[member.id]['joined_at']).to be_present
    end

    it 'returns 404 for a band the user does not belong to' do
      get "/api/mobile/bands/#{stranger_band.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band not found')
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id
  # ==========================================================================
  describe 'PUT /api/mobile/bands/:id' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/bands/1'

    it 'updates name and notes (any member can edit, web parity)' do
      put_json "/api/mobile/bands/#{band.id}", { name: 'Renamed Band', notes: 'New notes' }, member_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['name']).to eq('Renamed Band')
      expect(data['notes']).to eq('New notes')
      expect(band.reload.name).to eq('Renamed Band')
      expect(band.notes).to eq('New notes')
    end

    it 'clears an absent notes field (full replace, like the practice PUT)' do
      put_json "/api/mobile/bands/#{band.id}", { name: band.name }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['notes']).to be_nil
      expect(band.reload.notes).to be_nil
    end

    it 'returns 422 with details for a blank name' do
      put_json "/api/mobile/bands/#{band.id}", { name: '' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include("Name can't be blank")
    end

    it 'returns 422 for a duplicate name' do
      put_json "/api/mobile/bands/#{band.id}", { name: stranger_band.name }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Name has already been taken')
    end

    it 'returns 404 for a band the user does not belong to' do
      put_json "/api/mobile/bands/#{stranger_band.id}", { name: 'Nope' }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band not found')
    end
  end

  # ==========================================================================
  # DELETE /api/mobile/bands/:id
  # ==========================================================================
  describe 'DELETE /api/mobile/bands/:id' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/bands/1'

    it 'deletes the band and its memberships (owner only)' do
      delete "/api/mobile/bands/#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('id' => band.id, 'deleted' => true)
      expect(Band.exists?(band.id)).to be false
      expect(UserBand.where(band_id: band.id)).to be_empty
    end

    it 'returns 403 for a non-owner member' do
      delete "/api/mobile/bands/#{band.id}", {}, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Only the band owner can delete this band')
      expect(Band.exists?(band.id)).to be true
    end

    it 'returns 404 for a band the user does not belong to' do
      delete "/api/mobile/bands/#{stranger_band.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band not found')
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands/:id/members
  # ==========================================================================
  describe 'POST /api/mobile/bands/:id/members' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands/1/members'

    let(:invitee) { create(:user) }

    it 'adds an existing user by email (case-insensitive) with the member role' do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: invitee.email.upcase }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']

      added = data['members'].find { |m| m['id'] == invitee.id }
      expect(added['role']).to eq('member')
      expect(invitee.member_of?(band)).to be true
    end

    it 'honors an explicit owner role' do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: invitee.email, role: 'owner' }, auth_headers

      expect(last_response).to be_ok
      expect(invitee.reload.owner_of?(band)).to be true
    end

    it 'returns 403 for a non-owner caller' do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: invitee.email }, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Only band owners can add new members')
    end

    it 'returns 422 for a blank email' do
      post_json "/api/mobile/bands/#{band.id}/members", { email: '   ' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Email cannot be blank')
    end

    it "returns 404 when no user matches the email" do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: 'nobody@example.com' }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to include('nobody@example.com')
    end

    it 'returns 422 when the user is already a member' do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: member.email }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to include('already a member')
    end

    it "returns 422 for a role outside member/owner" do
      post_json "/api/mobile/bands/#{band.id}/members",
                { email: invitee.email, role: 'admin' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq("Invalid role. Must be 'member' or 'owner'")
    end

    it 'returns 404 for a band the user does not belong to' do
      post_json "/api/mobile/bands/#{stranger_band.id}/members",
                { email: invitee.email }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band not found')
    end
  end

  # ==========================================================================
  # DELETE /api/mobile/bands/:id/members/:user_id
  # ==========================================================================
  describe 'DELETE /api/mobile/bands/:id/members/:user_id' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/bands/1/members/1'

    it 'lets the owner remove another member' do
      delete "/api/mobile/bands/#{band.id}/members/#{member.id}", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('user_id' => member.id, 'removed' => true)
      expect(member.reload.member_of?(band)).to be false
    end

    it 'lets a member remove themselves' do
      delete "/api/mobile/bands/#{band.id}/members/#{member.id}", {}, member_headers

      expect(last_response).to be_ok
      expect(member.reload.member_of?(band)).to be false
    end

    it 'returns 403 when a member tries to remove someone else' do
      third = create(:user)
      create(:user_band, user: third, band: band, role: 'member')

      delete "/api/mobile/bands/#{band.id}/members/#{third.id}", {}, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Only band owners can remove other members')
    end

    it 'refuses to remove an owner on behalf of another member (even an owner)' do
      delete "/api/mobile/bands/#{band.id}/members/#{user.id}", {}, member_headers

      # member is not an owner: the 403 owner check fires first
      expect(last_response.status).to eq(403)

      # an owner still cannot remove a fellow owner
      create(:user_band, user: outsider, band: band, role: 'owner')
      delete "/api/mobile/bands/#{band.id}/members/#{user.id}", {}, jwt_headers(outsider)

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to include('Cannot remove an owner')
    end

    it 'refuses to remove the last member' do
      solo_band = create(:band, owner: user)

      delete "/api/mobile/bands/#{solo_band.id}/members/#{user.id}", {}, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Cannot remove the last member from the band')
    end

    it 'refuses to remove the last owner (self-removal with members left)' do
      delete "/api/mobile/bands/#{band.id}/members/#{user.id}", {}, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to include('Cannot remove the last owner')
    end

    it 'returns 404 when the target is not a member of the band' do
      delete "/api/mobile/bands/#{band.id}/members/#{outsider.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('User is not a member of this band')
    end

    it 'returns 404 for an unknown user id' do
      delete "/api/mobile/bands/#{band.id}/members/999999", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band or user not found')
    end

    it 'returns 404 for a band the user does not belong to' do
      delete "/api/mobile/bands/#{stranger_band.id}/members/#{user.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # PATCH /api/mobile/bands/:id/members/:user_id
  # ==========================================================================
  describe 'PATCH /api/mobile/bands/:id/members/:user_id' do
    it_behaves_like 'a mobile-auth-required route', :patch, '/api/mobile/bands/1/members/1'

    it 'promotes a member to owner and returns the updated roster' do
      patch_json "/api/mobile/bands/#{band.id}/members/#{member.id}", { role: 'owner' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']

      expect(member.reload.owner_of?(band)).to be true
      expect(data['members'].find { |m| m['id'] == member.id }['role']).to eq('owner')
    end

    it 'repoints owner_id to the first remaining owner when the original is demoted' do
      member.user_bands.find_by(band: band).update!(role: 'owner') # two owners now

      patch_json "/api/mobile/bands/#{band.id}/members/#{user.id}", { role: 'member' }, auth_headers

      expect(last_response).to be_ok
      expect(band.reload.owner_id).to eq(member.id)
      expect(user.reload.owner_of?(band)).to be false
    end

    it 'returns 403 for a non-owner caller' do
      patch_json "/api/mobile/bands/#{band.id}/members/#{member.id}", { role: 'owner' }, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Only band owners can change membership roles')
    end

    it "returns 422 for a role outside member/owner" do
      patch_json "/api/mobile/bands/#{band.id}/members/#{member.id}", { role: 'chief' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq("Invalid role. Must be 'member' or 'owner'")
    end

    it 'returns 404 when the target is not a member of the band' do
      patch_json "/api/mobile/bands/#{band.id}/members/#{outsider.id}", { role: 'owner' }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('User is not a member of this band')
    end

    it 'refuses to demote the last owner' do
      patch_json "/api/mobile/bands/#{band.id}/members/#{user.id}", { role: 'member' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to include('Cannot remove the last owner')
    end

    it 'returns 404 for a band the user does not belong to' do
      patch_json "/api/mobile/bands/#{stranger_band.id}/members/#{user.id}",
                 { role: 'owner' }, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands/:id/transfer_ownership
  # ==========================================================================
  describe 'POST /api/mobile/bands/:id/transfer_ownership' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands/1/transfer_ownership'

    it 'promotes a member to owner (the caller keeps their own owner role)' do
      post_json "/api/mobile/bands/#{band.id}/transfer_ownership",
                { user_id: member.id }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']

      expect(member.reload.owner_of?(band)).to be true
      expect(user.reload.owner_of?(band)).to be true # web parity: no swap
      expect(data['members'].find { |m| m['id'] == member.id }['role']).to eq('owner')
    end

    it 'returns 403 for a non-owner caller' do
      post_json "/api/mobile/bands/#{band.id}/transfer_ownership",
                { user_id: member.id }, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Only band owners can transfer ownership')
    end

    it 'returns 422 when the target is already an owner' do
      post_json "/api/mobile/bands/#{band.id}/transfer_ownership",
                { user_id: user.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to include('already an owner')
    end

    it 'returns 404 when the target is not a member of the band' do
      post_json "/api/mobile/bands/#{band.id}/transfer_ownership",
                { user_id: outsider.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('The new owner must be a member of this band')
    end

    it 'returns 404 for a band the user does not belong to' do
      post_json "/api/mobile/bands/#{stranger_band.id}/transfer_ownership",
                { user_id: member.id }, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands/:id/copy_songs
  # ==========================================================================
  describe 'POST /api/mobile/bands/:id/copy_songs' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands/1/copy_songs'

    let(:source_band) { create(:band, owner: user) }

    def associate_song_with(band, archived: false)
      song = create(:song)
      song.band_ids = [band.id]
      song.archive! if archived
      song
    end

    let!(:source_song) { associate_song_with(source_band) }
    let!(:second_source_song) { associate_song_with(source_band) }
    let!(:archived_source_song) { associate_song_with(source_band, archived: true) }
    let!(:target_song) { associate_song_with(band) }
    # Already shared with the target band: exercises the skip path.
    let!(:shared_song) do
      song = create(:song)
      song.band_ids = [source_band.id, band.id]
      song
    end

    it "copies the source band's active songs as shared joins" do
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: source_band.id }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']

      expect(data).to eq(
        'source_band_id' => source_band.id,
        'target_band_id' => band.id,
        'copied_count' => 2,
        'skipped_existing' => 1 # shared_song was already in the target band
      )

      # The same Song record is shared, not duplicated
      expect(source_song.reload.bands.map(&:id)).to contain_exactly(source_band.id, band.id)
      expect(Song.where(title: source_song.title).count).to eq(1)
      expect(archived_source_song.reload.bands.map(&:id)).to eq([source_band.id])
    end

    it 'is idempotent: a second call skips everything' do
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: source_band.id }, auth_headers
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: source_band.id }, auth_headers

      data = JSON.parse(last_response.body)['data']
      expect(data['copied_count']).to eq(0)
      expect(data['skipped_existing']).to eq(3) # both new songs + the shared one
    end

    it 'makes copied songs visible to /sync/delta for the target band' do
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: source_band.id }, auth_headers

      get "/api/mobile/sync/delta?band_id=#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      song_ids = JSON.parse(last_response.body)['data']['changes']['songs'].map { |s| s['id'] }
      expect(song_ids).to include(source_song.id, second_source_song.id)
      expect(song_ids).not_to include(archived_source_song.id)
    end

    it 'returns 404 for a source band the user does not belong to' do
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: stranger_band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Band not found')
    end

    it 'returns 404 for a target band the user does not belong to' do
      post_json "/api/mobile/bands/#{stranger_band.id}/copy_songs",
                { source_band_id: source_band.id }, auth_headers

      expect(last_response.status).to eq(404)
    end

    it 'returns 422 when source and target are the same band' do
      post_json "/api/mobile/bands/#{band.id}/copy_songs",
                { source_band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Source band cannot be the same as the target band')
    end

    it 'returns 422 when source_band_id is missing' do
      post_json "/api/mobile/bands/#{band.id}/copy_songs", {}, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Source band is required')
    end
  end
end
