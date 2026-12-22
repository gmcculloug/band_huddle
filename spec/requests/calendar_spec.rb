require 'spec_helper'

RSpec.describe 'Calendar API', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let(:band) { create(:band, owner: user) }
  let(:other_band) { create(:band, owner: user) }
  let(:other_user) { create(:user) }

  before do
    # UserBand relationships for user as owner are automatically created by the band factory
    create(:user_band, user: other_user, band: band)
  end

  describe 'GET /calendar' do
    it_behaves_like 'a login-required route', :get, '/calendar'

    it 'displays calendar for current month by default' do
      login_as(user, band)
      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(frozen_date.strftime('%B %Y'))
    end

    it 'displays calendar for specified month and year' do
      login_as(user, band)
      get '/calendar', year: frozen_date.year, month: frozen_date.month

      expect(last_response).to be_ok
      expect(last_response.body).to include(frozen_date.strftime('%B %Y'))
    end

    it 'validates month parameter' do
      login_as(user, band)
      get '/calendar', year: frozen_date.year, month: 13

      expect(last_response).to be_ok
      expect(last_response.body).to include("December #{frozen_date.year}") # Should clamp to 12
    end

    it 'shows current band gigs' do
      login_as(user, band)
      gig = create(:gig, band: band, performance_date: tomorrow)

      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(gig.name)
    end

    it 'shows other band gigs' do
      login_as(user, band)
      other_gig = create(:gig, band: other_band, performance_date: tomorrow)

      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(other_gig.name)
    end

    it 'shows band_huddle conflicts' do
      login_as(user, band)
      band_huddle_band = create(:band, owner: other_user)
      # UserBand relationship is automatically created by the band factory
      conflict_gig = create(:gig, band: band_huddle_band, performance_date: tomorrow)

      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(conflict_gig.name)
    end

    it 'shows blackout dates for current band members' do
      login_as(user, band)
      blackout = create(:blackout_date, user: other_user, blackout_date: tomorrow)

      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(blackout.reason.to_s)
    end

    it 'shows user blackout dates when no current band' do
      login_as(user)
      blackout = create(:blackout_date, user: user, blackout_date: tomorrow)

      get '/calendar'

      expect(last_response).to be_ok
      expect(last_response.body).to include(blackout.reason.to_s)
    end
  end
end
