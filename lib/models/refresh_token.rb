class RefreshToken < ActiveRecord::Base
  belongs_to :user

  validates :jti, presence: true, uniqueness: true

  scope :active, -> { where(revoked_at: nil).where('expires_at > ?', Time.current) }

  def revoked?
    revoked_at.present?
  end

  def active?
    !revoked? && expires_at > Time.current
  end
end
