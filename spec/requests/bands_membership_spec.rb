require 'spec_helper'

RSpec.describe 'Band membership management', type: :request do
  let(:owner) { create(:user, username: 'the_owner') }
  let!(:band) { create(:band, name: 'The Band', owner: owner) }
  let(:member) { create(:user, username: 'the_member') }
  let!(:membership) { create(:user_band, band: band, user: member, role: 'member') }
  let(:outsider) { create(:user, username: 'outsider') }

  before { login_as(owner, band) }

  describe 'POST /bands/:id/add_user' do
    it 'adds a user to the band as a member' do
      new_user = create(:user, username: 'newbie')

      expect {
        post "/bands/#{band.id}/add_user", username: 'newbie'
      }.to change { band.users.count }.by(1)

      expect(last_response).to be_ok
      expect(last_response.body).to include("Successfully added 'newbie' to the band")
      expect(new_user.user_bands.find_by(band: band).role).to eq('member')
    end

    it 'matches usernames case-insensitively' do
      create(:user, username: 'CaseSensitive')

      post "/bands/#{band.id}/add_user", username: 'casesensitive'

      expect(last_response.body).to include("Successfully added 'casesensitive' to the band")
    end

    it 'refuses non-owners' do
      login_as(member, band)

      post "/bands/#{band.id}/add_user", username: 'outsider'

      expect(last_response.body).to include('Only band owners can add new members')
      expect(band.users).not_to include(outsider)
    end

    it 'rejects unknown usernames' do
      post "/bands/#{band.id}/add_user", username: 'ghost_user'

      expect(last_response.body).to include("User 'ghost_user' not found")
    end

    it 'rejects blank usernames' do
      post "/bands/#{band.id}/add_user", username: '   '

      expect(last_response.body).to include('Username cannot be empty')
    end

    it 'rejects users already in the band' do
      post "/bands/#{band.id}/add_user", username: 'the_member'

      expect(last_response.body).to include("'the_member' is already a member of this band")
    end
  end

  describe 'POST /bands/:id/remove_user' do
    it 'lets an owner remove another member' do
      expect {
        post "/bands/#{band.id}/remove_user", user_id: member.id
      }.to change { band.users.count }.by(-1)

      expect(last_response.body).to include("Successfully removed 'the_member' from the band")
    end

    it 'lets a member remove themselves and redirects to profile' do
      login_as(member, band)

      expect {
        post "/bands/#{band.id}/remove_user", user_id: member.id
      }.to change { band.users.count }.by(-1)

      expect(last_response).to be_redirect
      expect(last_response.location).to end_with('/profile')
    end

    it 'refuses a non-owner removing another member' do
      login_as(member, band)
      other = create(:user, username: 'other_member')
      create(:user_band, band: band, user: other, role: 'member')

      post "/bands/#{band.id}/remove_user", user_id: other.id

      expect(last_response.body).to include('Only band owners can remove other members')
      expect(band.users).to include(other)
    end

    it 'refuses removing another band owner' do
      second_owner = create(:user, username: 'second_owner')
      create(:user_band, band: band, user: second_owner, role: 'owner')

      post "/bands/#{band.id}/remove_user", user_id: second_owner.id

      expect(last_response.body).to include('Cannot remove an owner')
      expect(band.users).to include(second_owner)
    end

    it 'refuses removing the last owner' do
      post "/bands/#{band.id}/remove_user", user_id: owner.id

      expect(last_response.body).to include('Cannot remove the last owner from the band')
      expect(band.users).to include(owner)
    end

    it 'refuses removing the last member of a band' do
      solo_band = create(:band, name: 'Solo Band', owner: owner)
      login_as(owner, solo_band)

      post "/bands/#{solo_band.id}/remove_user", user_id: owner.id

      expect(last_response.body).to include('Cannot remove the last member from the band')
      expect(solo_band.users).to include(owner)
    end

    it 'refuses removing a user who is not a member' do
      post "/bands/#{band.id}/remove_user", user_id: outsider.id

      expect(last_response.body).to include('User is not a member of this band')
    end
  end

  describe 'POST /bands/:id/change_membership' do
    it 'promotes a member to owner and keeps owner_id in sync' do
      post "/bands/#{band.id}/change_membership", user_id: member.id, role: 'owner'

      expect(last_response.body).to include("Successfully changed 'the_member' to owner")
      expect(membership.reload.role).to eq('owner')
      expect(band.reload.owner_id).to be_in([owner.id, member.id])
    end

    it 'demotes a co-owner to member' do
      membership.update!(role: 'owner')

      post "/bands/#{band.id}/change_membership", user_id: owner.id, role: 'member'

      expect(last_response.body).to include("Successfully changed 'the_owner' to member")
      expect(band.reload.owner_id).to eq(member.id)
      expect(band.user_bands.find_by(user: owner).role).to eq('member')
    end

    it 'refuses demoting the last owner' do
      post "/bands/#{band.id}/change_membership", user_id: owner.id, role: 'member'

      expect(last_response.body).to include('Cannot remove the last owner from the band')
      expect(band.user_bands.find_by(user: owner).role).to eq('owner')
    end

    it 'rejects invalid roles' do
      post "/bands/#{band.id}/change_membership", user_id: member.id, role: 'admin'

      expect(last_response.body).to include("Invalid role. Must be 'member' or 'owner'")
    end

    it 'refuses non-owners' do
      login_as(member, band)

      post "/bands/#{band.id}/change_membership", user_id: member.id, role: 'owner'

      expect(last_response.body).to include('Only band owners can change membership roles')
      expect(membership.reload.role).to eq('member')
    end

    it 'refuses changing a user who is not a member' do
      post "/bands/#{band.id}/change_membership", user_id: outsider.id, role: 'owner'

      expect(last_response.body).to include('User is not a member of this band')
    end
  end

  describe 'POST /bands/:id/transfer_ownership' do
    it 'makes another member an owner' do
      post "/bands/#{band.id}/transfer_ownership", new_owner_id: member.id

      expect(last_response.body).to include("Successfully made 'the_member' an owner")
      expect(membership.reload.role).to eq('owner')
      expect(band.reload.owner_id).to be_in([owner.id, member.id])
    end

    it 'is an error when the member is already an owner' do
      membership.update!(role: 'owner')

      post "/bands/#{band.id}/transfer_ownership", new_owner_id: member.id

      expect(last_response.body).to include('the_member is already an owner of this band')
    end

    it 'refuses a non-member as new owner' do
      post "/bands/#{band.id}/transfer_ownership", new_owner_id: outsider.id

      expect(last_response.body).to include('The new owner must be a member of this band')
    end

    it 'refuses a non-owner initiating the transfer' do
      login_as(member, band)

      post "/bands/#{band.id}/transfer_ownership", new_owner_id: member.id

      expect(last_response.body).to include('Only band owners can transfer ownership')
      expect(membership.reload.role).to eq('member')
    end
  end

  describe 'access from a non-member band context' do
    it 'raises RecordNotFound for every membership route' do
      login_as(outsider)

      [
        [:post, "/bands/#{band.id}/add_user", { username: 'x' }],
        [:post, "/bands/#{band.id}/remove_user", { user_id: member.id }],
        [:post, "/bands/#{band.id}/change_membership", { user_id: member.id, role: 'owner' }],
        [:post, "/bands/#{band.id}/transfer_ownership", { new_owner_id: member.id }]
      ].each do |method, path, params|
        expect {
          send(method, path, params)
        }.to raise_error(ActiveRecord::RecordNotFound), "expected RecordNotFound for #{method} #{path}"
      end
    end
  end
end
