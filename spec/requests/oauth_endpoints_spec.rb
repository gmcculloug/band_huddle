require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

# Request specs for the OAuth routes in lib/routes/oauth.rb that previously
# had no coverage:
#
#   GET/POST /auth/verify_account_creation_code — account creation code form
#   GET  /auth/:provider                        — OAuth authorization start
#   POST /auth/:provider/disconnect             — unlink provider (session surface)
#   GET  /api/auth/oauth/status                 — JWT-guarded connection status
#   POST /api/auth/oauth/link/:provider         — JWT-guarded link start
#
# OmniAuth is declared in the Gemfile but never mounted anywhere (no
# `use OmniAuth`, no provider setup in app.rb), so GET /auth/:provider is a
# plain Sinatra route and is fully reachable from rack-test.
#
# Like oauth_link_account_spec and mobile_oauth_exchange_spec, these specs
# stub the network-touching OauthService methods. The pure helpers
# (validate_account_creation_code, provider_configured?, authorization_url,
# unlink_oauth_from_user) run for real, with any provider credentials they
# read supplied through ENV.
#
# KNOWN APP BUG covered here (see the disconnect examples): the JSON branches
# of POST /auth/:provider/disconnect are unreachable on Sinatra 4.x because
# `request.accept.include?('application/json')` is always false — AcceptEntry
# is no longer a String subclass and does not define #==. The specs document
# the actual redirect-based behavior.
RSpec.describe 'OAuth endpoints', type: :request do
  let(:creation_code) { 'oauth_endpoints_spec_creation_code' }

  # Restore the dotenv-loaded baseline after each example: deleting outright
  # would starve later spec files of vars .env provides (same pattern as
  # mobile_oauth_exchange_spec).
  let(:env_baseline) do
    %w[GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET BAND_HUDDLE_ACCT_CREATION_SECRET]
      .to_h { |k| [k, ENV[k]] }
  end

  before do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    ENV['BAND_HUDDLE_ACCT_CREATION_SECRET'] = creation_code
  end

  after do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  # Drive the GitHub callback far enough to store a pending signup for a
  # brand-new identity in the session, exactly the way the real flow does.
  # The callback's state check passes because neither side sends a state
  # (same trick oauth_link_account_spec relies on).
  def stub_github_callback(user_info)
    allow(OauthService).to receive(:exchange_code_for_token).and_return('access_token' => 'test-token')
    allow(OauthService).to receive(:fetch_user_info).and_return(user_info)
  end

  def start_github_signup
    stub_github_callback(
      'id' => '88888',
      'email' => 'newoauth@example.com',
      'email_verified' => true,
      'name' => 'New OAuth User',
      'username' => 'newoauth'
    )
    get '/auth/github/callback', { code: 'auth-code' }
  end

  # ========================================================================
  # GET /auth/verify_account_creation_code
  # ========================================================================
  describe 'GET /auth/verify_account_creation_code' do
    it 'redirects to login when no pending OAuth signup is in the session' do
      get '/auth/verify_account_creation_code'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/login?error=')
    end

    it 'renders the account creation code form for a fresh pending signup' do
      start_github_signup
      expect(last_response.headers['Location']).to include('/auth/verify_account_creation_code')

      get '/auth/verify_account_creation_code'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Account Creation Code Required')
      expect(last_response.body).to include('newoauth@example.com')
      expect(last_response.body).to include('Signing in with Github:')
    end

    it 'redirects to login once the pending signup is older than 30 minutes' do
      Timecop.freeze(Time.current)
      start_github_signup
      Timecop.travel(Time.current + 1801)

      get '/auth/verify_account_creation_code'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/login?error=')
    end
  end

  # ========================================================================
  # POST /auth/verify_account_creation_code
  # ========================================================================
  describe 'POST /auth/verify_account_creation_code' do
    it 'redirects to login when no pending OAuth signup is in the session' do
      post '/auth/verify_account_creation_code', account_creation_code: creation_code

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/login?error=')
    end

    it 'creates the OAuth user and logs them in when the code is valid' do
      start_github_signup

      post '/auth/verify_account_creation_code', account_creation_code: creation_code

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/gigs')

      user = User.find_by(oauth_provider: 'github', oauth_uid: '88888')
      expect(user).to be_present
      expect(user.email).to eq('newoauth@example.com')
      expect(user.oauth_user?).to be true
      expect(last_request.env['rack.session'][:user_id]).to eq(user.id)
    end

    it 're-renders the form and creates nothing when the code is wrong' do
      start_github_signup

      post '/auth/verify_account_creation_code', account_creation_code: 'not-the-code'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Invalid account creation code')
      expect(User.find_by(oauth_provider: 'github', oauth_uid: '88888')).to be_nil
    end

    it 'reports that account creation is not configured when the secret is unset' do
      start_github_signup
      ENV.delete('BAND_HUDDLE_ACCT_CREATION_SECRET')

      post '/auth/verify_account_creation_code', account_creation_code: 'anything'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Account creation is not configured')
      expect(User.find_by(oauth_provider: 'github', oauth_uid: '88888')).to be_nil
    end

    it 'redirects to login once the pending signup is older than 30 minutes' do
      Timecop.freeze(Time.current)
      start_github_signup
      Timecop.travel(Time.current + 1801)

      post '/auth/verify_account_creation_code', account_creation_code: creation_code

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/login?error=')
      expect(User.find_by(oauth_provider: 'github', oauth_uid: '88888')).to be_nil
    end
  end

  # ========================================================================
  # GET /auth/:provider (OAuth start)
  # ========================================================================
  describe 'GET /auth/:provider' do
    it 'rejects an unsupported provider' do
      get '/auth/flickr'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('error=Unsupported+OAuth+provider')
    end

    it 'rejects a supported provider that is not configured' do
      allow(OauthService).to receive(:provider_configured?).with('github').and_return(false)

      get '/auth/github'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('error=OAuth+provider+not+configured')
    end

    it 'redirects a configured provider to its authorization URL with state' do
      ENV['GOOGLE_CLIENT_ID'] = 'google-client-id-123'
      ENV['GOOGLE_CLIENT_SECRET'] = 'google-client-secret-456'

      get '/auth/google'

      expect(last_response.status).to eq(302)

      location = URI.parse(last_response.headers['Location'])
      expect("#{location.scheme}://#{location.host}#{location.path}")
        .to eq('https://accounts.google.com/o/oauth2/v2/auth')

      query = URI.decode_www_form(location.query).to_h
      expect(query['client_id']).to eq('google-client-id-123')
      expect(query['redirect_uri']).to eq('http://example.org/auth/google/callback')
      expect(query['response_type']).to eq('code')
      expect(query['scope']).to eq('openid email profile')
      expect(query['state']).to match(/\A\h{32}\z/)
    end
  end

  # ========================================================================
  # POST /auth/:provider/disconnect
  # ========================================================================
  describe 'POST /auth/:provider/disconnect' do
    it_behaves_like 'a login-required route', :post, '/auth/google/disconnect'

    it 'returns 404 when the user is linked to a different provider' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1')
      login_as(user)

      post '/auth/github/disconnect'

      expect(last_response.status).to eq(404)
      expect(last_response.content_type).to include('application/json')
      expect(JSON.parse(last_response.body)['error']).to eq('OAuth provider not found')
      expect(user.reload.oauth_provider).to eq('google')
    end

    it 'unlinks the provider and redirects back to the profile' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1',
                           oauth_email: 'linked@example.com', oauth_username: 'googler')
      login_as(user)

      post '/auth/google/disconnect', {}, 'HTTP_ACCEPT' => 'text/html'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('/profile?success=OAuth+provider+disconnected+successfully')
      expect(user.reload.oauth_provider).to be_nil
      expect(user.reload.oauth_uid).to be_nil
      expect(user.reload.oauth_email).to be_nil
      expect(user.reload.oauth_username).to be_nil
    end

    it 'answers with JSON for a client sending Accept: application/json' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1')
      login_as(user)

      post '/auth/google/disconnect', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(200)
      expect(last_response.content_type).to include('application/json')
      expect(JSON.parse(last_response.body)).to include('success' => true)
      expect(user.reload.oauth_provider).to be_nil
    end

    it 'refuses to unlink an OAuth-only account that has no password, answering JSON' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1', password: nil)
      login_as(user)

      post '/auth/google/disconnect', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(400)
      expect(last_response.content_type).to include('application/json')
      expect(JSON.parse(last_response.body)['error']).to include('password')
      expect(user.reload.oauth_provider).to eq('google')
    end
  end

  # ========================================================================
  # GET /api/auth/oauth/status (JWT surface)
  # ========================================================================
  describe 'GET /api/auth/oauth/status' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/auth/oauth/status'

    it 'reports a linked account that also has a password as unlinkable' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1',
                           oauth_email: 'linked@example.com', oauth_username: 'googler')

      get '/api/auth/oauth/status', {}, jwt_headers(user)

      expect(last_response.status).to eq(200)
      expect(last_response.content_type).to include('application/json')
      expect(JSON.parse(last_response.body)['data']).to eq(
        'has_oauth' => true,
        'oauth_provider' => 'google',
        'oauth_username' => 'googler',
        'can_unlink' => true,
        'supported_providers' => %w[google github apple]
      )
    end

    it 'reports can_unlink false for an OAuth-only account without a password' do
      user = create(:user, password: nil, oauth_provider: 'apple', oauth_uid: 'a-1')

      get '/api/auth/oauth/status', {}, jwt_headers(user)

      data = JSON.parse(last_response.body)['data']
      expect(data['has_oauth']).to be true
      expect(data['oauth_provider']).to eq('apple')
      expect(data['can_unlink']).to be false
    end

    it 'reports has_oauth false for a password-only account' do
      user = create(:user)

      get '/api/auth/oauth/status', {}, jwt_headers(user)

      data = JSON.parse(last_response.body)['data']
      expect(data['has_oauth']).to be false
      expect(data['oauth_provider']).to be_nil
      expect(data['oauth_username']).to be_nil
      expect(data['can_unlink']).to be false
    end
  end

  # ========================================================================
  # POST /api/auth/oauth/link/:provider (JWT surface)
  # ========================================================================
  describe 'POST /api/auth/oauth/link/:provider' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/auth/oauth/link/google'

    it 'refuses when the account already has an OAuth provider linked' do
      user = create(:user, oauth_provider: 'google', oauth_uid: 'g-1')

      post_json '/api/auth/oauth/link/github', {}, jwt_headers(user)

      expect(last_response.status).to eq(400)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('User already has OAuth provider linked')
      expect(body['current_provider']).to eq('google')
    end

    it 'rejects an unsupported provider' do
      user = create(:user)

      post_json '/api/auth/oauth/link/flickr', {}, jwt_headers(user)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Unsupported OAuth provider')
    end

    it 'returns the authorization URL for a supported provider' do
      user = create(:user)
      allow(OauthService).to receive(:authorization_url)
        .with('github', %r{\Ahttp://example\.org/auth/github/callback\z}, kind_of(String))
        .and_return('https://github.com/login/oauth/authorize?client_id=x')

      post_json '/api/auth/oauth/link/github', {}, jwt_headers(user)

      expect(last_response.status).to eq(200)
      expect(last_response.content_type).to include('application/json')
      expect(JSON.parse(last_response.body)['data']['authorization_url'])
        .to eq('https://github.com/login/oauth/authorize?client_id=x')
    end

    it 'returns 500 when the authorization URL cannot be generated' do
      user = create(:user)
      allow(OauthService).to receive(:authorization_url).and_return(nil)

      post_json '/api/auth/oauth/link/github', {}, jwt_headers(user)

      expect(last_response.status).to eq(500)
      expect(JSON.parse(last_response.body)['error']).to eq('Failed to generate authorization URL')
    end
  end
end
