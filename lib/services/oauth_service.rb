require 'net/http'
require 'json'
require 'uri'
require 'securerandom'
require 'openssl'
require 'jwt' # For Apple OAuth JWT authentication
require_relative '../helpers/oauth_debug_log'

class OauthService
  # OAuth provider configurations
  PROVIDERS = {
    'google' => {
      auth_url: 'https://accounts.google.com/o/oauth2/v2/auth',
      token_url: 'https://oauth2.googleapis.com/token',
      user_info_url: 'https://www.googleapis.com/oauth2/v2/userinfo',
      scope: 'openid email profile'
    },
    'github' => {
      auth_url: 'https://github.com/login/oauth/authorize',
      token_url: 'https://github.com/login/oauth/access_token',
      user_info_url: 'https://api.github.com/user',
      scope: 'user:email'
    },
    'apple' => {
      auth_url: 'https://appleid.apple.com/auth/authorize',
      token_url: 'https://appleid.apple.com/auth/token',
      user_info_url: nil, # Apple returns user info with token exchange
      scope: 'name email'
    }
  }.freeze

  # JWKS endpoints and signing algorithms for verifying provider-issued ID
  # tokens from native clients (POST /api/mobile/auth/oauth). Unlike the web
  # callback -- where the id_token arrives inside a server-to-server token
  # exchange response -- mobile ID tokens come straight from the client and
  # must be fully verified: signature against the provider's published JWKS,
  # plus issuer, audience, and expiry claims.
  JWKS_URLS = {
    'google' => 'https://www.googleapis.com/oauth2/v3/certs',
    'apple' => 'https://appleid.apple.com/auth/keys'
  }.freeze

  ID_TOKEN_ISSUERS = {
    'google' => ['accounts.google.com', 'https://accounts.google.com'],
    'apple' => ['https://appleid.apple.com']
  }.freeze

  ID_TOKEN_ALGORITHMS = {
    'google' => 'RS256',
    'apple' => 'ES256'
  }.freeze

  # JWKS are cached in-process for an hour; a kid miss forces a refresh
  # (see decode_id_token) so provider key rotation self-heals.
  JWKS_CACHE_TTL = 3600

  class << self
    # Generate OAuth authorization URL
    def authorization_url(provider, redirect_uri, state = nil)
      config = PROVIDERS[provider.to_s]
      return nil unless config

      client_id = self.client_id(provider)
      return nil unless client_id

      params = {
        client_id: client_id,
        redirect_uri: redirect_uri,
        response_type: 'code',
        scope: config[:scope]
      }

      # Apple-specific parameters
      if provider.to_s == 'apple'
        params[:response_mode] = 'form_post'
      end

      params[:state] = state if state && !state.empty?

      "#{config[:auth_url]}?#{URI.encode_www_form(params)}"
    end

    # Exchange authorization code for access token
    def exchange_code_for_token(provider, code, redirect_uri)
      OauthDebugLog.log "[OAUTH DEBUG] Starting token exchange for #{provider}"
      OauthDebugLog.log "[OAUTH DEBUG] Redirect URI: #{redirect_uri}"

      config = PROVIDERS[provider.to_s]
      unless config
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: No config found for provider #{provider}"
        return nil
      end

      client_id = self.client_id(provider)
      OauthDebugLog.log "[OAUTH DEBUG] Client ID: #{client_id ? "#{client_id[0..10]}..." : 'MISSING'}"

      # Handle Apple's JWT-based authentication
      if provider.to_s == 'apple'
        client_secret = generate_apple_client_secret(client_id)
        OauthDebugLog.log "[OAUTH DEBUG] Apple client secret: #{client_secret ? 'GENERATED' : 'FAILED TO GENERATE'}"
        return nil unless client_secret
      else
        client_secret = self.client_secret(provider)
        OauthDebugLog.log "[OAUTH DEBUG] Client secret: #{client_secret ? 'PRESENT' : 'MISSING'}"
        return nil unless client_secret
      end

      return nil unless client_id

      uri = URI(config[:token_url])
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true

      # Configure SSL settings for development
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.ca_file = nil
      http.ca_path = nil

      # In development, we might need to be more lenient with SSL verification
      # but we should try to verify certificates when possible
      begin
        # Try to set up proper certificate verification
        http.cert_store = OpenSSL::X509::Store.new
        http.cert_store.set_default_paths
      rescue => ssl_setup_error
        OauthDebugLog.log "[OAUTH DEBUG] SSL setup warning: #{ssl_setup_error.message}"
        # Fallback to less strict verification in development only
        if ENV['RACK_ENV'] == 'development' || ENV['RAILS_ENV'] == 'development'
          OauthDebugLog.log "[OAUTH DEBUG] Using less strict SSL verification for development"
          http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        end
      end

      request = Net::HTTP::Post.new(uri)
      request['Accept'] = 'application/json'
      request['Content-Type'] = 'application/x-www-form-urlencoded'

      request_params = {
        client_id: client_id,
        client_secret: client_secret,
        code: code,
        redirect_uri: redirect_uri,
        grant_type: 'authorization_code'
      }

      request.body = URI.encode_www_form(request_params)
      OauthDebugLog.log "[OAUTH DEBUG] Making token request to: #{config[:token_url]}"

      response = http.request(request)
      OauthDebugLog.log "[OAUTH DEBUG] Token response status: #{response.code}"

      if response.is_a?(Net::HTTPSuccess)
        OauthDebugLog.log "[OAUTH DEBUG] Token exchange successful"
        token_data = JSON.parse(response.body)

        # For Apple, extract user info from id_token if available
        if provider.to_s == 'apple' && token_data['id_token']
          OauthDebugLog.log "[OAUTH DEBUG] Extracting user info from Apple ID token"
          token_data['user_info'] = decode_apple_id_token(token_data['id_token'])
        end

        token_data
      else
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: Token exchange failed - #{response.code}"
        Rails.logger.error("OAuth token exchange failed for #{provider}: #{response.code}") if defined?(Rails)
        nil
      end
    rescue JSON::ParserError => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: JSON parsing failed - #{e.message}"
      Rails.logger.error("OAuth token parsing error for #{provider}: #{e.message}") if defined?(Rails)
      nil
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: Token exchange exception - #{e.message}"
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{e.backtrace.first(3).join("\n")}"
      Rails.logger.error("OAuth token exchange error for #{provider}: #{e.message}") if defined?(Rails)
      nil
    end

    # Fetch user information from OAuth provider
    def fetch_user_info(provider, access_token_or_data)
      OauthDebugLog.log "[OAUTH DEBUG] Starting user info fetch for #{provider}"

      config = PROVIDERS[provider.to_s]
      unless config
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: No config found for provider #{provider}"
        return nil
      end

      # Apple returns user info with token exchange, not separate endpoint
      if provider.to_s == 'apple'
        OauthDebugLog.log "[OAUTH DEBUG] Processing Apple user info from token data"
        # For Apple, access_token_or_data is actually the token response with user_info
        user_info = access_token_or_data.is_a?(Hash) ? access_token_or_data['user_info'] : nil
        OauthDebugLog.log "[OAUTH DEBUG] Apple user info: #{user_info ? 'PRESENT' : 'MISSING'}"
        if user_info
          normalized = normalize_user_info(provider, user_info)
          OauthDebugLog.log "[OAUTH DEBUG] Normalized Apple user info: #{normalized.inspect}"
          return normalized
        end
        return nil
      end

      # For other providers, fetch from user info endpoint
      unless config[:user_info_url]
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: No user info URL configured for #{provider}"
        return nil
      end

      OauthDebugLog.log "[OAUTH DEBUG] Fetching user info from: #{config[:user_info_url]}"

      uri = URI(config[:user_info_url])
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true

      # Configure SSL settings for development (same as token exchange)
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.ca_file = nil
      http.ca_path = nil

      begin
        # Try to set up proper certificate verification
        http.cert_store = OpenSSL::X509::Store.new
        http.cert_store.set_default_paths
      rescue => ssl_setup_error
        OauthDebugLog.log "[OAUTH DEBUG] SSL setup warning for user info: #{ssl_setup_error.message}"
        # Fallback to less strict verification in development only
        if ENV['RACK_ENV'] == 'development' || ENV['RAILS_ENV'] == 'development'
          OauthDebugLog.log "[OAUTH DEBUG] Using less strict SSL verification for user info in development"
          http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        end
      end

      request = Net::HTTP::Get.new(uri)
      request['Authorization'] = "Bearer #{access_token_or_data}"
      request['Accept'] = 'application/json'

      # GitHub requires User-Agent header
      if provider.to_s == 'github'
        request['User-Agent'] = 'BandHuddle-OAuth-Client'
        OauthDebugLog.log "[OAUTH DEBUG] Added User-Agent header for GitHub"
      end

      response = http.request(request)
      OauthDebugLog.log "[OAUTH DEBUG] User info response status: #{response.code}"

      if response.is_a?(Net::HTTPSuccess)
        OauthDebugLog.log "[OAUTH DEBUG] User info fetch successful"
        user_info = JSON.parse(response.body)

        # GitHub's /user endpoint returns the public profile email, which the
        # user can set to any address. Only emails GitHub has confirmed via
        # /user/emails may be trusted for account matching or linking.
        if provider.to_s == 'github'
          verified_email = fetch_github_verified_email(access_token_or_data)
          user_info['email'] = verified_email || user_info['email']
          user_info['email_verified'] = !verified_email.nil?
        end

        OauthDebugLog.log "[OAUTH DEBUG] Raw user info keys: #{user_info.keys}"
        OauthDebugLog.log "[OAUTH DEBUG] User email: #{user_info['email']}"
        OauthDebugLog.log "[OAUTH DEBUG] User ID: #{user_info['id']}"
        OauthDebugLog.log "[OAUTH DEBUG] User name: #{user_info['name']}"

        # Normalize user info structure across providers
        normalized = normalize_user_info(provider, user_info)
        OauthDebugLog.log "[OAUTH DEBUG] Normalized user info: #{normalized.inspect}"
        OauthDebugLog.log "[OAUTH DEBUG] Name that will be used for username: #{normalized['name']}"
        normalized
      else
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: User info fetch failed - #{response.code}: #{response.body}"
        Rails.logger.error("OAuth user info fetch failed for #{provider}: #{response.code} #{response.body}") if defined?(Rails)
        nil
      end
    rescue JSON::ParserError => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: User info JSON parsing failed - #{e.message}"
      Rails.logger.error("OAuth user info parsing error for #{provider}: #{e.message}") if defined?(Rails)
      nil
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: User info fetch exception - #{e.message}"
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{e.backtrace.first(3).join("\n")}"
      Rails.logger.error("OAuth user info fetch error for #{provider}: #{e.message}") if defined?(Rails)
      nil
    end

    # Find a user already linked to this OAuth identity (provider + uid).
    # Email matching is intentionally excluded here: attaching an OAuth
    # identity to an existing account is handled explicitly through
    # find_link_candidate_by_email and the /auth/link_account confirmation
    # flow, so an unverified provider email can never take over an account.
    def find_existing_oauth_user(provider, user_info)
      provider = provider.to_s
      oauth_uid = user_info['id']

      User.find_by(oauth_provider: provider, oauth_uid: oauth_uid)
    end

    # Look up an account by email the same way the User model enforces
    # uniqueness: case-insensitively. A plain find_by(email:) misses accounts
    # whose stored address differs only in case, which would send an existing
    # user down the account-creation path and fail on the uniqueness
    # validation instead of linking.
    def find_user_by_email(email)
      email = email.to_s
      return nil if email.empty?

      User.where('LOWER(email) = ?', email.downcase).first
    end

    # Find an existing account eligible for OAuth linking by email. Returns
    # nil unless the provider explicitly verified the email address, and nil
    # when the account already carries an OAuth identity (uid uniqueness
    # would reject that link anyway).
    def find_link_candidate_by_email(provider, user_info)
      email = user_info['email']
      return nil if email.nil? || email.empty?
      return nil unless user_info['email_verified'] == true

      user = find_user_by_email(email)
      return nil if user.nil?
      return nil if user.oauth_provider.present?

      user
    end

    # Verify a provider-issued ID token supplied by a native client
    # (Sign in with Apple / Google SDK) and return normalized user info --
    # the same shape fetch_user_info produces -- or nil on any failure.
    # Failures are never raised; callers treat nil as "reject the token".
    def verify_id_token(provider, id_token)
      provider = provider.to_s
      return nil unless ID_TOKEN_ISSUERS.key?(provider)
      return nil if id_token.to_s.empty?

      claims = decode_id_token(provider, id_token)
      return nil unless claims

      build_id_token_user_info(provider, claims)
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ID token verification error for #{provider}: #{e.message}"
      nil
    end

    # Fetch the provider's JWKS, cached in-process for JWKS_CACHE_TTL. A
    # failed download falls back to a stale cached set (stale beats nothing);
    # returns nil only when there is nothing to fall back to.
    def fetch_jwks(provider)
      cache = (@jwks_cache ||= {})
      entry = cache[provider]

      return entry[:set] if entry && (Time.current - entry[:fetched_at]) < JWKS_CACHE_TTL

      set = download_jwks(JWKS_URLS.fetch(provider, nil))
      return entry[:set] if set.nil? && entry
      return nil if set.nil?

      cache[provider] = { set: set, fetched_at: Time.current }
      set
    end

    # Drop the cached JWKS and re-download (used after a kid mismatch, which
    # usually means the provider rotated keys since the last fetch).
    def refresh_jwks(provider)
      (@jwks_cache ||= {}).delete(provider)
      fetch_jwks(provider)
    end

    # Create OAuth user with account creation code validation
    def create_oauth_user_with_validation(provider, user_info, account_creation_code)
      OauthDebugLog.log "[OAUTH DEBUG] Creating OAuth user with validation for #{provider}"
      OauthDebugLog.log "[OAUTH DEBUG] Validating account creation code"

      # Validate account creation code
      unless validate_account_creation_code(account_creation_code)
        error_msg = "Invalid account creation code. Please check your code and try again."
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{error_msg}"
        raise error_msg
      end

      OauthDebugLog.log "[OAUTH DEBUG] Account creation code validated successfully"
      create_user_with_oauth(provider, user_info)
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR in create_oauth_user_with_validation: #{e.message}"
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{e.backtrace.first(5).join("\n")}"
      raise e
    end

    # Validate account creation code
    def validate_account_creation_code(code)
      login_secret = ENV['BAND_HUDDLE_ACCT_CREATION_SECRET']

      # Check if secret is configured
      if login_secret.nil? || login_secret.empty?
        OauthDebugLog.log "[OAUTH DEBUG] ERROR: Account creation code not configured"
        raise "Account creation code not configured. Please contact administrator."
      end

      # Compare submitted code with environment secret
      result = code == login_secret
      OauthDebugLog.log "[OAUTH DEBUG] Account creation code validation result: #{result ? 'VALID' : 'INVALID'}"
      result
    end

    # Find or create user from OAuth provider data (backward compatibility)
    def find_or_create_user(provider, user_info)
      OauthDebugLog.log "[OAUTH DEBUG] Starting find_or_create_user for #{provider} (backward compatibility mode)"
      OauthDebugLog.log "[OAUTH DEBUG] User info received: #{user_info.inspect}"

      # Try to find existing user first
      existing_user = find_existing_oauth_user(provider, user_info)
      return existing_user if existing_user

      # If no existing user, create new one (without code validation for backward compatibility)
      OauthDebugLog.log "[OAUTH DEBUG] Creating new user with OAuth (no code validation)"
      create_user_with_oauth(provider, user_info)
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR in find_or_create_user: #{e.message}"
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{e.backtrace.first(5).join("\n")}"
      raise e
    end

    # Unlink OAuth provider from user
    def unlink_oauth_from_user(user)
      # Ensure user has password authentication available
      if user.password_digest.nil?
        raise "Cannot unlink OAuth - user has no password set. Please set a password first."
      end

      user.update!(
        oauth_provider: nil,
        oauth_uid: nil,
        oauth_email: nil,
        oauth_username: nil
      )

      user
    end

    # Link OAuth to an existing user. Callers must have authenticated the
    # user (password confirmation or provider-verified email); the guard
    # below only prevents attaching a second OAuth identity.
    def link_oauth_to_user(user, provider, user_info)
      if user.oauth_provider.present?
        raise "User already has #{user.oauth_provider} OAuth account. Only one OAuth provider per user is allowed."
      end

      user.update!(
        oauth_provider: provider,
        oauth_uid: user_info['id'],
        oauth_email: user_info['email'],
        oauth_username: user_info['username']
      )

      user
    end

    # Check if provider is properly configured
    def provider_configured?(provider)
      case provider.to_s
      when 'google'
        !!(client_id(provider) && client_secret(provider))
      when 'github'
        !!(client_id(provider) && client_secret(provider))
      when 'apple'
        !!(client_id(provider) && ENV['APPLE_KEY_ID'] && ENV['APPLE_TEAM_ID'] && ENV['APPLE_PRIVATE_KEY'])
      else
        false
      end
    end

    # Get list of configured providers
    def configured_providers
      PROVIDERS.keys.select { |provider| provider_configured?(provider) }
    end

    # Public because the mobile signup endpoint (POST /api/mobile/auth/signup,
    # issue #34) derives usernames from the user-entered name exactly the way
    # create_user_with_oauth derives them from the provider name.
    # Generate unique username
    def generate_unique_username(base_username)
      # Clean up username (only alphanumeric and underscore)
      clean_base = base_username.to_s.gsub(/[^a-zA-Z0-9_]/, '_').downcase

      # Ensure it's not empty
      clean_base = 'user' if clean_base.empty?

      # Find unique username
      username = clean_base
      counter = 1

      while User.exists?(username: username)
        username = "#{clean_base}_#{counter}"
        counter += 1
      end

      username
    end

    private

    # Decode and fully verify a provider ID token against the provider's
    # JWKS: signature (via kid lookup), issuer, audience, and expiry.
    # A kid miss triggers exactly one forced JWKS refresh and one retry --
    # enough to survive provider key rotation without hammering the JWKS
    # endpoint on every forgery attempt.
    def decode_id_token(provider, id_token)
      jwks = fetch_jwks(provider)
      return nil unless jwks

      audiences = accepted_audiences(provider)
      return nil if audiences.empty? # provider client ID unconfigured -> fail closed

      options = {
        algorithms: [ID_TOKEN_ALGORITHMS[provider]],
        jwks: jwks,
        iss: ID_TOKEN_ISSUERS[provider],
        verify_iss: true,
        aud: audiences,
        verify_aud: true
      }

      begin
        JWT.decode(id_token, nil, true, options).first
      rescue JWT::DecodeError => e
        if e.message.match?(/kid/i)
          fresh = refresh_jwks(provider)
          return nil unless fresh

          begin
            JWT.decode(id_token, nil, true, options.merge(jwks: fresh)).first
          rescue JWT::DecodeError
            nil
          end
        else
          OauthDebugLog.log "[OAUTH DEBUG] ID token rejected for #{provider}: #{e.class}: #{e.message}"
          nil
        end
      end
    end

    # Normalize the verified ID token claims into the provider-specific
    # raw-info shape normalize_user_info expects.
    def build_id_token_user_info(provider, claims)
      case provider.to_s
      when 'google'
        normalize_user_info('google', {
          'id' => claims['sub'],
          'email' => claims['email'],
          'verified_email' => claims['email_verified'] == true,
          'name' => claims['name'],
          'picture' => claims['picture']
        })
      when 'apple'
        normalize_user_info('apple', {
          'sub' => claims['sub'],
          'email' => claims['email'],
          'email_verified' => claims['email_verified']
        })
      end
    end

    # Native apps usually sign in with a different client identifier than
    # the web app (Apple bundle ID / services ID, Google iOS OAuth client),
    # so accept both the web client ID and an optional mobile-specific one.
    def accepted_audiences(provider)
      [client_id(provider), ENV["#{provider.upcase}_MOBILE_CLIENT_ID"]]
        .compact.map(&:to_s).uniq
    end

    def download_jwks(url)
      return nil unless url

      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 5
      http.read_timeout = 5

      response = http.get(uri.path)
      return nil unless response.is_a?(Net::HTTPSuccess)

      JWT::JWK::Set.new(JSON.parse(response.body))
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] JWKS fetch failed from #{url}: #{e.message}"
      nil
    end

    # Normalize user info from different providers to consistent format
    def normalize_user_info(provider, raw_info)
      return nil unless raw_info

      case provider.to_s
      when 'google'
        {
          'id' => raw_info['id'],
          'email' => raw_info['email'],
          'email_verified' => raw_info['verified_email'] == true,
          'name' => raw_info['name'],
          'username' => raw_info['email']&.split('@')&.first,
          'picture' => raw_info['picture'],
          'provider' => 'google',
          'raw_info' => raw_info
        }
      when 'github'
        {
          'id' => raw_info['id'].to_s,
          'email' => raw_info['email'],
          'email_verified' => raw_info['email_verified'] == true,
          'name' => raw_info['name'] || raw_info['login'],
          'username' => raw_info['login'],
          'picture' => raw_info['avatar_url'],
          'provider' => 'github',
          'raw_info' => raw_info
        }
      when 'apple'
        # Apple user info comes from ID token
        email = raw_info['email']
        name = raw_info['name'] ? "#{raw_info['name']['firstName']} #{raw_info['name']['lastName']}".strip : nil
        name = email&.split('@')&.first if name.nil? || name.empty?

        {
          'id' => raw_info['sub'],
          'email' => email,
          'email_verified' => provider_email_verified?(raw_info['email_verified']),
          'name' => name,
          'username' => email&.split('@')&.first,
          'picture' => nil, # Apple doesn't provide profile pictures
          'provider' => 'apple',
          'raw_info' => raw_info
        }
      else
        raw_info
      end
    end

    # Create new user with OAuth
    def create_user_with_oauth(provider, user_info)
      OauthDebugLog.log "[OAUTH DEBUG] Creating new user with OAuth"

      # Use the name from the provider as the base for username
      # Priority: name > username > email local part > fallback
      base_username = user_info['name'] || user_info['username'] || user_info['email']&.split('@')&.first || 'user'
      OauthDebugLog.log "[OAUTH DEBUG] Using provider name for username base: #{base_username}"

      username = generate_unique_username(base_username)
      OauthDebugLog.log "[OAUTH DEBUG] Generated unique username: #{username}"

      user_params = {
        username: username,
        email: user_info['email'],
        password_digest: nil, # OAuth-only user
        oauth_provider: provider,
        oauth_uid: user_info['id'],
        oauth_email: user_info['email'],
        oauth_username: user_info['username']
      }

      user = User.create!(user_params)
      OauthDebugLog.log "[OAUTH DEBUG] New user created successfully: #{user.username} (ID: #{user.id})"
      user
    rescue => e
      OauthDebugLog.log "[OAUTH DEBUG] ERROR creating user: #{e.message}"
      OauthDebugLog.log "[OAUTH DEBUG] ERROR: #{e.backtrace.first(3).join("\n")}"

      # Log validation errors if it's a validation failure
      if e.respond_to?(:record) && e.record&.errors&.any?
        OauthDebugLog.log "[OAUTH DEBUG] Validation errors: #{e.record.errors.full_messages.join(', ')}"
      end

      raise e
    end

    # Fetch the user's verified email addresses from GitHub. The /user
    # endpoint exposes a user-controlled public email; /user/emails returns
    # only addresses GitHub has actually confirmed with the user.
    def fetch_github_verified_email(access_token)
      uri = URI('https://api.github.com/user/emails')
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true

      request = Net::HTTP::Get.new(uri)
      request['Authorization'] = "Bearer #{access_token}"
      request['Accept'] = 'application/vnd.github+json'
      request['User-Agent'] = 'BandHuddle-OAuth-Client'

      response = http.request(request)
      return nil unless response.is_a?(Net::HTTPSuccess)

      select_verified_github_email(JSON.parse(response.body))
    rescue => e
      Rails.logger.error("GitHub verified email fetch failed: #{e.message}") if defined?(Rails)
      nil
    end

    # Pick the primary verified email, falling back to any verified address
    def select_verified_github_email(emails)
      return nil unless emails.is_a?(Array)

      verified = emails.select { |entry| entry.is_a?(Hash) && entry['verified'] == true }
      verified.find { |entry| entry['primary'] == true }&.fetch('email', nil) ||
        verified.first&.fetch('email', nil)
    end

    # Provider email-verification claims arrive as booleans (Google, GitHub)
    # or strings (Apple: "true"/"false")
    def provider_email_verified?(value)
      value == true || value == 'true'
    end

    # Get client ID for provider
    def client_id(provider)
      ENV["#{provider.to_s.upcase}_CLIENT_ID"]
    end

    # Get client secret for provider
    def client_secret(provider)
      ENV["#{provider.to_s.upcase}_CLIENT_SECRET"]
    end

    # Generate Apple JWT client secret
    def generate_apple_client_secret(client_id)
      # Get Apple-specific environment variables
      key_id = ENV['APPLE_KEY_ID']
      team_id = ENV['APPLE_TEAM_ID']
      private_key_content = ENV['APPLE_PRIVATE_KEY']

      return nil unless key_id && team_id && private_key_content

      # Create private key object
      private_key = OpenSSL::PKey::EC.new(private_key_content)

      # JWT headers
      headers = {
        'kid' => key_id,
        'alg' => 'ES256'
      }

      # JWT payload
      payload = {
        'iss' => team_id,
        'iat' => Time.now.to_i,
        'exp' => Time.now.to_i + 3600, # Expires in 1 hour
        'aud' => 'https://appleid.apple.com',
        'sub' => client_id
      }

      # Generate JWT
      JWT.encode(payload, private_key, 'ES256', headers)
    rescue => e
      Rails.logger.error("Apple JWT generation error: #{e.message}") if defined?(Rails)
      nil
    end

    # Decode Apple ID token to extract user information
    def decode_apple_id_token(id_token)
      # For security in production, this should validate the token signature
      # For now, we'll decode without verification (Apple's token should be trusted)
      decoded_token = JWT.decode(id_token, nil, false)[0]

      # Extract user information from the token
      user_info = {
        'sub' => decoded_token['sub'],
        'email' => decoded_token['email'],
        'email_verified' => decoded_token['email_verified']
      }

      # Name information might be present
      if decoded_token['name']
        user_info['name'] = decoded_token['name']
      end

      user_info
    rescue JWT::DecodeError => e
      Rails.logger.error("Apple ID token decode error: #{e.message}") if defined?(Rails)
      nil
    rescue => e
      Rails.logger.error("Apple ID token processing error: #{e.message}") if defined?(Rails)
      nil
    end
  end
end
