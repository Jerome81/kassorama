class Order < ApplicationRecord
  belongs_to :cash_register
  has_many :order_items, dependent: :destroy
  has_many :articles, through: :order_items
  has_many :entries, dependent: :nullify
  has_many :vouchers, dependent: :destroy

  accepts_nested_attributes_for :order_items
  
  enum status: { pending: 'pending', completed: 'completed', parked: 'parked' }
  validates :status, presence: true

  def associated_entries
    Entry.where(order_id: id)
         .or(Entry.where(order_id: nil).where("reference_number LIKE ?", "#{id}/%"))
  end

  def exported_to_bexio?
    return true if exported.present?

    associated_entries.where.not(exported_at: nil).exists?
  end

  def undoable?
    completed? && !exported_to_bexio?
  end

  def self.exported_ids_for(orders)
    order_list = Array(orders)
    return Set.new if order_list.empty?

    order_ids = order_list.map(&:id)
    exported_ids = order_list.select { |o| o.exported.present? }.map(&:id).to_set

    exported_ids.merge(
      Entry.where(order_id: order_ids).where.not(exported_at: nil).distinct.pluck(:order_id)
    )

    remaining_ids = order_ids.reject { |oid| exported_ids.include?(oid) }
    if remaining_ids.any?
      remaining_set = remaining_ids.to_set
      Entry.where(order_id: nil).where.not(exported_at: nil).where("reference_number LIKE '%/%'").pluck(:reference_number).each do |ref|
        if (m = ref.to_s.match(/\A(\d+)\//))
          oid = m[1].to_i
          exported_ids.add(oid) if remaining_set.include?(oid)
        end
      end
    end

    exported_ids
  end

  def voucher_amount
    return 0.0 if voucher.blank?

    if (m = voucher.to_s.match(/Betrag:\s*(?:CHF\s*)?([0-9]+(?:[.,][0-9]+)?)/i))
      m[1].tr(',', '.').to_f.round(2)
    else
      0.0
    end
  end

  def voucher_code
    return "" if voucher.blank?

    voucher.to_s.sub(/\s*-?\s*Betrag:.*$/i, "").strip
  end
end
