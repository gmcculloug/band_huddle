require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API', type: :request do
  def jwt_secret
    JwtService.send(:jwt_secret)
  end

  def jwt_headers(user)
    tokens = JwtService.generate_tokens(user, {})
    { 'HTTP_AUTHORIZATION' => "Bearer #{tokens[:access_token]}" }
  end

  def expired_jwt_headers(user)
    payload = {
      user_id: user.id,
      type: 'access',
      iat: Time.current.to_i - 7200,
      exp: Time.current.to_i - 3600,
      jti: SecureRandom.uuid
    }
    { 'HTTP_AUTHORIZATION' => "Bearer #{JWT.encode(payload, jwt_secret, 'HS256')}" }
  end

  describe 'unauthenticated requests (JSON 401s)' do
    it 'returns a JSON 401 instead of redirecting to /login' do
      get '/api/mobile/gigs'

      expect(last_response.status).to eq(401)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq(
        'error' => 'Authentication required',
        'code' => 'UNAUTHORIZED'
      )
    end

    it 'returns a JSON 401 for an expired token' do
      user = create(:user)

      get '/api/mobile/gigs', {}, expired_jwt_headers(user)

      expect(last_response.status).to eq(401)
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end

    it 'returns a JSON 401 for a malformed Authorization header' do
      get '/api/mobile/gigs', {}, { 'HTTP_AUTHORIZATION' => 'Bearer not-a-jwt' }

      expect(last_response.status).to eq(401)
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end

    it 'guards every mobile data route, not just the validate endpoint' do
      user = create(:user)

      %w[
        /api/mobile/gigs
        /api/mobile/songs
        /api/mobile/venues
        /api/mobile/sync/manifest
        /api/mobile/sync/delta
      ].each do |path|
        get path
        expect(last_response.status).to eq(401), "expected 401 for #{path}"
        expect(last_response.headers['Content-Type']).to include('application/json'), "expected JSON for #{path}"
      end
    end
  end

  describe 'JSON request bodies' do
    let(:user) { create(:user, username: 'jsonuser') }
    let(:login_password) { 'password123' }

    it 'issues tokens for a JSON body login' do
      post '/api/mobile/auth/token',
           JSON.generate({ username: user.username, password: login_password }),
           { 'CONTENT_TYPE' => 'application/json' }

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true
      expect(body['data']['access_token']).to be_present
      expect(body['data']['expires_in']).to be_present
      expect(body['data']['user']['id']).to eq(user.id)
    end

    it 'still issues tokens for form-encoded logins' do
      post '/api/mobile/auth/token', { username: user.username, password: login_password }

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['success']).to be true
    end

    it 'refreshes tokens from a JSON body' do
      tokens = JwtService.generate_tokens(user, {})
      post '/api/mobile/auth/refresh',
           JSON.generate({ refresh_token: tokens[:refresh_token] }),
           { 'CONTENT_TYPE' => 'application/json' }

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['data']['access_token']).to be_present
    end

    it 'rejects malformed JSON with a 400' do
      post '/api/mobile/auth/token', '{not valid json', { 'CONTENT_TYPE' => 'application/json' }

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid JSON body')
    end

    it 'rejects a JSON array body with a 400' do
      post '/api/mobile/auth/token', JSON.generate([1, 2]), { 'CONTENT_TYPE' => 'application/json' }

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to include('expected an object')
    end

    it 'authenticates a valid Bearer token against the validate endpoint' do
      get '/api/mobile/auth/validate', {}, jwt_headers(user)

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['valid']).to be true
      expect(body['user']['id']).to eq(user.id)
    end
  end

  describe 'band context' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let(:other_band) { create(:band) }

    it 'scopes data to the band_id supplied by a JWT-only client' do
      create(:gig, band: band, name: 'My band gig')
      create(:gig, band: other_band, name: 'Their gig')

      clear_cookies
      get '/api/mobile/gigs', { band_id: band.id }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      names = JSON.parse(last_response.body)['data'].map { |g| g['name'] }
      expect(names).to eq(['My band gig'])
    end

    it 'returns 403 for a band the user does not belong to' do
      get '/api/mobile/gigs', { band_id: other_band.id }, jwt_headers(user)

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Access denied to this band')
    end

    it 'defaults to the last selected band when no band_id is sent' do
      second_band = create(:band, owner: user)
      create(:gig, band: band, name: 'First band gig')
      create(:gig, band: second_band, name: 'Second band gig')
      user.update!(last_selected_band: second_band)

      clear_cookies
      get '/api/mobile/gigs', {}, jwt_headers(user)

      names = JSON.parse(last_response.body)['data'].map { |g| g['name'] }
      expect(names).to eq(['Second band gig'])
    end

    it 'accepts band_id in a JSON body for mutations' do
      post '/api/mobile/gigs',
           JSON.generate({ name: 'JSON Gig', performance_date: '2026-07-04', band_id: band.id }),
           jwt_headers(user).merge('CONTENT_TYPE' => 'application/json')

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['success']).to be true
      expect(Gig.find_by(name: 'JSON Gig').band).to eq(band)
    end

    it 'never leaks another band\'s songs through a band_id mixup' do
      secret_song = create(:song, title: 'Their secret song')
      other_band.songs << secret_song
      our_song = create(:song, title: 'Our song')
      band.songs << our_song

      get '/api/mobile/songs', { band_id: band.id }, jwt_headers(user)

      titles = JSON.parse(last_response.body)['data'].map { |s| s['title'] }
      expect(titles).to eq(['Our song'])
    end

    it 'returns 400 from sync endpoints when the user has no bands' do
      lonely = create(:user)

      get '/api/mobile/sync/manifest', {}, jwt_headers(lonely)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('No band selected')
    end
  end
end
