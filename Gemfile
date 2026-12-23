source 'https://rubygems.org'

gem 'sinatra'
gem 'sinatra-activerecord'
gem 'pg'
gem 'rake'
gem 'erb'
gem 'bcrypt'
gem 'puma'
gem 'ostruct'
gem 'google-apis-calendar_v3'
gem 'googleauth'
gem 'json'
gem 'dotenv'
gem 'redis'            # Redis client (Valkey compatible)
gem 'redis-rack'       # Redis session store for Rack (more stable alternative)
gem 'connection_pool'  # Connection pooling
gem 'icalendar'        # iCalendar (.ics) file generation
gem 'irb'

# OAuth and JWT support
gem 'jwt'              # JSON Web Token handling
# OAuth is implemented directly via OauthService (lib/services/oauth_service.rb);
# the OmniAuth middleware stack was never mounted, so those gems are unused.
# erubi was previously pulled in transitively via omniauth-rails_csrf_protection
# -> actionpack; Sinatra compiles every .erb view with it, so declare it
# explicitly (stdlib ERB cannot parse several of this app's templates).
gem 'erubi'


group :development, :test do
  gem 'rspec'
  gem 'rack-test'
  gem 'factory_bot'
  gem 'faker'
  gem 'timecop'
end

gem "rackup", "~> 2.2"
