# DB-backed rate limiting for authentication endpoints
# (docs/security-guidelines.md section 8). Every login attempt is recorded;
# failed attempts within the window throttle the (username, IP) pair -- and
# the IP alone, to blunt username spraying.
class LoginAttempt < ActiveRecord::Base
  FAILURE_WINDOW = 15.minutes
  MAX_FAILURES_PER_USERNAME = 8
  MAX_FAILURES_PER_IP = 20

  # Seconds until the caller may retry, or nil if not throttled.
  # Used to set the HTTP Retry-After header on 429 responses.
  def self.retry_after(username, ip_address)
    username_failures = failures_for(username: username)
    ip_failures = failures_for(ip_address: ip_address)

    binding_scope = if username_failures.size >= MAX_FAILURES_PER_USERNAME
                      username_failures
                    elsif ip_failures.size >= MAX_FAILURES_PER_IP
                      ip_failures
                    end

    return nil unless binding_scope

    oldest = binding_scope.first.attempted_at
    [(oldest + FAILURE_WINDOW - Time.current).to_i, 1].max
  end

  def self.throttled?(username, ip_address)
    !retry_after(username, ip_address).nil?
  end

  def self.record!(username:, ip_address:, user_agent:, successful:)
    create!(
      username: username.to_s[0, 255].downcase,
      ip_address: ip_address.to_s[0, 255],
      user_agent: user_agent.to_s[0, 255],
      successful: !!successful,
      attempted_at: Time.current
    )
    prune_stale_rows!
  end

  def self.failures_for(username: nil, ip_address: nil)
    scope = where(successful: false).where(attempted_at: FAILURE_WINDOW.ago..)
    scope = scope.where(username: username.to_s.downcase) if username
    scope = scope.where(ip_address: ip_address.to_s) if ip_address
    scope.order(:attempted_at)
  end

  # Login attempts are low-volume; a probabilistic sweep keeps the table
  # bounded without a background job (this app has none).
  def self.prune_stale_rows!
    where(attempted_at: ...24.hours.ago).delete_all if rand < 0.05
  end
end
