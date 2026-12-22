require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API versioning', type: :request do
  describe 'versioned data endpoints' do
    let(:user) { create(:user) }
    let(:band) { create(:band) }

    before do
      band.users << user
    end

    it 'serves /api/mobile/v1/gigs with the identical payload as the unversioned alias' do
      create(:gig, band: band, name: 'Versioned Gig')

      get '/api/mobile/v1/gigs', { band_id: band.id }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      versioned_body = last_response.body
      expect(JSON.parse(versioned_body)['data'].length).to eq(1)

      get '/api/mobile/gigs', { band_id: band.id }, jwt_headers(user)

      expect(last_response.status).to eq(200)
      expect(JSON.parse(versioned_body)).to eq(JSON.parse(last_response.body))
    end
  end

  describe 'versioned auth endpoints' do
    let(:user) { create(:user, username: 'v1user') }
    let(:login_password) { 'password123' }

    it 'issues tokens from POST /api/mobile/v1/auth/token' do
      post '/api/mobile/v1/auth/token', { username: user.username, password: login_password }

      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect(body['success']).to be true
      expect(body['data']['access_token']).to be_present
      expect(body['data']['user']['id']).to eq(user.id)
    end
  end

  describe 'error semantics under the versioned prefix' do
    it 'keeps the JSON 401 for unauthenticated requests (no HTML redirect)' do
      get '/api/mobile/v1/gigs'

      expect(last_response.status).to eq(401)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end

    it 'returns a JSON 404 for an unknown version' do
      user = create(:user)

      get '/api/mobile/v2/gigs', { band_id: 1 }, jwt_headers(user)

      expect(last_response.status).to eq(404)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq('error' => 'Not found', 'code' => 'NOT_FOUND')
    end

    it 'returns a JSON 404 for unknown paths under /api/mobile/' do
      user = create(:user)

      get '/api/mobile/unknown', {}, jwt_headers(user)

      expect(last_response.status).to eq(404)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)).to eq('error' => 'Not found', 'code' => 'NOT_FOUND')
    end

    it 'returns a JSON 404 without any credentials (guard order does not leak HTML)' do
      get '/api/mobile/v2/gigs'

      expect(last_response.status).to eq(404)
      expect(last_response.headers['Content-Type']).to include('application/json')
      expect(JSON.parse(last_response.body)['code']).to eq('NOT_FOUND')
    end
  end
end
