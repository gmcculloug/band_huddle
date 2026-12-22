require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API venue management', type: :request do
  def jwt_headers(user)
    tokens = JwtService.generate_tokens(user, {})
    { 'HTTP_AUTHORIZATION' => "Bearer #{tokens[:access_token]}" }
  end

  def post_json(path, body, headers = {})
    post path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def put_json(path, body, headers = {})
    put path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let!(:other_band) { create(:band) }
  let!(:venue) do
    create(:venue, band: band, name: 'Our Venue', location: '123 Main St',
                   contact_name: 'John Smith', phone_number: '(555) 123-4567')
  end
  let!(:foreign_venue) { create(:venue, band: other_band, name: 'Their Venue') }
  let(:auth_headers) { jwt_headers(user) }

  def tombstone_for(venue)
    SyncDeletion.where(band_id: band.id, resource_type: 'venue', resource_id: venue.id)
  end

  describe 'POST /api/mobile/venues' do
    it 'creates a venue in the current band and returns the full payload' do
      post_json '/api/mobile/venues',
                { name: 'New Venue', location: '456 Oak Ave', contact_name: 'Jane Doe',
                  phone_number: '(555) 987-6543', website: 'https://venue.example.com',
                  map_url: 'https://maps.google.com/xyz', notes: 'Load-in through the alley',
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['name']).to eq('New Venue')
      expect(data['location']).to eq('456 Oak Ave')
      expect(data['contact_name']).to eq('Jane Doe')
      expect(data['phone_number']).to eq('(555) 987-6543')
      expect(data['website']).to eq('https://venue.example.com')
      expect(data['map_url']).to eq('https://maps.google.com/xyz')
      expect(data['notes']).to eq('Load-in through the alley')
      expect(data['archived']).to be false

      created = Venue.find(data['id'])
      expect(created.band).to eq(band)
    end

    it 'omits optional fields cleanly' do
      post_json '/api/mobile/venues',
                { name: 'Bare Venue', location: '789 Pine Rd', contact_name: 'Jane Doe',
                  phone_number: '(555) 000-0000', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['website']).to be_nil
      expect(data['map_url']).to be_nil
      expect(data['notes']).to be_nil
    end

    it '422s with field errors when required fields are missing' do
      post_json '/api/mobile/venues', { name: 'No Contact', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include('Location can\'t be blank')
      expect(body['details']).to include('Contact name can\'t be blank')
      expect(body['details']).to include('Phone number can\'t be blank')
    end

    it '422s on an invalid website URL' do
      post_json '/api/mobile/venues',
                { name: 'Bad URL Venue', location: '1 Bad St', contact_name: 'Jane Doe',
                  phone_number: '(555) 111-2222', website: 'ftp://not-http.example.com',
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('Website must be a valid http:// or https:// URL')
    end

    it 'serves on the v1 path' do
      post_json '/api/mobile/v1/venues',
                { name: 'V1 Venue', location: '1 V1 St', contact_name: 'Jane Doe',
                  phone_number: '(555) 222-3333', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['name']).to eq('V1 Venue')
    end
  end

  describe 'PUT /api/mobile/venues/:id' do
    it 'updates provided fields and returns the updated payload' do
      put_json "/api/mobile/venues/#{venue.id}",
               { name: 'Renamed Venue', location: '999 New Address', band_id: band.id },
               auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['name']).to eq('Renamed Venue')
      expect(data['location']).to eq('999 New Address')
      expect(data['contact_name']).to eq('John Smith')
      venue.reload
      expect(venue.name).to eq('Renamed Venue')
      expect(venue.contact_name).to eq('John Smith')
    end

    it 'leaves absent fields untouched and clears optional fields sent blank' do
      put_json "/api/mobile/venues/#{venue.id}", { website: '', band_id: band.id }, auth_headers
      expect(venue.reload.website).to be_blank
      expect(venue.name).to eq('Our Venue')

      put_json "/api/mobile/venues/#{venue.id}", { notes: 'Corner stage', band_id: band.id }, auth_headers
      expect(venue.reload.notes).to eq('Corner stage')
      expect(venue.website).to be_blank
    end

    it '422s when a required field is cleared' do
      put_json "/api/mobile/venues/#{venue.id}", { name: '', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include("Name can't be blank")
      expect(venue.reload.name).to eq('Our Venue')
    end

    it "404s on another band's venue" do
      put_json "/api/mobile/venues/#{foreign_venue.id}",
               { name: 'Hostile Takeover', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Venue not found')
      expect(foreign_venue.reload.name).to eq('Their Venue')
    end

    it '404s for an unknown id' do
      put_json '/api/mobile/venues/99999999', { name: 'Ghost', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/venues/:id/archive' do
    it 'archives the venue and records a sync tombstone' do
      post "/api/mobile/venues/#{venue.id}/archive", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['archived']).to be true
      expect(data['archived_at']).to be_present

      expect(venue.reload.archived?).to be true
      expect(tombstone_for(venue)).to exist
    end

    it 'drops the venue from the active delta feed' do
      post "/api/mobile/venues/#{venue.id}/archive", { band_id: band.id }, auth_headers

      get '/api/mobile/venues', { band_id: band.id }, auth_headers
      ids = JSON.parse(last_response.body)['data'].map { |v| v['id'] }
      expect(ids).not_to include(venue.id)
    end

    it "404s on another band's venue" do
      post "/api/mobile/venues/#{foreign_venue.id}/archive", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(foreign_venue.reload.archived?).to be false
      expect(tombstone_for(foreign_venue)).not_to exist
    end
  end

  describe 'POST /api/mobile/venues/:id/unarchive' do
    it 'reactivates the venue and clears its tombstone' do
      venue.archive!

      post "/api/mobile/venues/#{venue.id}/unarchive", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['archived']).to be false
      expect(data['archived_at']).to be_nil

      expect(venue.reload.archived?).to be false
      expect(tombstone_for(venue)).not_to exist
    end

    it 'lists the venue again in the active feed' do
      venue.archive!
      post "/api/mobile/venues/#{venue.id}/unarchive", { band_id: band.id }, auth_headers

      get '/api/mobile/venues', { band_id: band.id }, auth_headers
      ids = JSON.parse(last_response.body)['data'].map { |v| v['id'] }
      expect(ids).to include(venue.id)
    end
  end

  describe 'DELETE /api/mobile/venues/:id' do
    it 'hard-deletes an unattached venue and records a sync tombstone' do
      delete "/api/mobile/venues/#{venue.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']).to eq('id' => venue.id, 'deleted' => true)
      expect(Venue.exists?(venue.id)).to be false
      expect(tombstone_for(venue)).to exist
    end

    it '422s when the venue has gigs instead of 500ing, leaving it intact' do
      create(:gig, band: band, venue: venue, performance_date: Date.new(2026, 8, 15))

      delete "/api/mobile/venues/#{venue.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to include('gigs')
      expect(Venue.exists?(venue.id)).to be true
      expect(tombstone_for(venue)).not_to exist
    end

    it "404s on another band's venue" do
      delete "/api/mobile/venues/#{foreign_venue.id}", { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
      expect(Venue.exists?(foreign_venue.id)).to be true
    end
  end

  describe 'authentication' do
    it 'returns a JSON 401 without a token' do
      post_json '/api/mobile/venues', { name: 'Anon Venue', band_id: band.id }

      expect(last_response.status).to eq(401)
      expect(JSON.parse(last_response.body)['code']).to eq('UNAUTHORIZED')
    end
  end
end
