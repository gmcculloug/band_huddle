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
end
