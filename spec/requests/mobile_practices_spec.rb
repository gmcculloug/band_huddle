require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API practices', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let(:member) { create(:user) }
  let!(:member_band) { create(:user_band, user: member, band: band, role: 'member') }
  let(:auth_headers) { jwt_headers(user) }
  let(:member_headers) { jwt_headers(member) }
  let!(:other_band) { create(:band) }
  let!(:upcoming_practice) do
    create(:practice, band: band, created_by_user: user,
                      start_date: frozen_date, end_date: frozen_date + 6.days)
  end
  let!(:past_practice) do
    create(:practice, band: band, created_by_user: user,
                      start_date: frozen_date - 7.days, end_date: frozen_date - 5.days)
  end

  def tombstone_for(practice)
    SyncDeletion.where(band_id: band.id, resource_type: 'practice', resource_id: practice.id)
  end

  describe 'GET /api/mobile/practices' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/practices'

    it 'lists upcoming practices by default, oldest first' do
      get '/api/mobile/practices', {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data.map { |p| p['id'] }).to eq([upcoming_practice.id])
      expect(data.first['start_date']).to eq(frozen_date.strftime('%Y-%m-%d'))
      expect(data.first['end_date']).to eq((frozen_date + 6.days).strftime('%Y-%m-%d'))
    end

    it 'includes a practice ending today in the upcoming scope' do
      # Own band so the default practice (starting today) cannot trip the
      # overlap validation
      solo_user = create(:user)
      solo_band = create(:band)
      create(:user_band, user: solo_user, band: solo_band, role: 'member')
      ending_today = create(:practice, band: solo_band, created_by_user: solo_user,
                                       start_date: frozen_date - 1.day, end_date: frozen_date)

      get "/api/mobile/practices?band_id=#{solo_band.id}", {}, jwt_headers(solo_user)

      ids = JSON.parse(last_response.body)['data'].map { |p| p['id'] }
      expect(ids).to eq([ending_today.id])
    end

    it 'lists past practices with scope=past' do
      get '/api/mobile/practices?scope=past', {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data.map { |p| p['id'] }).to eq([past_practice.id])
    end

    it 'excludes other bands practices' do
      create(:practice, band: other_band, created_by_user: other_band.owner,
                        start_date: frozen_date, end_date: frozen_date + 6.days)

      get '/api/mobile/practices', {}, auth_headers

      ids = JSON.parse(last_response.body)['data'].map { |p| p['id'] }
      expect(ids).to all(eq(upcoming_practice.id))
    end

    it 'returns pagination meta' do
      create(:practice, band: band, created_by_user: user,
                        start_date: frozen_date + 8.days, end_date: frozen_date + 14.days)
      create(:practice, band: band, created_by_user: user,
                        start_date: frozen_date + 16.days, end_date: frozen_date + 22.days)

      get '/api/mobile/practices?per_page=2&page=2', {}, auth_headers

      meta = JSON.parse(last_response.body)['meta']
      expect(meta['total_count']).to eq(3)
      expect(meta['page']).to eq(2)
      expect(meta['per_page']).to eq(2)
      expect(meta['total_pages']).to eq(2)
      expect(meta['last_modified']).to be_present
      expect(JSON.parse(last_response.body)['data'].length).to eq(1)
    end

    it 'carries RSVP summary fields in list items' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date + 3.days, availability: 'available')

      get '/api/mobile/practices', {}, auth_headers

      item = JSON.parse(last_response.body)['data'].first
      expect(item['response_count']).to eq(1)
      expect(item['total_members']).to eq(2)
      expect(item['all_members_responded']).to be false
      expect(item['best_practice_date']).to eq((frozen_date + 3.days).strftime('%Y-%m-%d'))
      expect(item['status']).to eq('active')
      expect(item['created_by']).to include('id' => user.id, 'username' => user.username)
    end

    it 'rejects an unknown scope with 400' do
      get '/api/mobile/practices?scope=someday', {}, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid scope')
    end

    it 'returns 403 for a band the user does not belong to' do
      get "/api/mobile/practices?band_id=#{other_band.id}", {}, auth_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to eq('Access denied to this band')
    end

    it 'returns 400 without a band when the user has no bands' do
      loner = create(:user)

      get '/api/mobile/practices', {}, jwt_headers(loner)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('No band selected')
    end
  end

  describe 'GET /api/mobile/practices/:id' do
    it_behaves_like 'a mobile-auth-required route', :get, '/api/mobile/practices/1'

    it 'returns the practice with dates, RSVP rows, and per-date summary' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date + 3.days, availability: 'available')
      create(:practice_availability, practice: upcoming_practice, user: member,
                                     specific_date: frozen_date + 3.days, availability: 'maybe',
                                     notes: 'only after work')

      get "/api/mobile/practices/#{upcoming_practice.id}", {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['practice_dates']).to eq((frozen_date..(frozen_date + 6.days)).map { |d| d.strftime('%Y-%m-%d') })
      expect(data['availabilities'].length).to eq(2)
      member_row = data['availabilities'].find { |a| a['user_id'] == member.id }
      expect(member_row).to include('availability' => 'maybe', 'notes' => 'only after work')
      expect(data['availability_per_date'][(frozen_date + 3.days).strftime('%Y-%m-%d')])
        .to include('available' => 1, 'maybe' => 1, 'not_available' => 0, 'no_response' => 0)
      expect(data['availability_per_date'][frozen_date.strftime('%Y-%m-%d')])
        .to include('available' => 0, 'no_response' => 2)
      expect(data['best_practice_date']).to eq((frozen_date + 3.days).strftime('%Y-%m-%d'))
      expect(JSON.parse(last_response.body)['meta']['last_modified']).to be_present
    end

    it 'returns 404 for another bands practice' do
      foreign = create(:practice, band: other_band, created_by_user: other_band.owner)

      get "/api/mobile/practices/#{foreign.id}?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to eq('Practice not found')
    end

    it 'returns 404 for an unknown id' do
      get '/api/mobile/practices/999999', {}, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/practices' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/practices'

    it 'creates a practice and returns the full payload' do
      post_json '/api/mobile/practices',
                { start_date: (frozen_date + 30.days).strftime('%Y-%m-%d'),
                  end_date: (frozen_date + 36.days).strftime('%Y-%m-%d'),
                  title: 'Pre-tour bootcamp', description: 'Full set, twice',
                  start_time: '20:00', duration: 120, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['id']).to be_present
      expect(data['title']).to eq('Pre-tour bootcamp')
      expect(data['status']).to eq('active')
      expect(data['duration_minutes']).to eq(120)
      expect(data['created_by']).to include('id' => user.id)
      expect(Time.parse(data['start_time_utc'])).to eq(Time.parse('20:00').utc)
      expect((Time.parse(data['end_time_utc']) - Time.parse(data['start_time_utc']))).to eq(120.minutes)
      expect(data['practice_dates'].length).to eq(7)

      created = Practice.find(data['id'])
      expect(created.band).to eq(band)
      expect(created.created_by_user).to eq(user)
    end

    it 'creates without optional fields' do
      post_json '/api/mobile/practices',
                { start_date: (frozen_date + 30.days).strftime('%Y-%m-%d'),
                  end_date: (frozen_date + 30.days).strftime('%Y-%m-%d'),
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['title']).to be_nil
      expect(data['start_time_utc']).to be_nil
      expect(data['duration_minutes']).to be_nil
      expect(data['practice_dates'].length).to eq(1)
    end

    it 'requires both dates with 400' do
      post_json '/api/mobile/practices', { start_date: '2024-06-20', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('start_date and end_date are required')
    end

    it 'rejects malformed dates with 400' do
      post_json '/api/mobile/practices',
                { start_date: 'not-a-date', end_date: '2024-06-20', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid date format')
    end

    it 'rejects a malformed start_time with 400' do
      post_json '/api/mobile/practices',
                { start_date: '2024-06-20', end_date: '2024-06-21',
                  start_time: 'whenever', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('Invalid start time format')
    end

    it 'returns 422 details when end precedes start' do
      post_json '/api/mobile/practices',
                { start_date: '2024-06-20', end_date: '2024-06-19', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('End date must be after start date')
    end

    it 'returns 422 details for overlapping practice dates' do
      post_json '/api/mobile/practices',
                { start_date: frozen_date.strftime('%Y-%m-%d'),
                  end_date: (frozen_date + 6.days).strftime('%Y-%m-%d'),
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('overlap')
    end

    it 'returns 422 details for a non-positive duration' do
      post_json '/api/mobile/practices',
                { start_date: '2024-06-20', end_date: '2024-06-21',
                  duration: 0, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('Duration')
    end

    it 'returns 400 without a band when the user has no bands' do
      loner = create(:user)

      post_json '/api/mobile/practices',
                { start_date: '2024-06-20', end_date: '2024-06-21' }, jwt_headers(loner)

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('No band selected')
    end
  end

  describe 'PUT /api/mobile/practices/:id' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/practices/1'

    it 'updates fields without disturbing RSVPs when dates are unchanged' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date, availability: 'available')

      put_json "/api/mobile/practices/#{upcoming_practice.id}",
               { start_date: frozen_date.strftime('%Y-%m-%d'),
                 end_date: (frozen_date + 6.days).strftime('%Y-%m-%d'),
                 title: 'Renamed session', description: 'New notes',
                 start_time: '19:00', duration: 90, band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['title']).to eq('Renamed session')
      expect(data['duration_minutes']).to eq(90)
      expect(data['availabilities'].length).to eq(1)
      expect(upcoming_practice.reload.title).to eq('Renamed session')
    end

    it 'clears all RSVPs when the date range moves' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date, availability: 'available')

      put_json "/api/mobile/practices/#{upcoming_practice.id}",
               { start_date: (frozen_date + 30.days).strftime('%Y-%m-%d'),
                 end_date: (frozen_date + 36.days).strftime('%Y-%m-%d'),
                 band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['availabilities']).to eq([])
      expect(upcoming_practice.reload.practice_availabilities).to be_empty
    end

    it 'lets a band owner update a practice they did not create' do
      owned_by_member = create(:practice, band: band, created_by_user: member,
                                           start_date: frozen_date + 30.days, end_date: frozen_date + 36.days)

      put_json "/api/mobile/practices/#{owned_by_member.id}",
               { start_date: (frozen_date + 30.days).strftime('%Y-%m-%d'),
                 end_date: (frozen_date + 36.days).strftime('%Y-%m-%d'),
                 title: 'Owner edit', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(owned_by_member.reload.title).to eq('Owner edit')
    end

    it 'refuses a regular member who did not create the practice' do
      put_json "/api/mobile/practices/#{upcoming_practice.id}",
               { start_date: frozen_date.strftime('%Y-%m-%d'),
                 end_date: (frozen_date + 6.days).strftime('%Y-%m-%d'),
                 band_id: band.id }, member_headers

      expect(last_response.status).to eq(403)
      expect(JSON.parse(last_response.body)['error']).to include('creator or a band owner')
    end

    it 'returns 404 for another bands practice' do
      foreign = create(:practice, band: other_band, created_by_user: other_band.owner)

      put_json "/api/mobile/practices/#{foreign.id}",
               { start_date: '2024-06-20', end_date: '2024-06-21', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
    end

    it 'returns 422 details on validation failure' do
      put_json "/api/mobile/practices/#{upcoming_practice.id}",
               { start_date: '2024-06-20', end_date: '2024-06-19', band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to include('End date must be after start date')
    end
  end

  describe 'DELETE /api/mobile/practices/:id' do
    it_behaves_like 'a mobile-auth-required route', :delete, '/api/mobile/practices/1'

    it 'hard-deletes and records a sync tombstone' do
      delete "/api/mobile/practices/#{upcoming_practice.id}?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']).to include('id' => upcoming_practice.id, 'deleted' => true)
      expect(Practice.exists?(upcoming_practice.id)).to be false
      expect(tombstone_for(upcoming_practice)).to exist
    end

    it 'refuses a regular member who did not create the practice' do
      delete "/api/mobile/practices/#{upcoming_practice.id}?band_id=#{band.id}", {}, member_headers

      expect(last_response.status).to eq(403)
      expect(Practice.exists?(upcoming_practice.id)).to be true
      expect(tombstone_for(upcoming_practice)).not_to exist
    end

    it 'lets the creating member delete their own practice' do
      owned_by_member = create(:practice, band: band, created_by_user: member,
                                           start_date: frozen_date + 30.days, end_date: frozen_date + 36.days)

      delete "/api/mobile/practices/#{owned_by_member.id}?band_id=#{band.id}", {}, member_headers

      expect(last_response.status).to eq(200)
      expect(tombstone_for(owned_by_member)).to exist
    end

    it 'returns 404 for another bands practice' do
      foreign = create(:practice, band: other_band, created_by_user: other_band.owner)

      delete "/api/mobile/practices/#{foreign.id}?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/practices/:id/availability' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/practices/1/availability'

    it 'replaces the current users RSVPs and leaves other members alone' do
      create(:practice_availability, practice: upcoming_practice, user: member,
                                     specific_date: frozen_date, availability: 'available')

      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [
                  { 'date' => frozen_date.strftime('%Y-%m-%d'), 'availability' => 'maybe' },
                  { 'date' => (frozen_date + 1.day).strftime('%Y-%m-%d'),
                    'availability' => 'available', 'notes' => 'after 8pm' }
                ], band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['availabilities'].map { |a| a['date'] })
        .to eq([frozen_date.strftime('%Y-%m-%d'), (frozen_date + 1.day).strftime('%Y-%m-%d')])
      expect(data['availabilities'].last).to include('availability' => 'available', 'notes' => 'after 8pm')
      expect(data['response_count']).to eq(2)
      expect(data['total_members']).to eq(2)

      user_dates = upcoming_practice.practice_availabilities.where(user: user).pluck(:specific_date)
      expect(user_dates).to contain_exactly(frozen_date, frozen_date + 1.day)
      member_row = upcoming_practice.practice_availabilities.find_by(user: member)
      expect(member_row.availability).to eq('available')
    end

    it 'clears the users RSVPs for an empty dates array' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date, availability: 'available')

      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [], band_id: band.id }, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['availabilities']).to eq([])
      expect(upcoming_practice.practice_availabilities.where(user: user)).to be_empty
    end

    it 'bumps the practice updated_at so /sync/delta reports the RSVP change' do
      Timecop.travel(frozen_time + 2.hours) do
        post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                  { dates: [{ 'date' => frozen_date.strftime('%Y-%m-%d'),
                              'availability' => 'available' }],
                    band_id: band.id }, auth_headers

        expect(last_response.status).to eq(200)

        get "/api/mobile/sync/delta?since=#{(frozen_time + 1.hour).iso8601}&band_id=#{band.id}", {}, auth_headers
        changes = JSON.parse(last_response.body)['data']['changes']
        expect(changes['practices'].map { |p| p['id'] }).to include(upcoming_practice.id)
      end
    end

    it 'rejects a date outside the practice period without touching stored rows' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date, availability: 'available')

      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [{ 'date' => '2024-08-01', 'availability' => 'available' }],
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('outside the practice period')
      expect(upcoming_practice.practice_availabilities.where(user: user).count).to eq(1)
    end

    it 'rejects an unknown availability value' do
      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [{ 'date' => frozen_date.strftime('%Y-%m-%d'), 'availability' => 'fashionably late' }],
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('availability must be one of')
    end

    it 'rejects a malformed date entry' do
      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [{ 'date' => 'the nineteenth', 'availability' => 'available' }],
                  band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('invalid date')
    end

    it 'rejects non-object entries' do
      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: ['whenever'], band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('must be an object')
    end

    it 'rejects a duplicate date in one submission' do
      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { dates: [
                  { 'date' => frozen_date.strftime('%Y-%m-%d'), 'availability' => 'available' },
                  { 'date' => frozen_date.strftime('%Y-%m-%d'), 'availability' => 'maybe' }
                ], band_id: band.id }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details'].join).to include('duplicate date')
      expect(upcoming_practice.practice_availabilities.where(user: user)).to be_empty
    end

    it 'requires dates as an array' do
      post_json "/api/mobile/practices/#{upcoming_practice.id}/availability",
                { band_id: band.id }, auth_headers

      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)['error']).to eq('dates must be an array')
    end

    it 'returns 404 for another bands practice' do
      foreign = create(:practice, band: other_band, created_by_user: other_band.owner)

      post_json "/api/mobile/practices/#{foreign.id}/availability",
                { dates: [], band_id: band.id }, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/practices/:id/finalize' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/practices/1/finalize'

    it 'finalizes for the creator and reports the best date' do
      create(:practice_availability, practice: upcoming_practice, user: user,
                                     specific_date: frozen_date + 2.days, availability: 'available')
      create(:practice_availability, practice: upcoming_practice, user: member,
                                     specific_date: frozen_date + 2.days, availability: 'available')

      post "/api/mobile/practices/#{upcoming_practice.id}/finalize?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(200)
      data = JSON.parse(last_response.body)['data']
      expect(data['status']).to eq('finalized')
      expect(data['best_practice_date']).to eq((frozen_date + 2.days).strftime('%Y-%m-%d'))
      expect(upcoming_practice.reload.status).to eq('finalized')
    end

    it 'is idempotent' do
      post "/api/mobile/practices/#{upcoming_practice.id}/finalize?band_id=#{band.id}", {}, auth_headers
      expect(last_response.status).to eq(200)

      post "/api/mobile/practices/#{upcoming_practice.id}/finalize?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['status']).to eq('finalized')
    end

    it 'refuses a regular member who did not create the practice' do
      post "/api/mobile/practices/#{upcoming_practice.id}/finalize?band_id=#{band.id}", {}, member_headers

      expect(last_response.status).to eq(403)
      expect(upcoming_practice.reload.status).to eq('active')
    end

    it 'returns 404 for another bands practice' do
      foreign = create(:practice, band: other_band, created_by_user: other_band.owner)

      post "/api/mobile/practices/#{foreign.id}/finalize?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(404)
    end
  end

  describe 'POST /api/mobile/practices/:id/reopen' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/practices/1/reopen'

    it 'reopens a finalized practice for the band owner' do
      upcoming_practice.update!(status: 'finalized')

      post "/api/mobile/practices/#{upcoming_practice.id}/reopen?band_id=#{band.id}", {}, auth_headers

      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)['data']['status']).to eq('active')
      expect(upcoming_practice.reload.status).to eq('active')
    end

    it 'refuses a regular member who did not create the practice' do
      upcoming_practice.update!(status: 'finalized')

      post "/api/mobile/practices/#{upcoming_practice.id}/reopen?band_id=#{band.id}", {}, member_headers

      expect(last_response.status).to eq(403)
      expect(upcoming_practice.reload.status).to eq('finalized')
    end
  end

  describe 'sync coverage' do
    it 'includes practices in the manifest' do
      get "/api/mobile/sync/manifest?band_id=#{band.id}", {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['counts']['practices']).to eq(2)
      expect(Time.parse(data['last_modified']['practices'])).to eq(upcoming_practice.updated_at)
    end

    it 'carries practice updates in the delta feed' do
      since = (frozen_time - 1.hour).iso8601

      get "/api/mobile/sync/delta?since=#{since}&band_id=#{band.id}", {}, auth_headers

      changes = JSON.parse(last_response.body)['data']['changes']
      ids = changes['practices'].map { |p| p['id'] }
      expect(ids).to include(upcoming_practice.id, past_practice.id)
      row = changes['practices'].find { |p| p['id'] == upcoming_practice.id }
      expect(row).to include('title' => upcoming_practice.title, 'status' => 'active', 'action' => 'update')
      expect(row['start_date']).to eq(frozen_date.strftime('%Y-%m-%d'))
    end

    it 'reports destroyed practices as practice tombstones' do
      upcoming_practice.destroy

      since = (frozen_time - 1.hour).iso8601
      get "/api/mobile/sync/delta?since=#{since}&band_id=#{band.id}", {}, auth_headers

      deletions = JSON.parse(last_response.body)['data']['deletions']
      practice_deletions = deletions.select { |d| d['resource_type'] == 'practice' }
      expect(practice_deletions.map { |d| d['resource_id'] }).to include(upcoming_practice.id)
    end
  end
end
