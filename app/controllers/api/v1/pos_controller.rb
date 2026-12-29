module Api
  module V1
    class PosController < BaseController
      include Rails.application.routes.url_helpers

      def health
        render json: {
          ok: true,
          server_time: Time.current.iso8601
        }
      end

      def registers
        registers = CashRegister.order(:id).map { |cr| serialize_register(cr) }
        render json: {
          ok: true,
          registers: registers
        }
      end

      def bootstrap
        cash_register = CashRegister.includes(sections: :article_sections).find(params[:cash_register_id])
        other_registers = CashRegister.where.not(id: cash_register.id).where(status: "active").order(:name)

        active_articles = Article.where(status: "active")
                                 .includes(:tax_code, :article_category, { image_attachment: :blob }, { variants: { image_attachment: :blob } })
                                 .order(:name)
                                 .to_a

        tip_article = Article.includes(:tax_code, :article_category, { image_attachment: :blob }, { variants: { image_attachment: :blob } })
                             .find_by(barcode: "tip")
        if tip_article && active_articles.none? { |a| a.id == tip_article.id }
          active_articles << tip_article
        end

        variants = active_articles.flat_map(&:variants)
        article_categories = ArticleCategory.order(:name)
        users = User.includes(image_attachment: :blob).order(:name)

        recent_orders = cash_register.orders
                                     .where(status: "completed")
                                     .includes(order_items: [:article, :variant, { article: :tax_code }])
                                     .order(updated_at: :desc)
                                     .limit(100)

        recent_transactions = Transaction.where(cash_register_id: cash_register.id)
                                         .order(created_at: :desc)
                                         .limit(200)

        exported_order_ids = Order.exported_ids_for(recent_orders)
        exported_tx_ids = Transaction.exported_ids_for(recent_transactions)

        render json: {
          ok: true,
          server_time: Time.current.iso8601,
          cash_register: serialize_register(cash_register),
          other_registers: other_registers.map { |r| { id: r.id, name: r.name, status: r.status } },
          sections: cash_register.sections.order(:id).map do |sec|
            {
              id: sec.id,
              name: sec.name,
              cash_register_id: sec.cash_register_id,
              article_sections: sec.article_sections.order(:sort_order, :id).map do |as|
                { article_id: as.article_id, sort_order: as.sort_order }
              end
            }
          end,
          article_categories: article_categories.map { |c| { id: c.id, name: c.name } },
          articles: active_articles.map { |a| serialize_article(a) },
          variants: variants.map { |v| serialize_variant(v) },
          users: users.map { |u| serialize_user(u) },
          recent_orders: recent_orders.map { |o| serialize_order(o, exported_to_bexio: exported_order_ids.include?(o.id)) },
          recent_transactions: recent_transactions.map { |t| serialize_transaction(t, exported_to_bexio: exported_tx_ids.include?(t.id)) }
        }
      end

      def sync
        cash_register = CashRegister.find(params[:cash_register_id])
        events = params[:events]
        unless events.is_a?(Array)
          render json: { ok: false, error: "events must be an array" }, status: :unprocessable_entity
          return
        end

        results = []

        events.each do |raw_event|
          event = raw_event.respond_to?(:to_unsafe_h) ? raw_event.to_unsafe_h : raw_event.to_h
          uuid = event["client_uuid"].to_s.strip
          event_type = event["event_type"].to_s.strip
          occurred_at = parse_timestamp(event["occurred_at"])
          payload = event["payload"].is_a?(Hash) ? event["payload"] : {}

          if uuid.blank?
            results << { client_uuid: uuid, status: "error", error: "Missing client_uuid" }
            next
          end

          begin
            result = case event_type
                     when "order"
                       sync_order(cash_register, uuid, occurred_at, payload)
                     when "withdrawal"
                       sync_withdrawal(cash_register, uuid, occurred_at, payload)
                     when "transfer"
                       sync_transfer(cash_register, uuid, occurred_at, payload)
                     when "cash_count"
                       sync_cash_count(cash_register, uuid, occurred_at, payload)
                     when "undo_order"
                       sync_undo_order(cash_register, uuid, payload)
                     when "undo_transaction"
                       sync_undo_transaction(cash_register, uuid, payload)
                     else
                       { client_uuid: uuid, status: "error", error: "Unknown event_type: #{event_type}" }
                     end
            results << result
          rescue StandardError => e
            Rails.logger.error("POS Sync error for #{event_type} (#{uuid}): #{e.message}")
            results << { client_uuid: uuid, status: "error", error: e.message }
          end
        end

        cash_register.reload
        render json: {
          ok: true,
          results: results,
          cash_register: serialize_register(cash_register)
        }
      end

      def undo
        cash_register = CashRegister.find(params[:cash_register_id])
        target_type = params[:target_type].to_s.strip
        server_id = params[:server_id].presence
        client_uuid = params[:client_uuid].to_s.strip.presence

        case target_type
        when "order"
          order = find_target_order(cash_register, server_id: server_id, client_uuid: client_uuid)
          unless order
            render json: {
              ok: true,
              status: "already_undone",
              cash_register: serialize_register(cash_register.reload)
            }
            return
          end
          TransactionUndoService.undo_order!(cash_register: cash_register, order: order)
          render json: {
            ok: true,
            status: "undone",
            cash_register: serialize_register(cash_register.reload)
          }
        when "transaction"
          tx = find_target_transaction(cash_register, server_id: server_id, client_uuid: client_uuid)
          unless tx
            render json: {
              ok: true,
              status: "already_undone",
              cash_register: serialize_register(cash_register.reload)
            }
            return
          end
          TransactionUndoService.undo_transaction!(cash_register: cash_register, transaction: tx)
          render json: {
            ok: true,
            status: "undone",
            cash_register: serialize_register(cash_register.reload)
          }
        else
          render json: { ok: false, error: "Ungültiger Typ: #{target_type}" }, status: :unprocessable_entity
        end
      rescue TransactionUndoService::AlreadyExportedError => e
        render json: { ok: false, error: e.message, exported_to_bexio: true }, status: :unprocessable_entity
      rescue TransactionUndoService::Error => e
        render json: { ok: false, error: e.message }, status: :unprocessable_entity
      end

      private

      def parse_timestamp(val)
        return Time.current if val.blank?
        Time.zone.parse(val.to_s) || Time.current
      rescue ArgumentError
        Time.current
      end

      def sync_order(cash_register, uuid, occurred_at, payload)
        existing = Order.find_by(client_uuid: uuid)
        if existing
          return { client_uuid: uuid, status: "already_synced", server_id: existing.id }
        end

        items_payload = Array(payload["items"])
        raise "Order has no items" if items_payload.empty?

        payment_method = payload["payment_method"].presence || "cash"
        vouchers_data = []
        if payload["vouchers"].is_a?(Array)
          payload["vouchers"].each do |entry|
            next unless entry.is_a?(Hash)
            amt = entry["amount"].to_s.tr(",", ".").to_f.round(2)
            next unless amt > 0
            vouchers_data << { code: entry["code"].to_s.strip, amount: amt }
          end
        end

        if vouchers_data.any?
          voucher_amount = vouchers_data.sum { |v| v[:amount] }.round(2)
          voucher_code = vouchers_data.map { |v| v[:code] }.reject(&:blank?).join(", ")
        else
          voucher_amount = payload["voucher_amount"].to_f.round(2)
          voucher_code = payload["voucher_code"].to_s.strip
          if voucher_amount > 0
            vouchers_data << { code: voucher_code, amount: voucher_amount }
          end
        end

        voucher_info = payload["voucher"].presence
        if voucher_info.blank? && (voucher_amount > 0 || voucher_code.present?)
          parts = []
          if vouchers_data.size > 1
            per_voucher = vouchers_data.map do |v|
              v[:code].present? ? format("%s (CHF %.2f)", v[:code], v[:amount]) : format("Gutschein (CHF %.2f)", v[:amount])
            end
            parts << per_voucher.join(", ")
          elsif voucher_code.present?
            parts << voucher_code
          end
          parts << format("Betrag: CHF %.2f", voucher_amount) if voucher_amount > 0
          voucher_info = parts.join(" - ")
        end

        stock_location = cash_register.stock_location
        booking_date = occurred_at.to_date

        created_order = nil
        ActiveRecord::Base.transaction do
          created_order = cash_register.orders.create!(
            client_uuid: uuid,
            status: "completed",
            name: payload["name"].presence,
            payment_method: payment_method,
            voucher: voucher_info,
            user_name: payload["user_name"].presence || "POS",
            total_amount: 0,
            discount: 0,
            created_at: occurred_at,
            updated_at: occurred_at
          )

          vouchers_data.each do |v|
            created_order.vouchers.create!(
              code: v[:code].presence,
              amount: v[:amount],
              redeemed_at: occurred_at
            )
          end

          built_items = items_payload.map do |item_data|
            article = Article.includes(:tax_code).find(item_data["article_id"])
            variant = item_data["variant_id"].present? ? Variant.find_by(id: item_data["variant_id"]) : nil
            qty = [item_data["quantity"].to_i, 1].max
            unit_price = item_data["unit_price"].to_f.round(2)
            gross_price = (item_data["gross_price"] || (qty * unit_price)).to_f.round(2)
            disc = item_data["discount"].to_f.round(2)
            net_price = (item_data["net_price"] || (gross_price - disc)).to_f.round(2)

            created_order.order_items.create!(
              article: article,
              variant: variant,
              quantity: qty,
              unit_price: unit_price,
              gross_price: gross_price,
              discount: disc,
              net_price: net_price,
              created_at: occurred_at,
              updated_at: occurred_at
            )
          end

          discount_amount = built_items.sum { |i| i.discount.to_f }.round(2)
          final_total = built_items.sum { |i| i.net_price.to_f }.round(2)

          effective_voucher_amount = 0.0
          voucher_ratio = 0.0
          if final_total > 0
            effective_voucher_amount = [voucher_amount, final_total].min
            voucher_ratio = effective_voucher_amount / final_total
          end

          accumulated_voucher_amount = 0.0
          built_items.each_with_index do |item, index|
            article = item.article
            if stock_location && article.price_type != "free"
              stock = Stock.find_or_initialize_by(article: article, variant: item.variant, location: stock_location)
              stock.quantity = (stock.quantity || 0) - item.quantity
              stock.save!
            end
            article.increment!(:sales_count, item.quantity)

            if index == built_items.size - 1
              amount_voucher = (effective_voucher_amount - accumulated_voucher_amount).round(2)
            else
              amount_voucher = (item.net_price.to_f * voucher_ratio).round(2)
            end

            accumulated_voucher_amount += amount_voucher
            amount_remaining = (item.net_price.to_f - amount_voucher).round(2)

            if amount_voucher != 0
              Entry.create!(
                order_id: created_order.id,
                booking_date: booking_date,
                debit_account: "2215",
                credit_account: article.booking_account,
                tax_code: article.tax_code&.rate&.to_s,
                amount: amount_voucher,
                reference_number: "#{created_order.id}/#{article.name}",
                description: "POS Sale"
              )
            end

            if amount_remaining != 0
              Entry.create!(
                order_id: created_order.id,
                booking_date: booking_date,
                debit_account: (payment_method == "cash" ? "1000" : "1030"),
                credit_account: article.booking_account,
                tax_code: article.tax_code&.rate&.to_s,
                amount: amount_remaining,
                reference_number: "#{created_order.id}/#{article.name}",
                description: "POS Sale"
              )
            end
          end

          created_order.update!(
            total_amount: final_total,
            discount: discount_amount,
            updated_at: occurred_at
          )

          if payment_method == "cash"
            cash_paid = [final_total - voucher_amount, 0.0].max.round(2)
            cash_register.lock!
            cash_register.amount = (cash_register.amount || 0).to_f + cash_paid
            cash_register.save!
          end
        end

        { client_uuid: uuid, status: "synced", server_id: created_order.id }
      end

      def sync_withdrawal(cash_register, uuid, occurred_at, payload)
        existing = Transaction.find_by(client_uuid: uuid)
        if existing
          return { client_uuid: uuid, status: "already_synced", server_id: existing.id }
        end

        amount = payload["amount"].to_f.round(2)
        reason = payload["reason"].to_s.strip
        user_name = payload["user_name"].presence || "POS"
        raise "Withdrawal amount must be positive" if amount <= 0

        tx = nil
        ActiveRecord::Base.transaction do
          cash_register.lock!
          cash_register.amount = ((cash_register.amount || 0).to_f - amount).round(2)
          cash_register.save!

          tx = Transaction.create!(
            cash_register: cash_register,
            client_uuid: uuid,
            transaction_type: "removal",
            amount: amount,
            description: reason.presence || "Entnahme",
            user_name: user_name,
            created_at: occurred_at,
            updated_at: occurred_at
          )

          Entry.create!(
            transaction_id: tx.id,
            booking_date: occurred_at.to_date,
            debit_account: "1005",
            credit_account: "1000",
            amount: amount,
            description: reason.presence || "Entnahme",
            tax_code: "",
            reference_number: "Withdrawal"
          )
        end

        { client_uuid: uuid, status: "synced", server_id: tx.id }
      end

      def sync_undo_order(cash_register, uuid, payload)
        order = find_target_order(
          cash_register,
          server_id: payload["target_server_id"].presence,
          client_uuid: payload["target_client_uuid"].to_s.strip.presence
        )
        return { client_uuid: uuid, status: "already_synced" } unless order

        TransactionUndoService.undo_order!(cash_register: cash_register, order: order)
        { client_uuid: uuid, status: "synced" }
      end

      def sync_undo_transaction(cash_register, uuid, payload)
        tx = find_target_transaction(
          cash_register,
          server_id: payload["target_server_id"].presence,
          client_uuid: payload["target_client_uuid"].to_s.strip.presence
        )
        return { client_uuid: uuid, status: "already_synced" } unless tx

        TransactionUndoService.undo_transaction!(cash_register: cash_register, transaction: tx)
        { client_uuid: uuid, status: "synced" }
      end

      def find_target_order(cash_register, server_id:, client_uuid:)
        order = cash_register.orders.find_by(id: server_id) if server_id.present?
        order ||= cash_register.orders.find_by(client_uuid: client_uuid) if client_uuid.present?
        order
      end

      def find_target_transaction(cash_register, server_id:, client_uuid:)
        tx = cash_register.transactions.find_by(id: server_id) if server_id.present?
        tx ||= cash_register.transactions.find_by(client_uuid: client_uuid) if client_uuid.present?
        tx
      end

      def sync_transfer(cash_register, uuid, occurred_at, payload)
        out_uuid = "#{uuid}:out"
        in_uuid = "#{uuid}:in"
        existing = Transaction.find_by(client_uuid: out_uuid)
        if existing
          return { client_uuid: uuid, status: "already_synced", server_id: existing.id }
        end

        amount = payload["amount"].to_f.round(2)
        target_register_id = payload["target_register_id"].to_i
        user_name = payload["user_name"].presence || "POS"
        raise "Transfer amount must be positive" if amount <= 0

        target_register = CashRegister.find(target_register_id)
        raise "Cannot transfer to same register" if target_register.id == cash_register.id

        tx_out = nil
        ActiveRecord::Base.transaction do
          # Lock in deterministic order to avoid deadlocks
          [cash_register, target_register].sort_by(&:id).each(&:lock!)

          cash_register.amount = ((cash_register.amount || 0).to_f - amount).round(2)
          target_register.amount = ((target_register.amount || 0).to_f + amount).round(2)
          cash_register.save!
          target_register.save!

          tx_out = Transaction.create!(
            cash_register: cash_register,
            client_uuid: out_uuid,
            transaction_type: "transfer to",
            amount: amount,
            description: "Transfer nach #{target_register.name}",
            user_name: user_name,
            created_at: occurred_at,
            updated_at: occurred_at
          )

          Transaction.create!(
            cash_register: target_register,
            client_uuid: in_uuid,
            transaction_type: "transfer from",
            amount: amount,
            description: "Transfer von #{cash_register.name}",
            user_name: user_name,
            created_at: occurred_at,
            updated_at: occurred_at
          )
        end

        { client_uuid: uuid, status: "synced", server_id: tx_out.id }
      end

      def sync_cash_count(cash_register, uuid, occurred_at, payload)
        existing = Transaction.find_by(client_uuid: uuid)
        if existing
          return { client_uuid: uuid, status: "already_synced", server_id: existing.id }
        end

        counted_amount = payload["total_counted"].to_f.round(2)
        user_name = payload["user_name"].presence || "POS"

        tx = nil
        ActiveRecord::Base.transaction do
          cash_register.lock!
          expected_amount = (cash_register.amount || 0).to_f.round(2)
          difference = (counted_amount - expected_amount).round(2)

          cash_register.update!(amount: counted_amount)

          tx = Transaction.create!(
            cash_register: cash_register,
            client_uuid: uuid,
            transaction_type: "reconciliation",
            amount: difference,
            description: "Kassensturz",
            user_name: user_name,
            created_at: occurred_at,
            updated_at: occurred_at
          )

          if difference.abs >= 0.005
            Entry.create!(
              transaction_id: tx.id,
              booking_date: occurred_at.to_date,
              debit_account: "1000",
              credit_account: "1006",
              amount: difference,
              description: "Kassensturz",
              tax_code: "",
              reference_number: "Kassensturz"
            )
          end
        end

        { client_uuid: uuid, status: "synced", server_id: tx.id }
      end

      def sync_undo_order(cash_register, uuid, payload)
        order = find_target_order(
          cash_register,
          server_id: payload["target_server_id"].presence,
          client_uuid: payload["target_client_uuid"].to_s.strip.presence
        )
        return { client_uuid: uuid, status: "already_synced" } unless order

        TransactionUndoService.undo_order!(cash_register: cash_register, order: order)
        { client_uuid: uuid, status: "synced" }
      end

      def sync_undo_transaction(cash_register, uuid, payload)
        tx = find_target_transaction(
          cash_register,
          server_id: payload["target_server_id"].presence,
          client_uuid: payload["target_client_uuid"].to_s.strip.presence
        )
        return { client_uuid: uuid, status: "already_synced" } unless tx

        TransactionUndoService.undo_transaction!(cash_register: cash_register, transaction: tx)
        { client_uuid: uuid, status: "synced" }
      end

      def find_target_order(cash_register, server_id:, client_uuid:)
        order = cash_register.orders.find_by(id: server_id) if server_id.present?
        order ||= cash_register.orders.find_by(client_uuid: client_uuid) if client_uuid.present?
        order
      end

      def find_target_transaction(cash_register, server_id:, client_uuid:)
        tx = cash_register.transactions.find_by(id: server_id) if server_id.present?
        tx ||= cash_register.transactions.find_by(client_uuid: client_uuid) if client_uuid.present?
        tx
      end

      def serialize_register(cr)
        {
          id: cr.id,
          name: cr.name,
          status: cr.status,
          amount: (cr.amount || 0).to_f.round(2),
          stock_location_id: cr.stock_location_id,
          precreated_tabs: cr.precreated_tabs.to_s,
          terminal_ip: cr.terminal_ip.to_s,
          terminal_port: cr.terminal_port || 4100,
          printer_ip: cr.printer_ip.to_s,
          printer_port: cr.printer_port || 8081
        }
      end

      def serialize_article(article)
        image_path = article.image.attached? ? rails_blob_path(article.image, only_path: true) : nil
        image_checksum = article.image.attached? ? article.image.blob.checksum : nil

        {
          id: article.id,
          name: article.name,
          sku: article.sku.to_s,
          barcode: article.barcode.to_s,
          price: (article.price || 0).to_f.round(2),
          price_type: article.price_type || "fixed",
          status: article.status,
          is_voucher: !!article.is_voucher,
          article_category_id: article.article_category_id,
          booking_account: article.booking_account.to_s,
          tax_rate: (article.tax_code&.rate || 0).to_f,
          picture: article.picture.to_s,
          image_path: image_path,
          image_checksum: image_checksum
        }
      end

      def serialize_user(user)
        image_path = user.image.attached? ? rails_blob_path(user.image, only_path: true) : nil
        image_checksum = user.image.attached? ? user.image.blob.checksum : nil

        {
          id: user.id,
          name: user.name,
          pin: user.pin.to_s,
          role: user.role,
          image_path: image_path,
          image_checksum: image_checksum
        }
      end

      def serialize_variant(variant)
        image_path = variant.image.attached? ? rails_blob_path(variant.image, only_path: true) : nil
        image_checksum = variant.image.attached? ? variant.image.blob.checksum : nil

        {
          id: variant.id,
          article_id: variant.article_id,
          name: variant.name,
          sku: variant.sku.to_s,
          barcode: variant.barcode.to_s,
          price: (variant.price || 0).to_f.round(2),
          picture: variant.picture.to_s,
          image_path: image_path,
          image_checksum: image_checksum
        }
      end

      def serialize_order(order, exported_to_bexio: nil)
        is_exported = exported_to_bexio.nil? ? order.exported_to_bexio? : !!exported_to_bexio
        {
          id: order.id,
          client_uuid: order.client_uuid,
          cash_register_id: order.cash_register_id,
          name: order.name,
          status: order.status,
          total_amount: (order.total_amount || 0).to_f.round(2),
          discount: (order.discount || 0).to_f.round(2),
          voucher: order.voucher.to_s,
          voucher_amount: order.voucher_amount.to_f.round(2),
          voucher_code: order.voucher_code.to_s,
          payment_method: order.payment_method.to_s,
          user_name: order.user_name.to_s,
          exported_to_bexio: is_exported,
          created_at: order.created_at&.iso8601,
          updated_at: order.updated_at&.iso8601,
          items: order.order_items.map do |item|
            gross = (item.gross_price || (item.quantity.to_i * item.unit_price.to_f)).to_f.round(2)
            disc = item.discount.to_f.round(2)
            net = (item.net_price || (gross - disc)).to_f.round(2)
            {
              article_id: item.article_id,
              variant_id: item.variant_id,
              article_name: item.article&.name || "Artikel ##{item.article_id}",
              variant_name: item.variant&.name,
              quantity: item.quantity.to_i,
              unit_price: item.unit_price.to_f.round(2),
              gross_price: gross,
              discount: disc,
              net_price: net,
              tax_rate: (item.article&.tax_code&.rate || 0).to_f,
              price_type: item.article&.price_type || "fixed"
            }
          end
        }
      end

      def serialize_transaction(tx, exported_to_bexio: nil)
        is_exported = exported_to_bexio.nil? ? tx.exported_to_bexio? : !!exported_to_bexio
        {
          id: tx.id,
          client_uuid: tx.client_uuid,
          cash_register_id: tx.cash_register_id,
          transaction_type: tx.transaction_type,
          amount: (tx.amount || 0).to_f.round(2),
          description: tx.description.to_s,
          user_name: tx.user_name.to_s,
          exported_to_bexio: is_exported,
          created_at: tx.created_at&.iso8601
        }
      end
    end
  end
end

