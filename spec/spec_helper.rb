ENV['RACK_ENV'] = 'test'

require 'rspec'
require 'rack/test'
require 'factory_bot'
require 'faker'
require 'timecop'
require_relative '../app'

# Load factories
require_relative 'factories'
require_relative 'support/shared_examples'

# Use bcrypt's minimum cost in tests: every create(:user) would otherwise
# spend ~100-300ms hashing at the default cost of 12. Rails' test railtie
# sets this automatically in test env; plain Sinatra has no railtie, so set
# it here. Any-cost digests still verify correctly.
ActiveModel::SecurePassword.min_cost = true

module CsrfTestHelpers
  def csrf_test_token
    return @csrf_test_token if @csrf_test_token

    get '/login'
    @csrf_test_token = last_response.body[/name="authenticity_token" value="([^"]+)"/, 1]
    set_cookie_headers = Array(last_response.headers['Set-Cookie'])
    @csrf_session_cookie = set_cookie_headers.find { |cookie| cookie.start_with?('rack.session=') }&.split(';').first
    raise 'Could not read CSRF token from login form' unless @csrf_test_token

    @csrf_test_token
  end

  def clear_cookies
    @csrf_test_token = nil
    @csrf_session_cookie = nil
    current_session.clear_cookies
  end

  def post_without_csrf(uri, params = {}, env = {}, &block)
    current_session.custom_request('POST', uri, params, env, &block)
  end

  %w[post put patch delete].each do |method_name|
    define_method(method_name) do |uri, params = {}, env = {}, &block|
      env = env.merge('HTTP_X_CSRF_TOKEN' => csrf_test_token)
      if env['HTTP_COOKIE'] && @csrf_session_cookie
        env['HTTP_COOKIE'] = "#{env['HTTP_COOKIE']}; #{@csrf_session_cookie}"
      end
      current_session.custom_request(method_name.upcase, uri, params, env, &block)
    end
  end
end

# JSON request helpers shared by every mobile API spec. These were previously
# defined identically in six separate mobile spec files.
module MobileApiTestHelpers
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

  def patch_json(path, body, headers = {})
    patch path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def delete_json(path, body, headers = {})
    delete path, JSON.generate(body), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end
end

# Time helpers for consistent date testing
module TimeHelpers
  # Freeze time to a consistent date for reliable testing
  def self.included(base)
    base.extend(ClassMethods)
  end

  module ClassMethods
    def freeze_time_for_testing
      let(:frozen_date) { Date.new(2024, 6, 15) } # Saturday, June 15th, 2024
      let(:frozen_time) { Time.new(2024, 6, 15, 12, 0, 0) } # Noon on the frozen date
      let(:tomorrow) { frozen_date + 1.day }
      let(:yesterday) { frozen_date - 1.day }
      let(:next_week) { frozen_date + 7.days }
      let(:last_week) { frozen_date - 7.days }
      let(:next_month) { frozen_date + 1.month }
      let(:last_month) { frozen_date - 1.month }
      let(:last_christmas) { Date.new(frozen_date.year - 1, 12, 25) }
      let(:next_christmas) { Date.new(frozen_date.year, 12, 25) }

      before do
        Timecop.freeze(frozen_time)
      end
    end
  end
end


RSpec.configure do |config|
  config.include Rack::Test::Methods
  config.include CsrfTestHelpers
  config.include MobileApiTestHelpers
  config.include FactoryBot::Syntax::Methods

  def app
    Sinatra::Application
  end

  def login_as(user, band = nil)
    # For testing, we'll use the test auth route
    # This bypasses the normal authentication flow
    if band
      # Ensure user is a member of the band
      user.bands << band unless user.bands.include?(band)
    end
    
    # Use the test auth route to set the session
    post '/test_auth', user_id: user.id, band_id: band&.id
  end

  # One-time clean before the suite. Every example runs inside a rolled-back
  # transaction (see around(:each) below), so rows never accumulate during a
  # run; this sweep only clears leftovers from interrupted runs.
  config.before(:suite) do
    # Clear in proper order to respect foreign key constraints
    # Only clear tables that exist
    begin
      LoginAttempt.delete_all
    rescue ActiveRecord::StatementInvalid
      # LoginAttempt table doesn't exist in test DB, skip
    end
    begin
      GoogleCalendarEvent.delete_all
    rescue ActiveRecord::StatementInvalid
      # Table doesn't exist in test DB, skip
    end

    begin
      PracticeAvailability.delete_all
      Practice.delete_all
    rescue ActiveRecord::StatementInvalid
      # Practice tables don't exist in test DB, skip
    end
    begin
      GigSong.delete_all
      Gig.delete_all
    rescue ActiveRecord::StatementInvalid
      # Gig tables don't exist in test DB, skip
    end
    begin
      UserBand.delete_all
    rescue ActiveRecord::StatementInvalid
      # UserBand table doesn't exist in test DB, skip
    end
    # Clear blackout dates before users
    begin
      BlackoutDate.delete_all
    rescue ActiveRecord::StatementInvalid
      # BlackoutDate table doesn't exist in test DB, skip
    end
    begin
      SongRecommendation.delete_all
    rescue ActiveRecord::StatementInvalid
      # SongRecommendation table doesn't exist in test DB, skip
    end
    begin
      SongVote.delete_all
    rescue ActiveRecord::StatementInvalid
      # SongVote table doesn't exist in test DB, skip
    end
    # Clear many-to-many relationships first
    begin
      ActiveRecord::Base.connection.execute("DELETE FROM songs_bands")
    rescue ActiveRecord::StatementInvalid
      # songs_bands table doesn't exist in test DB, skip
    end
    begin
      Song.delete_all
      Venue.delete_all
    rescue ActiveRecord::StatementInvalid
      # Song/Venue tables don't exist in test DB, skip
    end
    # Clear user's last_selected_band_id reference before deleting bands
    begin
      User.update_all(last_selected_band_id: nil)
      RefreshToken.delete_all
      SyncDeletion.delete_all
      Band.delete_all
      User.delete_all
    rescue ActiveRecord::StatementInvalid
      # User/Band tables don't exist in test DB, skip
    end
    begin
      SongCatalog.delete_all
    rescue ActiveRecord::StatementInvalid
      # SongCatalog table doesn't exist in test DB, skip
    end
  end

  # Transaction-per-example: wrap each example in a transaction on the same
  # connection the in-process Sinatra app uses, then roll it back afterwards.
  # This replaces per-example delete_all teardown (~16 statements before
  # every example) with the same isolation guarantees at a fraction of the
  # cost. Nested app-code transactions run as savepoints inside it, matching
  # how Rails transactional tests behave. The app has no after_commit
  # callbacks, specs are single-threaded, and sessions are cookie-based, so
  # rollback is safe here.
  config.around(:each) do |example|
    connection = ActiveRecord::Base.connection
    connection.begin_transaction(joinable: false, _lazy: false)
    example.run
  ensure
    connection.rollback_transaction if connection.transaction_open?
  end

  config.after(:each) do
    # Reset time after each test to prevent test contamination
    Timecop.return
  end
end

class String
  def camelize
    self.split('_').map(&:capitalize).join
  end
end
