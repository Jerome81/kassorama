class TransactionUndoService
  class Error < StandardError; end
  class AlreadyExportedError < Error; end

  def self.undo_order!(cash_register:, order:)
    ActiveRecord::Base.transaction do
      cash_register.lock!
      order.reload

      unless order.cash_register_id == cash_register.id
        raise Error, "Bestellung gehört nicht zu dieser Kasse."
      end

      unless order.completed?
        raise Error, "Nur abgeschlossene Bestellungen können rückgängig gemacht werden."
      end

      if order.exported_to_bexio?
        raise AlreadyExportedError, "Diese Bestellung wurde bereits nach Bexio exportiert und kann nicht gelöscht werden."
      end

      stock_location = cash_register.stock_location
      order.order_items.includes(:article, :variant).each do |item|
        article = item.article
        next unless article

        if stock_location && article.price_type != "free"
          stock = Stock.find_or_initialize_by(
            article: article,
            variant: item.variant,
            location: stock_location
          )
          stock.quantity = (stock.quantity || 0) + item.quantity.to_i
          stock.save!
        end

        new_sales_count = [(article.sales_count || 0) - item.quantity.to_i, 0].max
        article.update!(sales_count: new_sales_count)
      end

      if order.payment_method == "cash"
        cash_paid = [(order.total_amount || 0).to_f - order.voucher_amount, 0.0].max.round(2)
        cash_register.amount = ((cash_register.amount || 0).to_f - cash_paid).round(2)
        cash_register.save!
      end

      order.associated_entries.where(exported_at: nil).destroy_all
      order.destroy!
    end
  end

  def self.undo_transaction!(cash_register:, transaction:)
    ActiveRecord::Base.transaction do
      cash_register.lock!
      transaction.reload

      unless transaction.cash_register_id == cash_register.id
        raise Error, "Transaktion gehört nicht zu dieser Kasse."
      end

      unless transaction.transaction_type == "removal"
        raise Error, "Dieser Transaktionstyp kann nicht rückgängig gemacht werden."
      end

      if transaction.exported_to_bexio?
        raise AlreadyExportedError, "Diese Transaktion wurde bereits nach Bexio exportiert und kann nicht gelöscht werden."
      end

      cash_register.amount = ((cash_register.amount || 0).to_f + (transaction.amount || 0).to_f).round(2)
      cash_register.save!

      linked_entries = transaction.entries.where(exported_at: nil)
      if linked_entries.exists?
        linked_entries.destroy_all
      else
        legacy_entry = transaction.legacy_matching_entries.where(exported_at: nil).min_by do |e|
          (e.created_at - transaction.created_at).abs
        end
        legacy_entry&.destroy!
      end

      transaction.destroy!
    end
  end
end

