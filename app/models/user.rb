class User < ApplicationRecord
  has_one_attached :image

  def initials
    name.to_s.split.map(&:first).join.upcase
  end
end
