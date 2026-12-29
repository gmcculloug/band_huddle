require 'sinatra/base'

module Routes
end

class Routes::MobileAPI < Sinatra::Base
  configure do
    set :views, File.join(File.dirname(__FILE__), '..', '..', 'views')
    # Same public directory the web routes mount (public/uploads/band_logos
    # stores band logos written by the settings endpoints below).
    set :public_folder, File.expand_path('../../public', __dir__)
  end

  helpers ApplicationHelpers

  # OauthService powers the OAuth token exchange endpoint below (and is
  # already loaded via lib/routes/oauth.rb; required here so this file does
  # not depend on route load order).
  require_relative '../services/oauth_service'

  # Mobile routes serve native clients (iOS/Android), not browsers: they must
  # reject unauthenticated callers with a JSON 401 (require_api_auth), never
  # the require_login redirect to the HTML /login page.

  # API versioning: /api/mobile/v1/* is the canonical base path for native
  # clients. The unversioned /api/mobile/* paths alias to v1 during the
  # transition and serve identical responses (see
  # docs/api-contracts-guidelines.md section 11). Implemented as a before
  # filter (which runs before route matching) so every route below is defined
  # once, unversioned, and both paths serve it — future routes inherit the
  # versioned prefix for free. Unknown versions (e.g. /api/mobile/v2/*) are
  # not rewritten and fall through to the JSON 404 catch-all at the bottom
  # of this file.
  before do
    if request.path_info == '/api/mobile/v1'
      request.path_info = '/api/mobile'
    elsif request.path_info.start_with?('/api/mobile/v1/')
      request.path_info = request.path_info.sub('/api/mobile/v1', '/api/mobile')
    end
  end

  # Native clients send JSON request bodies (URLSession/Alamofire defaults).
  # Sinatra only parses form-encoded bodies into params, so merge JSON bodies
  # in here. Route path params and query string values win over body values.
  before do
    next unless request.media_type == 'application/json'

    raw_body = request.body.read
    request.body.rewind
    next if raw_body.nil? || raw_body.strip.empty?

    begin
      parsed = JSON.parse(raw_body)
    rescue JSON::ParserError
      content_type :json
      halt 400, { error: 'Invalid JSON body' }.to_json
    end

    unless parsed.is_a?(Hash)
      content_type :json
      halt 400, { error: 'Invalid JSON body - expected an object' }.to_json
    end

    parsed.each do |key, value|
      params[key.to_s] = value unless params.key?(key.to_s)
    end
  end

  # Mobile band context is client-held state, not a server session: the client
  # stores the current band and sends band_id explicitly (query string or JSON
  # body). A band_id outside the user's membership halts with a JSON 403
  # instead of silently scoping queries to nothing. Without band_id, fall back
  # to the session band (cookie-based clients), then the user's last selected
  # band, then their first band — the same band POST /api/mobile/auth/token
  # reports as current_band.
  def current_band
    @mobile_current_band ||= begin
      return nil unless logged_in?

      if params[:band_id].present?
        band = current_user.bands.find_by(id: params[:band_id])

        unless band
          content_type :json
          halt 403, { error: 'Access denied to this band' }.to_json
        end

        band
      else
        fallback = super

        if fallback.nil? && current_user.last_selected_band && current_user.bands.include?(current_user.last_selected_band)
          fallback = current_user.last_selected_band
        end

        fallback || current_user.bands.first
      end
    end
  end

  # Shared success payload for the credential and OAuth token endpoints:
  # app JWTs plus the user/band context the client needs right after login.
  def mobile_login_payload(user, device_info)
    require_relative '../services/jwt_service'
    tokens = JwtService.generate_tokens(user, device_info)

    selected_band = nil
    if user.last_selected_band && user.bands.include?(user.last_selected_band)
      selected_band = user.last_selected_band
    elsif user.bands.any?
      selected_band = user.bands.first
    end

    {
      user: {
        id: user.id,
        username: user.username,
        email: user.email,
        oauth_provider: user.oauth_provider
      },
      bands: user.bands.map { |band|
        {
          id: band.id,
          name: band.name,
          role: user.user_bands.find_by(band: band)&.role || 'member'
        }
      },
      current_band: selected_band ? { id: selected_band.id, name: selected_band.name } : nil
    }.merge(tokens)
  end

  # ============================================================================
  # MOBILE JWT AUTHENTICATION API
  # ============================================================================

  # JWT-based login for mobile apps
  post '/api/mobile/auth/token' do
    content_type :json

    username = params[:username]
    password = params[:password]

    unless username.present? && password.present?
      status 400
      return { error: 'Username and password are required' }.to_json
    end

    client_ip = request.ip

    if (retry_secs = LoginAttempt.retry_after(username, client_ip))
      status 429
      response.headers['Retry-After'] = retry_secs.to_s
      return { success: false, error: 'Too many login attempts. Please try again later.' }.to_json
    end

    # Find user
    user = User.where('LOWER(username) = ?', username.downcase).first

    if user && user.authenticate(password)
      LoginAttempt.record!(username: username, ip_address: client_ip,
                           user_agent: request.user_agent, successful: true)

      # Prepare device info for JWT
      device_info = {
        device_type: params[:device_type] || 'mobile',
        device_id: params[:device_id]
      }.compact

      # Response data (shared with the OAuth token exchange endpoint)
      response_data = mobile_login_payload(user, device_info)

      {
        success: true,
        data: response_data
      }.to_json
    else
      LoginAttempt.record!(username: username, ip_address: client_ip,
                           user_agent: request.user_agent, successful: false)
      status 401
      { success: false, error: 'Invalid username or password' }.to_json
    end
  end

  # Exchange a provider ID token for app JWTs (Sign in with Apple / Google
  # native SDKs). The client sends the provider's ID token directly -- no
  # webview, no cookies -- and the server verifies it against the provider's
  # published JWKS (OauthService.verify_id_token). This is the only way in
  # for OAuth-only users: they have no password, so /auth/token can't
  # authenticate them.
  post '/api/mobile/auth/oauth' do
    content_type :json

    provider = params[:provider].to_s.downcase
    id_token = params[:id_token].to_s

    unless OauthService::ID_TOKEN_ISSUERS.key?(provider) && id_token.present?
      status 400
      return { success: false, error: 'provider must be google or apple, and id_token is required' }.to_json
    end

    client_ip = request.ip
    throttle_key = "oauth:#{provider}"

    if (retry_secs = LoginAttempt.retry_after(throttle_key, client_ip))
      status 429
      response.headers['Retry-After'] = retry_secs.to_s
      return { success: false, error: 'Too many login attempts. Please try again later.' }.to_json
    end

    user_info = OauthService.verify_id_token(provider, id_token)

    unless user_info
      LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                           user_agent: request.user_agent, successful: false)
      status 401
      return { success: false, error: 'Invalid or expired provider token' }.to_json
    end

    user = OauthService.find_existing_oauth_user(provider, user_info)

    if user.nil?
      # Verified provider identity with no linked account.
      link_candidate = OauthService.find_link_candidate_by_email(provider, user_info)

      if link_candidate
        # A password account exists for this (verified) email. Linking
        # requires confirming that password -- a web-flow step, so the
        # client is pointed there rather than linking silently here.
        status 409
        return { success: false, error: 'An account with this email already exists. Sign in on the web and link this sign-in provider from account settings, then try again.' }.to_json
      end

      if user_info['email'].present? && OauthService.find_user_by_email(user_info['email'])
        # Unverified email collision -- refuse rather than mint a second
        # account claiming the same address (same rule as the web callback).
        status 409
        return { success: false, error: "An account with this email already exists. Verify this email address with #{provider.capitalize} and try again." }.to_json
      end

      # Brand-new identity: registration stays gated by the account creation
      # code, exactly like web sign-up.
      begin
        user = OauthService.create_oauth_user_with_validation(
          provider, user_info, params[:account_creation_code]
        )
      rescue => e
        LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                             user_agent: request.user_agent, successful: false)
        status 403
        error = e.message.to_s.match?(/account creation code/i) ? e.message : 'Account creation failed'
        return { success: false, error: error }.to_json
      end
    end

    LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                         user_agent: request.user_agent, successful: true)

    device_info = {
      device_type: params[:device_type] || 'mobile',
      device_id: params[:device_id]
    }.compact

    {
      success: true,
      data: mobile_login_payload(user, device_info)
    }.to_json
  end

  # Email/password registration for native clients (issue #34) — the
  # credential twin of the OAuth signup path above. Mirrors the web's
  # /signup gate: registration requires the account creation code, which
  # the user types (BAND_HUDDLE_ACCT_CREATION_SECRET must never ship
  # inside the app binary). There is no username field on mobile: the
  # username is derived from the submitted name exactly the way the OAuth
  # flow derives it from the provider name
  # (OauthService.generate_unique_username), appending _N when the
  # normalized name collides. Account rules mirror the OAuth endpoint:
  # wrong/missing code -> 403, existing email -> 409 (case-insensitive
  # match, same as the User model's uniqueness check).
  #
  # Success returns the same token-pair shape as POST /auth/token.
  # Throttled per IP like login (the username throttle key is fixed to
  # 'signup': there is no account to key on yet, so failed code attempts
  # count globally — that key protects the shared secret from distributed
  # guessing). Validation failures (mismatched confirmation, short
  # password) are client errors and do not count toward the throttle.
  post '/api/mobile/auth/signup' do
    content_type :json

    client_ip = request.ip
    throttle_key = 'signup'

    if (retry_secs = LoginAttempt.retry_after(throttle_key, client_ip))
      status 429
      response.headers['Retry-After'] = retry_secs.to_s
      return { success: false, error: 'Too many signup attempts. Please try again later.' }.to_json
    end

    name = params[:name].to_s.strip
    email = params[:email].to_s.strip
    password = params[:password]
    code = params[:account_creation_code]

    if name.empty? || password.blank?
      status 400
      return { success: false, error: 'Name and password are required' }.to_json
    end

    # Account creation code gate (web /signup + OAuth signup parity).
    begin
      unless OauthService.validate_account_creation_code(code)
        LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                             user_agent: request.user_agent, successful: false)
        status 403
        return { success: false, error: 'Invalid account creation code. Please check your code and try again.' }.to_json
      end
    rescue => e
      LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                           user_agent: request.user_agent, successful: false)
      status 403
      return { success: false, error: e.message }.to_json
    end

    # An account already holding this email makes a new one impossible —
    # answer 409 up front instead of failing the uniqueness validation.
    if email.present? && OauthService.find_user_by_email(email)
      status 409
      return { success: false, error: 'An account with this email already exists' }.to_json
    end

    if password != params[:password_confirmation]
      status 422
      return { success: false, error: "Passwords don't match" }.to_json
    end

    user = User.new(
      username: OauthService.generate_unique_username(name),
      email: email.presence,
      password: password
    )

    if user.save
      LoginAttempt.record!(username: throttle_key, ip_address: client_ip,
                           user_agent: request.user_agent, successful: true)

      device_info = {
        device_type: params[:device_type] || 'mobile',
        device_id: params[:device_id]
      }.compact

      { success: true, data: mobile_login_payload(user, device_info) }.to_json
    else
      status 422
      { success: false, error: 'Validation failed', details: user.errors.full_messages }.to_json
    end
  end

  # Refresh JWT access token
  post '/api/mobile/auth/refresh' do
    content_type :json

    refresh_token = params[:refresh_token]

    unless refresh_token.present?
      status 400
      return { error: 'Refresh token is required' }.to_json
    end

    require_relative '../services/jwt_service'
    result = JwtService.refresh_access_token(refresh_token)

    if result
      {
        success: true,
        data: result
      }.to_json
    else
      status 401
      { success: false, error: 'Invalid or expired refresh token' }.to_json
    end
  end

  # Revoke JWT tokens (logout)
  post '/api/mobile/auth/revoke' do
    content_type :json

    if params[:revoke_all].to_s == 'true'
      # Revoke every session for the user (logout everywhere / lost device).
      # Requires a valid access token.
      require_api_auth
      require_relative '../services/jwt_service'
      JwtService.revoke_all_for_user(current_user)

      return { success: true, message: 'All refresh tokens revoked' }.to_json
    end

    refresh_token = params[:refresh_token]

    unless refresh_token.present?
      status 400
      return { error: 'refresh_token or revoke_all is required' }.to_json
    end

    # Revoke a single device's refresh token. Idempotent — always reports
    # success so we don't leak whether the token existed.
    require_relative '../services/jwt_service'
    JwtService.revoke_refresh_token(refresh_token)

    { success: true, message: 'Logout successful' }.to_json
  end

  # Validate current JWT token
  get '/api/mobile/auth/validate' do
    require_api_auth
    content_type :json

    {
      valid: true,
      user: {
        id: current_user.id,
        username: current_user.username,
        email: current_user.email,
        oauth_provider: current_user.oauth_provider
      },
      bands: current_user.bands.map { |band|
        {
          id: band.id,
          name: band.name,
          role: current_user.user_bands.find_by(band: band)&.role || 'member'
        }
      },
      current_band: current_band ? {
        id: current_band.id,
        name: current_band.name
      } : nil
    }.to_json
  end

  # ============================================================================
  # MOBILE PROFILE AND ACCOUNT API (issue #33)
  # ============================================================================
  # User-scoped endpoints: no band_id involvement anywhere in this section
  # (current_band is never consulted). Web parity:
  # lib/routes/authentication.rb (/profile, /profile/change_password,
  # /profile/public_profile_settings, /api/check_slug_availability,
  # /account/delete).

  get '/api/mobile/profile' do
    require_api_auth
    content_type :json

    { data: profile_data(current_user), meta: {} }.to_json
  end

  # Edit the profile fields the web form edits: display name + email. The
  # web form marks username read-only, so username is not accepted here
  # either (unlike the web route's params[:user] mass assignment). Full
  # replace like the mobile band PUT: absent fields are cleared.
  put '/api/mobile/profile' do
    require_api_auth
    content_type :json

    user = current_user

    if user.update(display_name: params[:display_name], email: params[:email])
      { success: true, data: profile_data(user) }.to_json
    else
      status 422
      { error: 'Validation failed', details: user.errors.full_messages }.to_json
    end
  end

  # { current_password, password, password_confirmation }. On success every
  # refresh token is revoked (JwtService.revoke_all_for_user — same as the
  # web route), so all devices, this one included, go back through login;
  # short-lived access tokens simply age out. OAuth-only users have no
  # password, so the current-password check fails for them, like the web.
  post '/api/mobile/profile/change_password' do
    require_api_auth
    content_type :json

    user = current_user

    unless params[:current_password].present? && params[:password].present?
      status 400
      return { error: 'current_password and password are required' }.to_json
    end

    unless user.authenticate(params[:current_password])
      status 422
      return { error: 'Current password is incorrect' }.to_json
    end

    if params[:password] != params[:password_confirmation]
      status 422
      return { error: "New passwords don't match" }.to_json
    end

    if user.update(password: params[:password])
      require_relative '../services/jwt_service'
      JwtService.revoke_all_for_user(user)

      { success: true, data: profile_data(user) }.to_json
    else
      status 422
      { error: 'Validation failed', details: user.errors.full_messages }.to_json
    end
  end

  # Public profile settings (web /profile/public_profile_settings parity):
  # { public_profile_enabled, slug? }. The enabled flag is checkbox parity
  # (JSON true/false, or 'true'/'1' from form clients). A blank or absent
  # slug keeps the current one — the web route only assigns a slug when
  # the field is submitted non-blank, so there is no way to clear a slug
  # here, same as the web.
  put '/api/mobile/profile/settings/public' do
    require_api_auth
    content_type :json

    user = current_user
    enabled = [true, 'true', '1'].include?(params[:public_profile_enabled])
    slug = params[:slug].to_s.strip

    begin
      if slug.empty?
        user.update!(public_profile_enabled: enabled)
      else
        unique_slug = user.ensure_slug_uniqueness(slug.downcase)

        if unique_slug.blank?
          status 422
          return { error: 'Invalid slug: must contain at least one letter or number' }.to_json
        end

        user.update!(public_profile_enabled: enabled, slug: unique_slug)
      end

      { success: true, data: profile_data(user.reload) }.to_json
    rescue ActiveRecord::RecordInvalid => e
      status 422
      { error: 'Validation failed', details: e.record.errors.full_messages }.to_json
    end
  end

  # Mirrors the web's GET /api/check_slug_availability: parameterize the
  # requested slug exactly like the save path does, then report whether
  # another user holds it (the caller's own slug counts as available).
  get '/api/mobile/profile/slug_availability' do
    require_api_auth
    content_type :json

    slug = params[:slug].to_s

    if slug.strip.empty?
      return { data: { available: false, message: 'Slug cannot be empty' }, meta: {} }.to_json
    end

    parameterized_slug = slug.strip.parameterize

    if parameterized_slug.empty?
      return { data: { available: false, message: 'Slug must contain at least one letter or number' }, meta: {} }.to_json
    end

    taken = User.where(slug: parameterized_slug).where.not(id: current_user.id).exists?

    if taken
      { data: { available: false, message: 'This URL is already taken' }, meta: {} }.to_json
    else
      { data: { available: true, message: 'This URL is available', slug: parameterized_slug }, meta: {} }.to_json
    end
  end

  # { password } for password users; OAuth users skip the password check,
  # like the web. Mirrors the web ownership handoff: owned bands with other
  # members are handed to a surviving owner (the first member is promoted
  # when no other owner remains), owned bands with no members are destroyed,
  # and memberships are removed. Two fixes over the web route: owner_id is
  # repointed to a surviving owner in every hand-off case (the web only
  # repoints on promotion, so its bands.owner_id foreign key blocks
  # deletion whenever a co-owner remains), and the user's refresh tokens
  # are deleted on the way out — revocation alone would leave rows whose
  # user_id foreign key makes user.destroy raise, so web users with mobile
  # logins currently cannot delete their account at all.
  delete '/api/mobile/account' do
    require_api_auth
    content_type :json

    user = current_user

    if user.password_user?
      unless user.authenticate(params[:password])
        status 422
        return { error: 'Incorrect password. Please try again.' }.to_json
      end
    end

    begin
      # Clear the band reference first: destroying an owned band would
      # otherwise trip the users.last_selected_band_id foreign key.
      user.update(last_selected_band_id: nil)

      user.user_bands.where(role: 'owner').each do |user_band|
        band = user_band.band
        other_members = band.users.where.not(id: user.id)

        if other_members.any?
          # Hand off to a surviving owner: promote the first member when no
          # other owner remains; when one does, repoint the legacy owner_id
          # column at them — the web route skips that repoint, so the
          # bands.owner_id foreign key makes user.destroy raise and co-owned
          # bands block web account deletion entirely.
          surviving_owners = band.owners.where.not(id: user.id)
          if surviving_owners.empty?
            first_member = other_members.first
            member_user_band = UserBand.find_by(band: band, user: first_member)
            if member_user_band
              member_user_band.update!(role: 'owner')
              band.update_column(:owner_id, first_member.id)
            end
          else
            band.update_column(:owner_id, surviving_owners.first.id)
          end
        else
          band.users.clear
          band.destroy
        end
      end

      user.user_bands.destroy_all

      RefreshToken.where(user_id: user.id).delete_all

      user.destroy

      { success: true, data: { id: user.id, deleted: true } }.to_json
    rescue => e
      status 500
      { error: 'Failed to delete account. Please try again or contact support.' }.to_json
    end
  end

  # ============================================================================
  # MOBILE GIGS API
  # ============================================================================

  # List gigs for current band with pagination
  get '/api/mobile/gigs' do
    require_api_auth
    content_type :json

    begin
      page = [(params[:page] || 1).to_i, 1].max
      per_page = [[(params[:per_page] || 20).to_i, 1].max, 50].min # Cap at 50 per page

      gigs_query = filter_by_current_band(Gig).includes(:venue, gig_songs: :song)

      # Filter by date range if provided
      if params[:start_date]
        gigs_query = gigs_query.where('performance_date >= ?', Date.parse(params[:start_date]))
      end

      if params[:end_date]
        gigs_query = gigs_query.where('performance_date <= ?', Date.parse(params[:end_date]))
      end

      # Order by performance date (upcoming gigs first)
      gigs_query = gigs_query.order(:performance_date, :start_time)

      # Apply pagination
      total_count = gigs_query.count
      gigs = gigs_query.limit(per_page).offset((page - 1) * per_page)

      gigs_data = gigs.map do |gig|
        {
          id: gig.id,
          name: gig.name,
          performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
          start_time: gig.start_time&.strftime('%H:%M'),
          end_time: gig.end_time&.strftime('%H:%M'),
          start_time_utc: gig.start_time&.utc&.iso8601,
          end_time_utc: gig.end_time&.utc&.iso8601,
          notes: gig.notes,
          venue: gig.venue ? {
            id: gig.venue.id,
            name: gig.venue.name,
            location: gig.venue.location,
            contact_name: gig.venue.contact_name,
            phone_number: gig.venue.phone_number
          } : nil,
          song_count: gig.songs.count,
          sets_count: gig.gig_songs.maximum(:set_number) || 0,
          estimated_duration: calculate_gig_duration(gig.songs),
          created_at: gig.created_at.iso8601,
          updated_at: gig.updated_at.iso8601
        }
      end

      {
        data: gigs_data,
        meta: {
          total_count: total_count,
          page: page,
          per_page: per_page,
          total_pages: (total_count.to_f / per_page).ceil,
          last_modified: gigs.maximum(:updated_at)&.iso8601
        }
      }.to_json

    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch gigs' }.to_json
    end
  end

  # Get detailed gig data
  get '/api/mobile/gigs/:id' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).includes(:venue, gig_songs: { song: :bands }).find(params[:id])

      # Organize songs by sets
      gig_songs_by_set = gig.gig_songs.includes(:song).order(:set_number, :position).group_by(&:set_number)

      sets_data = {}
      gig_songs_by_set.each do |set_number, gig_songs|
        sets_data[set_number] = {
          number: set_number,
          song_count: gig_songs.count,
          estimated_duration: calculate_gig_duration(gig_songs.map(&:song)),
          songs: gig_songs.map.with_index do |gig_song, index|
            song = gig_song.song
            {
              id: song.id,
              gig_song_id: gig_song.id,
              position: gig_song.position,
              title: song.title,
              artist: song.artist,
              key: song.key,
              original_key: song.original_key,
              duration: song.duration,
              tempo: song.tempo,
              notes: song.notes,
              lyrics: song.lyrics,
              url: song.url,
              year: song.year,
              album: song.album,
              genre: song.genre,
              has_transition: gig_song.has_transition,
              transition_type: gig_song.transition_type,
              transition_timing: gig_song.transition_timing,
              transition_notes: gig_song.transition_notes,
              updated_at: song.updated_at.iso8601
            }
          end
        }
      end

      gig_data = {
        id: gig.id,
        name: gig.name,
        notes: gig.notes,
        performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
        start_time: gig.start_time&.strftime('%H:%M'),
        end_time: gig.end_time&.strftime('%H:%M'),
        start_time_utc: gig.start_time&.utc&.iso8601,
        end_time_utc: gig.end_time&.utc&.iso8601,
        venue: gig.venue ? {
          id: gig.venue.id,
          name: gig.venue.name,
          location: gig.venue.location,
          contact_name: gig.venue.contact_name,
          phone_number: gig.venue.phone_number,
          website: gig.venue.website,
          notes: gig.venue.notes
        } : nil,
        sets: sets_data,
        total_songs: gig.songs.count,
        estimated_duration: calculate_gig_duration(gig.songs),
        created_at: gig.created_at.iso8601,
        updated_at: gig.updated_at.iso8601
      }

      {
        data: gig_data,
        meta: {
          last_modified: gig.updated_at.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch gig data' }.to_json
    end
  end

  # Create new gig
  post '/api/mobile/gigs' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      gig = current_band.gigs.build(
        name: params[:name],
        performance_date: params[:performance_date] ? Date.parse(params[:performance_date]) : nil,
        start_time: params[:start_time],
        end_time: params[:end_time],
        notes: params[:notes],
        venue_id: params[:venue_id]
      )

      if gig.save
        {
          success: true,
          data: {
            id: gig.id,
            name: gig.name,
            performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
            start_time: gig.start_time&.strftime('%H:%M'),
            end_time: gig.end_time&.strftime('%H:%M'),
            start_time_utc: gig.start_time&.utc&.iso8601,
            end_time_utc: gig.end_time&.utc&.iso8601,
            notes: gig.notes,
            created_at: gig.created_at.iso8601
          }
        }.to_json
      else
        status 422
        { error: 'Validation failed', details: gig.errors.full_messages }.to_json
      end

    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to create gig' }.to_json
    end
  end

  # Update gig
  put '/api/mobile/gigs/:id' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])

      update_params = {}
      update_params[:name] = params[:name] if params[:name]
      update_params[:performance_date] = Date.parse(params[:performance_date]) if params[:performance_date]
      update_params[:start_time] = params[:start_time] if params[:start_time]
      update_params[:end_time] = params[:end_time] if params[:end_time]
      update_params[:notes] = params[:notes] if params.key?(:notes)
      update_params[:venue_id] = params[:venue_id] if params.key?(:venue_id)

      if gig.update(update_params)
        {
          success: true,
          data: {
            id: gig.id,
            name: gig.name,
            performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
            start_time: gig.start_time&.strftime('%H:%M'),
            end_time: gig.end_time&.strftime('%H:%M'),
            start_time_utc: gig.start_time&.utc&.iso8601,
            end_time_utc: gig.end_time&.utc&.iso8601,
            notes: gig.notes,
            updated_at: gig.updated_at.iso8601
          }
        }.to_json
      else
        status 422
        { error: 'Validation failed', details: gig.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update gig' }.to_json
    end
  end

  # Delete gig
  delete '/api/mobile/gigs/:id' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])
      gig.destroy

      { success: true, message: 'Gig deleted successfully' }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to delete gig' }.to_json
    end
  end

  # ============================================================================
  # MOBILE SETLIST API (gig_songs management, issue #27)
  # ============================================================================

  # Setlist writes operate on a gig's gig_songs rows: add, remove, reorder,
  # transition flags, and copy-from. Every successful write touches the gig's
  # updated_at so /sync/delta picks the gig up, and every success response
  # carries the full updated setlist (setlist_data below) so the client
  # re-renders without a refetch. Rows are addressed by gig_song_id (returned
  # by GET /gigs/:id and these responses) except adds, which address songs.

  # Add a song to a set. set_number defaults to 1; position defaults to the
  # end of that set; an explicit position inserts and shifts later rows down.
  post '/api/mobile/gigs/:id/songs' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])

      unless params[:song_id].present?
        status 400
        return { error: 'song_id is required' }.to_json
      end

      song = filter_by_current_band(Song).find(params[:song_id])

      set_number = params[:set_number].present? ? params[:set_number].to_i : 1
      existing_count = gig.gig_songs.where(set_number: set_number).count
      position = params[:position].present? ? params[:position].to_i : existing_count + 1

      unless position.between?(1, existing_count + 1)
        status 422
        return { error: "position must be between 1 and #{existing_count + 1}" }.to_json
      end

      ActiveRecord::Base.transaction do
        if position <= existing_count
          # Open the slot by shifting later rows down. update_column skips
          # the model-level position uniqueness check (the DB index on
          # gig_id/set_number/position is not unique); descending order
          # keeps intermediate states collision-free anyway.
          gig.gig_songs.where(set_number: set_number)
              .where('position >= ?', position)
              .order(position: :desc)
              .each { |row| row.update_column(:position, row.position + 1) }
        end

        gig.gig_songs.create!(song: song, set_number: set_number, position: position)
        gig.touch
      end

      { success: true, data: setlist_data(gig) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig or song not found' }.to_json
    rescue ActiveRecord::RecordInvalid => e
      status 422
      { error: 'Validation failed', details: e.record.errors.full_messages }.to_json
    rescue => e
      status 500
      { error: 'Failed to add song to setlist' }.to_json
    end
  end

  # Remove one setlist row and compact positions within its set.
  delete '/api/mobile/gigs/:id/songs/:gig_song_id' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])
      gig_song = gig.gig_songs.find(params[:gig_song_id])

      ActiveRecord::Base.transaction do
        set_number = gig_song.set_number
        gig_song.destroy
        gig.gig_songs.where(set_number: set_number).order(:position).each_with_index do |row, index|
          next if row.position == index + 1
          row.update_column(:position, index + 1)
        end
        gig.touch
      end

      { success: true, data: setlist_data(gig) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig or setlist entry not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to remove song from setlist' }.to_json
    end
  end

  # Full-list replacement, mirroring the web update_songs semantics: the
  # items array IS the new setlist. Rows are addressed by gig_song_id and
  # recreated, so gig_song_ids change — the response carries the full
  # updated setlist so the client can replace its local ids. Positions run
  # 1..n in item order within each set (an explicit position field sorts
  # within the set). Transition flags carry over. All-or-nothing: a bad
  # item rolls the setlist back untouched.
  post '/api/mobile/gigs/:id/songs/reorder' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])
      items = params[:items]

      unless items.is_a?(Array)
        status 400
        return { error: 'items must be an array' }.to_json
      end

      existing_rows = gig.gig_songs.index_by(&:id)

      unless items.all? { |item| item.is_a?(Hash) && existing_rows[item['gig_song_id'].to_i] }
        status 422
        return { error: 'items must reference setlist entries in this gig' }.to_json
      end

      ActiveRecord::Base.transaction do
        gig.gig_songs.destroy_all

        items.group_by { |item| item['set_number'].to_i }.each do |set_number, set_items|
          ordered = set_items.each_with_index
                             .sort_by { |item, index| [item['position'].present? ? item['position'].to_i : index + 1, index] }
                             .map(&:first)

          ordered.each_with_index do |item, index|
            source = existing_rows[item['gig_song_id'].to_i]
            gig.gig_songs.create!(
              song_id: source.song_id,
              set_number: set_number,
              position: index + 1,
              has_transition: source.has_transition,
              transition_type: source.transition_type,
              transition_notes: source.transition_notes,
              transition_timing: source.transition_timing
            )
          end
        end

        gig.touch
      end

      { success: true, data: setlist_data(gig) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue ActiveRecord::RecordInvalid => e
      status 422
      { error: 'Validation failed', details: e.record.errors.full_messages }.to_json
    rescue => e
      status 500
      { error: 'Failed to reorder setlist' }.to_json
    end
  end

  # Set transition flags on one setlist row. has_transition is required;
  # transition_type / transition_notes / transition_timing are written when
  # their keys are present in the request (blank clears) and left untouched
  # when absent. Mirrors the web toggle rule (GigSong#can_have_transition?):
  # the last song in a set cannot carry a transition, so has_transition is
  # forced off for it regardless of what was requested.
  patch '/api/mobile/gigs/:id/songs/:gig_song_id/transition' do
    require_api_auth
    content_type :json

    begin
      gig = filter_by_current_band(Gig).find(params[:id])
      gig_song = gig.gig_songs.find(params[:gig_song_id])

      if params[:has_transition].to_s.strip.empty?
        status 400
        return { error: 'has_transition is required' }.to_json
      end

      has_transition = params[:has_transition] == true || params[:has_transition] == 'true'

      transition_attrs = { has_transition: has_transition }
      transition_attrs[:transition_type] = params[:transition_type].presence if params.key?(:transition_type)
      transition_attrs[:transition_notes] = params[:transition_notes].presence if params.key?(:transition_notes)
      if params.key?(:transition_timing)
        transition_attrs[:transition_timing] = params[:transition_timing].present? ? params[:transition_timing].to_i : nil
      end

      transition_attrs[:has_transition] = false if has_transition && !gig_song.can_have_transition?

      if gig_song.update(transition_attrs)
        gig.touch
        { success: true, data: setlist_data(gig) }.to_json
      else
        status 422
        { error: 'Validation failed', details: gig_song.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig or setlist entry not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update transition' }.to_json
    end
  end

  # Copy another gig's setlist onto this gig. Both gigs must belong to the
  # current band — the source lookup goes through filter_by_current_band,
  # so a cross-band source is a 404, not a leak. Mirrors the web
  # copy_to_gig: the target must have no songs yet, and transition flags
  # are not copied.
  post '/api/mobile/gigs/:id/setlist/copy_from' do
    require_api_auth
    content_type :json

    begin
      target_gig = filter_by_current_band(Gig).find(params[:id])

      unless params[:source_gig_id].present?
        status 400
        return { error: 'source_gig_id is required' }.to_json
      end

      source_gig = filter_by_current_band(Gig).find(params[:source_gig_id])

      if target_gig.id == source_gig.id
        status 422
        return { error: 'Cannot copy a setlist onto itself' }.to_json
      end

      if target_gig.gig_songs.exists?
        status 422
        return { error: 'Gig already has songs assigned' }.to_json
      end

      ActiveRecord::Base.transaction do
        source_gig.gig_songs.order(:set_number, :position).each do |source_gig_song|
          target_gig.gig_songs.create!(
            song_id: source_gig_song.song_id,
            set_number: source_gig_song.set_number,
            position: source_gig_song.position
          )
        end
        target_gig.touch
      end

      { success: true, data: setlist_data(target_gig) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to copy setlist' }.to_json
    end
  end

  # ============================================================================
  # GIG MODE API
  # ============================================================================

  # Gig Mode — the live-performance view. These four endpoints moved from the
  # session surface (issue #21): they previously lived in lib/routes/api.rb
  # behind require_login and read the band from the cookie session, so JWT
  # clients got empty data. They also referenced a nonexistent `songs_bands`
  # association (the association is `song_bands`; the table is songs_bands),
  # so any gig with songs 500'd. Both are fixed here.

  # Complete gig data for gig mode: sets, songs with per-band practice state,
  # transitions, and display helpers. Superset of GET /api/mobile/gigs/:id.
  get '/api/mobile/gigs/:id/gig_mode' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      gig = filter_by_current_band(Gig).includes(:venue, gig_songs: { song: :song_bands }).find(params[:id])

      gig_data = {
        id: gig.id,
        name: gig.name,
        notes: gig.notes,
        performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
        start_time: gig.start_time&.strftime('%H:%M'),
        end_time: gig.end_time&.strftime('%H:%M'),
        start_time_utc: gig.start_time&.utc&.iso8601,
        end_time_utc: gig.end_time&.utc&.iso8601,
        venue: gig.venue ? {
          id: gig.venue.id,
          name: gig.venue.name,
          location: gig.venue.location,
          contact_name: gig.venue.contact_name,
          phone_number: gig.venue.phone_number,
          website: gig.venue.website,
          notes: gig.venue.notes
        } : nil,
        sets: {},
        total_songs: gig.songs.count,
        estimated_duration: calculate_gig_duration(gig.songs),
        band: {
          id: current_band.id,
          name: current_band.name,
          member_count: current_band.users.count
        },
        cached_at: Time.current.iso8601,
        last_modified: [gig.updated_at, gig.songs.maximum(:updated_at)].compact.max.iso8601
      }

      # Organize songs by sets with complete data including practice states
      gig_songs_by_set = gig.gig_songs.includes(song: :song_bands).order(:set_number, :position).group_by(&:set_number)

      gig_songs_by_set.each do |set_number, gig_songs|
        gig_data[:sets][set_number] = {
          number: set_number,
          song_count: gig_songs.count,
          estimated_duration: calculate_gig_duration(gig_songs.map(&:song)),
          songs: gig_songs.map.with_index do |gig_song, index|
            song = gig_song.song

            # Practice state for the current band
            song_band = song.song_bands.find { |sb| sb.band_id == current_band.id }

            {
              id: song.id,
              gig_song_id: gig_song.id,
              position: gig_song.position,
              title: song.title,
              artist: song.artist,
              key: song.key,
              original_key: song.original_key,
              duration: song.duration,
              tempo: song.tempo,
              notes: song.notes,
              lyrics: song.lyrics,
              url: song.url,
              year: song.year,
              album: song.album,
              genre: song.genre,
              practice_state: song_band&.practice_state || false,
              practice_state_updated_at: song_band&.practice_state_updated_at&.iso8601,
              has_transition: gig_song.has_transition,
              transition_type: gig_song.transition_type,
              transition_timing: gig_song.transition_timing,
              transition_notes: gig_song.transition_notes,
              display_key: song.key || song.original_key,
              tempo_display: song.tempo ? "#{song.tempo} BPM" : nil,
              duration_seconds: parse_duration_to_seconds(song.duration),
              updated_at: song.updated_at.iso8601
            }
          end
        }
      end

      { data: gig_data }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch enhanced gig data' }.to_json
    end
  end

  # Toggle the practice state for a song in the current band
  post '/api/mobile/gigs/:gig_id/songs/:song_id/practice_state' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      gig = filter_by_current_band(Gig).find(params[:gig_id])
      song = filter_by_current_band(Song).find(params[:song_id])

      # Verify the song is in this gig
      unless gig.songs.include?(song)
        status 400
        return { error: 'Song is not in this gig' }.to_json
      end

      practice_state = params[:practice_state] == true || params[:practice_state] == 'true'

      # SongBand has no primary key (composite song_id + band_id), so instance
      # update!/reload are impossible — write via update_all, the model's own
      # pattern (SongBand#toggle_practice_state!). The response echoes the
      # values just written instead of refetching the keyless record.
      song_band = song.song_bands.find_by(band_id: current_band.id)
      if song_band
        updated_at = Time.current
        SongBand.where(song_id: song.id, band_id: current_band.id).update_all(
          practice_state: practice_state,
          practice_state_updated_at: updated_at
        )
      else
        # This shouldn't happen if the song is properly associated with the band
        status 400
        return { error: 'Song is not associated with current band' }.to_json
      end

      {
        success: true,
        data: {
          song_id: song.id,
          practice_state: practice_state,
          practice_state_updated_at: updated_at.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig or song not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update practice state' }.to_json
    end
  end

  # Real-time updates for band members during gig mode: practice-state changes
  # since a timestamp (polling). See docs/api-contracts-guidelines.md section 8.
  get '/api/mobile/gigs/:id/live_updates' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      gig = filter_by_current_band(Gig).includes(:songs).find(params[:id])
      since = params[:since] ? Time.parse(params[:since]) : 5.minutes.ago

      # Get recently updated practice states
      updated_songs = gig.songs.joins(:song_bands)
                           .where(songs_bands: { band_id: current_band.id })
                           .where('songs_bands.practice_state_updated_at > ?', since)

      updates = updated_songs.map do |song|
        song_band = song.song_bands.find { |sb| sb.band_id == current_band.id }
        {
          song_id: song.id,
          title: song.title,
          practice_state: song_band.practice_state,
          practice_state_updated_at: song_band.practice_state_updated_at.iso8601
        }
      end

      {
        data: {
          gig_id: gig.id,
          since: since.iso8601,
          updates: updates,
          generated_at: Time.current.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue ArgumentError
      status 400
      { error: 'Invalid timestamp format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch live updates' }.to_json
    end
  end

  # Current set position and navigation info for gig mode
  get '/api/mobile/gigs/:id/navigation' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      gig = filter_by_current_band(Gig).includes(gig_songs: :song).find(params[:id])

      # Organize sets for navigation
      sets_data = {}
      gig_songs_by_set = gig.gig_songs.order(:set_number, :position).group_by(&:set_number)

      total_songs = 0
      gig_songs_by_set.each do |set_number, gig_songs|
        sets_data[set_number] = {
          number: set_number,
          song_count: gig_songs.count,
          start_position: total_songs + 1,
          end_position: total_songs + gig_songs.count,
          songs: gig_songs.map { |gs|
            total_songs += 1
            {
              id: gs.song.id,
              gig_song_id: gs.id,
              position: gs.position,
              overall_position: total_songs,
              title: gs.song.title,
              artist: gs.song.artist,
              key: gs.song.key,
              duration: gs.song.duration,
              has_transition: gs.has_transition,
              transition_type: gs.transition_type
            }
          }
        }
      end

      navigation_data = {
        gig_id: gig.id,
        total_sets: sets_data.keys.count,
        total_songs: total_songs,
        sets: sets_data,
        generated_at: Time.current.iso8601
      }

      { data: navigation_data }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch navigation data' }.to_json
    end
  end

  # ============================================================================
  # MOBILE SONGS API
  # ============================================================================

  # List songs for current band with pagination and search
  get '/api/mobile/songs' do
    require_api_auth
    content_type :json

    begin
      page = [(params[:page] || 1).to_i, 1].max
      per_page = [[(params[:per_page] || 20).to_i, 1].max, 50].min

      songs_query = filter_by_current_band(Song)

      # Search functionality
      if params[:search] && !params[:search].empty?
        search_term = "%#{params[:search]}%"
        songs_query = songs_query.where(
          'LOWER(title) LIKE LOWER(?) OR LOWER(artist) LIKE LOWER(?)',
          search_term, search_term
        )
      end

      # Filter by key
      if params[:key] && !params[:key].empty?
        songs_query = songs_query.where(key: params[:key])
      end

      # Filter by genre
      if params[:genre] && !params[:genre].empty?
        songs_query = songs_query.where(genre: params[:genre])
      end

      # Exclude archived songs unless specifically requested
      unless params[:include_archived] == 'true'
        songs_query = songs_query.where(archived: false)
      end

      # Order by title
      songs_query = songs_query.order(:title)

      # Apply pagination
      total_count = songs_query.count
      songs = songs_query.limit(per_page).offset((page - 1) * per_page)

      songs_data = songs.map do |song|
        # Get practice state for current band
        songs_band = song.song_bands.find { |sb| sb.band_id == current_band&.id }

        {
          id: song.id,
          title: song.title,
          artist: song.artist,
          key: song.key,
          original_key: song.original_key,
          tempo: song.tempo,
          duration: song.duration,
          genre: song.genre,
          year: song.year,
          album: song.album,
          url: song.url,
          notes: song.notes,
          practice_state: songs_band&.practice_state || false,
          practice_state_updated_at: songs_band&.practice_state_updated_at&.iso8601,
          created_at: song.created_at.iso8601,
          updated_at: song.updated_at.iso8601
        }
      end

      {
        data: songs_data,
        meta: {
          total_count: total_count,
          page: page,
          per_page: per_page,
          total_pages: (total_count.to_f / per_page).ceil,
          last_modified: songs.maximum(:updated_at)&.iso8601
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to fetch songs' }.to_json
    end
  end

  # Full song library in one response — the offline cache's data source.
  # The paginated list omits lyrics (they live in the detail endpoint), so a
  # client pulling the whole library for offline use would otherwise need
  # one request per song. This returns every unarchived song in the current
  # band with the exact shape of GET /api/mobile/songs/:id, ordered by title
  # like the list endpoint. Defined before the :id route so Sinatra doesn't
  # match "library" as an id.
  get '/api/mobile/songs/library' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      songs = filter_by_current_band(Song).where(archived: false).includes(:song_bands).order(:title)

      songs_data = songs.map do |song|
        # Practice state for the current band (includes above avoids N+1)
        songs_band = song.song_bands.find { |sb| sb.band_id == current_band.id }

        {
          id: song.id,
          title: song.title,
          artist: song.artist,
          key: song.key,
          original_key: song.original_key,
          tempo: song.tempo,
          duration: song.duration,
          genre: song.genre,
          year: song.year,
          album: song.album,
          url: song.url,
          notes: song.notes,
          lyrics: song.lyrics,
          practice_state: songs_band&.practice_state || false,
          practice_state_updated_at: songs_band&.practice_state_updated_at&.iso8601,
          archived: song.archived,
          created_at: song.created_at.iso8601,
          updated_at: song.updated_at.iso8601
        }
      end

      {
        data: songs_data,
        meta: {
          total_count: songs_data.size,
          last_modified: songs.maximum(:updated_at)&.iso8601
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to fetch song library' }.to_json
    end
  end

  # Get detailed song data
  get '/api/mobile/songs/:id' do
    require_api_auth
    content_type :json

    begin
      song = filter_by_current_band(Song).find(params[:id])

      # Get practice state for current band
      songs_band = song.song_bands.find { |sb| sb.band_id == current_band&.id }

      song_data = {
        id: song.id,
        title: song.title,
        artist: song.artist,
        key: song.key,
        original_key: song.original_key,
        tempo: song.tempo,
        duration: song.duration,
        genre: song.genre,
        year: song.year,
        album: song.album,
        url: song.url,
        notes: song.notes,
        lyrics: song.lyrics,
        practice_state: songs_band&.practice_state || false,
        practice_state_updated_at: songs_band&.practice_state_updated_at&.iso8601,
        archived: song.archived,
        created_at: song.created_at.iso8601,
        updated_at: song.updated_at.iso8601
      }

      {
        data: song_data,
        meta: {
          last_modified: song.updated_at.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Song not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch song data' }.to_json
    end
  end

  # Create new song
  post '/api/mobile/songs' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      song = Song.new(
        title: params[:title],
        artist: params[:artist],
        key: params[:key],
        original_key: params[:original_key],
        tempo: params[:tempo]&.to_i,
        duration: params[:duration],
        genre: params[:genre],
        year: params[:year]&.to_i,
        album: params[:album],
        url: params[:url],
        notes: params[:notes],
        lyrics: params[:lyrics]
      )

      if song.save
        # Associate with current band
        song.bands << current_band

        {
          success: true,
          data: {
            id: song.id,
            title: song.title,
            artist: song.artist,
            key: song.key,
            created_at: song.created_at.iso8601
          }
        }.to_json
      else
        status 422
        { error: 'Validation failed', details: song.errors.full_messages }.to_json
      end

    rescue => e
      status 500
      { error: 'Failed to create song' }.to_json
    end
  end

  # Update song
  put '/api/mobile/songs/:id' do
    require_api_auth
    content_type :json

    begin
      song = filter_by_current_band(Song).find(params[:id])

      update_params = {}
      update_params[:title] = params[:title] if params[:title]
      update_params[:artist] = params[:artist] if params[:artist]
      update_params[:key] = params[:key] if params[:key]
      update_params[:original_key] = params[:original_key] if params.key?(:original_key)
      update_params[:tempo] = params[:tempo]&.to_i if params[:tempo]
      update_params[:duration] = params[:duration] if params.key?(:duration)
      update_params[:genre] = params[:genre] if params.key?(:genre)
      update_params[:year] = params[:year]&.to_i if params[:year]
      update_params[:album] = params[:album] if params.key?(:album)
      update_params[:url] = params[:url] if params.key?(:url)
      update_params[:notes] = params[:notes] if params.key?(:notes)
      update_params[:lyrics] = params[:lyrics] if params.key?(:lyrics)

      if song.update(update_params)
        {
          success: true,
          data: {
            id: song.id,
            title: song.title,
            artist: song.artist,
            key: song.key,
            updated_at: song.updated_at.iso8601
          }
        }.to_json
      else
        status 422
        { error: 'Validation failed', details: song.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Song not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update song' }.to_json
    end
  end

  # ============================================================================
  # MOBILE SONG RECOMMENDATION REVIEW API (issue #35)
  # ============================================================================
  # Fans submit recommendations on the public songs page (web-only by
  # design — device_id/ip rate-limited); these endpoints are the band-side
  # review queue. Web parity: lib/routes/song_recommendations.rb. Band
  # scoping goes through the client-held band context (current_band), the
  # same gate every other band-scoped mobile endpoint uses.

  # Review queue: band-scoped, newest first, paginated (§6); `pending` is
  # the default filter, like the web review page.
  get '/api/mobile/song_recommendations' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    status_filter = params[:status].presence || 'pending'
    unless %w[pending approved rejected].include?(status_filter)
      status 400
      return { error: 'status must be pending, approved, or rejected' }.to_json
    end

    begin
      page = [(params[:page] || 1).to_i, 1].max
      per_page = [[(params[:per_page] || 20).to_i, 1].max, 50].min

      recs = SongRecommendation.where(band: current_band, status: status_filter)
                               .order(created_at: :desc)
      total_count = recs.count
      entries = recs.limit(per_page).offset((page - 1) * per_page)

      {
        data: entries.map { |rec| song_recommendation_data(rec) },
        meta: {
          total_count: total_count,
          page: page,
          per_page: per_page,
          total_pages: (total_count.to_f / per_page).ceil,
          status: status_filter,
          last_modified: entries.maximum(:updated_at)&.iso8601
        }
      }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch song recommendations' }.to_json
    end
  end

  # Approve: promote a recommendation into the band's song list (web
  # parity — provenance notes, key 'C', duration '0:00'; the song is a
  # shared record linked through SongBand like every other song, so it
  # enters delta sync automatically: its updated_at is fresh). The
  # response carries the created song_id so the client can deep-link to
  # the new song for detail edits.
  #
  # Deliberate divergence from the web route: only pending recommendations
  # can be approved — the web route happily creates a second duplicate
  # song for an already-approved rec, which a double-tapped or retried
  # mobile request would trigger.
  post '/api/mobile/song_recommendations/:id/approve' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      rec = SongRecommendation.where(band: current_band).find(params[:id])

      unless rec.status == 'pending'
        status 422
        return { error: 'Recommendation has already been reviewed' }.to_json
      end

      song = nil
      SongRecommendation.transaction do
        song_notes = 'Recommended via public song list'
        song_notes += ": #{rec.notes}" if rec.notes.present?

        song = Song.create!(title: rec.title, artist: rec.artist, key: 'C', duration: '0:00', notes: song_notes)
        SongBand.find_or_create_by_song_and_band(song, current_band)
        rec.update!(status: 'approved')
      end

      { success: true,
        data: { recommendation: song_recommendation_data(rec.reload), song_id: song.id } }.to_json
    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Recommendation not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to approve recommendation' }.to_json
    end
  end

  # Reject: status update only (web parity) — no song is created.
  post '/api/mobile/song_recommendations/:id/reject' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      rec = SongRecommendation.where(band: current_band).find(params[:id])

      unless rec.status == 'pending'
        status 422
        return { error: 'Recommendation has already been reviewed' }.to_json
      end

      rec.update!(status: 'rejected')

      { success: true, data: { recommendation: song_recommendation_data(rec) } }.to_json
    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Recommendation not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to reject recommendation' }.to_json
    end
  end

  # ============================================================================
  # MOBILE VENUES API
  # ============================================================================

  # List venues for current band
  get '/api/mobile/venues' do
    require_api_auth
    content_type :json

    begin
      venues = filter_by_current_band(Venue).where(archived: false).order(:name)

      venues_data = venues.map { |venue| venue_data(venue) }

      {
        data: venues_data,
        meta: {
          total_count: venues.count,
          last_modified: venues.maximum(:updated_at)&.iso8601
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to fetch venues' }.to_json
    end
  end

  # Get detailed venue data
  get '/api/mobile/venues/:id' do
    require_api_auth
    content_type :json

    begin
      venue = filter_by_current_band(Venue).find(params[:id])

      {
        data: venue_data(venue),
        meta: {
          last_modified: venue.updated_at.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Venue not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch venue data' }.to_json
    end
  end

  # ============================================================================
  # MOBILE VENUE WRITE API (issue #28)
  # ============================================================================

  # Writes mirror lib/routes/venues.rb: name/location/contact_name/phone_number
  # are required, website/map_url/notes optional. Archive/unarchive/destroy
  # fire and clear delta-sync tombstones through the model hooks that shipped
  # with #17 — no route-level tombstone code here. Every write response
  # carries the full venue payload (venue_data helper) including `archived`,
  # so the client updates its cache without a refetch; venue writes also bump
  # updated_at, which /sync/delta picks up.

  # Create venue in the current band
  post '/api/mobile/venues' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      venue = current_band.venues.build(
        name: params[:name],
        location: params[:location],
        contact_name: params[:contact_name],
        phone_number: params[:phone_number],
        website: params[:website],
        map_url: params[:map_url],
        notes: params[:notes]
      )

      if venue.save
        { success: true, data: venue_data(venue) }.to_json
      else
        status 422
        { error: 'Validation failed', details: venue.errors.full_messages }.to_json
      end

    rescue => e
      status 500
      { error: 'Failed to create venue' }.to_json
    end
  end

  # Update venue. Partial update: fields whose keys are present are written
  # (blank clears an optional field, and 422s a required one), absent fields
  # are left untouched.
  put '/api/mobile/venues/:id' do
    require_api_auth
    content_type :json

    begin
      venue = filter_by_current_band(Venue).find(params[:id])

      update_params = {}
      %i[name location contact_name phone_number website map_url notes].each do |field|
        update_params[field] = params[field] if params.key?(field)
      end

      if venue.update(update_params)
        { success: true, data: venue_data(venue) }.to_json
      else
        status 422
        { error: 'Validation failed', details: venue.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Venue not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update venue' }.to_json
    end
  end

  # Archive venue (soft delete). The model hook records the sync tombstone;
  # updated_at bumps so /sync/delta reports the change.
  post '/api/mobile/venues/:id/archive' do
    require_api_auth
    content_type :json

    begin
      venue = filter_by_current_band(Venue).find(params[:id])
      venue.archive!

      { success: true, data: venue_data(venue) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Venue not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to archive venue' }.to_json
    end
  end

  # Unarchive venue. The model hook clears the sync tombstone, so the venue
  # re-enters the delta feed as a normal update.
  post '/api/mobile/venues/:id/unarchive' do
    require_api_auth
    content_type :json

    begin
      venue = filter_by_current_band(Venue).find(params[:id])
      venue.unarchive!

      { success: true, data: venue_data(venue) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Venue not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to unarchive venue' }.to_json
    end
  end

  # Hard delete venue. The model hook records the sync tombstone. Venues with
  # gigs are protected by the gigs_venues_fk foreign key — the web surface
  # lets that bubble up as a 500, but a native client gets a clean 422 and
  # the archive alternative.
  delete '/api/mobile/venues/:id' do
    require_api_auth
    content_type :json

    begin
      venue = filter_by_current_band(Venue).find(params[:id])
      venue.destroy

      { success: true, data: { id: venue.id, deleted: true } }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Venue not found' }.to_json
    rescue ActiveRecord::InvalidForeignKey
      status 422
      { error: 'Cannot delete a venue that has gigs associated with it. Archive it instead.' }.to_json
    rescue => e
      status 500
      { error: 'Failed to delete venue' }.to_json
    end
  end

  # ============================================================================
  # MOBILE PRACTICES API (issue #29)
  # ============================================================================

  # Web parity: lib/routes/practices.rb. Practices belong to one band;
  # RSVPs are self-reported (organizer bulk-editing of other members'
  # responses stays web-only, deferred in #19).

  # Shared payload for a practice. List, detail, and write responses use the
  # same base shape so the client caches one representation (venues/setlists
  # follow the same rule). Detail adds the date list, per-member availability
  # rows, and per-date summary counts.
  def practice_data(practice, detail: false)
    base = {
      id: practice.id,
      title: practice.title,
      description: practice.description,
      start_date: practice.start_date.strftime('%Y-%m-%d'),
      end_date: practice.end_date.strftime('%Y-%m-%d'),
      start_time_utc: practice.start_time&.utc&.iso8601,
      end_time_utc: practice.end_time&.utc&.iso8601,
      duration_minutes: practice.duration,
      status: practice.status,
      created_by: practice.created_by_user ? {
        id: practice.created_by_user.id,
        username: practice.created_by_user.username
      } : nil,
      response_count: practice.response_count,
      total_members: practice.total_band_members,
      all_members_responded: practice.all_members_responded?,
      best_practice_date: practice.best_practice_date&.strftime('%Y-%m-%d'),
      created_at: practice.created_at.iso8601,
      updated_at: practice.updated_at.iso8601
    }
    return base unless detail

    availabilities = practice.practice_availabilities.includes(:user).order(:specific_date, :user_id)

    per_date = {}
    practice.practice_dates.each do |date|
      rows = availabilities.select { |a| a.specific_date == date }
      per_date[date.strftime('%Y-%m-%d')] = {
        available: rows.count { |a| a.availability == 'available' },
        maybe: rows.count { |a| a.availability == 'maybe' },
        not_available: rows.count { |a| a.availability == 'not_available' },
        no_response: practice.total_band_members - rows.length
      }
    end

    base.merge(
      practice_dates: practice.practice_dates.map { |d| d.strftime('%Y-%m-%d') },
      availabilities: availabilities.map { |a|
        {
          user_id: a.user_id,
          username: a.user&.username,
          date: a.specific_date.strftime('%Y-%m-%d'),
          availability: a.availability,
          notes: a.notes,
          updated_at: a.updated_at.iso8601
        }
      },
      availability_per_date: per_date
    )
  end

  # Only the practice creator or a band owner may edit, finalize, reopen, or
  # delete a practice (web parity).
  def practice_manager?(practice)
    practice.created_by_user_id == current_user.id || current_band.owned_by?(current_user)
  end

  # Parse + validate the write params shared by POST /practices and
  # PUT /practices/:id. Halts with a 400 on malformed input; the model's own
  # validations (end >= start, no overlaps, duration > 0) surface as 422s
  # from the caller.
  def practice_attrs_or_halt!
    unless params[:start_date].present? && params[:end_date].present?
      halt 400, { error: 'start_date and end_date are required' }.to_json
    end

    begin
      start_date = Date.parse(params[:start_date])
      end_date = Date.parse(params[:end_date])
    rescue Date::Error
      halt 400, { error: 'Invalid date format' }.to_json
    end

    start_time = nil
    if params[:start_time].present?
      begin
        start_time = Time.parse(params[:start_time]).utc
      rescue ArgumentError
        halt 400, { error: 'Invalid start time format' }.to_json
      end
    end

    {
      start_date: start_date,
      end_date: end_date,
      title: params[:title],
      description: params[:description],
      start_time: start_time,
      duration: params[:duration].present? ? params[:duration].to_i : nil
    }
  end

  # List practices. scope=upcoming (default) returns end_date >= today,
  # scope=past returns ended practices; both ascending by start_date.
  get '/api/mobile/practices' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      scope = params[:scope].presence || 'upcoming'
      unless %w[upcoming past].include?(scope)
        status 400
        return { error: 'Invalid scope' }.to_json
      end

      page = [(params[:page] || 1).to_i, 1].max
      per_page = [[(params[:per_page] || 20).to_i, 1].max, 50].min

      today = Date.current
      practices_query = filter_by_current_band(Practice).includes(:created_by_user)

      if scope == 'upcoming'
        practices_query = practices_query.where('end_date >= ?', today).order(:start_date)
      else
        practices_query = practices_query.where('end_date < ?', today).order(:start_date)
      end

      total_count = practices_query.count
      # last_modified reflects the whole scope, not just the page
      last_modified = practices_query.maximum(:updated_at)&.iso8601
      practices = practices_query.limit(per_page).offset((page - 1) * per_page)

      {
        data: practices.map { |practice| practice_data(practice) },
        meta: {
          total_count: total_count,
          page: page,
          per_page: per_page,
          total_pages: (total_count.to_f / per_page).ceil,
          last_modified: last_modified
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to fetch practices' }.to_json
    end
  end

  # Practice detail with the date list, every member's RSVPs, and per-date
  # summary counts. The client derives its own responses by user_id.
  get '/api/mobile/practices/:id' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      {
        data: practice_data(practice, detail: true),
        meta: { last_modified: practice.updated_at.iso8601 }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch practice' }.to_json
    end
  end

  # Create a practice. Dates are YYYY-MM-DD; start_time is parsed to UTC the
  # same way the web form does it.
  post '/api/mobile/practices' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      attrs = practice_attrs_or_halt!

      practice = current_band.practices.build(attrs.merge(created_by_user: current_user))

      if practice.save
        { success: true, data: practice_data(practice, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: practice.errors.full_messages }.to_json
      end

    rescue => e
      status 500
      { error: 'Failed to create practice' }.to_json
    end
  end

  # Update a practice (creator or band owner). Full replace, like the web
  # form: absent optional fields are cleared.
  put '/api/mobile/practices/:id' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      unless practice_manager?(practice)
        status 403
        return { error: 'Only the practice creator or a band owner can edit this practice' }.to_json
      end

      attrs = practice_attrs_or_halt!
      dates_changed = practice.start_date != attrs[:start_date] || practice.end_date != attrs[:end_date]

      practice.assign_attributes(attrs)

      if practice.save
        # Web parity: moving the date range invalidates collected RSVPs.
        practice.practice_availabilities.destroy_all if dates_changed

        { success: true, data: practice_data(practice, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: practice.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update practice' }.to_json
    end
  end

  # Hard delete a practice (creator or band owner). The model hook records
  # the sync tombstone.
  delete '/api/mobile/practices/:id' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      unless practice_manager?(practice)
        status 403
        return { error: 'Only the practice creator or a band owner can delete this practice' }.to_json
      end

      practice.destroy

      { success: true, data: { id: practice.id, deleted: true } }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to delete practice' }.to_json
    end
  end

  # Self-report availability (web POST /practices/:id/availability parity).
  # dates is an array of { date:, availability:, notes? } entries and
  # REPLACES the current user's existing RSVPs for the practice — send an
  # empty array to clear them. Other members' responses are never touched.
  post '/api/mobile/practices/:id/availability' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      entries = params[:dates]
      unless entries.is_a?(Array)
        status 400
        return { error: 'dates must be an array' }.to_json
      end

      # Validate the whole batch before touching stored rows so a bad entry
      # never wipes the user's existing RSVPs mid-flight.
      parsed_entries = []
      errors = []

      entries.each_with_index do |entry, index|
        unless entry.is_a?(Hash)
          errors << "dates[#{index}]: must be an object"
          next
        end

        date = begin
          Date.parse(entry['date'].to_s)
        rescue Date::Error, ArgumentError
          nil
        end

        if date.nil?
          errors << "dates[#{index}]: invalid date"
        elsif !practice.practice_dates.include?(date)
          errors << "dates[#{index}]: #{entry['date']} is outside the practice period"
        elsif %w[available maybe not_available].exclude?(entry['availability'].to_s)
          errors << "dates[#{index}]: availability must be one of: available, maybe, not_available"
        elsif parsed_entries.any? { |pe| pe[:specific_date] == date }
          errors << "dates[#{index}]: duplicate date #{entry['date']}"
        else
          parsed_entries << {
            specific_date: date,
            availability: entry['availability'].to_s,
            notes: entry['notes'].presence
          }
        end
      end

      if errors.any?
        status 422
        return { error: 'Validation failed', details: errors }.to_json
      end

      ActiveRecord::Base.transaction do
        practice.practice_availabilities.where(user: current_user).destroy_all
        parsed_entries.each do |parsed|
          practice.practice_availabilities.create!(parsed.merge(user: current_user))
        end
      end

      practice.reload

      {
        success: true,
        data: {
          availabilities: practice.practice_availabilities.where(user: current_user).order(:specific_date).map { |a|
            {
              date: a.specific_date.strftime('%Y-%m-%d'),
              availability: a.availability,
              notes: a.notes,
              updated_at: a.updated_at.iso8601
            }
          },
          response_count: practice.response_count,
          total_members: practice.total_band_members,
          practice_updated_at: practice.updated_at.iso8601
        }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to save availability' }.to_json
    end
  end

  # Finalize a practice (creator or band owner). Idempotent; the response
  # carries best_practice_date computed from the collected RSVPs.
  post '/api/mobile/practices/:id/finalize' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      unless practice_manager?(practice)
        status 403
        return { error: 'Only the practice creator or a band owner can finalize this practice' }.to_json
      end

      practice.update!(status: 'finalized')

      { success: true, data: practice_data(practice, detail: true) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to finalize practice' }.to_json
    end
  end

  # Reopen a finalized practice (creator or band owner).
  post '/api/mobile/practices/:id/reopen' do
    require_api_auth
    content_type :json

    begin
      practice = filter_by_current_band(Practice).find(params[:id])

      unless practice_manager?(practice)
        status 403
        return { error: 'Only the practice creator or a band owner can reopen this practice' }.to_json
      end

      practice.update!(status: 'active')

      { success: true, data: practice_data(practice, detail: true) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Practice not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to reopen practice' }.to_json
    end
  end

  # ============================================================================
  # MOBILE SYNC API
  # ============================================================================

  # Get data modification timestamps for sync
  get '/api/mobile/sync/manifest' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      manifest = {
        band_id: current_band.id,
        last_modified: {
          gigs: filter_by_current_band(Gig).maximum(:updated_at)&.iso8601,
          songs: filter_by_current_band(Song).maximum(:updated_at)&.iso8601,
          venues: filter_by_current_band(Venue).maximum(:updated_at)&.iso8601,
          practices: filter_by_current_band(Practice).maximum(:updated_at)&.iso8601,
          band: current_band.updated_at.iso8601
        },
        counts: {
          gigs: filter_by_current_band(Gig).count,
          songs: filter_by_current_band(Song).active.count,
          venues: filter_by_current_band(Venue).active.count,
          practices: filter_by_current_band(Practice).count,
          pending_deletions: SyncDeletion.pending_count(current_band)
        },
        generated_at: Time.current.iso8601
      }

      { data: manifest }.to_json

    rescue => e
      status 500
      { error: 'Failed to generate sync manifest' }.to_json
    end
  end

  # Get changes since timestamp for delta sync
  get '/api/mobile/sync/delta' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      since = params[:since] ? Time.parse(params[:since]) : 24.hours.ago

      # Clients polling less often than the tombstone retention window may
      # have missed tombstones that were already pruned; they must resync
      # from scratch instead of applying this delta.
      full_sync_required = since < SyncDeletion.retention_floor

      # Each changes section is capped (issue #38). A section hitting its
      # cap means the response is truncated: records past the cap would
      # strand forever once the client advances its anchor to generated_at,
      # because their updated_at is older than every future anchor. Flag
      # truncation and fold it into full_sync_required so clients take the
      # existing purge + resync recovery path instead of silently applying
      # a partial delta. Detection uses the cap + 1 trick: fetch one row
      # past the cap, then slice the overflow back off.
      gig_cap = 100
      song_cap = 100
      venue_cap = 50
      practice_cap = 100

      # Get updated gigs
      updated_gigs = filter_by_current_band(Gig).where('updated_at > ?', since)
                                                 .includes(:venue, gig_songs: :song)
                                                 .limit(gig_cap + 1).to_a
      truncated_gigs = updated_gigs.size > gig_cap
      updated_gigs = updated_gigs.first(gig_cap)

      # Get updated songs. Archived songs are dead to the band — they arrive
      # via the deletions feed, never as updates.
      updated_songs = filter_by_current_band(Song).active.where('songs.updated_at > ?', since)
                                                  .limit(song_cap + 1).to_a
      truncated_songs = updated_songs.size > song_cap
      updated_songs = updated_songs.first(song_cap)

      # Get updated venues
      updated_venues = filter_by_current_band(Venue).active.where('venues.updated_at > ?', since)
                                                    .limit(venue_cap + 1).to_a
      truncated_venues = updated_venues.size > venue_cap
      updated_venues = updated_venues.first(venue_cap)

      # Get updated practices. RSVP writes bump the practice's updated_at
      # (PracticeAvailability belongs_to :practice, touch: true) so
      # availability changes ride the same feed.
      updated_practices = filter_by_current_band(Practice).where('updated_at > ?', since)
                                                          .limit(practice_cap + 1).to_a
      truncated_practices = updated_practices.size > practice_cap
      updated_practices = updated_practices.first(practice_cap)

      truncated = truncated_gigs || truncated_songs || truncated_venues || truncated_practices
      full_sync_required ||= truncated

      # Tombstones: records the client should purge. Clients apply changes
      # first, then deletions — if a resource appears in both, the deletion
      # wins (docs/api-contracts-guidelines.md section 7).
      deletions = SyncDeletion.for_band_since(current_band, since).map do |tombstone|
        {
          resource_type: tombstone.resource_type,
          resource_id: tombstone.resource_id,
          deleted_at: tombstone.deleted_at.iso8601
        }
      end

      delta_data = {
        since: since.iso8601,
        generated_at: Time.current.iso8601,
        full_sync_required: full_sync_required,
        truncated: truncated,
        changes: {
          gigs: updated_gigs.map { |gig|
            {
              id: gig.id,
              name: gig.name,
              performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
              start_time_utc: gig.start_time&.utc&.iso8601,
              end_time_utc: gig.end_time&.utc&.iso8601,
              updated_at: gig.updated_at.iso8601,
              # Include minimal data for sync
              action: 'update'
            }
          },
          songs: updated_songs.map { |song|
            {
              id: song.id,
              title: song.title,
              artist: song.artist,
              updated_at: song.updated_at.iso8601,
              action: 'update'
            }
          },
          venues: updated_venues.map { |venue|
            {
              id: venue.id,
              name: venue.name,
              updated_at: venue.updated_at.iso8601,
              action: 'update'
            }
          },
          practices: updated_practices.map { |practice|
            {
              id: practice.id,
              title: practice.title,
              start_date: practice.start_date.strftime('%Y-%m-%d'),
              end_date: practice.end_date.strftime('%Y-%m-%d'),
              status: practice.status,
              updated_at: practice.updated_at.iso8601,
              action: 'update'
            }
          }
        },
        deletions: deletions
      }

      { data: delta_data }.to_json

    rescue ArgumentError
      status 400
      { error: 'Invalid timestamp format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to generate delta sync' }.to_json
    end
  end

  # ============================================================================
  # MOBILE CALENDAR AND BLACKOUT DATES API (issue #30)
  # ============================================================================
  # Web parity: lib/routes/calendar.rb. Blackout dates are USER-scoped, not
  # band-scoped: the CRUD endpoints below never filter by band_id, and the
  # calendar feed exposes the current band members' blackout dates read-only
  # so iOS can render the same merged view the web calendar does.

  # Merged calendar feed for a date window. start/end are YYYY-MM-DD and
  # default to the current month; the window is capped at 62 days. Sections:
  #   current_band_gigs     — gigs of the client-held band (band-scoped read)
  #   other_band_gigs       — the user's own gigs with their other bands
  #   band_huddle_conflicts — gigs of bands the user is NOT in, but other
  #                           current-band members are (bands already covered
  #                           by other_band_gigs are excluded, web parity)
  #   blackout_dates        — every current-band member's blackouts in the
  #                           window, tagged with the owning user
  #   best_practice_dates   — active/finalized practices across the user's
  #                           bands whose best date falls in the window
  get '/api/mobile/calendar' do
    require_api_auth
    content_type :json

    unless current_band
      status 400
      return { error: 'No band selected' }.to_json
    end

    begin
      if params[:start].present? || params[:end].present?
        unless params[:start].present? && params[:end].present?
          status 400
          return { error: 'start and end are both required' }.to_json
        end

        begin
          start_date = Date.parse(params[:start].to_s.strip)
          end_date = Date.parse(params[:end].to_s.strip)
        rescue Date::Error
          status 400
          return { error: 'Invalid date format' }.to_json
        end
      else
        start_date = Date.current.beginning_of_month
        end_date = Date.current.end_of_month
      end

      if end_date < start_date
        status 400
        return { error: 'end must be on or after start' }.to_json
      end

      if (end_date - start_date).to_i > 62
        status 400
        return { error: 'Date range too large (max 62 days)' }.to_json
      end

      user_band_ids = current_user.bands.pluck(:id)

      current_band_gigs = filter_by_current_band(Gig)
        .where(performance_date: start_date..end_date)
        .includes(:venue)
        .order(:performance_date, :start_time)

      other_band_gigs = Gig.joins(:band)
        .where(bands: { id: user_band_ids })
        .where(performance_date: start_date..end_date)
        .where.not(band_id: current_band.id)
        .includes(:band, :venue)
        .order(:performance_date, :start_time)

      # Other current-band members' bands (minus the current band)...
      band_huddle_ids = current_band.users.where.not(id: current_user.id).pluck(:id)
      band_huddle_band_ids = UserBand.where(user_id: band_huddle_ids)
                                     .where.not(band_id: current_band.id)
                                     .pluck(:band_id)
      # ...minus bands whose gigs the feed already lists under other_band_gigs
      conflict_band_ids = band_huddle_band_ids - other_band_gigs.map(&:band_id).uniq

      band_huddle_conflicts = if conflict_band_ids.any?
        Gig.joins(:band)
          .where(bands: { id: conflict_band_ids })
          .where(performance_date: start_date..end_date)
          .includes(:band)
          .order(:performance_date, :start_time)
      else
        []
      end

      blackout_dates = BlackoutDate.where(user_id: current_band.users.pluck(:id))
        .where(blackout_date: start_date..end_date)
        .includes(:user)
        .order(:blackout_date)

      best_practice_dates = []
      current_user.bands.includes(:practices).each do |band|
        band.practices.where(status: %w[active finalized]).each do |practice|
          best_date = practice.best_practice_date
          next unless best_date && best_date >= start_date && best_date <= end_date

          best_practice_dates << {
            date: best_date.strftime('%Y-%m-%d'),
            band: { id: band.id, name: band.name },
            practice: { id: practice.id, title: practice.title, status: practice.status }
          }
        end
      end

      {
        data: {
          start: start_date.strftime('%Y-%m-%d'),
          end: end_date.strftime('%Y-%m-%d'),
          current_band_gigs: current_band_gigs.map { |gig| calendar_gig_entry(gig, include_venue: true) },
          other_band_gigs: other_band_gigs.map { |gig| calendar_gig_entry(gig, include_band: true) },
          band_huddle_conflicts: band_huddle_conflicts.map { |gig| calendar_gig_entry(gig, include_band: true) },
          blackout_dates: blackout_dates.map { |blackout|
            {
              id: blackout.id,
              date: blackout.blackout_date.strftime('%Y-%m-%d'),
              reason: blackout.reason,
              user: { id: blackout.user_id, username: blackout.user&.username }
            }
          },
          best_practice_dates: best_practice_dates
        },
        meta: {
          band_id: current_band.id,
          generated_at: Time.current.utc.iso8601
        }
      }.to_json

    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch calendar' }.to_json
    end
  end

  # The current user's blackout dates (user-scoped — no band_id filtering).
  # start/end are optional YYYY-MM-DD filters; without them every blackout
  # the user has is returned (the model forbids past dates, so the set is
  # naturally bounded). Unpaginated: user-scoped and small by construction.
  get '/api/mobile/blackout_dates' do
    require_api_auth
    content_type :json

    begin
      scope = current_user.blackout_dates.order(:blackout_date)

      if params[:start].present?
        scope = scope.where('blackout_date >= ?', Date.parse(params[:start].to_s.strip))
      end

      if params[:end].present?
        scope = scope.where('blackout_date <= ?', Date.parse(params[:end].to_s.strip))
      end

      blackouts = scope.to_a

      {
        data: blackouts.map { |blackout| blackout_data(blackout) },
        meta: {
          total_count: blackouts.size,
          last_modified: blackouts.map(&:updated_at).max&.iso8601
        }
      }.to_json

    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch blackout dates' }.to_json
    end
  end

  # Create one blackout date for the current user. Body: { date:, reason? }.
  # Duplicates and past dates are 422s (validation semantics, matching the
  # practice endpoints), not 400s — the shape is fine, the value is not.
  post '/api/mobile/blackout_dates' do
    require_api_auth
    content_type :json

    begin
      unless params[:date].present?
        status 400
        return { error: 'date is required' }.to_json
      end

      begin
        date = Date.parse(params[:date].to_s.strip)
      rescue Date::Error
        status 400
        return { error: 'Invalid date format' }.to_json
      end

      if current_user.blackout_dates.exists?(blackout_date: date)
        status 422
        return { error: 'Validation failed', details: ['Blackout date already exists'] }.to_json
      end

      blackout = current_user.blackout_dates.build(
        blackout_date: date,
        reason: params[:reason].presence
      )

      if blackout.save
        { success: true, data: blackout_data(blackout) }.to_json
      else
        status 422
        { error: 'Validation failed', details: blackout.errors.full_messages }.to_json
      end

    rescue => e
      status 500
      { error: 'Failed to create blackout date' }.to_json
    end
  end

  # Bulk-create the user's blackout dates across an inclusive date range.
  # Body: { start_date:, end_date:, reason? }. Existing and past dates are
  # skipped and counted, not treated as errors — the call is idempotent
  # (web parity: the web bulk create also skips what is already there).
  # Capped at 366 days per call so a fat-fingered year range cannot insert
  # unbounded rows.
  post '/api/mobile/blackout_dates/bulk' do
    require_api_auth
    content_type :json

    begin
      unless params[:start_date].present? && params[:end_date].present?
        status 400
        return { error: 'start_date and end_date are required' }.to_json
      end

      begin
        start_date = Date.parse(params[:start_date].to_s.strip)
        end_date = Date.parse(params[:end_date].to_s.strip)
      rescue Date::Error
        status 400
        return { error: 'Invalid date format' }.to_json
      end

      if end_date < start_date
        status 400
        return { error: 'end_date must be on or after start_date' }.to_json
      end

      if (end_date - start_date).to_i > 365
        status 400
        return { error: 'Date range too large (max 366 days)' }.to_json
      end

      existing_dates = current_user.blackout_dates
        .where(blackout_date: start_date..end_date)
        .pluck(:blackout_date)

      today = Date.current
      created = []
      skipped_existing = 0
      skipped_past = 0

      (start_date..end_date).each do |date|
        if existing_dates.include?(date)
          skipped_existing += 1
        elsif date < today
          skipped_past += 1
        else
          begin
            blackout = current_user.blackout_dates.create(
              blackout_date: date,
              reason: params[:reason].presence
            )
            created << blackout if blackout.persisted?
          rescue ActiveRecord::RecordNotUnique
            # Lost a race with a concurrent create — treat as already there.
            skipped_existing += 1
          end
        end
      end

      {
        success: true,
        data: {
          created_count: created.size,
          skipped_existing: skipped_existing,
          skipped_past: skipped_past,
          blackout_dates: created.map { |blackout| blackout_data(blackout) }
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to create blackout dates' }.to_json
    end
  end

  # Bulk-delete the user's blackout dates across an inclusive date range.
  # Body: { start_date:, end_date: }. Deletes everything the user has in the
  # range and reports the count; other users' dates are never touched.
  delete '/api/mobile/blackout_dates/bulk' do
    require_api_auth
    content_type :json

    begin
      unless params[:start_date].present? && params[:end_date].present?
        status 400
        return { error: 'start_date and end_date are required' }.to_json
      end

      begin
        start_date = Date.parse(params[:start_date].to_s.strip)
        end_date = Date.parse(params[:end_date].to_s.strip)
      rescue Date::Error
        status 400
        return { error: 'Invalid date format' }.to_json
      end

      if end_date < start_date
        status 400
        return { error: 'end_date must be on or after start_date' }.to_json
      end

      deleted_count = current_user.blackout_dates
        .where(blackout_date: start_date..end_date)
        .delete_all

      { success: true, data: { deleted_count: deleted_count } }.to_json

    rescue => e
      status 500
      { error: 'Failed to remove blackout dates' }.to_json
    end
  end

  # Delete one of the current user's blackout dates by its YYYY-MM-DD date.
  # A date that exists for another user is a 404 — user-scoped lookup.
  # NOTE: defined after /blackout_dates/bulk so the literal route matches
  # first; a :date param would otherwise capture "bulk".
  delete '/api/mobile/blackout_dates/:date' do
    require_api_auth
    content_type :json

    begin
      date = Date.parse(params[:date].to_s.strip)

      blackout = current_user.blackout_dates.find_by(blackout_date: date)

      if blackout
        blackout.destroy
        { success: true, data: { date: date.strftime('%Y-%m-%d'), deleted: true } }.to_json
      else
        status 404
        { error: 'Blackout date not found' }.to_json
      end

    rescue Date::Error
      status 400
      { error: 'Invalid date format' }.to_json
    rescue => e
      status 500
      { error: 'Failed to remove blackout date' }.to_json
    end
  end

  # ============================================================================
  # MOBILE BAND MANAGEMENT API (issue #31)
  # ============================================================================
  # Web parity for lib/routes/bands.rb, JSON-ified. Band lookups are
  # membership-scoped (user_bands.find — never Band.find), so a band the
  # caller does not belong to is a 404, like the web's RecordNotFound.
  # Band switching needs no endpoint: the client sends band_id explicitly
  # (decision recorded in #8).

  get '/api/mobile/bands' do
    require_api_auth
    content_type :json

    begin
      bands = user_bands

      {
        data: bands.map { |band| band_data(band) },
        meta: {
          total_count: bands.count,
          last_modified: bands.maximum(:updated_at)&.iso8601
        }
      }.to_json

    rescue => e
      status 500
      { error: 'Failed to fetch bands' }.to_json
    end
  end

  # Create a band: the caller becomes its owner. Web parity on the
  # first-band side effect (last_selected_band_id), which the client-held
  # band_id fallback uses; the client then sends the new band's id
  # explicitly.
  post '/api/mobile/bands' do
    require_api_auth
    content_type :json

    begin
      band = Band.new(name: params[:name], notes: params[:notes])
      band.owner = current_user

      if band.save
        UserBand.create!(band: band, user: current_user, role: 'owner')
        current_user.update(last_selected_band_id: band.id) if current_user.bands.count == 1

        status 201
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue => e
      status 500
      { error: 'Failed to create band' }.to_json
    end
  end

  get '/api/mobile/bands/:id' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      {
        data: band_data(band, detail: true),
        meta: { band_id: band.id, last_modified: band.updated_at.iso8601 }
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch band' }.to_json
    end
  end

  # Update basic fields. Full replace like the practice PUT: an absent
  # notes is cleared, and likewise for the tip fields (tip_url/tip_text
  # ride the web's basic edit form, so they live here, not in #32's
  # settings endpoints). Any member can edit (web parity).
  put '/api/mobile/bands/:id' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      band.assign_attributes(
        name: params[:name],
        notes: params[:notes],
        tip_url: params[:tip_url],
        tip_text: params[:tip_text]
      )

      if band.save
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update band' }.to_json
    end
  end

  delete '/api/mobile/bands/:id' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      unless band.owned_by?(current_user)
        status 403
        return { error: 'Only the band owner can delete this band' }.to_json
      end

      band.destroy

      { success: true, data: { id: band.id, deleted: true } }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to delete band' }.to_json
    end
  end

  # Add an existing user by email (web add_user parity: owner only,
  # member role by default). Web looks up by username; the mobile spec
  # uses the email the iOS contact picker hands over. Lookup is
  # case-insensitive like the web's username lookup.
  post '/api/mobile/bands/:id/members' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      unless band.owned_by?(current_user)
        status 403
        return { error: 'Only band owners can add new members' }.to_json
      end

      email = params[:email].to_s.strip

      if email.blank?
        status 422
        return { error: 'Validation failed', details: ['Email cannot be blank'] }.to_json
      end

      role = params[:role].presence || 'member'

      unless %w[member owner].include?(role)
        status 422
        return { error: "Invalid role. Must be 'member' or 'owner'" }.to_json
      end

      user = User.where('LOWER(email) = ?', email.downcase).first

      if user.nil?
        status 404
        return { error: "No user found with email '#{email}'" }.to_json
      end

      if band.users.include?(user)
        status 422
        return { error: "'#{user.username}' is already a member of this band" }.to_json
      end

      UserBand.create!(band: band, user: user, role: role)

      { success: true, data: band_data(band.reload, detail: true) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to add member' }.to_json
    end
  end

  # Remove a member. Permission rules mirror web remove_user: members can
  # always remove themselves; only owners can remove others; owners are
  # protected from removal by others; the last member and the last owner
  # cannot be removed.
  delete '/api/mobile/bands/:id/members/:user_id' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])
      user_to_remove = User.find(params[:user_id])

      if user_to_remove.id != current_user.id && !band.owned_by?(current_user)
        status 403
        return { error: 'Only band owners can remove other members' }.to_json
      end

      if user_to_remove.id != current_user.id && band.owner_of?(user_to_remove)
        status 422
        return { error: 'Cannot remove an owner. Change their role to member first or have them transfer ownership.' }.to_json
      end

      if band.users.count <= 1
        status 422
        return { error: 'Cannot remove the last member from the band' }.to_json
      end

      if band.owner_of?(user_to_remove) && band.owners.count <= 1
        status 422
        return { error: 'Cannot remove the last owner from the band. Add another owner first.' }.to_json
      end

      user_band = UserBand.find_by(band: band, user: user_to_remove)

      if user_band
        user_band.destroy
        { success: true, data: { user_id: user_to_remove.id, removed: true } }.to_json
      else
        status 404
        { error: 'User is not a member of this band' }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band or user not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to remove member' }.to_json
    end
  end

  # Change a member's role (web change_membership parity: owners only,
  # last owner cannot be demoted). owner_id is repointed to the first
  # remaining owner like the web route.
  patch '/api/mobile/bands/:id/members/:user_id' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])
      user = User.find(params[:user_id])
      new_role = params[:role]

      unless band.owned_by?(current_user)
        status 403
        return { error: 'Only band owners can change membership roles' }.to_json
      end

      unless %w[member owner].include?(new_role)
        status 422
        return { error: "Invalid role. Must be 'member' or 'owner'" }.to_json
      end

      user_band = UserBand.find_by(band: band, user: user)

      unless user_band
        status 404
        return { error: 'User is not a member of this band' }.to_json
      end

      if user_band.owner? && new_role == 'member' && band.owners.count <= 1
        status 422
        return { error: 'Cannot remove the last owner from the band. Add another owner first.' }.to_json
      end

      user_band.update!(role: new_role)

      # Web parity: keep owner_id pointing at an owner (first by join age).
      # Queried fresh — the band's owners association may be stale after
      # the role change above.
      first_owner = UserBand.where(band: band, role: 'owner').order(:id).first
      band.update_column(:owner_id, first_owner.user_id) if first_owner

      { success: true, data: band_data(band.reload, detail: true) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band or user not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to change member role' }.to_json
    end
  end

  # Promote a member to owner (web transfer_ownership parity: owners
  # only; the caller keeps their own owner role — web "transfer" adds an
  # owner rather than swapping).
  post '/api/mobile/bands/:id/transfer_ownership' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])
      new_owner = User.find(params[:user_id])

      unless band.owned_by?(current_user)
        status 403
        return { error: 'Only band owners can transfer ownership' }.to_json
      end

      user_band = UserBand.find_by(band: band, user: new_owner)

      unless user_band
        status 404
        return { error: 'The new owner must be a member of this band' }.to_json
      end

      if user_band.owner?
        status 422
        return { error: "'#{new_owner.username}' is already an owner of this band" }.to_json
      end

      user_band.update!(role: 'owner')

      # Web parity: keep owner_id pointing at an owner (first by join age).
      first_owner = UserBand.where(band: band, role: 'owner').order(:id).first
      band.update_column(:owner_id, first_owner.user_id) if first_owner

      { success: true, data: band_data(band.reload, detail: true) }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band or user not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to transfer ownership' }.to_json
    end
  end

  # Copy the source band's active songs into this band. Songs are shared
  # records joined per band, so the copy creates songs_bands rows rather
  # than duplicating Song records — edits to a copied song propagate to
  # every band sharing it, matching the song model's archive/tombstone
  # behavior. Songs already in the target are skipped (idempotent), and
  # archived songs are not copied. Each newly shared song is touched so
  # /sync/delta reports it to this band's clients — a bare join row does
  # not bump songs.updated_at.
  post '/api/mobile/bands/:id/copy_songs' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      unless params[:source_band_id].present?
        status 422
        return { error: 'Validation failed', details: ['Source band is required'] }.to_json
      end

      source_band = user_bands.find(params[:source_band_id])

      if source_band.id == band.id
        status 422
        return { error: 'Source band cannot be the same as the target band' }.to_json
      end

      copied_count = 0
      skipped_existing = 0

      Song.joins(:bands)
          .where(bands: { id: source_band.id }, archived: false)
          .find_each do |song|
        if SongBand.find_by_song_and_band(song, band)
          skipped_existing += 1
        else
          SongBand.create!(song: song, band: band)
          song.touch
          copied_count += 1
        end
      end

      { success: true, data: {
        source_band_id: source_band.id,
        target_band_id: band.id,
        copied_count: copied_count,
        skipped_existing: skipped_existing
      } }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to copy songs' }.to_json
    end
  end

  # ============================================================================
  # MOBILE BAND SETTINGS API (issue #32)
  # ============================================================================
  # Web parity for the settings routes in lib/routes/bands.rb. Permission
  # gate mirrors the web: any band member can configure settings, so the
  # membership-scoped user_bands.find lookup is the whole gate (a band the
  # caller does not belong to is a 404). Google Calendar calls go through
  # the Band model methods, which wrap GoogleCalendarService in
  # lib/services/ — routes never touch the external API directly.

  # Full replace of the Google Calendar settings, mirroring the web form:
  # enabled is checkbox parity (absent/false disables), and a calendar ID
  # is required when enabled (route-level check with the web's message,
  # on top of the model's conditional presence validation).
  put '/api/mobile/bands/:id/settings/google_calendar' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      enabled = truthy_param?(:google_calendar_enabled)
      calendar_id = params[:google_calendar_id].to_s.strip

      if enabled && calendar_id.blank?
        status 422
        return {
          error: 'Validation failed',
          details: ['Calendar ID is required when Google Calendar sync is enabled']
        }.to_json
      end

      band.assign_attributes(google_calendar_enabled: enabled, google_calendar_id: calendar_id)

      if band.save
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update Google Calendar settings' }.to_json
    end
  end

  # Test a candidate calendar ID without saving it permanently: the web
  # route temporarily writes the candidate onto the band, runs the service
  # connection test, and restores the original on failure; on success the
  # candidate is kept and sync is enabled. The test's outcome — including
  # a blank ID and a service error — is a 200 result payload, not a 4xx:
  # like the web route, "run a test and report the outcome" is the
  # contract. (The web route leaks enabled=true on failure because it
  # only restores the ID; this restores both.)
  post '/api/mobile/bands/:id/google_calendar/test' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      calendar_id = params[:calendar_id].to_s.strip

      if calendar_id.blank?
        return { data: { success: false, error: 'Calendar ID is required' } }.to_json
      end

      original_id = band.google_calendar_id
      original_enabled = band.google_calendar_enabled?
      band.update!(google_calendar_id: calendar_id, google_calendar_enabled: true)

      begin
        result = band.test_google_calendar_connection

        unless result[:success]
          band.update!(google_calendar_id: original_id, google_calendar_enabled: original_enabled)
        end

        { data: result }.to_json
      rescue => e
        band.update!(google_calendar_id: original_id, google_calendar_enabled: original_enabled)
        { data: { success: false, error: e.message } }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to test Google Calendar connection' }.to_json
    end
  end

  # Trigger a synchronous sync of all gigs to the band's Google Calendar
  # (no background jobs in this app — the work runs in the request cycle
  # like the web route). Outcome is a 200 result payload mirroring the
  # web's JSON contract: "not enabled" and partial syncs are outcomes,
  # not transport errors.
  post '/api/mobile/bands/:id/google_calendar/sync' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      unless band.google_calendar_enabled?
        return { data: {
          success: false,
          error: 'Google Calendar sync is not enabled for this band',
          synced_count: 0,
          total_count: 0
        } }.to_json
      end

      begin
        result = band.sync_all_gigs_to_google_calendar
        { data: result }.to_json
      rescue => e
        { data: { success: false, error: e.message, synced_count: 0, total_count: 0 } }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to sync Google Calendar' }.to_json
    end
  end

  # Full replace of the public schedule page settings, mirroring the web
  # form. Booleans are checkbox parity (absent = false). logo_shape is
  # optional: absent keeps the current shape (the web form's fallback);
  # a provided value must be round or square. The web form uploads the
  # logo as multipart; JSON clients send a data URI
  # (data:image/png;base64,...) instead — validated image types and the
  # 5 MB cap match the web route. remove_logo clears an existing logo;
  # logo_data_uri replaces it (and wins if both are sent, web order).
  put '/api/mobile/bands/:id/settings/public_schedule' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      logo_shape = if params[:logo_shape].present?
                     unless %w[round square].include?(params[:logo_shape].to_s)
                       status 422
                       return { error: 'Validation failed', details: ['Logo shape must be round or square'] }.to_json
                     end

                     params[:logo_shape].to_s
                   else
                     band.logo_shape.presence || 'round'
                   end

      band_updates = {
        public_schedule_enabled: truthy_param?(:enabled),
        show_band_name: truthy_param?(:show_band_name),
        logo_shape: logo_shape
      }

      if truthy_param?(:remove_logo) && band.logo_filename.present?
        _delete_band_logo_file(band.logo_filename)
        band_updates[:logo_filename] = nil
      end

      if params[:logo_data_uri].present?
        match = params[:logo_data_uri].to_s.match(/\Adata:image\/(png|jpe?g|gif|webp);base64,([A-Za-z0-9+\/=]+)\z/)
        logo_error = 'Logo must be an image file (JPG, PNG, GIF, or WebP)'

        if match.nil?
          status 422
          return { error: 'Validation failed', details: [logo_error] }.to_json
        end

        begin
          logo_bytes = Base64.strict_decode64(match[2])
        rescue ArgumentError
          status 422
          return { error: 'Validation failed', details: [logo_error] }.to_json
        end

        if logo_bytes.bytesize > 5 * 1024 * 1024
          status 422
          return { error: 'Validation failed', details: ['Logo must be smaller than 5 MB'] }.to_json
        end

        ext = { 'png' => '.png', 'jpg' => '.jpg', 'jpeg' => '.jpg', 'gif' => '.gif', 'webp' => '.webp' }[match[1]]
        _delete_band_logo_file(band.logo_filename) if band.logo_filename.present?
        filename = "#{band.id}-#{SecureRandom.hex(8)}#{ext}"
        dir = File.join(settings.public_folder, 'uploads', 'band_logos')
        FileUtils.mkdir_p(dir)
        File.binwrite(File.join(dir, filename), logo_bytes)
        band_updates[:logo_filename] = filename
      end

      band.assign_attributes(band_updates)

      if band.save
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update public schedule settings' }.to_json
    end
  end

  # Full replace of the public songs page settings (web checkbox parity:
  # absent enabled = false).
  put '/api/mobile/bands/:id/settings/public_songs' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      band.assign_attributes(public_songs_enabled: truthy_param?(:enabled))

      if band.save
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update public songs settings' }.to_json
    end
  end

  # Full replace of the social media links, mirroring the web form: only
  # known platforms (Band::SOCIAL_MEDIA_PLATFORMS) are read, blank values
  # remove the link, and every provided URL must be a valid http(s) URL
  # (web message parity). Platforms absent from the request are removed —
  # the web form submits every input, so an empty links hash clears all.
  put '/api/mobile/bands/:id/settings/social_media' do
    require_api_auth
    content_type :json

    begin
      band = user_bands.find(params[:id])

      submitted = params[:links]
      unless submitted.is_a?(Hash)
        status 422
        return { error: 'Validation failed', details: ['links must be an object of platform URLs'] }.to_json
      end

      links = Band::SOCIAL_MEDIA_PLATFORMS.each_with_object({}) do |(platform, _label), result|
        result[platform] = submitted[platform].to_s.strip
      end

      links.each do |platform, url|
        next if url.empty?

        begin
          parsed_url = URI.parse(url)
        rescue URI::InvalidURIError
          status 422
          return {
            error: 'Validation failed',
            details: ["Enter a valid http:// or https:// URL for #{Band::SOCIAL_MEDIA_PLATFORMS[platform]}"]
          }.to_json
        end

        unless %w[http https].include?(parsed_url.scheme&.downcase) && parsed_url.host.present?
          status 422
          return {
            error: 'Validation failed',
            details: ["Enter a valid http:// or https:// URL for #{Band::SOCIAL_MEDIA_PLATFORMS[platform]}"]
          }.to_json
        end
      end

      band.assign_attributes(social_media_links: links.reject { |_platform, url| url.empty? })

      if band.save
        { success: true, data: band_data(band, detail: true) }.to_json
      else
        status 422
        { error: 'Validation failed', details: band.errors.full_messages }.to_json
      end

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Band not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to update social media settings' }.to_json
    end
  end

  # JSON 404 catch-all for unknown mobile paths. Without it, unmatched
  # requests fall through the Rack stack to the main app and get its HTML
  # 404 page — useless to a native client. This also gives unsupported API
  # versions (e.g. /api/mobile/v2/*) a clean JSON 404. Defined last so the
  # specific routes above match first.
  ['get', 'post', 'put', 'patch', 'delete'].each do |verb|
    send(verb, '/api/mobile/*') do
      content_type :json
      status 404
      { error: 'Not found', code: 'NOT_FOUND' }.to_json
    end
  end

  # Helpers shared with the session-surface gig_mode route (lib/routes/api.rb)
  def parse_duration_to_seconds(duration)
    return nil unless duration&.match?(/^\d+:\d+$/)

    parts = duration.split(':').map(&:to_i)
    (parts[0] * 60) + parts[1]
  end

  # Setlist summary returned by every setlist write endpoint (issue #27):
  # the gig's sets keyed by set number, mirroring the `sets` shape of
  # GET /api/mobile/gigs/:id (song id under `id`, row id under
  # `gig_song_id`) so the client re-renders from one shape everywhere.
  # Built from a fresh query — the calling route may have just mutated the
  # association's loaded target.
  def setlist_data(gig)
    rows = gig.gig_songs.includes(:song).order(:set_number, :position).to_a
    gig_songs_by_set = rows.group_by(&:set_number)

    sets = {}
    gig_songs_by_set.each do |set_number, set_rows|
      sets[set_number] = {
        number: set_number,
        song_count: set_rows.count,
        songs: set_rows.map do |gig_song|
          song = gig_song.song
          {
            id: song.id,
            gig_song_id: gig_song.id,
            position: gig_song.position,
            title: song.title,
            artist: song.artist,
            key: song.key,
            duration: song.duration,
            has_transition: gig_song.has_transition,
            transition_type: gig_song.transition_type,
            transition_timing: gig_song.transition_timing,
            transition_notes: gig_song.transition_notes,
            updated_at: gig_song.updated_at.iso8601
          }
        end
      }
    end

    {
      gig_id: gig.id,
      sets: sets,
      total_songs: rows.count,
      sets_count: gig_songs_by_set.keys.map(&:to_i).max || 0,
      updated_at: gig.updated_at.iso8601
    }
  end

  def calculate_gig_duration(songs)
    total_minutes = songs.sum do |song|
      if song.duration.present? && song.duration.match?(/^\d+:\d+$/)
        parts = song.duration.split(':').map(&:to_i)
        parts[0] + parts[1]/60.0
      else
        0
      end
    end

    if total_minutes > 0
      hours = (total_minutes / 60).to_i
      minutes = (total_minutes % 60).round

      if hours > 0
        "#{hours}h #{minutes}m"
      else
        "#{minutes}m"
      end
    else
      'N/A'
    end
  end

  # Venue payload shared by the mobile venue endpoints (issue #28). Adds
  # `archived`/`archived_at` over the pre-#28 read shape so archive and
  # unarchive responses carry the record's live state for the client cache.
  def venue_data(venue)
    {
      id: venue.id,
      name: venue.name,
      location: venue.location,
      contact_name: venue.contact_name,
      phone_number: venue.phone_number,
      website: venue.website,
      map_url: venue.map_url,
      notes: venue.notes,
      archived: venue.archived?,
      archived_at: venue.archived_at&.iso8601,
      created_at: venue.created_at.iso8601,
      updated_at: venue.updated_at.iso8601
    }
  end

  # Blackout date payload shared by the mobile blackout endpoints (issue #30).
  def blackout_data(blackout)
    {
      id: blackout.id,
      date: blackout.blackout_date.strftime('%Y-%m-%d'),
      reason: blackout.reason,
      created_at: blackout.created_at.iso8601,
      updated_at: blackout.updated_at.iso8601
    }
  end

  # Compact gig entry for the calendar feed (issue #30). Current-band
  # entries carry times + venue (tappable into gig detail); other-band and
  # conflict entries carry just the band identity — the client only needs
  # to know the user (or a bandmate) is busy that day.
  def calendar_gig_entry(gig, include_band: false, include_venue: false)
    entry = {
      id: gig.id,
      name: gig.name,
      performance_date: gig.performance_date&.strftime('%Y-%m-%d'),
      start_time_utc: gig.start_time&.utc&.iso8601,
      end_time_utc: gig.end_time&.utc&.iso8601
    }
    entry[:venue] = gig.venue ? { id: gig.venue.id, name: gig.venue.name } : nil if include_venue
    entry[:band] = { id: gig.band_id, name: gig.band.name } if include_band
    entry
  end

  # Band payload shared by the mobile band endpoints (issue #31). Every
  # payload carries updated_at — the sync manifest tracks band.updated_at,
  # so the client cache can age band records the same way as everything
  # else. `detail` adds the member list; counts are always included so the
  # band list doubles as a summary. Settings (#32) and the tip fields ride
  # every payload so the read side of the settings endpoints needs no
  # separate resource.
  def band_data(band, detail: false)
    user_band = current_user.user_bands.find_by(band: band)

    data = {
      id: band.id,
      name: band.name,
      slug: band.slug,
      notes: band.notes,
      tip_text: band.tip_text,
      tip_url: band.tip_url,
      role: user_band&.role || 'member',
      owner_id: band.owner_id,
      created_at: band.created_at.iso8601,
      updated_at: band.updated_at.iso8601,
      settings: band_settings_data(band),
      counts: band_counts(band)
    }

    data[:members] = band.user_bands.includes(:user).map { |ub| member_data(ub) } if detail

    data
  end

  # Settings sub-object of every band payload (issue #32) — the read side
  # of the band-settings endpoints, grouped by area; each group mirrors
  # the corresponding PUT. logo_url is relative to the server root (the
  # client resolves it against its configured base URL) and nil when no
  # logo is set. social_media carries only platforms with a stored link.
  def band_settings_data(band)
    {
      google_calendar: {
        enabled: band.google_calendar_enabled?,
        calendar_id: band.google_calendar_id
      },
      public_schedule: {
        enabled: band.public_schedule_enabled?,
        show_band_name: band.show_band_name == true,
        logo_shape: band.logo_shape,
        logo_url: band.logo_filename.present? ? "/uploads/band_logos/#{band.logo_filename}" : nil
      },
      public_songs: {
        enabled: band.public_songs_enabled?
      },
      social_media: {
        links: band.social_media_links || {}
      }
    }
  end

  # Per-band counts. Mirrors the sync manifest's count semantics (active
  # songs/venues, all gigs/practices) so the numbers agree across surfaces.
  def band_counts(band)
    {
      members: band.user_bands.count,
      gigs: band.gigs.count,
      songs: band.songs.active.count,
      venues: band.venues.active.count,
      practices: band.practices.count
    }
  end

  def member_data(user_band)
    user = user_band.user
    {
      id: user.id,
      username: user.username,
      display_name: user.display_name,
      email: user.email,
      role: user_band.role,
      joined_at: user_band.created_at.iso8601
    }
  end

  # Profile payload shared by the mobile profile/account endpoints (issue
  # #33). User-scoped — no band data. `has_password` tells the client which
  # credential surface applies (OAuth-only users cannot change a password).
  def profile_data(user)
    {
      id: user.id,
      username: user.username,
      display_name: user.display_name,
      email: user.email,
      oauth_provider: user.oauth_provider,
      has_password: user.password_user?,
      public_profile: {
        enabled: user.public_profile_enabled?,
        slug: user.slug
      },
      created_at: user.created_at.iso8601,
      updated_at: user.updated_at.iso8601
    }
  end

  # Recommendation payload shared by the mobile review endpoints (issue
  # #35). Fan-submitted fields only — submission (device_id/ip rate
  # limiting) stays on the public web surface.
  def song_recommendation_data(rec)
    {
      id: rec.id,
      title: rec.title,
      artist: rec.artist,
      notes: rec.notes,
      status: rec.status,
      created_at: rec.created_at.iso8601,
      updated_at: rec.updated_at.iso8601
    }
  end

  # Boolean request param. JSON bodies yield true/false, form-encoded
  # bodies yield 'true'/'false' — accept both (same pattern as the gig
  # mode and practice-state routes).
  def truthy_param?(key)
    params[key] == true || params[key] == 'true'
  end

  # Delete a stored band logo file from public/uploads/band_logos (web
  # parity with Routes::Bands#_delete_band_logo). Missing files are a
  # no-op so remove_logo/replace flows can call it unconditionally.
  def _delete_band_logo_file(filename)
    path = File.join(settings.public_folder, 'uploads', 'band_logos', filename)
    File.delete(path) if File.exist?(path)
  end
end
