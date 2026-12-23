require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API', type: :request do
  def jwt_secret
    JwtService.send(:jwt_secret)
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

      [
        [:get, '/api/mobile/gigs'],
        [:get, '/api/mobile/songs'],
        [:get, '/api/mobile/venues'],
        [:get, '/api/mobile/sync/manifest'],
        [:get, '/api/mobile/sync/delta'],
        [:post, '/api/mobile/venues'],
        [:post, '/api/mobile/gigs/1/songs']
      ].each do |method, path|
        if method == :post
          post path, {}
        else
          get path
        end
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

    it 'includes the users bands with roles in the validate response' do
      band = create(:band, owner: user)
      member = create(:user)
      create(:user_band, user: member, band: band, role: 'member')

      get '/api/mobile/auth/validate', { band_id: band.id }, jwt_headers(member)

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['bands']).to include(
        'id' => band.id, 'name' => band.name, 'role' => 'member'
      )
      expect(body['current_band']).to include('id' => band.id)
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

  describe 'gig time serialization (ISO UTC fields)' do
    let(:user) { create(:user) }
    let!(:band) { create(:band, owner: user) }
    let!(:gig) do
      create(:gig, band: band,
                   start_time: Time.utc(2026, 7, 4, 23, 30),
                   end_time: Time.utc(2026, 7, 5, 1, 0))
    end

    it 'includes ISO 8601 UTC timestamps in the gig list' do
      get '/api/mobile/gigs', { band_id: band.id }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      payload = JSON.parse(last_response.body)['data'].first
      expect(payload['start_time_utc']).to eq('2026-07-04T23:30:00Z')
      expect(payload['end_time_utc']).to eq('2026-07-05T01:00:00Z')
      expect(payload['start_time']).to eq('23:30')
      expect(payload['end_time']).to eq('01:00')
    end

    it 'includes ISO 8601 UTC timestamps in the gig detail' do
      get "/api/mobile/gigs/#{gig.id}", { band_id: band.id }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      payload = JSON.parse(last_response.body)['data']
      expect(payload['start_time_utc']).to eq('2026-07-04T23:30:00Z')
      expect(payload['end_time_utc']).to eq('2026-07-05T01:00:00Z')
      expect(payload['start_time']).to eq('23:30')
      expect(payload['end_time']).to eq('01:00')
    end

    it 'includes ISO 8601 UTC timestamps in gig create responses' do
      post '/api/mobile/gigs',
           JSON.generate({
             name: 'New Gig',
             performance_date: '2026-08-15',
             start_time: '2026-08-15 19:00',
             end_time: '2026-08-15 21:00',
             band_id: band.id
           }),
           jwt_headers(user).merge('CONTENT_TYPE' => 'application/json')

      expect(last_response.status).to eq(200)
      payload = JSON.parse(last_response.body)['data']
      expect(payload['start_time_utc']).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
      expect(payload['end_time_utc']).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
    end

    it 'includes ISO 8601 UTC timestamps in the sync delta gigs' do
      get '/api/mobile/sync/delta', { band_id: band.id, since: 1.hour.ago.iso8601 }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      gigs = JSON.parse(last_response.body)['data']['changes']['gigs']
      expect(gigs).not_to be_empty
      expect(gigs.first['start_time_utc']).to eq('2026-07-04T23:30:00Z')
      expect(gigs.first['end_time_utc']).to eq('2026-07-05T01:00:00Z')
    end
  end

  describe 'refresh token lifecycle' do
    let(:user) { create(:user, username: 'tokenuser') }
    let(:login_password) { 'password123' }
    let(:replacement_password) { 'new_password123' }

    def login_tokens
      post '/api/mobile/auth/token',
           JSON.generate({ username: user.username, password: login_password }),
           { 'CONTENT_TYPE' => 'application/json' }
      JSON.parse(last_response.body)['data']
    end

    it 'stores the issued refresh token server-side on login' do
      data = login_tokens

      jti = JwtService.decode_refresh_token(data['refresh_token'])[:jti]
      stored = RefreshToken.find_by(jti: jti)

      expect(stored).not_to be_nil
      expect(stored.user).to eq(user)
      expect(stored).to be_active
    end

    it 'rotates refresh tokens: the old one fails after use' do
      data = login_tokens

      post_json '/api/mobile/auth/refresh', { refresh_token: data['refresh_token'] }
      expect(last_response.status).to eq(200)
      rotated = JSON.parse(last_response.body)['data']
      expect(rotated['access_token']).to be_present
      expect(rotated['refresh_token']).to be_present
      expect(rotated['refresh_token']).not_to eq(data['refresh_token'])

      post_json '/api/mobile/auth/refresh', { refresh_token: data['refresh_token'] }
      expect(last_response.status).to eq(401)

      post_json '/api/mobile/auth/refresh', { refresh_token: rotated['refresh_token'] }
      expect(last_response.status).to eq(200)
    end

    it 'rejects refresh tokens that were never issued (no stored jti)' do
      payload = {
        user_id: user.id,
        type: 'refresh',
        iat: Time.current.to_i,
        exp: Time.current.to_i + 3600,
        jti: SecureRandom.uuid
      }
      forged = JWT.encode(payload, jwt_secret, 'HS256')

      post_json '/api/mobile/auth/refresh', { refresh_token: forged }

      expect(last_response.status).to eq(401)
    end

    it 'revokes a single refresh token via the revoke endpoint' do
      data = login_tokens

      post_json '/api/mobile/auth/revoke', { refresh_token: data['refresh_token'] }
      expect(last_response.status).to eq(200)

      post_json '/api/mobile/auth/refresh', { refresh_token: data['refresh_token'] }
      expect(last_response.status).to eq(401)
    end

    it 'revokes every refresh token via revoke_all with a Bearer token' do
      first = login_tokens
      second = login_tokens

      post_json '/api/mobile/auth/revoke', { revoke_all: true }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      expect(RefreshToken.where(user_id: user.id).active.count).to eq(0)

      post_json '/api/mobile/auth/refresh', { refresh_token: first['refresh_token'] }
      expect(last_response.status).to eq(401)

      post_json '/api/mobile/auth/refresh', { refresh_token: second['refresh_token'] }
      expect(last_response.status).to eq(401)
    end

    it 'requires a valid access token for revoke_all' do
      post_json '/api/mobile/auth/revoke', { revoke_all: true }

      expect(last_response.status).to eq(401)
    end

    it 'forces mobile re-login after a password change' do
      data = login_tokens
      band = create(:band, owner: user)
      login_as(user, band)

      post '/profile/change_password', {
        current_password: login_password,
        new_password: replacement_password,
        confirm_password: replacement_password
      }

      post_json '/api/mobile/auth/refresh', { refresh_token: data['refresh_token'] }
      expect(last_response.status).to eq(401)
    end
  end
end
