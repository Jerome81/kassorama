class Transaction < ApplicationRecord
  belongs_to :cash_register, optional: true
  has_many :entries, foreign_key: :transaction_id, dependent: :nullify

  def legacy_matching_entries
    return Entry.none unless transaction_type == "removal" && created_at.present?

    Entry.where(
      transaction_id: nil,
      reference_number: "Withdrawal",
      debit_account: "1005",
      credit_account: "1000",
      booking_date: created_at.to_date,
      amount: amount,
      description: description
    )
  end

  def exported_to_bexio?
    return true if exported.present?
    return true if entries.where.not(exported_at: nil).exists?

    if transaction_type == "removal" && entries.none?
      return legacy_matching_entries.where.not(exported_at: nil).exists?
    end

    false
  end

  def undoable?
    transaction_type == "removal" && !exported_to_bexio?
  end

  def self.exported_ids_for(transactions)
    tx_list = Array(transactions)
    return Set.new if tx_list.empty?

    tx_ids = tx_list.map(&:id)
    exported_ids = tx_list.select { |t| t.exported.present? }.map(&:id).to_set

    linked_entries = Entry.where(transaction_id: tx_ids).pluck(:transaction_id, :exported_at)
    linked_tx_ids = Set.new
    linked_entries.each do |tid, exp_at|
      linked_tx_ids.add(tid)
      exported_ids.add(tid) if exp_at.present?
    end

    legacy_removals = tx_list.select do |t|
      t.transaction_type == "removal" && !exported_ids.include?(t.id) && !linked_tx_ids.include?(t.id) && t.created_at.present?
    end

    if legacy_removals.any?
      dates = legacy_removals.map { |t| t.created_at.to_date }.uniq
      exported_keys = Entry.where(
        transaction_id: nil,
        reference_number: "Withdrawal",
        debit_account: "1005",
        credit_account: "1000",
        booking_date: dates
      ).where.not(exported_at: nil).pluck(:booking_date, :amount, :description).map do |bdate, amt, desc|
        [bdate, amt.to_f.round(2), desc.to_s]
      end.to_set

      legacy_removals.each do |t|
        key = [t.created_at.to_date, t.amount.to_f.round(2), t.description.to_s]
        exported_ids.add(t.id) if exported_keys.include?(key)
      end
    end

    exported_ids
  end
end
