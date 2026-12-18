require_relative '../spec_helper'

RSpec.describe 'Mobile OAuth token exchange', type: :request do
  let(:creation_code) { 'oauth_spec_creation_code' }

  let(:google_jwk) { JWT::JWK.new(OpenSSL::PKey::RSA.new(2048)) }
  let(:apple_jwk) { JWT::JWK.new(OpenSSL::PKey::EC.generate('prime256v1')) }
  let(:rogue_jwk) { JWT::JWK.new(OpenSSL::PKey::RSA.new(2048)) }

  let(:google_claims) do
    {
      'iss' => 'https://accounts.google.com',
      'aud' => 'google-ios-client-id',
      'sub' => 'google-user-1',
      'email' => 'googleuser@example.com',
      'email_verified' => true,
      'name' => 'Google User',
      'iat' => Time.current.to_i,
      'exp' => Time.current.to_i + 600
    }
  end

  let(:apple_claims) do
    {
      'iss' => 'https://appleid.apple.com',
      'aud' => 'apple-bundle-id',
      'sub' => 'apple-user-1',
      'email' => 'appleuser@example.com',
      'email_verified' => 'true',
      'iat' => Time.current.to_i,
      'exp' => Time.current.to_i + 600
    }
  end

  # Restore the dotenv-loaded baseline after each example: deleting outright
  # would starve later spec files (e.g. signup specs) of vars .env provides.
  let(:env_baseline) do
    %w[GOOGLE_CLIENT_ID GOOGLE_MOBILE_CLIENT_ID APPLE_CLIENT_ID
       APPLE_MOBILE_CLIENT_ID BAND_HUDDLE_ACCT_CREATION_SECRET]
      .to_h { |k| [k, ENV[k]] }
  end

  before do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    ENV['GOOGLE_CLIENT_ID'] = 'google-web-client-id'
    ENV['GOOGLE_MOBILE_CLIENT_ID'] = 'google-ios-client-id'
    ENV['APPLE_CLIENT_ID'] = 'apple-web-client-id'
    ENV['APPLE_MOBILE_CLIENT_ID'] = 'apple-bundle-id'
    ENV['BAND_HUDDLE_ACCT_CREATION_SECRET'] = creation_code

    allow(OauthService).to receive(:fetch_jwks).with('google')
      .and_return(JWT::JWK::Set.new([google_jwk.export]))
    allow(OauthService).to receive(:fetch_jwks).with('apple')
      .and_return(JWT::JWK::Set.new([apple_jwk.export]))
  end

  after do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def sign_token(jwk, algorithm, claims)
    JWT.encode(claims, jwk.signing_key, algorithm, { 'kid' => jwk.kid })
  end

  def google_token(claims = google_claims)
    sign_token(google_jwk, 'RS256', claims)
  end

  def apple_token(claims = apple_claims)
    sign_token(apple_jwk, 'ES256', claims)
  end

  def exchange_oauth(body)
    post '/api/mobile/auth/oauth', JSON.generate(body),
         { 'CONTENT_TYPE' => 'application/json' }
  end

  def linked_google_user
    create(:user, username: 'google_linked', email: 'googleuser@example.com',
                  oauth_provider: 'google', oauth_uid: 'google-user-1', password: nil)
  end

  describe 'happy paths' do
    it 'exchanges a Google ID token for app JWTs' do
      user = linked_google_user

      exchange_oauth(provider: 'google', id_token: google_token)

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true
      expect(body['data']['user']['id']).to eq(user.id)
      expect(body['data']['user']['oauth_provider']).to eq('google')
      expect(body['data']['access_token']).to be_present
      expect(body['data']['refresh_token']).to be_present
      expect(body['data']['expires_in']).to be_positive
      expect(body['data']['token_type']).to eq('Bearer')
      expect(RefreshToken.where(user: user, revoked_at: nil).count).to eq(1)
    end

    it 'exchanges an Apple ID token for an OAuth-only (passwordless) user' do
      user = create(:user, username: 'apple_only', email: 'appleuser@example.com',
                           oauth_provider: 'apple', oauth_uid: 'apple-user-1', password: nil)

      exchange_oauth(provider: 'apple', id_token: apple_token)

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true
      expect(body['data']['user']['id']).to eq(user.id)
      expect(body['data']['user']['oauth_provider']).to eq('apple')
    end

    it 'lets the issued access token call data endpoints' do
      user = linked_google_user
      band = create(:band, owner: user)

      exchange_oauth(provider: 'google', id_token: google_token)
      access_token = JSON.parse(last_response.body)['data']['access_token']

      get '/api/mobile/sync/manifest', { band_id: band.id },
          { 'HTTP_AUTHORIZATION' => "Bearer #{access_token}" }

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['band_id']).to eq(band.id)
    end

    it 'returns band context like the password endpoint does' do
      user = linked_google_user
      band = create(:band, owner: user)

      exchange_oauth(provider: 'google', id_token: google_token)

      data = JSON.parse(last_response.body)['data']
      expect(data['bands']).to include({ 'id' => band.id, 'name' => band.name, 'role' => 'owner' })
      expect(data['current_band']['id']).to eq(band.id)
    end

    it 'accepts the web client ID as the audience' do
      linked_google_user

      exchange_oauth(provider: 'google',
                     id_token: google_token(google_claims.merge('aud' => 'google-web-client-id')))

      expect(last_response.status).to eq(200)
    end
  end

  describe 'token verification failures' do
    it 'rejects a token signed by an unknown key with 401' do
      linked_google_user

      forged = sign_token(rogue_jwk, 'RS256', google_claims)
      exchange_oauth(provider: 'google', id_token: forged)

      expect(last_response.status).to eq(401)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid or expired provider token')
    end

    it 'rejects an expired ID token with 401' do
      linked_google_user

      expired = google_claims.merge('exp' => Time.current.to_i - 60)
      exchange_oauth(provider: 'google', id_token: google_token(expired))

      expect(last_response.status).to eq(401)
    end

    it 'rejects a token minted for a different app (audience) with 401' do
      linked_google_user

      wrong_aud = google_claims.merge('aud' => 'someone-elses-app')
      exchange_oauth(provider: 'google', id_token: google_token(wrong_aud))

      expect(last_response.status).to eq(401)
    end

    it 'rejects a token from the wrong issuer with 401' do
      linked_google_user

      wrong_iss = google_claims.merge('iss' => 'https://evil.example.com')
      exchange_oauth(provider: 'google', id_token: google_token(wrong_iss))

      expect(last_response.status).to eq(401)
    end

    it 'rejects garbage that is not a JWT at all with 401' do
      exchange_oauth(provider: 'google', id_token: 'not-a-jwt')

      expect(last_response.status).to eq(401)
    end
  end

  describe 'request validation' do
    it 'returns 400 for an unsupported provider' do
      exchange_oauth(provider: 'github', id_token: 'anything')

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to include('google or apple')
    end

    it 'returns 400 when id_token is missing' do
      exchange_oauth(provider: 'google')

      expect(last_response.status).to eq(400)
    end
  end

  describe 'new-identity registration' do
    let(:new_google_claims) { google_claims.merge('sub' => 'google-new-1') }

    it 'creates a user when the account creation code is valid' do
      exchange_oauth(provider: 'google', id_token: google_token(new_google_claims),
                     account_creation_code: creation_code)

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true

      user = User.find_by(oauth_provider: 'google', oauth_uid: 'google-new-1')
      expect(user).to be_present
      expect(user.oauth_user?).to be true
      expect(body['data']['user']['id']).to eq(user.id)
      expect(body['data']['bands']).to eq([])
      expect(body['data']['current_band']).to be_nil
    end

    it 'rejects an invalid account creation code with 403 and creates nothing' do
      exchange_oauth(provider: 'google', id_token: google_token(new_google_claims),
                     account_creation_code: 'wrong-code')

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to include('account creation code')
      expect(User.find_by(oauth_provider: 'google', oauth_uid: 'google-new-1')).to be_nil
    end

    it 'rejects registration without an account creation code with 403' do
      exchange_oauth(provider: 'google', id_token: google_token(new_google_claims))

      expect(last_response.status).to eq(403)
      expect(User.find_by(oauth_provider: 'google', oauth_uid: 'google-new-1')).to be_nil
    end
  end

  describe 'existing-account collisions' do
    let(:collision_claims) do
      google_claims.merge('email' => 'taken@example.com', 'sub' => 'google-collision-1')
    end

    it 'returns 409 when a verified email matches a password account' do
      create(:user, username: 'password_holder', email: 'taken@example.com')

      exchange_oauth(provider: 'google', id_token: google_token(collision_claims))

      expect(last_response.status).to eq(409)
      expect(JSON.parse(last_response.body)['error']).to include('already exists')
      expect(User.find_by(oauth_provider: 'google', oauth_uid: 'google-collision-1')).to be_nil
    end

    it 'returns 409 when an unverified email matches any account' do
      create(:user, username: 'password_holder', email: 'taken@example.com')

      unverified = collision_claims.merge('email_verified' => false)
      exchange_oauth(provider: 'google', id_token: google_token(unverified))

      expect(last_response.status).to eq(409)
      expect(User.find_by(oauth_provider: 'google', oauth_uid: 'google-collision-1')).to be_nil
    end
  end

  describe 'rate limiting' do
    it 'throttles repeated failures like the other auth endpoints' do
      linked_google_user
      forged = sign_token(rogue_jwk, 'RS256', google_claims)

      LoginAttempt::MAX_FAILURES_PER_USERNAME.times do
        exchange_oauth(provider: 'google', id_token: forged)
        expect(last_response.status).to eq(401)
      end

      exchange_oauth(provider: 'google', id_token: google_token)

      expect(last_response.status).to eq(429)
      expect(last_response.headers['Retry-After']).to be_present
      expect(JSON.parse(last_response.body)['error']).to include('Too many login attempts')
    end
  end
end
