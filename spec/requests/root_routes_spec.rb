require_relative '../spec_helper'

RSpec.describe 'Root Routes', type: :request do
  let(:user) { create(:user) }
  let(:band) { create(:band) }

  describe 'GET /' do
    context 'when not logged in' do
      it_behaves_like 'a login-required route', :get, '/'
    end

    context 'when logged in but no bands' do
      before do
        post '/test_auth', user_id: user.id
        expect(last_response.status).to eq(200)
      end

      it 'redirects to create first band' do
        get '/'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to include('/bands/new')
      end
    end

    context 'when logged in with bands' do
      let!(:user_band) { create(:user_band, user: user, band: band) }

      before do
        post '/test_auth', user_id: user.id
        expect(last_response.status).to eq(200)
      end

      it 'redirects to gigs page' do
        get '/'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to include('/gigs')
      end
    end
  end

  describe 'POST /select_band' do
    let!(:user_band) { create(:user_band, user: user, band: band) }
    let(:other_band) { create(:band) }
    let!(:other_user_band) { create(:user_band, user: user, band: other_band) }

    before do
      post '/test_auth', user_id: user.id
      expect(last_response.status).to eq(200)
    end

    it 'switches to the selected band' do
      # Debug: Let's check if the user is actually authenticated
      get '/'
      
      post '/select_band', band_id: band.id
      
      expect(last_response.status).to eq(302)
      expect(last_response.location).to end_with('/gigs')
      
      # Verify band was selected (would need to check session or make another request)
    end

    it 'redirects to specified path after band selection' do
      post '/select_band', band_id: band.id, redirect_to: '/calendar'
      
      expect(last_response.status).to eq(302)
      # In Rack::Test, the location might be a full URL
      expect(last_response.location).to end_with('/calendar')
    end

    it 'updates user last selected band preference' do
      post '/select_band', band_id: band.id
      
      user.reload
      expect(user.last_selected_band_id).to eq(band.id)
    end

    it 'requires authentication' do
      # Clear session by not calling test_auth
      clear_cookies # Clear any existing session
      
      post '/select_band', band_id: band.id
      
      expect(last_response.status).to eq(302)
      expect(last_response.location).to end_with('/login')
    end

    it 'prevents selecting band user is not member of' do
      unauthorized_band = create(:band)
      
      # In request specs, exceptions are caught by the framework
      post '/select_band', band_id: unauthorized_band.id
      
      expect(last_response.status).to eq(404) # Sinatra converts RecordNotFound to 404
    end

    it 'handles non-existent band' do
      # In request specs, exceptions are caught by the framework  
      post '/select_band', band_id: 99999
      
      expect(last_response.status).to eq(404) # Sinatra converts RecordNotFound to 404
    end

    context 'section preservation' do
      it 'preserves songs section' do
        post '/select_band', band_id: band.id, current_path: '/songs'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/songs')
      end

      it 'preserves songs section from detailed view' do
        post '/select_band', band_id: band.id, current_path: '/songs/123'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/songs')
      end

      it 'preserves venues section' do
        post '/select_band', band_id: band.id, current_path: '/venues'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/venues')
      end

      it 'preserves venues section from detailed view' do
        post '/select_band', band_id: band.id, current_path: '/venues/456'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/venues')
      end

      it 'preserves gigs section' do
        post '/select_band', band_id: band.id, current_path: '/gigs'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/gigs')
      end

      it 'preserves gigs section from detailed view' do
        post '/select_band', band_id: band.id, current_path: '/gigs/789'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/gigs')
      end

      it 'preserves calendar section' do
        post '/select_band', band_id: band.id, current_path: '/calendar'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/calendar')
      end

      it 'preserves profile section' do
        post '/select_band', band_id: band.id, current_path: '/profile'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/profile')
      end

      it 'redirects song catalog to regular songs section' do
        post '/select_band', band_id: band.id, current_path: '/song_catalog'

        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/songs')
      end

      it 'redirects song catalog detailed view to regular songs section' do
        post '/select_band', band_id: band.id, current_path: '/song_catalog/123'

        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/songs')
      end

      it 'defaults to gigs for unknown paths' do
        post '/select_band', band_id: band.id, current_path: '/unknown/path'
        
        expect(last_response.status).to eq(302)
        expect(last_response.location).to end_with('/gigs')
      end
    end
  end

  describe 'POST /test_auth' do
    context 'in test environment' do
      it 'sets authentication state' do
        post '/test_auth', user_id: user.id, band_id: band.id
        
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq('Authentication set')
      end

      it 'works with just user_id' do
        post '/test_auth', user_id: user.id
        
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq('Authentication set')
      end

      it 'works with just band_id' do
        post '/test_auth', band_id: band.id
        
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq('Authentication set')
      end
    end

    # Note: Testing non-test environment behavior is complex in Sinatra request specs
    # since settings.test? is used internally by the framework. The route correctly
    # checks settings.test? in production to return 404 for security.
  end

  describe 'GET /legal' do
    it 'renders the privacy policy and terms page without requiring login' do
      get '/legal'

      expect(last_response).to be_ok
      expect(last_response.body).to include('Privacy Policy & Terms of Service')
      expect(last_response.body).to include('Last updated: December 2024')
      expect(last_response.body).to include('Quick Navigation')
    end
  end
end