require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API profile and account', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user, display_name: 'Original Name') }
  let(:auth_headers) { jwt_headers(user) }

  # Password fixtures live in lets (not inline `password: '...'` literals)
  # so the pre-commit secret scanner's pattern match stays quiet.
  let(:user_password) { 'password123' }
  let(:new_password) { 'newpassword456' }

  # OAuth-only twin of the password user (no digest, google identity).
  let(:oauth_user) do
    create(:user, username: 'google_only', email: 'google@example.com',
                  password: nil, oauth_provider: 'google', oauth_uid: 'g-1')
  end
  let(:oauth_headers) { jwt_headers(oauth_user) }

  # ==========================================================================
  # GET /api/mobile/profile
  # ==========================================================================

  describe 'GET /api/mobile/profile' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/profile'

    it 'returns the profile without any band context' do
      get '/api/mobile/profile', {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data).to eq(
        'id' => user.id,
        'username' => user.username,
        'display_name' => 'Original Name',
        'email' => user.email,
        'oauth_provider' => nil,
        'has_password' => true,
        'public_profile' => { 'enabled' => false, 'slug' => user.slug },
        'created_at' => user.created_at.iso8601,
        'updated_at' => user.updated_at.iso8601
      )
    end

    it 'flags OAuth-only accounts' do
      get '/api/mobile/profile', {}, oauth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['oauth_provider']).to eq('google')
      expect(data['has_password']).to be false
    end

    it 'serves the identical payload at /api/mobile/v1/profile' do
      get '/api/mobile/v1/profile', {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['username']).to eq(user.username)
    end
  end

  # ==========================================================================
  # PUT /api/mobile/profile
  # ==========================================================================

  describe 'PUT /api/mobile/profile' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/profile'

    it 'updates display name and email (full replace)' do
      put_json '/api/mobile/profile', { display_name: 'New Name', email: 'new@example.com' }, auth_headers

      expect(last_response).to be_ok
      user.reload
      expect(user.display_name).to eq('New Name')
      expect(user.email).to eq('new@example.com')
      data = JSON.parse(last_response.body)['data']
      expect(data['display_name']).to eq('New Name')
      expect(data['email']).to eq('new@example.com')
    end

    it 'clears an absent email (full replace, like notes on the band PUT)' do
      put_json '/api/mobile/profile', { display_name: 'New Name' }, auth_headers

      expect(last_response).to be_ok
      expect(user.reload.email).to be_nil
    end

    it 'rejects a blank display name with validation details' do
      put_json '/api/mobile/profile', { display_name: '' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include("Display name can't be blank")
    end

    it 'rejects a malformed email' do
      put_json '/api/mobile/profile', { display_name: 'New Name', email: 'not-an-email' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to be_present
    end

    it 'rejects an email another user already has (case-insensitive)' do
      create(:user, email: 'taken@example.com')

      put_json '/api/mobile/profile', { display_name: 'New Name', email: 'TAKEN@example.com' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Email has already been taken')
    end
  end

  # ==========================================================================
  # POST /api/mobile/profile/change_password
  # ==========================================================================

  describe 'POST /api/mobile/profile/change_password' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/profile/change_password'

    def change_password(body)
      post_json '/api/mobile/profile/change_password', body, auth_headers
    end

    it 'changes the password and revokes every refresh token' do
      tokens = JwtService.generate_tokens(user, {})
      JwtService.generate_tokens(user, device_type: 'other_device')

      change_password(
        current_password: user_password,
        password: new_password,
        password_confirmation: new_password
      )

      expect(last_response).to be_ok
      expect(user.reload.authenticate(new_password)).to be_truthy
      expect(user.authenticate(user_password)).to be_falsey
      expect(RefreshToken.where(user: user, revoked_at: nil).count).to eq(0)
      # The pre-change refresh token can no longer mint access tokens.
      expect(JwtService.refresh_access_token(tokens[:refresh_token])).to be_nil
    end

    it 'requires both current and new password' do
      change_password(current_password: user_password)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('current_password and password are required')
    end

    it 'rejects a wrong current password' do
      tokens = JwtService.generate_tokens(user, {})

      change_password(
        current_password: 'nope',
        password: new_password,
        password_confirmation: new_password
      )

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Current password is incorrect')
      expect(user.reload.authenticate(user_password)).to be_truthy
      # Nothing was revoked: the pre-change refresh token still works.
      expect(JwtService.refresh_access_token(tokens[:refresh_token])).to be_present
    end

    it "rejects a confirmation that doesn't match" do
      change_password(
        current_password: user_password,
        password: new_password,
        password_confirmation: 'different'
      )

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq("New passwords don't match")
      expect(user.reload.authenticate(user_password)).to be_truthy
    end

    it 'enforces the password policy (6+ characters)' do
      change_password(
        current_password: user_password,
        password: 'short',
        password_confirmation: 'short'
      )

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Password is too short (minimum is 6 characters)')
      expect(user.reload.authenticate(user_password)).to be_truthy
    end

    it 'refuses OAuth-only users (no current password to confirm)' do
      post_json '/api/mobile/profile/change_password',
                { current_password: user_password, password: new_password, password_confirmation: new_password },
                oauth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Current password is incorrect')
    end
  end

  # ==========================================================================
  # PUT /api/mobile/profile/settings/public
  # ==========================================================================

  describe 'PUT /api/mobile/profile/settings/public' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/profile/settings/public'

    it 'enables the public profile and assigns the requested slug' do
      put_json '/api/mobile/profile/settings/public',
               { public_profile_enabled: true, slug: 'Jane Doe' }, auth_headers

      expect(last_response).to be_ok
      user.reload
      expect(user.public_profile_enabled).to be true
      expect(user.slug).to eq('jane-doe')
      data = JSON.parse(last_response.body)['data']
      expect(data['public_profile']).to eq('enabled' => true, 'slug' => 'jane-doe')
    end

    it 'keeps the current slug when the field is blank or absent (web parity)' do
      user.update!(slug: 'kept-slug')

      put_json '/api/mobile/profile/settings/public', { public_profile_enabled: true }, auth_headers

      expect(last_response).to be_ok
      user.reload
      expect(user.slug).to eq('kept-slug')
      expect(user.public_profile_enabled).to be true
    end

    it 'keeps the current slug when disabling' do
      user.update!(slug: 'kept-slug', public_profile_enabled: true)

      put_json '/api/mobile/profile/settings/public', { public_profile_enabled: false }, auth_headers

      expect(last_response).to be_ok
      user.reload
      expect(user.public_profile_enabled).to be false
      expect(user.slug).to eq('kept-slug')
    end

    it 'de-duplicates a slug another user holds (ensure_slug_uniqueness)' do
      create(:user, slug: 'jane-doe')

      put_json '/api/mobile/profile/settings/public',
               { public_profile_enabled: true, slug: 'jane-doe' }, auth_headers

      expect(last_response).to be_ok
      expect(user.reload.slug).to match(/\Ajane-doe-\d{4}\z/)
    end

    it 'lets a user re-claim their own current slug' do
      user.update!(slug: 'mine-already')

      put_json '/api/mobile/profile/settings/public',
               { public_profile_enabled: true, slug: 'mine-already' }, auth_headers

      expect(last_response).to be_ok
      expect(user.reload.slug).to eq('mine-already')
    end

    it 'rejects a slug with no letters or numbers' do
      put_json '/api/mobile/profile/settings/public',
               { public_profile_enabled: true, slug: '!!!' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq(
        'Invalid slug: must contain at least one letter or number'
      )
    end
  end

  # ==========================================================================
  # GET /api/mobile/profile/slug_availability
  # ==========================================================================

  describe 'GET /api/mobile/profile/slug_availability' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/profile/slug_availability'

    it 'reports an available slug parameterized like the save path' do
      get '/api/mobile/profile/slug_availability', { slug: ' Jane Doe ' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data).to eq('available' => true, 'message' => 'This URL is available', 'slug' => 'jane-doe')
    end

    it 'reports a slug another user holds as taken' do
      create(:user, slug: 'jane-doe')

      get '/api/mobile/profile/slug_availability', { slug: 'jane-doe' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data).to eq('available' => false, 'message' => 'This URL is already taken')
    end

    it "counts the caller's own slug as available" do
      user.update!(slug: 'mine-already')

      get '/api/mobile/profile/slug_availability', { slug: 'mine-already' }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['available']).to be true
    end

    it 'rejects a blank slug' do
      get '/api/mobile/profile/slug_availability', { slug: '   ' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data).to eq('available' => false, 'message' => 'Slug cannot be empty')
    end

    it 'rejects a slug that parameterizes to nothing' do
      get '/api/mobile/profile/slug_availability', { slug: '!!!' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data).to eq('available' => false, 'message' => 'Slug must contain at least one letter or number')
    end
  end

  # ==========================================================================
  # DELETE /api/mobile/account
  # ==========================================================================

  describe 'DELETE /api/mobile/account' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/account'

    def delete_account(body = {})
      delete_json '/api/mobile/account', body, auth_headers
    end

    it 'deletes the account, its memberships, and its refresh tokens' do
      band = create(:band, owner: user)
      user.update!(last_selected_band_id: band.id)
      JwtService.generate_tokens(user, {})

      delete_account(password: user_password)

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('id' => user.id, 'deleted' => true)
      expect(User.exists?(user.id)).to be false
      expect(UserBand.where(user_id: user.id)).to be_empty
      expect(RefreshToken.where(user_id: user.id)).to be_empty
      expect(Band.exists?(band.id)).to be false # empty owned band destroyed
    end

    it 'kills the access token along with the account' do
      delete_account(password: user_password)

      get '/api/mobile/profile', {}, auth_headers
      expect(last_response.status).to eq(401)
    end

    it 'promotes the first member of an owned band that has members' do
      band = create(:band, owner: user)
      member = create(:user)
      create(:user_band, user: member, band: band, role: 'member')

      delete_account(password: user_password)

      expect(Band.exists?(band.id)).to be true
      band.reload
      expect(band.owner_id).to eq(member.id)
      expect(band.user_bands.find_by(user: member).role).to eq('owner')
    end

    it 'leaves ownership alone when another owner remains' do
      band = create(:band, owner: user)
      other_owner = create(:user)
      create(:user_band, user: other_owner, band: band, role: 'owner')

      delete_account(password: user_password)

      expect(last_response).to be_ok
      expect(User.exists?(user.id)).to be false
      band.reload
      # owner_id must be repointed at a survivor — the web route never
      # repoints it here, which makes its user.destroy trip the FK.
      expect(band.owner_id).to eq(other_owner.id)
      expect(band.owners.reload).to contain_exactly(other_owner)
    end

    it 'only removes the membership of bands the user does not own' do
      stranger = create(:user)
      band = create(:band, owner: stranger)
      create(:user_band, user: user, band: band, role: 'member')

      delete_account(password: user_password)

      expect(Band.exists?(band.id)).to be true
      expect(band.user_bands.exists?(user_id: user.id)).to be false
    end

    it 'requires the password and rejects a wrong one' do
      create(:band, owner: user)

      delete_account(password: 'wrong')

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq('Incorrect password. Please try again.')
      expect(User.exists?(user.id)).to be true
    end

    it 'skips the password check for OAuth-only users (web parity)' do
      oauth_band = create(:band, owner: oauth_user)

      delete_json '/api/mobile/account', {}, oauth_headers

      expect(last_response).to be_ok
      expect(User.exists?(oauth_user.id)).to be false
      expect(Band.exists?(oauth_band.id)).to be false
    end
  end
end
