require_relative '../spec_helper'

# Session-surface auth API endpoints (cookie auth via login_as) defined in
# lib/routes/authentication.rb. This is NOT the mobile JWT surface — see
# spec/requests/mobile_api_spec.rb for that.
#
# Per docs/api-contracts-guidelines.md section 3:
#   - GET /api/auth/session and POST /api/auth/logout handle unauthenticated
#     callers themselves (JSON 401); they are unguarded by design.
#   - GET /api/auth/user, POST /api/auth/switch_band,
#     POST /profile/public_profile_settings, and GET /api/check_slug_availability
#     use require_login, which redirects unauthenticated callers to /login.
#
# POST /api/auth/* paths are CSRF-exempt (lib/middleware/browser_csrf_protection.rb);
# the /profile/* POST goes through the auto-CSRF helper in spec_helper.
RSpec.describe 'Session API auth routes', type: :request do
  describe 'GET /api/auth/session' do
    let(:user) { create(:user, username: 'sessionuser', email: 'session@example.com') }
    let(:band) { create(:band, name: 'Session Band', owner: user) }

    it 'returns a valid session with user and current band when logged in' do
      login_as(user, band)

      get '/api/auth/session'

      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'valid' => true,
        'user' => {
          'id' => user.id,
          'username' => 'sessionuser',
          'display_name' => user.display_name_or_fallback,
          'email' => 'session@example.com'
        },
        'current_band' => {
          'id' => band.id,
          'name' => 'Session Band'
        }
      )
    end

    it 'returns a null current_band when the logged-in user has no band' do
      login_as(user)

      get '/api/auth/session'

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(
        'valid' => true,
        'user' => {
          'id' => user.id,
          'username' => 'sessionuser',
          'display_name' => user.display_name_or_fallback,
          'email' => 'session@example.com'
        },
        'current_band' => nil
      )
    end

    it 'returns a JSON 401 when not logged in' do
      get '/api/auth/session'

      expect(last_response.status).to eq(401)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'valid' => false,
        'error' => 'Session expired or invalid'
      )
    end
  end

  describe 'POST /api/auth/logout' do
    let(:user) { create(:user, username: 'logoutuser') }
    let!(:band) { create(:band, name: 'Logout Band', owner: user) }

    it 'clears the session and records the last selected band' do
      login_as(user, band)

      post '/api/auth/logout'

      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'success' => true,
        'message' => 'Logged out successfully'
      )

      # The session is really gone: the session probe now reports 401.
      get '/api/auth/session'
      expect(last_response.status).to eq(401)

      # Band selection was persisted before the session was cleared.
      expect(user.reload.last_selected_band_id).to eq(band.id)
    end

    it 'returns a JSON 401 when not logged in' do
      post '/api/auth/logout'

      expect(last_response.status).to eq(401)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'success' => false,
        'error' => 'Not logged in'
      )
    end
  end

  describe 'GET /api/auth/user' do
    let(:user) { create(:user, username: 'payloaduser', email: 'payload@example.com') }
    let!(:band) { create(:band, name: 'Payload Band', owner: user) }

    it 'returns the current user with band details' do
      login_as(user, band)

      get '/api/auth/user'

      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('application/json')

      json = JSON.parse(last_response.body)

      expect(json['data']['user']).to eq(
        'id' => user.id,
        'username' => 'payloaduser',
        'display_name' => user.display_name_or_fallback,
        'email' => 'payload@example.com',
        'created_at' => user.created_at.iso8601
      )

      bands = json['data']['bands']
      expect(bands).to be_an(Array)
      expect(bands.size).to eq(1)
      expect(bands.first).to include(
        'id' => band.id,
        'name' => 'Payload Band',
        'role' => 'owner',
        'notes' => band.notes,
        'google_calendar_enabled' => band.google_calendar_enabled
      )
      expect(bands.first['created_at']).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/)

      expect(json['data']['current_band']).to eq(
        'id' => band.id,
        'name' => 'Payload Band'
      )
    end

    it_behaves_like 'a login-required route', :get, '/api/auth/user'
  end

  describe 'POST /api/auth/switch_band' do
    let(:user) { create(:user, username: 'switchuser') }
    let(:band_a) { create(:band, name: 'Band A', owner: user) }
    let(:band_b) { create(:band, name: 'Band B', owner: create(:user)) }
    let!(:band_b_membership) { create(:user_band, user: user, band: band_b, role: 'member') }
    let(:other_band) { create(:band, name: 'Other Band', owner: create(:user)) }

    it 'switches the active band for a band the user belongs to' do
      login_as(user, band_a)

      post '/api/auth/switch_band', band_id: band_b.id

      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'success' => true,
        'data' => {
          'current_band' => { 'id' => band_b.id, 'name' => 'Band B' }
        }
      )

      # The switch sticks: the session probe reports the new band...
      get '/api/auth/session'
      expect(JSON.parse(last_response.body)['current_band']).to eq(
        'id' => band_b.id, 'name' => 'Band B'
      )

      # ...and the selection is persisted for the next login.
      expect(user.reload.last_selected_band_id).to eq(band_b.id)
    end

    it 'returns a JSON 403 for a band the user does not belong to' do
      login_as(user, band_a)

      post '/api/auth/switch_band', band_id: other_band.id

      expect(last_response.status).to eq(403)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'success' => false,
        'error' => 'Access denied to this band'
      )

      # Session band and persisted selection are untouched.
      get '/api/auth/session'
      expect(JSON.parse(last_response.body)['current_band']).to eq(
        'id' => band_a.id, 'name' => 'Band A'
      )
      expect(user.reload.last_selected_band_id).to be_nil
    end

    it 'returns a JSON 400 when band_id is missing' do
      login_as(user, band_a)

      post '/api/auth/switch_band'

      expect(last_response.status).to eq(400)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'success' => false,
        'error' => 'Band ID is required'
      )
    end

    it_behaves_like 'a login-required route', :post, '/api/auth/switch_band'
  end

  describe 'POST /profile/public_profile_settings' do
    let(:user) { create(:user, username: 'profileuser') }
    let!(:other_user) { create(:user, username: 'collider') } # auto-slug: 'collider'

    it 'enables the public profile and assigns the requested slug' do
      login_as(user)

      post '/profile/public_profile_settings', public_profile_enabled: '1', slug: 'My Profile Slug!'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/profile?success=')

      user.reload
      expect(user.public_profile_enabled).to be(true)
      # Input is downcased and parameterized before saving.
      expect(user.slug).to eq('my-profile-slug')
    end

    it 'appends a numeric suffix when the slug is already taken by another user' do
      login_as(user)

      post '/profile/public_profile_settings', public_profile_enabled: '1', slug: 'collider'

      expect(last_response.status).to eq(302)

      user.reload
      # User#ensure_slug_uniqueness appends "-NNNN" when the desired slug is taken.
      expect(user.slug).to match(/\Acollider-\d{4}\z/)
      expect(user.public_profile_enabled).to be(true)
    end

    it 're-renders the profile page without updating when the slug parameterizes to nothing' do
      login_as(user)

      post '/profile/public_profile_settings', public_profile_enabled: '1', slug: '!!!'

      # 200 HTML re-render of the profile page with the validation error
      # surfaced through _errors.erb (@errors array).
      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('text/html')
      expect(last_response.body).to include('User Profile')
      expect(last_response.body).to include('Invalid slug: must contain at least one letter or number')

      user.reload
      expect(user.public_profile_enabled).to be(false)
      expect(user.slug).to eq('profileuser')
    end

    it_behaves_like 'a login-required route', :post,
                    '/profile/public_profile_settings', { public_profile_enabled: '1', slug: 'anything' }
  end

  describe 'GET /api/check_slug_availability' do
    let(:user) { create(:user, username: 'slugchecker') } # auto-slug: 'slugchecker'
    let!(:other_user) { create(:user, username: 'takentest') } # auto-slug: 'takentest'

    it 'reports an available slug, parameterized like the save path' do
      login_as(user)

      get '/api/check_slug_availability', slug: 'My Free Slug!'

      expect(last_response.status).to eq(200)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'available' => true,
        'message' => 'This URL is available',
        'slug' => 'my-free-slug'
      )
    end

    it 'reports a slug taken by another user as unavailable' do
      login_as(user)

      get '/api/check_slug_availability', slug: 'takentest'

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(
        'available' => false,
        'message' => 'This URL is already taken'
      )
    end

    it 'treats the current user own slug as available' do
      login_as(user)

      get '/api/check_slug_availability', slug: 'slugchecker'

      expect(JSON.parse(last_response.body)).to eq(
        'available' => true,
        'message' => 'This URL is available',
        'slug' => 'slugchecker'
      )
    end

    it 'rejects a missing slug param' do
      login_as(user)

      get '/api/check_slug_availability'

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(
        'available' => false,
        'message' => 'Slug cannot be empty'
      )
    end

    it 'rejects a slug with no letters or numbers after parameterization' do
      login_as(user)

      get '/api/check_slug_availability', slug: '!!!'

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(
        'available' => false,
        'message' => 'Slug must contain at least one letter or number'
      )
    end

    it_behaves_like 'a login-required route', :get, '/api/check_slug_availability'
  end
end
