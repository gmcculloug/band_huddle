require_relative '../spec_helper'
require_relative '../../lib/services/jwt_service'

RSpec.describe 'Mobile API band settings', type: :request do
  include TimeHelpers
  freeze_time_for_testing

  let(:user) { create(:user) }
  let!(:band) { create(:band, owner: user) }
  let(:auth_headers) { jwt_headers(user) }

  # Any band member can configure settings (web parity), so the
  # non-owner member exercises the permissive gate...
  let(:member) { create(:user) }
  let!(:member_link) { create(:user_band, user: member, band: band, role: 'member') }
  let(:member_headers) { jwt_headers(member) }

  # ...and membership scoping hides stranger bands entirely (404).
  let(:outsider) { create(:user) }
  let(:outsider_headers) { jwt_headers(outsider) }
  let!(:stranger_band) { create(:band) }

  def logo_dir
    File.expand_path('../../public/uploads/band_logos', __dir__)
  end

  def write_logo_file!(filename, content = 'fake image')
    FileUtils.mkdir_p(logo_dir)
    File.binwrite(File.join(logo_dir, filename), content)
  end

  # Logo specs write real files into public/uploads/band_logos (same dir
  # the web route uses); clean up only this band's files afterward — the
  # directory is shared with dev uploads, so no broad globbing.
  def cleanup_logo_files!
    Dir[File.join(logo_dir, "#{band.id}-*")].each { |f| File.delete(f) if File.file?(f) }
  end

  # ==========================================================================
  # Settings read surface (band payload)
  # ==========================================================================

  describe 'settings in band payloads' do
    it 'includes settings and tip fields with defaults on band detail' do
      get "/api/mobile/bands/#{band.id}", {}, auth_headers

      data = JSON.parse(last_response.body)['data']
      expect(data['tip_text']).to be_nil
      expect(data['tip_url']).to be_nil
      expect(data['settings']).to eq(
        'google_calendar' => { 'enabled' => false, 'calendar_id' => nil },
        'public_schedule' => {
          'enabled' => false, 'show_band_name' => true, 'logo_shape' => 'round', 'logo_url' => nil
        },
        'public_songs' => { 'enabled' => false },
        'social_media' => { 'links' => {} }
      )
    end

    it 'carries settings on the band list payload too (one shape everywhere)' do
      get '/api/mobile/bands', {}, auth_headers

      entry = JSON.parse(last_response.body)['data'].find { |b| b['id'] == band.id }
      expect(entry['settings']['google_calendar']).to eq('enabled' => false, 'calendar_id' => nil)
      expect(entry['tip_text']).to be_nil
    end

    it 'reflects stored settings' do
      band.update!(
        google_calendar_enabled: true,
        google_calendar_id: 'cal-1',
        public_schedule_enabled: true,
        show_band_name: false,
        logo_shape: 'square',
        public_songs_enabled: true,
        social_media_links: { 'facebook' => 'https://facebook.com/band' },
        tip_text: 'Venmo us',
        tip_url: 'https://venmo.com/band'
      )

      get "/api/mobile/bands/#{band.id}", {}, auth_headers

      data = JSON.parse(last_response.body)['data']
      expect(data['tip_text']).to eq('Venmo us')
      expect(data['tip_url']).to eq('https://venmo.com/band')
      expect(data['settings']).to eq(
        'google_calendar' => { 'enabled' => true, 'calendar_id' => 'cal-1' },
        'public_schedule' => {
          'enabled' => true, 'show_band_name' => false, 'logo_shape' => 'square', 'logo_url' => nil
        },
        'public_songs' => { 'enabled' => true },
        'social_media' => { 'links' => { 'facebook' => 'https://facebook.com/band' } }
      )
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id (tip fields ride the basic edit)
  # ==========================================================================

  describe 'PUT /api/mobile/bands/:id tip fields' do
    it 'updates tip_text and tip_url alongside name/notes' do
      put_json "/api/mobile/bands/#{band.id}",
               { name: band.name, notes: 'new notes', tip_text: 'Tip us', tip_url: 'https://venmo.com/band' },
               auth_headers

      expect(last_response).to be_ok
      band.reload
      expect(band.notes).to eq('new notes')
      expect(band.tip_text).to eq('Tip us')
      expect(band.tip_url).to eq('https://venmo.com/band')
    end

    it 'clears absent tip fields (full replace, like notes)' do
      band.update!(tip_text: 'Old text', tip_url: 'https://old.example')

      put_json "/api/mobile/bands/#{band.id}", { name: band.name, notes: 'x' }, auth_headers

      expect(last_response).to be_ok
      band.reload
      expect(band.tip_text).to be_nil
      expect(band.tip_url).to be_nil
    end

    it 'rejects an invalid tip_url' do
      put_json "/api/mobile/bands/#{band.id}", { name: band.name, tip_url: 'ftp://nope.example' }, auth_headers

      expect(last_response.status).to eq(422)
      details = JSON.parse(last_response.body)['details']
      expect(details).to include('Tip url must be a valid http:// or https:// URL')
    end

    it 'rejects tip_text over 80 characters' do
      put_json "/api/mobile/bands/#{band.id}", { name: band.name, tip_text: 'a' * 81 }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to be_present
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id/settings/google_calendar
  # ==========================================================================

  describe 'PUT /api/mobile/bands/:id/settings/google_calendar' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/bands/1/settings/google_calendar'

    it 'enables sync with a calendar id' do
      put_json "/api/mobile/bands/#{band.id}/settings/google_calendar",
               { google_calendar_enabled: true, google_calendar_id: 'cal-9' },
               auth_headers

      expect(last_response).to be_ok
      band.reload
      expect(band.google_calendar_enabled).to be true
      expect(band.google_calendar_id).to eq('cal-9')
      expect(JSON.parse(last_response.body)['data']['settings']['google_calendar']).to eq(
        'enabled' => true, 'calendar_id' => 'cal-9'
      )
    end

    it 'strips the calendar id' do
      put_json "/api/mobile/bands/#{band.id}/settings/google_calendar",
               { google_calendar_enabled: true, google_calendar_id: '  cal-9  ' },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.google_calendar_id).to eq('cal-9')
    end

    it 'requires a calendar id when enabling (web message parity)' do
      put_json "/api/mobile/bands/#{band.id}/settings/google_calendar",
               { google_calendar_enabled: true, google_calendar_id: '' },
               auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(
        ['Calendar ID is required when Google Calendar sync is enabled']
      )
    end

    it 'allows disabling without a calendar id' do
      band.update!(google_calendar_enabled: true, google_calendar_id: 'cal-9')

      put_json "/api/mobile/bands/#{band.id}/settings/google_calendar",
               { google_calendar_enabled: false, google_calendar_id: '' },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.google_calendar_enabled).to be false
    end

    it 'lets any band member update (web parity)' do
      put_json "/api/mobile/bands/#{band.id}/settings/google_calendar",
               { google_calendar_enabled: true, google_calendar_id: 'member-cal' },
               member_headers

      expect(last_response).to be_ok
      expect(band.reload.google_calendar_id).to eq('member-cal')
    end

    it '404s for a band the caller does not belong to' do
      put_json "/api/mobile/bands/#{stranger_band.id}/settings/google_calendar",
               { google_calendar_enabled: true, google_calendar_id: 'x' },
               outsider_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands/:id/google_calendar/test
  # ==========================================================================

  describe 'POST /api/mobile/bands/:id/google_calendar/test' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands/1/google_calendar/test'

    let(:mock_service) { instance_double(GoogleCalendarService) }

    before do
      allow(GoogleCalendarService).to receive(:new).with(band).and_return(mock_service)
    end

    it 'reports a successful test and keeps the candidate id (web parity)' do
      allow(mock_service).to receive(:test_connection).and_return(success: true, calendar_name: 'Main Calendar')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: 'cal-9' }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('success' => true, 'calendar_name' => 'Main Calendar')
      band.reload
      expect(band.google_calendar_id).to eq('cal-9')
      expect(band.google_calendar_enabled).to be true
    end

    it 'restores the id AND enabled on failure (fixes the web route leak)' do
      allow(mock_service).to receive(:test_connection).and_return(success: false, error: 'no such calendar')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: 'bad-cal' }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('success' => false, 'error' => 'no such calendar')
      band.reload
      expect(band.google_calendar_id).to be_nil
      expect(band.google_calendar_enabled).to be false
    end

    it 'restores prior settings on failure' do
      band.update!(google_calendar_enabled: true, google_calendar_id: 'orig-cal')
      allow(mock_service).to receive(:test_connection).and_return(success: false, error: 'nope')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: 'bad-cal' }, auth_headers

      band.reload
      expect(band.google_calendar_id).to eq('orig-cal')
      expect(band.google_calendar_enabled).to be true
    end

    it 'reports a blank calendar id as an outcome, not an error status' do
      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: '' }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('success' => false, 'error' => 'Calendar ID is required')
      expect(band.reload.google_calendar_id).to be_nil
    end

    it 'returns the service error when the test raises' do
      allow(mock_service).to receive(:test_connection).and_raise(StandardError, 'Google API down')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: 'cal-9' }, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq('success' => false, 'error' => 'Google API down')
      expect(band.reload.google_calendar_id).to be_nil
    end

    it 'lets any band member run the test' do
      allow(mock_service).to receive(:test_connection).and_return(success: true, calendar_name: 'Cal')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/test", { calendar_id: 'cal-m' }, member_headers

      expect(last_response).to be_ok
    end

    it '404s for a band the caller does not belong to' do
      post_json "/api/mobile/bands/#{stranger_band.id}/google_calendar/test", { calendar_id: 'x' }, outsider_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # POST /api/mobile/bands/:id/google_calendar/sync
  # ==========================================================================

  describe 'POST /api/mobile/bands/:id/google_calendar/sync' do
    it_behaves_like 'a mobile-auth-required route', :post, '/api/mobile/bands/1/google_calendar/sync'

    let(:mock_service) { instance_double(GoogleCalendarService) }

    before do
      allow(GoogleCalendarService).to receive(:new).with(band).and_return(mock_service)
    end

    it 'reports not-enabled as an outcome, not an error status (web parity)' do
      post_json "/api/mobile/bands/#{band.id}/google_calendar/sync", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq(
        'success' => false,
        'error' => 'Google Calendar sync is not enabled for this band',
        'synced_count' => 0,
        'total_count' => 0
      )
    end

    it 'returns the sync result for a full sync' do
      band.update!(google_calendar_enabled: true, google_calendar_id: 'cal-9')
      create_list(:gig, 2, band: band, performance_date: Date.current + 7)
      allow(mock_service).to receive(:sync_all_gigs)
        .and_return(success: true, synced_count: 2, total_count: 2, errors: [])

      post_json "/api/mobile/bands/#{band.id}/google_calendar/sync", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq(
        'success' => true, 'synced_count' => 2, 'total_count' => 2, 'errors' => []
      )
    end

    it 'returns a partial sync as success=false with counts (still 200)' do
      band.update!(google_calendar_enabled: true, google_calendar_id: 'cal-9')
      create_list(:gig, 2, band: band, performance_date: Date.current + 7)
      allow(mock_service).to receive(:sync_all_gigs)
        .and_return(success: false, synced_count: 1, total_count: 2, errors: ['Failed to sync gig: Gig 1'])

      post_json "/api/mobile/bands/#{band.id}/google_calendar/sync", {}, auth_headers

      expect(last_response).to be_ok
      data = JSON.parse(last_response.body)['data']
      expect(data['success']).to be false
      expect(data['synced_count']).to eq(1)
      expect(data['total_count']).to eq(2)
    end

    it 'returns the service error when the sync raises' do
      band.update!(google_calendar_enabled: true, google_calendar_id: 'cal-9')
      allow(mock_service).to receive(:sync_all_gigs).and_raise(StandardError, 'quota exceeded')

      post_json "/api/mobile/bands/#{band.id}/google_calendar/sync", {}, auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']).to eq(
        'success' => false, 'error' => 'quota exceeded', 'synced_count' => 0, 'total_count' => 0
      )
    end

    it '404s for a band the caller does not belong to' do
      post_json "/api/mobile/bands/#{stranger_band.id}/google_calendar/sync", {}, outsider_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id/settings/public_schedule
  # ==========================================================================

  describe 'PUT /api/mobile/bands/:id/settings/public_schedule' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/bands/1/settings/public_schedule'

    after(:each) { cleanup_logo_files! }

    it 'updates the schedule page flags and logo shape' do
      put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
               { enabled: true, show_band_name: false, logo_shape: 'square' },
               auth_headers

      expect(last_response).to be_ok
      band.reload
      expect(band.public_schedule_enabled).to be true
      expect(band.show_band_name).to be false
      expect(band.logo_shape).to eq('square')
      expect(JSON.parse(last_response.body)['data']['settings']['public_schedule']).to eq(
        'enabled' => true, 'show_band_name' => false, 'logo_shape' => 'square', 'logo_url' => nil
      )
    end

    it 'full-replaces booleans but keeps an absent logo_shape (web fallback)' do
      band.update!(public_schedule_enabled: true, show_band_name: false, logo_shape: 'square')

      put_json "/api/mobile/bands/#{band.id}/settings/public_schedule", {}, auth_headers

      expect(last_response).to be_ok
      band.reload
      expect(band.public_schedule_enabled).to be false
      expect(band.show_band_name).to be false
      expect(band.logo_shape).to eq('square')
    end

    it 'rejects an invalid logo_shape' do
      put_json "/api/mobile/bands/#{band.id}/settings/public_schedule", { logo_shape: 'hexagon' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(['Logo shape must be round or square'])
    end

    it 'serves the identical payload at /api/mobile/v1/bands/:id/settings/public_schedule' do
      put_json "/api/mobile/v1/bands/#{band.id}/settings/public_schedule",
               { enabled: true, show_band_name: true, logo_shape: 'round' },
               auth_headers

      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)['data']['settings']['public_schedule']['enabled']).to be true
    end

    describe 'logo upload (data URI)' do
      let(:png_uri) { "data:image/png;base64,#{Base64.strict_encode64('fake png bytes')}" }

      it 'uploads a logo and reports its URL' do
        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: png_uri },
                 auth_headers

        expect(last_response).to be_ok
        band.reload
        expect(band.logo_filename).to match(/\A#{band.id}-[0-9a-f]{16}\.png\z/)
        stored = File.binread(File.join(logo_dir, band.logo_filename))
        expect(stored).to eq('fake png bytes')
        expect(JSON.parse(last_response.body)['data']['settings']['public_schedule']['logo_url'])
          .to eq("/uploads/band_logos/#{band.logo_filename}")
      end

      it 'replaces an existing logo file' do
        band.update!(logo_filename: "#{band.id}-oldlogo.png")
        write_logo_file!("#{band.id}-oldlogo.png", 'old bytes')

        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: png_uri },
                 auth_headers

        expect(last_response).to be_ok
        band.reload
        expect(band.logo_filename).not_to eq("#{band.id}-oldlogo.png")
        expect(File.exist?(File.join(logo_dir, "#{band.id}-oldlogo.png"))).to be false
        expect(File.exist?(File.join(logo_dir, band.logo_filename))).to be true
      end

      it 'rejects a non-image data URI' do
        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: "data:text/plain;base64,#{Base64.strict_encode64('hi')}" },
                 auth_headers

        expect(last_response.status).to eq(422)
        expect(JSON.parse(last_response.body)['details']).to eq(
          ['Logo must be an image file (JPG, PNG, GIF, or WebP)']
        )
      end

      it 'rejects malformed base64 payload' do
        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: 'data:image/png;base64,A' },
                 auth_headers

        expect(last_response.status).to eq(422)
        expect(JSON.parse(last_response.body)['details']).to eq(
          ['Logo must be an image file (JPG, PNG, GIF, or WebP)']
        )
      end

      it 'rejects a logo over 5 MB' do
        oversize_uri = "data:image/png;base64,#{Base64.strict_encode64('x' * (5 * 1024 * 1024 + 1))}"

        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: oversize_uri },
                 auth_headers

        expect(last_response.status).to eq(422)
        expect(JSON.parse(last_response.body)['details']).to eq(['Logo must be smaller than 5 MB'])
      end

      it 'maps jpeg mime types to the .jpg extension' do
        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, logo_data_uri: "data:image/jpeg;base64,#{Base64.strict_encode64('jpeg')}" },
                 auth_headers

        expect(last_response).to be_ok
        expect(band.reload.logo_filename).to match(/\A#{band.id}-[0-9a-f]{16}\.jpg\z/)
      end
    end

    describe 'logo removal' do
      it 'removes the logo file and clears the filename' do
        band.update!(logo_filename: "#{band.id}-existing.png")
        write_logo_file!("#{band.id}-existing.png")

        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, remove_logo: true },
                 auth_headers

        expect(last_response).to be_ok
        band.reload
        expect(band.logo_filename).to be_nil
        expect(File.exist?(File.join(logo_dir, "#{band.id}-existing.png"))).to be false
        expect(JSON.parse(last_response.body)['data']['settings']['public_schedule']['logo_url']).to be_nil
      end

      it 'is a no-op when no logo exists' do
        put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
                 { enabled: true, remove_logo: true },
                 auth_headers

        expect(last_response).to be_ok
        expect(band.reload.logo_filename).to be_nil
      end
    end

    it 'lets any band member update (web parity)' do
      put_json "/api/mobile/bands/#{band.id}/settings/public_schedule",
               { enabled: true, show_band_name: true, logo_shape: 'square' },
               member_headers

      expect(last_response).to be_ok
      expect(band.reload.public_schedule_enabled).to be true
    end

    it '404s for a band the caller does not belong to' do
      put_json "/api/mobile/bands/#{stranger_band.id}/settings/public_schedule",
               { enabled: true }, outsider_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id/settings/public_songs
  # ==========================================================================

  describe 'PUT /api/mobile/bands/:id/settings/public_songs' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/bands/1/settings/public_songs'

    it 'enables the public songs page' do
      put_json "/api/mobile/bands/#{band.id}/settings/public_songs", { enabled: true }, auth_headers

      expect(last_response).to be_ok
      expect(band.reload.public_songs_enabled).to be true
      expect(JSON.parse(last_response.body)['data']['settings']['public_songs']).to eq('enabled' => true)
    end

    it 'disables when enabled is absent (checkbox parity)' do
      band.update!(public_songs_enabled: true)

      put_json "/api/mobile/bands/#{band.id}/settings/public_songs", {}, auth_headers

      expect(last_response).to be_ok
      expect(band.reload.public_songs_enabled).to be false
    end

    it 'lets any band member update (web parity)' do
      put_json "/api/mobile/bands/#{band.id}/settings/public_songs", { enabled: true }, member_headers

      expect(last_response).to be_ok
      expect(band.reload.public_songs_enabled).to be true
    end

    it '404s for a band the caller does not belong to' do
      put_json "/api/mobile/bands/#{stranger_band.id}/settings/public_songs", { enabled: true }, outsider_headers

      expect(last_response.status).to eq(404)
    end
  end

  # ==========================================================================
  # PUT /api/mobile/bands/:id/settings/social_media
  # ==========================================================================

  describe 'PUT /api/mobile/bands/:id/settings/social_media' do
    it_behaves_like 'a mobile-auth-required route', :put, '/api/mobile/bands/1/settings/social_media'

    it 'stores valid links' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: {
                 'facebook' => 'https://facebook.com/band',
                 'website' => 'https://band.example'
               } },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq(
        'facebook' => 'https://facebook.com/band',
        'website' => 'https://band.example'
      )
      expect(JSON.parse(last_response.body)['data']['settings']['social_media']['links']).to include(
        'facebook' => 'https://facebook.com/band'
      )
    end

    it 'strips whitespace from submitted URLs' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'x' => '  https://x.com/band  ' } },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq('x' => 'https://x.com/band')
    end

    it 'removes platforms absent from the request (full replace)' do
      band.update!(social_media_links: { 'facebook' => 'https://facebook.com/old', 'spotify' => 'https://spotify.com/old' })

      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'instagram' => 'https://instagram.com/band' } },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq('instagram' => 'https://instagram.com/band')
    end

    it 'clears all links with an empty links object' do
      band.update!(social_media_links: { 'facebook' => 'https://facebook.com/old' })

      put_json "/api/mobile/bands/#{band.id}/settings/social_media", { links: {} }, auth_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq({})
    end

    it 'ignores unknown platforms' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'myspace' => 'https://myspace.com/x', 'facebook' => 'https://facebook.com/band' } },
               auth_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq('facebook' => 'https://facebook.com/band')
    end

    it 'rejects a non-http(s) scheme with the web message' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'facebook' => 'ftp://example.com' } },
               auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(
        ['Enter a valid http:// or https:// URL for Facebook']
      )
    end

    it 'rejects a URL without a host' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'youtube' => 'not a url' } },
               auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(
        ['Enter a valid http:// or https:// URL for YouTube']
      )
    end

    it 'rejects an unparseable URL' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'spotify' => 'https://exa mple.com' } },
               auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(
        ['Enter a valid http:// or https:// URL for Spotify']
      )
    end

    it 'rejects a non-object links payload' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media", { links: 'https://band.example' }, auth_headers

      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)['details']).to eq(['links must be an object of platform URLs'])
    end

    it 'lets any band member update (web parity)' do
      put_json "/api/mobile/bands/#{band.id}/settings/social_media",
               { links: { 'website' => 'https://band.example' } },
               member_headers

      expect(last_response).to be_ok
      expect(band.reload.social_media_links).to eq('website' => 'https://band.example')
    end

    it '404s for a band the caller does not belong to' do
      put_json "/api/mobile/bands/#{stranger_band.id}/settings/social_media",
               { links: {} }, outsider_headers

      expect(last_response.status).to eq(404)
    end
  end
end
