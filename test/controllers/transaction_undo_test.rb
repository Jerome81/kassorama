require "test_helper"

class TransactionUndoTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @location = Location.create!(name: "Main Store")
    @tax = TaxCode.create!(rate: 8.1)
    @register = CashRegister.create!(
      name: "Empfang",
      status: "active",
      amount: 100.0,
      stock_location: @location
    )
    @other_register = CashRegister.create!(
      name: "Cafe",
      status: "active",
      amount: 50.0,
      stock_location: @location
    )
    @article = Article.create!(
      name: "Espresso",
      sku: "ESP-UNDO-1",
      barcode: "761900000001",
      price: 5.00,
      price_type: "fixed",
      status: "active",
      tax_code: @tax,
      booking_account: "3200",
      sales_count: 10
    )
    @variant = Variant.create!(
      article: @article,
      name: "Double",
      sku: "ESP-UNDO-1-DBL",
      barcode: "761900000002",
      price: 7.00
    )
    @tip = Article.create!(
      name: "Trinkgeld",
      sku: "TIP-UNDO-1",
      barcode: "tip",
      price: 0.0,
      price_type: "free",
      status: "active",
      tax_code: @tax,
      booking_account: "3299",
      sales_count: 2
    )
    @stock_base = Stock.create!(article: @article, variant: nil, location: @location, quantity: 10)
    @stock_var = Stock.create!(article: @article, variant: @variant, location: @location, quantity: 5)
    @user = User.create!(name: "Tester", pin: "1234", role: "Admin")

    post login_url, params: { user_id: @user.id, pin: "1234" }
    follow_redirect!
  end

  test "process_withdrawal stores cash_register_id and links entry to transaction" do
    assert_difference("Transaction.count", 1) do
      assert_difference("Entry.count", 1) do
        post process_withdrawal_pos_url(@register), params: { amount: 25.0, reason: "Abschöpfen" }
      end
    end
    assert_redirected_to pos_path(@register)

    tx = Transaction.last
    assert_equal @register.id, tx.cash_register_id
    assert_equal "removal", tx.transaction_type
    assert_in_delta 25.0, tx.amount.to_f, 0.001
    assert_in_delta 75.0, @register.reload.amount.to_f, 0.001

    entry = Entry.last
    assert_equal tx.id, entry.transaction_id
  end

  test "undo cash order reverts cash balance, returns stock, decrements sales_count, and deletes entries" do
    order = @register.orders.create!(
      status: "completed",
      payment_method: "cash",
      total_amount: 19.0,
      discount: 0,
      voucher: "GUT5 - Betrag: CHF 5.00",
      user_name: @user.name
    )
    order.order_items.create!(article: @article, variant: nil, quantity: 2, unit_price: 5.0, gross_price: 10.0, discount: 0, net_price: 10.0)
    order.order_items.create!(article: @article, variant: @variant, quantity: 1, unit_price: 7.0, gross_price: 7.0, discount: 0, net_price: 7.0)
    order.order_items.create!(article: @tip, variant: nil, quantity: 1, unit_price: 2.0, gross_price: 2.0, discount: 0, net_price: 2.0)

    # Simulate cash register after cash payment of 14.0 (19 - 5 voucher)
    @register.update!(amount: 114.0)
    Entry.create!(order_id: order.id, booking_date: Date.current, debit_account: "1000", credit_account: "3200", amount: 14.0, reference_number: "#{order.id}/Espresso", description: "POS Sale")
    Entry.create!(order_id: order.id, booking_date: Date.current, debit_account: "2215", credit_account: "3200", amount: 5.0, reference_number: "#{order.id}/Espresso", description: "POS Sale")

    assert_difference("Order.count", -1) do
      assert_difference("Entry.count", -2) do
        delete undo_order_cash_register_url(@register, order_id: order.id)
      end
    end
    assert_redirected_to transactions_cash_register_path(@register)

    assert_in_delta 100.0, @register.reload.amount.to_f, 0.001
    assert_equal 12, @stock_base.reload.quantity
    assert_equal 6, @stock_var.reload.quantity
    assert_nil Stock.find_by(article: @tip, location: @location)
    assert_equal 7, @article.reload.sales_count
    assert_equal 1, @tip.reload.sales_count
  end

  test "undo card order returns stock but does not modify cash register balance" do
    order = @register.orders.create!(
      status: "completed",
      payment_method: "card",
      total_amount: 10.0,
      discount: 0,
      user_name: @user.name
    )
    order.order_items.create!(article: @article, variant: nil, quantity: 2, unit_price: 5.0, gross_price: 10.0, discount: 0, net_price: 10.0)
    Entry.create!(order_id: order.id, booking_date: Date.current, debit_account: "1030", credit_account: "3200", amount: 10.0, reference_number: "#{order.id}/Espresso", description: "POS Sale")

    assert_difference("Order.count", -1) do
      assert_difference("Entry.count", -1) do
        delete undo_order_cash_register_url(@register, order_id: order.id)
      end
    end
    assert_redirected_to transactions_cash_register_path(@register)

    # Cash balance untouched
    assert_in_delta 100.0, @register.reload.amount.to_f, 0.001
    # Items returned to stock
    assert_equal 12, @stock_base.reload.quantity
    assert_equal 8, @article.reload.sales_count
  end

  test "undo removal transaction adds cash back and deletes linked entry" do
    @register.update!(amount: 80.0)
    tx = Transaction.create!(
      cash_register: @register,
      transaction_type: "removal",
      amount: 20.0,
      description: "Support",
      user_name: @user.name
    )
    Entry.create!(
      transaction_id: tx.id,
      booking_date: Date.current,
      debit_account: "1005",
      credit_account: "1000",
      amount: 20.0,
      description: "Support",
      reference_number: "Withdrawal"
    )

    assert_difference("Transaction.count", -1) do
      assert_difference("Entry.count", -1) do
        delete undo_transaction_cash_register_url(@register, transaction_id: tx.id)
      end
    end
    assert_redirected_to transactions_cash_register_path(@register)
    assert_in_delta 100.0, @register.reload.amount.to_f, 0.001
  end

  test "cannot undo order or removal already exported to Bexio, nor transfer or reconciliation" do
    exported_order = @register.orders.create!(
      status: "completed",
      payment_method: "cash",
      total_amount: 5.0,
      user_name: @user.name
    )
    exported_order.order_items.create!(article: @article, quantity: 1, unit_price: 5.0, gross_price: 5.0, discount: 0, net_price: 5.0)
    # Legacy style entry (no order_id, only reference_number) marked exported_at
    Entry.create!(
      booking_date: Date.current,
      debit_account: "1000",
      credit_account: "3200",
      amount: 5.0,
      reference_number: "#{exported_order.id}/Espresso",
      description: "POS Sale",
      exported_at: Time.current
    )

    exported_removal = Transaction.create!(
      cash_register: @register,
      transaction_type: "removal",
      amount: 10.0,
      description: "Old Withdrawal",
      user_name: @user.name
    )
    Entry.create!(
      booking_date: exported_removal.created_at.to_date,
      debit_account: "1005",
      credit_account: "1000",
      amount: 10.0,
      description: "Old Withdrawal",
      reference_number: "Withdrawal",
      exported_at: Time.current
    )

    transfer_to = Transaction.create!(cash_register: @register, transaction_type: "transfer to", amount: 15.0, description: "Transfer nach Cafe", user_name: @user.name)
    transfer_from = Transaction.create!(cash_register: @register, transaction_type: "transfer from", amount: 15.0, description: "Transfer von Cafe", user_name: @user.name)
    reconciliation = Transaction.create!(cash_register: @register, transaction_type: "reconciliation", amount: -1.0, description: "Kassensturz", user_name: @user.name)

    assert_no_difference("Order.count") do
      delete undo_order_cash_register_url(@register, order_id: exported_order.id)
    end
    assert_in_delta 100.0, @register.reload.amount.to_f, 0.001
    assert_equal 10, @stock_base.reload.quantity

    [exported_removal, transfer_to, transfer_from, reconciliation].each do |tx|
      assert_no_difference("Transaction.count") do
        delete undo_transaction_cash_register_url(@register, transaction_id: tx.id)
      end
    end
    assert_in_delta 100.0, @register.reload.amount.to_f, 0.001
  end

  test "transactions view shows trash button only for unexported orders and unexported removals" do
    unexported_order = @register.orders.create!(status: "completed", payment_method: "cash", total_amount: 5.0, user_name: @user.name)
    unexported_order.order_items.create!(article: @article, quantity: 1, unit_price: 5.0, gross_price: 5.0, discount: 0, net_price: 5.0)

    exported_order = @register.orders.create!(status: "completed", payment_method: "card", total_amount: 5.0, user_name: @user.name)
    exported_order.order_items.create!(article: @article, quantity: 1, unit_price: 5.0, gross_price: 5.0, discount: 0, net_price: 5.0)
    Entry.create!(order_id: exported_order.id, booking_date: Date.current, debit_account: "1030", credit_account: "3200", amount: 5.0, reference_number: "#{exported_order.id}/Espresso", description: "POS Sale", exported_at: Time.current)

    unexported_removal = Transaction.create!(cash_register: @register, transaction_type: "removal", amount: 10.0, description: "Open Removal", user_name: @user.name)
    exported_removal = Transaction.create!(cash_register: @register, transaction_type: "removal", amount: 12.0, description: "Exported Removal", user_name: @user.name)
    Entry.create!(transaction_id: exported_removal.id, booking_date: Date.current, debit_account: "1005", credit_account: "1000", amount: 12.0, description: "Exported Removal", reference_number: "Withdrawal", exported_at: Time.current)

    transfer_to = Transaction.create!(cash_register: @register, transaction_type: "transfer to", amount: 5.0, description: "Transfer nach Cafe", user_name: @user.name)
    transfer_from = Transaction.create!(cash_register: @register, transaction_type: "transfer from", amount: 5.0, description: "Transfer von Cafe", user_name: @user.name)
    reconciliation = Transaction.create!(cash_register: @register, transaction_type: "reconciliation", amount: 0.0, description: "Kassensturz", user_name: @user.name)

    get transactions_cash_register_url(@register)
    assert_response :success

    assert_includes response.body, undo_order_cash_register_path(@register, order_id: unexported_order.id)
    assert_not_includes response.body, undo_order_cash_register_path(@register, order_id: exported_order.id)
    assert_includes response.body, undo_transaction_cash_register_path(@register, transaction_id: unexported_removal.id)
    assert_not_includes response.body, undo_transaction_cash_register_path(@register, transaction_id: exported_removal.id)
    assert_not_includes response.body, undo_transaction_cash_register_path(@register, transaction_id: transfer_to.id)
    assert_not_includes response.body, undo_transaction_cash_register_path(@register, transaction_id: transfer_from.id)
    assert_not_includes response.body, undo_transaction_cash_register_path(@register, transaction_id: reconciliation.id)
  end

  test "transactions view uses custom credit card warning popup for card orders" do
    card_order = @register.orders.create!(status: "completed", payment_method: "card", total_amount: 10.0, user_name: @user.name)
    card_order.order_items.create!(article: @article, quantity: 2, unit_price: 5.0, gross_price: 10.0, discount: 0, net_price: 10.0)

    cash_order = @register.orders.create!(status: "completed", payment_method: "cash", total_amount: 5.0, user_name: @user.name)
    cash_order.order_items.create!(article: @article, quantity: 1, unit_price: 5.0, gross_price: 5.0, discount: 0, net_price: 5.0)

    get transactions_cash_register_url(@register)
    assert_response :success

    assert_select "#card-undo-confirm-modal", count: 1
    assert_includes response.body, "Die Kreditkarten Zahlung wird durch das Löschen der Buchung NICHT rückgängig gemacht. Wenn diese rückgängig gemacht werden soll, bitte die Geschäftsleitung informieren."
    assert_select "#card-undo-cancel-btn", text: "Abbrechen"
    assert_select "#card-undo-confirm-btn", text: "Transaktion löschen"

    # Card order uses custom modal trigger rather than turbo_confirm
    assert_select "form#undo-card-form-#{card_order.id}[data-card-undo-confirm='true']", count: 1
    assert_select "form#undo-card-form-#{card_order.id} button[type='button'][onclick=\"openCardUndoModal('undo-card-form-#{card_order.id}')\"]", count: 1
    assert_select "form#undo-card-form-#{card_order.id}[data-turbo-confirm]", count: 0

    # Cash order keeps standard turbo_confirm
    assert_select "form[action='#{undo_order_cash_register_path(@register, order_id: cash_order.id)}'][data-turbo-confirm]", count: 1
  end

  test "API undo endpoint and offline sync undo events work and enforce Bexio export protection" do
    # 1. Create order and removal via sync API
    post "/api/v1/pos/sync", params: {
      cash_register_id: @register.id,
      events: [
        {
          client_uuid: "api-order-1",
          event_type: "order",
          occurred_at: Time.current.iso8601,
          payload: {
            payment_method: "cash",
            user_name: "Tester",
            items: [{ article_id: @article.id, quantity: 2, unit_price: 5.0, gross_price: 10.0, discount: 0.0, net_price: 10.0 }]
          }
        },
        {
          client_uuid: "api-wd-1",
          event_type: "withdrawal",
          occurred_at: Time.current.iso8601,
          payload: { amount: 15.0, reason: "Support", user_name: "Tester" }
        }
      ]
    }, as: :json
    assert_response :success
    # 100 + 10 - 15 = 95
    assert_in_delta 95.0, @register.reload.amount.to_f, 0.001
    assert_equal 8, @stock_base.reload.quantity

    order = Order.find_by!(client_uuid: "api-order-1")
    wd = Transaction.find_by!(client_uuid: "api-wd-1")

    # Bootstrap reports exported_to_bexio: false
    get "/api/v1/pos/bootstrap", params: { cash_register_id: @register.id }
    assert_response :success
    boot = JSON.parse(response.body)
    assert_equal false, boot["recent_orders"].find { |o| o["id"] == order.id }["exported_to_bexio"]
    assert_equal false, boot["recent_transactions"].find { |t| t["id"] == wd.id }["exported_to_bexio"]

    # Mark withdrawal's entry as exported to Bexio -> undo must return 422 with exported_to_bexio: true
    wd.entries.update_all(exported_at: Time.current)
    post "/api/v1/pos/undo", params: {
      cash_register_id: @register.id,
      target_type: "transaction",
      server_id: wd.id
    }, as: :json
    assert_response :unprocessable_entity
    err_body = JSON.parse(response.body)
    assert_equal true, err_body["exported_to_bexio"]

    # Undo unexported order via /api/v1/pos/undo
    post "/api/v1/pos/undo", params: {
      cash_register_id: @register.id,
      target_type: "order",
      server_id: order.id
    }, as: :json
    assert_response :success
    assert_in_delta 85.0, @register.reload.amount.to_f, 0.001
    assert_equal 10, @stock_base.reload.quantity
    assert_nil Order.find_by(id: order.id)

    # Second undo is idempotent
    post "/api/v1/pos/undo", params: {
      cash_register_id: @register.id,
      target_type: "order",
      server_id: order.id
    }, as: :json
    assert_response :success
    assert_equal "already_undone", JSON.parse(response.body)["status"]

    # Offline sync undo_transaction for a fresh unexported withdrawal
    post "/api/v1/pos/sync", params: {
      cash_register_id: @register.id,
      events: [
        {
          client_uuid: "api-wd-2",
          event_type: "withdrawal",
          occurred_at: Time.current.iso8601,
          payload: { amount: 5.0, reason: "Kaffee", user_name: "Tester" }
        }
      ]
    }, as: :json
    assert_response :success
    assert_in_delta 80.0, @register.reload.amount.to_f, 0.001

    post "/api/v1/pos/sync", params: {
      cash_register_id: @register.id,
      events: [
        {
          client_uuid: "undo-ev-1",
          event_type: "undo_transaction",
          occurred_at: Time.current.iso8601,
          payload: { target_client_uuid: "api-wd-2" }
        }
      ]
    }, as: :json
    assert_response :success
    assert_equal "synced", JSON.parse(response.body)["results"][0]["status"]
    assert_in_delta 85.0, @register.reload.amount.to_f, 0.001
    assert_nil Transaction.find_by(client_uuid: "api-wd-2")
  end
end

