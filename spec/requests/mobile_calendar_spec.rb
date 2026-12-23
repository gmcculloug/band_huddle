require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API calendar and blackout dates', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let(:member) { create(:user) }
  let!(:member_link) { create(:user_band, user: member, band: band, role: 'member') }
  let(:auth_headers) { jwt_headers(user) }
  let(:member_headers) { jwt_headers(member) }

  let(:month_start) { frozen_date.beginning_of_month }
  let(:month_end) { frozen_date.end_of_month }
  let(:calendar_path) { "/api/mobile/calendar?band_id=#{band.id}&start=#{month_start.strftime('%Y-%m-%d')}&end=#{month_end.strftime('%Y-%m-%d')}" }

  # ------------------------------------------------------------------
  # Shared merged-feed fixtures: a gig in each section of the feed plus
  # decoys that must NOT appear.
  # ------------------------------------------------------------------
  let(:user_other_band) { create(:band) }
  let!(:user_other_link) { create(:user_band, user: user, band: user_other_band, role: 'member') }
  let!(:other_band_gig) { create(:gig, band: user_other_band, performance_date: frozen_date + 5.days) }

  let(:member_side_band) { create(:band) }
  let!(:member_side_link) { create(:user_band, user: member, band: member_side_band, role: 'member') }
  let!(:conflict_gig) { create(:gig, band: member_side_band, performance_date: frozen_date + 7.days) }

  let!(:current_band_gig) { create(:gig, band: band, performance_date: frozen_date + 3.days) }
  let!(:out_of_window_gig) { create(:gig, band: band, performance_date: frozen_date + 40.days) }

  let!(:user_blackout) { create(:blackout_date, user: user, blackout_date: frozen_date + 2.days, reason: 'Vacation') }
  let!(:member_blackout) { create(:blackout_date, user: member, blackout_date: frozen_date + 10.days, reason: 'Work') }
  let!(:outsider_blackout) { create(:blackout_date, user: create(:user), blackout_date: frozen_date + 4.days) }

  let!(:practice) { create(:practice, band: band, created_by_user: user,
                                      start_date: frozen_date, end_date: frozen_date + 6.days) }
  let!(:practice_rsvp) do
    create(:practice_availability, practice: practice, user: user,
                                   specific_date: frozen_date + 4.days, availability: 'available')
  end

  describe 'GET /api/mobile/calendar' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/calendar'

    it 'merges all five feed sections for the requested window' do
      get calendar_path, {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)
      data = body['data']

      expect(data['start']).to eq(month_start.strftime('%Y-%m-%d'))
      expect(data['end']).to eq(month_end.strftime('%Y-%m-%d'))

      # Current band section: full entries with venue, no band key, windowed
      expect(data['current_band_gigs'].map { |g| g['id'] }).to eq([current_band_gig.id])
      entry = data['current_band_gigs'].first
      expect(entry['name']).to eq(current_band_gig.name)
      expect(entry['performance_date']).to eq((frozen_date + 3.days).strftime('%Y-%m-%d'))
      expect(entry['start_time_utc']).to be_present
      expect(entry['venue']).to eq({ 'id' => current_band_gig.venue_id, 'name' => current_band_gig.venue.name })
      expect(entry).not_to have_key('band')

      # Other band section: the user's own gigs elsewhere
      expect(data['other_band_gigs'].map { |g| g['id'] }).to eq([other_band_gig.id])
      expect(data['other_band_gigs'].first['band']).to eq(
        'id' => user_other_band.id, 'name' => user_other_band.name
      )

      # Conflict section: gigs from a bandmate's band the user is not in
      expect(data['band_huddle_conflicts'].map { |g| g['id'] }).to eq([conflict_gig.id])
      expect(data['band_huddle_conflicts'].first['band']).to eq(
        'id' => member_side_band.id, 'name' => member_side_band.name
      )

      # Blackouts: every current-band member's dates, tagged with the owner
      blackout_ids = data['blackout_dates'].map { |b| b['id'] }
      expect(blackout_ids).to contain_exactly(user_blackout.id, member_blackout.id)
      member_entry = data['blackout_dates'].find { |b| b['id'] == member_blackout.id }
      expect(member_entry['date']).to eq((frozen_date + 10.days).strftime('%Y-%m-%d'))
      expect(member_entry['reason']).to eq('Work')
      expect(member_entry['user']).to eq({ 'id' => member.id, 'username' => member.username })

      # Best practice dates: derived from the collected RSVPs
      expect(data['best_practice_dates']).to eq([
        {
          'date' => (frozen_date + 4.days).strftime('%Y-%m-%d'),
          'band' => { 'id' => band.id, 'name' => band.name },
          'practice' => { 'id' => practice.id, 'title' => practice.title, 'status' => 'active' }
        }
      ])

      expect(body['meta']['band_id']).to eq(band.id)
      expect(body['meta']['generated_at']).to be_present
    end

    it 'defaults to the current month without start/end' do
      get "/api/mobile/calendar?band_id=#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['start']).to eq(month_start.strftime('%Y-%m-%d'))
      expect(data['end']).to eq(month_end.strftime('%Y-%m-%d'))
    end

    it 'serves the identical payload at /api/mobile/v1/calendar' do
      get calendar_path, {}, auth_headers
      unversioned = last_response.body

      get calendar_path.sub('/api/mobile/', '/api/mobile/v1/'), {}, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq(JSON.parse(unversioned))
    end

    it 'excludes conflict gigs from bands already covered by other_band_gigs' do
      # The bandmate joins the user's other band too, so that band's gigs
      # already appear in other_band_gigs and must not be listed twice.
      create(:user_band, user: member, band: user_other_band, role: 'member')

      get calendar_path, {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      conflict_band_ids = data['band_huddle_conflicts'].map { |g| g['band']['id'] }
      expect(conflict_band_ids).to eq([member_side_band.id])
      expect(conflict_band_ids).not_to include(user_other_band.id)
    end

    it 'excludes cancelled practices from best_practice_dates' do
      # Window outside the primary practice's range to dodge the overlap
      # validation; its best date still lands inside the calendar window.
      cancelled = create(:practice, band: band, created_by_user: user,
                                    start_date: frozen_date + 14.days, end_date: frozen_date + 16.days,
                                    status: 'cancelled')
      create(:practice_availability, practice: cancelled, user: user,
                                     specific_date: frozen_date + 15.days, availability: 'available')

      get calendar_path, {}, auth_headers

      practice_ids = JSON.parse(last_response.body)['data']['best_practice_dates'].map { |p| p['practice']['id'] }
      expect(practice_ids).not_to include(cancelled.id)
      expect(practice_ids).to include(practice.id)
    end

    it 'returns 400 when only one of start/end is given' do
      get "/api/mobile/calendar?band_id=#{band.id}&start=#{month_start.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('start and end are both required')
    end

    it 'returns 400 for malformed dates' do
      get "/api/mobile/calendar?band_id=#{band.id}&start=not-a-date&end=#{month_end.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end

    it 'returns 400 when end precedes start' do
      get "/api/mobile/calendar?band_id=#{band.id}&start=#{month_end.strftime('%Y-%m-%d')}&end=#{month_start.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('end must be on or after start')
    end

    it 'returns 400 for ranges over 62 days' do
      get "/api/mobile/calendar?band_id=#{band.id}&start=#{month_start.strftime('%Y-%m-%d')}&end=#{(month_start + 63.days).strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Date range too large (max 62 days)')
    end

    it 'returns 403 for a band_id outside the user membership' do
      stranger_band = create(:band)

      get "/api/mobile/calendar?band_id=#{stranger_band.id}&start=#{month_start.strftime('%Y-%m-%d')}&end=#{month_end.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Access denied to this band')
    end

    it 'returns 400 when the user has no bands' do
      loner = create(:user)

      get "/api/mobile/calendar?start=#{month_start.strftime('%Y-%m-%d')}&end=#{month_end.strftime('%Y-%m-%d')}", {}, jwt_headers(loner)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('No band selected')
    end
  end

  describe 'GET /api/mobile/blackout_dates' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/blackout_dates'

    it 'lists the current user dates ascending, never other users' do
      later = create(:blackout_date, user: user, blackout_date: frozen_date + 20.days)

      get '/api/mobile/blackout_dates', {}, auth_headers

      expect(last_response).to be_ok
      body = JSON.parse(last_response.body)
      expect(body['data'].map { |b| b['id'] }).to eq([user_blackout.id, later.id])
      expect(body['data'].map { |b| b['date'] }).to eq(
        [(frozen_date + 2.days).strftime('%Y-%m-%d'), (frozen_date + 20.days).strftime('%Y-%m-%d')]
      )
      expect(body['data'].first['reason']).to eq('Vacation')
      expect(body['data'].first).to include('created_at', 'updated_at')
      expect(body['meta']['total_count']).to eq(2)
      expect(body['meta']['last_modified']).to be_present
    end

    it 'filters by the optional start/end window' do
      later = create(:blackout_date, user: user, blackout_date: frozen_date + 20.days)

      get "/api/mobile/blackout_dates?start=#{(frozen_date + 3.days).strftime('%Y-%m-%d')}&end=#{(frozen_date + 21.days).strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].map { |b| b['id'] }).to eq([later.id])
    end

    it 'works for a user with no bands (user-scoped, no band_id needed)' do
      loner = create(:user)
      loner_blackout = create(:blackout_date, user: loner, blackout_date: frozen_date + 1.day)

      get '/api/mobile/blackout_dates', {}, jwt_headers(loner)

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data'].map { |b| b['id'] }).to eq([loner_blackout.id])
    end

    it 'returns 400 for malformed dates' do
      get '/api/mobile/blackout_dates?start=gibberish', {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end
  end

  describe 'POST /api/mobile/blackout_dates' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/blackout_dates'

    it 'creates a blackout date for the current user' do
      date = frozen_date + 8.days

      post_json '/api/mobile/blackout_dates', { date: date.strftime('%Y-%m-%d'), reason: 'Tour' }, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)
      expect(data['success']).to be true
      expect(data['data']['date']).to eq(date.strftime('%Y-%m-%d'))
      expect(data['data']['reason']).to eq('Tour')
      expect(data['data']).to include('id', 'created_at', 'updated_at')

      record = user.blackout_dates.find_by(blackout_date: date)
      expect(record).to be_present
      expect(record.reason).to eq('Tour')
    end

    it 'allows a missing reason' do
      post_json '/api/mobile/blackout_dates', { date: (frozen_date + 8.days).strftime('%Y-%m-%d') }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['reason']).to be_nil
    end

    it 'returns 400 when date is missing' do
      post_json '/api/mobile/blackout_dates', { reason: 'Nope' }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('date is required')
    end

    it 'returns 400 for a malformed date' do
      post_json '/api/mobile/blackout_dates', { date: 'the-day-after-tomorrow' }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end

    it 'returns 422 for a date in the past' do
      post_json '/api/mobile/blackout_dates', { date: (frozen_date - 1.day).strftime('%Y-%m-%d') }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details'].join).to include('cannot be in the past')
    end

    it 'returns 422 for a duplicate date' do
      post_json '/api/mobile/blackout_dates', { date: user_blackout.blackout_date.strftime('%Y-%m-%d') }, auth_headers

      expect(last_response.status).to eq(422)
      body = JSON.parse(last_response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to include('Blackout date already exists')
    end
  end

  describe 'POST /api/mobile/blackout_dates/bulk' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/blackout_dates/bulk'

    it 'creates every date in the range for the current user' do
      start_d = frozen_date + 2.days
      end_d = frozen_date + 4.days

      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: start_d.strftime('%Y-%m-%d'), end_date: end_d.strftime('%Y-%m-%d'), reason: 'Tour' },
                auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['created_count']).to eq(2) # day 2 already exists as user_blackout
      expect(data['skipped_existing']).to eq(1)
      expect(data['skipped_past']).to eq(0)
      expect(data['blackout_dates'].length).to eq(2)
      expect(user.blackout_dates.where(blackout_date: start_d..end_d).count).to eq(3)
    end

    it 'is idempotent: a repeat run skips everything' do
      start_d = frozen_date + 2.days
      end_d = frozen_date + 3.days
      body = { start_date: start_d.strftime('%Y-%m-%d'), end_date: end_d.strftime('%Y-%m-%d') }

      post_json '/api/mobile/blackout_dates/bulk', body, auth_headers
      post_json '/api/mobile/blackout_dates/bulk', body, auth_headers

      data = JSON.parse(last_response.body)['data']
      expect(data['created_count']).to eq(0)
      expect(data['skipped_existing']).to eq(2)
      expect(user.blackout_dates.where(blackout_date: start_d..end_d).count).to eq(2)
    end

    it 'counts past dates as skipped instead of failing' do
      start_d = frozen_date - 1.day
      end_d = frozen_date + 1.day

      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: start_d.strftime('%Y-%m-%d'), end_date: end_d.strftime('%Y-%m-%d') },
                auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['skipped_past']).to eq(1) # yesterday
      expect(data['created_count']).to eq(2) # today + tomorrow
      expect(user.blackout_dates.exists?(blackout_date: frozen_date)).to be true
    end

    it 'never touches other users dates' do
      member_blackout # member's date at frozen_date + 10 already exists

      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: (frozen_date + 9.days).strftime('%Y-%m-%d'), end_date: (frozen_date + 11.days).strftime('%Y-%m-%d') },
                auth_headers

      expect(last_response).to be_ok
      expect(member.blackout_dates.count).to eq(1)
      expect(user.blackout_dates.where(blackout_date: frozen_date + 10.days).count).to eq(1)
    end

    it 'returns 400 when a bound is missing' do
      post_json '/api/mobile/blackout_dates/bulk', { start_date: frozen_date.strftime('%Y-%m-%d') }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('start_date and end_date are required')
    end

    it 'returns 400 for malformed dates' do
      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: 'soon', end_date: (frozen_date + 2.days).strftime('%Y-%m-%d') },
                auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end

    it 'returns 400 when end precedes start' do
      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: (frozen_date + 5.days).strftime('%Y-%m-%d'), end_date: (frozen_date + 2.days).strftime('%Y-%m-%d') },
                auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('end_date must be on or after start_date')
    end

    it 'returns 400 for ranges over 366 days' do
      post_json '/api/mobile/blackout_dates/bulk',
                { start_date: frozen_date.strftime('%Y-%m-%d'), end_date: (frozen_date + 366.days).strftime('%Y-%m-%d') },
                auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Date range too large (max 366 days)')
    end
  end

  describe 'DELETE /api/mobile/blackout_dates/bulk' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/blackout_dates/bulk'

    it 'deletes only the user dates inside the range' do
      in_range = create(:blackout_date, user: user, blackout_date: frozen_date + 12.days)
      survivor = create(:blackout_date, user: user, blackout_date: frozen_date + 30.days)

      delete_json '/api/mobile/blackout_dates/bulk',
                  { start_date: (frozen_date + 1.day).strftime('%Y-%m-%d'), end_date: (frozen_date + 14.days).strftime('%Y-%m-%d') },
                  auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['deleted_count']).to eq(2) # user_blackout + in_range

      expect(BlackoutDate.exists?(user_blackout.id)).to be false
      expect(BlackoutDate.exists?(in_range.id)).to be false
      expect(BlackoutDate.exists?(survivor.id)).to be true
    end

    it 'never deletes other users dates' do
      delete_json '/api/mobile/blackout_dates/bulk',
                  { start_date: (frozen_date + 1.day).strftime('%Y-%m-%d'), end_date: (frozen_date + 14.days).strftime('%Y-%m-%d') },
                  auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['deleted_count']).to eq(1) # user_blackout only
      expect(BlackoutDate.exists?(member_blackout.id)).to be true
    end

    it 'returns 400 when a bound is missing' do
      delete_json '/api/mobile/blackout_dates/bulk', { end_date: frozen_date.strftime('%Y-%m-%d') }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('start_date and end_date are required')
    end

    it 'returns 400 for malformed or reversed ranges' do
      delete_json '/api/mobile/blackout_dates/bulk',
                  { start_date: 'someday', end_date: frozen_date.strftime('%Y-%m-%d') },
                  auth_headers
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')

      delete_json '/api/mobile/blackout_dates/bulk',
                  { start_date: (frozen_date + 5.days).strftime('%Y-%m-%d'), end_date: (frozen_date + 2.days).strftime('%Y-%m-%d') },
                  auth_headers
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('end_date must be on or after start_date')
    end
  end

  describe 'DELETE /api/mobile/blackout_dates/:date' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/blackout_dates/2024-06-01'

    it 'deletes the current user date and reports it' do
      delete "/api/mobile/blackout_dates/#{user_blackout.blackout_date.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)
      expect(data['success']).to be true
      expect(data['data']).to eq(
        'date' => user_blackout.blackout_date.strftime('%Y-%m-%d'),
        'deleted' => true
      )
      expect(BlackoutDate.exists?(user_blackout.id)).to be false
    end

    it 'returns 404 for a date the user does not have' do
      delete "/api/mobile/blackout_dates/#{(frozen_date + 25.days).strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Blackout date not found')
    end

    it 'returns 404 when the date belongs to another user' do
      delete "/api/mobile/blackout_dates/#{member_blackout.blackout_date.strftime('%Y-%m-%d')}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(BlackoutDate.exists?(member_blackout.id)).to be true
    end

    it 'returns 400 for a malformed date' do
      delete '/api/mobile/blackout_dates/tomorrow-ish', {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end
  end
end
