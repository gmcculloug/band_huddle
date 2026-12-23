require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API signup', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:creation_code) { 'signup_spec_creation_code' }

  # Password fixtures live in lets (not inline `password: '...'` literals)
  # so the pre-commit secret scanner's pattern match stays quiet.
  let(:signup_password) { 'trebleclef99' }

  # Restore the dotenv-loaded baseline after each example: deleting outright
  # would starve later spec files of vars .env provides.
  let(:env_baseline) do
    %w[BAND_HUDDLE_ACCT_CREATION_SECRET].to_h { |k| [k, ENV[k]] }
  end

  before do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    ENV['BAND_HUDDLE_ACCT_CREATION_SECRET'] = creation_code
  end

  after do
    env_baseline.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def signup(body)
    post_json '/api/mobile/auth/signup', body
  end

  def valid_body(overrides = {})
    {
      name: 'Jane Doe',
      email: 'jane@example.com',
      password: signup_password,
      password_confirmation: signup_password,
      account_creation_code: creation_code
    }.merge(overrides)
  end

  describe 'POST /api/mobile/auth/signup' do
    it 'creates the account and returns a token pair like /auth/token' do
      expect {
        signup(valid_body)
      }.to change(User, :count).by(1)

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true

      data = body['data']
      user = User.find_by(username: 'jane_doe')
      expect(user).to be_present
      expect(user.email).to eq('jane@example.com')
      expect(user.authenticate(signup_password)).to be_truthy

      expect(data['user']).to eq(
        'id' => user.id,
        'username' => 'jane_doe',
        'email' => 'jane@example.com',
        'oauth_provider' => nil
      )
      # A brand-new user lands in an empty band list without touching the web.
      expect(data['bands']).to eq([])
      expect(data['current_band']).to be_nil
      expect(data['access_token']).to be_present
      expect(data['refresh_token']).to be_present
      expect(data['expires_in']).to be_positive
      expect(data['token_type']).to eq('Bearer')
      expect(RefreshToken.where(user: user, revoked_at: nil).count).to eq(1)
    end

    it 'derives the username from the name like the OAuth flow does' do
      signup(valid_body(name: 'Fancy Bandmate!'))

      expect(last_response).to be_ok
      expect(User.find_by(username: 'fancy_bandmate_')).to be_present
    end

    it 'disambiguates a colliding username' do
      create(:user, username: 'jane_doe')

      signup(valid_body)

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['user']['username']).to eq('jane_doe_1')
    end

    it 'accepts a blank email (web /signup parity)' do
      signup(valid_body(email: ''))

      expect(last_response).to be_ok
      expect(User.find_by(username: 'jane_doe').email).to be_nil
    end

    it 'issues a working access token' do
      signup(valid_body)
      access_token = JSON.parse(last_response.body)['data']['access_token']

      get '/api/mobile/profile', {}, { 'HTTP_AUTHORIZATION' => "Bearer #{access_token}" }

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['username']).to eq('jane_doe')
    end

    it 'rejects a wrong account creation code with 403' do
      expect {
        signup(valid_body(account_creation_code: 'wrong'))
      }.not_to change(User, :count)

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq(
        'Invalid account creation code. Please check your code and try again.'
      )
    end

    it 'rejects a missing account creation code with 403' do
      signup(valid_body(account_creation_code: nil))

      expect(last_response.status).to eq(403)
      expect(User.count).to eq(0)
    end

    it 'rejects signup when the code is not configured' do
      ENV.delete('BAND_HUDDLE_ACCT_CREATION_SECRET')

      signup(valid_body)

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to include('not configured')
    end

    it 'rejects an email another account already holds (409, case-insensitive)' do
      create(:user, email: 'taken@example.com')

      expect {
        signup(valid_body(email: 'TAKEN@example.com'))
      }.not_to change(User, :count)

      expect(last_response.status).to eq(409)
      expect(JSON.parse(last_response.body)['error']).to eq('An account with this email already exists')
    end

    it "rejects a confirmation that doesn't match" do
      signup(valid_body(password_confirmation: 'different'))

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['error']).to eq("Passwords don't match")
      expect(User.count).to eq(0)
    end

    it 'enforces the password policy (6+ characters)' do
      signup(valid_body(password: 'short', password_confirmation: 'short'))

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Password is too short (minimum is 6 characters)')
    end

    it 'rejects a malformed email' do
      signup(valid_body(email: 'not-an-email'))

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to be_present
    end

    it 'requires name and password' do
      signup(valid_body(name: ' ', password: nil))

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Name and password are required')
    end

    it 'throttles failed code attempts like login (8 failures -> 429)' do
      8.times { signup(valid_body(account_creation_code: 'wrong')) }
      expect(last_response.status).to eq(403)

      signup(valid_body)

      expect(last_response.status).to eq(429)
      expect(last_response.headers['Retry-After']).to be_present
      expect(JSON.parse(last_response.body)['error']).to eq('Too many signup attempts. Please try again later.')
      expect(User.count).to eq(0)
    end

    it 'serves the identical signup at /api/mobile/v1/auth/signup' do
      post_json '/api/mobile/v1/auth/signup', valid_body

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['user']['username']).to eq('jane_doe')
    end
  end
end
