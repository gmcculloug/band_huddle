require 'spec_helper'

RSpec.describe 'Public member routes', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:member) { create(:user, username: 'sparkly', display_name: 'Sparkly Dan', public_profile_enabled: true) }
  let!(:public_band) { create(:band, name: 'Public Band', owner: member, public_schedule_enabled: true) }
  let(:venue) { create(:venue, band: public_band, name: 'The Vault', location: '45 Alley Way') }

  describe 'GET /members/:slug' do
    it 'renders the public profile with upcoming gigs' do
      create(:gig, band: public_band, name: 'Summer Kickoff', performance_date: next_week, venue: venue)

      get "/members/#{member.slug}"

      expect(last_response).to be_ok
      expect(last_response.body).to include('Sparkly Dan')
      expect(last_response.body).to include('Upcoming Shows')
      expect(last_response.body).to include('Summer Kickoff')
      expect(last_response.body).to include('Public Band')
    end

    it 'excludes gigs from bands without public schedules' do
      private_band = create(:band, name: 'Private Band', owner: member, public_schedule_enabled: false)
      create(:gig, band: private_band, name: 'Hidden Gig', performance_date: next_week)

      get "/members/#{member.slug}"

      expect(last_response.body).not_to include('Hidden Gig')
      expect(last_response.body).not_to include('Private Band')
    end

    it 'excludes past gigs' do
      create(:gig, band: public_band, name: 'Long Gone Show', performance_date: last_week)

      get "/members/#{member.slug}"

      expect(last_response.body).not_to include('Long Gone Show')
    end

    it 'shows the not-available page when the profile is disabled' do
      user = create(:user, public_profile_enabled: false)

      get "/members/#{user.slug}"

      expect(last_response.status).to eq(200)
      expect(last_response.body).to include('Member Profile Not Available')
    end

    it 'shows the not-available page for an unknown slug' do
      get '/members/no-such-member'

      expect(last_response.status).to eq(200)
      expect(last_response.body).to include('Member Profile Not Available')
    end
  end

  describe 'GET /api/public/members/:slug/schedule' do
    it 'returns member and gig data' do
      create(:gig, band: public_band, name: 'Summer Kickoff', performance_date: next_week,
                   start_time: Time.utc(2025, 1, 1, 19, 0, 0), end_time: Time.utc(2025, 1, 1, 22, 0, 0),
                   venue: venue)

      get "/api/public/members/#{member.slug}/schedule"

      expect(last_response).to be_ok
      expect(last_response.content_type).to include('application/json')

      json = JSON.parse(last_response.body)
      expect(json['member']).to include('username' => 'sparkly', 'display_name' => 'Sparkly Dan')

      expect(json['gigs']).to be_an(Array)
      entry = json['gigs'].first
      expect(entry['name']).to eq('Summer Kickoff')
      expect(entry['performance_date']).to eq(next_week.iso8601)
      expect(entry['private_event']).to be false
      expect(entry['band']).to include('name' => 'Public Band')
      expect(entry['start_time']).to eq('19:00')
      expect(entry['venue']).to include('name' => 'The Vault', 'location' => '45 Alley Way')
    end

    it 'omits times and venue for private events' do
      create(:gig, band: public_band, name: 'Secret Show', performance_date: next_week, private_event: true)

      get "/api/public/members/#{member.slug}/schedule"

      entry = JSON.parse(last_response.body)['gigs'].first
      expect(entry['private_event']).to be true
      expect(entry).not_to have_key('start_time')
      expect(entry).not_to have_key('end_time')
      expect(entry).not_to have_key('venue')
    end

    it 'returns null venue when the gig has none' do
      create(:gig, band: public_band, name: 'Venueless Gig', performance_date: next_week, venue: nil)

      get "/api/public/members/#{member.slug}/schedule"

      entry = JSON.parse(last_response.body)['gigs'].first
      expect(entry['venue']).to be_nil
    end

    it 'returns a JSON 404 when the profile is disabled' do
      user = create(:user, public_profile_enabled: false)

      get "/api/public/members/#{user.slug}/schedule"

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to be_present
    end

    it 'returns a JSON 404 for an unknown slug' do
      get '/api/public/members/no-such-member/schedule'

      expect(last_response.status).to eq(404)
      expect(JSON.parse(last_response.body)['error']).to be_present
    end
  end

  describe 'GET /members/:slug/gigs/:gig_id/calendar.ics' do
    it 'serves an ics file for a public gig with a venue' do
      gig = create(:gig, band: public_band, name: 'Summer Kickoff', performance_date: next_week,
                         start_time: Time.utc(2025, 1, 1, 19, 0, 0), end_time: Time.utc(2025, 1, 1, 22, 0, 0),
                         venue: venue)

      get "/members/#{member.slug}/gigs/#{gig.id}/calendar.ics"

      expect(last_response.status).to eq(200)
      expect(last_response.content_type).to include('text/calendar')
      expect(last_response.headers['Content-Disposition']).to include('.ics')

      body = last_response.body
      expect(body).to include('BEGIN:VEVENT')
      expect(body).to include('SUMMARY:Public Band - The Vault')
      expect(body).to include("UID:gig-#{gig.id}@band-huddle")
      expect(body).to include('DTSTART:20250101T190000Z')
      expect(body).to include('DTEND:20250101T220000Z')
    end

    it 'serves an all-day event when the gig has no start time' do
      gig = create(:gig, band: public_band, name: 'All Dayer', performance_date: next_week,
                         start_time: nil, end_time: nil, venue: nil)

      get "/members/#{member.slug}/gigs/#{gig.id}/calendar.ics"

      expect(last_response.status).to eq(200)
      expect(last_response.body).to include("DTSTART;VALUE=DATE:#{next_week.strftime('%Y%m%d')}")
    end

    it 'returns 404 for private events' do
      gig = create(:gig, band: public_band, performance_date: next_week, private_event: true)

      get "/members/#{member.slug}/gigs/#{gig.id}/calendar.ics"

      expect(last_response.status).to eq(404)
      expect(last_response.body).to include('Calendar not available for private events')
    end

    it 'returns 404 when the gig belongs to a band with a disabled public schedule' do
      private_band = create(:band, name: 'Private Band', owner: member, public_schedule_enabled: false)
      gig = create(:gig, band: private_band, performance_date: next_week)

      get "/members/#{member.slug}/gigs/#{gig.id}/calendar.ics"

      expect(last_response.status).to eq(404)
      expect(last_response.body).to include('Gig not found')
    end

    it 'returns 404 when the gig does not exist' do
      get "/members/#{member.slug}/gigs/99999/calendar.ics"

      expect(last_response.status).to eq(404)
      expect(last_response.body).to include('Gig not found')
    end

    it 'returns 404 for an unknown member' do
      get '/members/no-such-member/gigs/1/calendar.ics'

      expect(last_response.status).to eq(404)
      expect(last_response.body).to include('Member profile not found or not public')
    end
  end
end
