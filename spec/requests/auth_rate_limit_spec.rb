require_relative '../spec_helper'

RSpec.describe 'Login attempt rate limiting', type: :request do
  let(:user) { create(:user, username: 'ratelimit_user') }
  let(:login_password) { 'password123' }
  let(:wrong_password) { 'totally_wrong_pass' }

  def post_mobile_token(username:, password:)
    post '/api/mobile/auth/token',
         JSON.generate({ username: username, password: password }),
         { 'CONTENT_TYPE' => 'application/json' }
  end

  def fail_mobile_token(times:, username: user.username)
    times.times { post_mobile_token(username: username, password: wrong_password) }
  end

  it 'returns 429 after repeated failures on the mobile token endpoint' do
    fail_mobile_token(times: LoginAttempt::MAX_FAILURES_PER_USERNAME)

    post_mobile_token(username: user.username, password: login_password)

    expect(last_response.status).to eq(429)
    expect(last_response.headers['Retry-After']).to be_present
    body = JSON.parse(last_response.body)
    expect(body['error']).to include('Too many login attempts')
  end

  it 'does not throttle a normal successful login' do
    fail_mobile_token(times: LoginAttempt::MAX_FAILURES_PER_USERNAME - 1)

    post_mobile_token(username: user.username, password: login_password)

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)['success']).to be true
  end

  it 'blocks username spraying from a single IP' do
    LoginAttempt::MAX_FAILURES_PER_IP.times do |n|
      post_mobile_token(username: "spray_user_#{n}", password: wrong_password)
    end

    post_mobile_token(username: user.username, password: login_password)

    expect(last_response.status).to eq(429)
  end

  it 'stops throttling once the failure window passes' do
    fail_mobile_token(times: LoginAttempt::MAX_FAILURES_PER_USERNAME)

    Timecop.travel(Time.current + LoginAttempt::FAILURE_WINDOW + 5.seconds) do
      post_mobile_token(username: user.username, password: login_password)

      expect(last_response.status).to eq(200)
    end
  end

  it 'renders a 429 page on the web login' do
    LoginAttempt::MAX_FAILURES_PER_USERNAME.times do
      post '/login', username: user.username, password: wrong_password
    end

    post '/login', username: user.username, password: login_password

    expect(last_response.status).to eq(429)
    expect(last_response.body).to include('Too many login attempts')
  end

  it 'returns 429 JSON from the session API login' do
    LoginAttempt::MAX_FAILURES_PER_USERNAME.times do
      post '/api/auth/login', username: user.username, password: wrong_password
    end

    post '/api/auth/login', username: user.username, password: login_password

    expect(last_response.status).to eq(429)
    expect(JSON.parse(last_response.body)['error']).to include('Too many login attempts')
  end

  it 'records both successes and failures for auditing' do
    fail_mobile_token(times: 1)
    post_mobile_token(username: user.username, password: login_password)

    attempts = LoginAttempt.where(username: user.username).order(:created_at)
    expect(attempts.count).to eq(2)
    expect(attempts.first.successful).to be false
    expect(attempts.last.successful).to be true
  end
end
