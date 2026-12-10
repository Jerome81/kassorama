require "test_helper"

class SlipPrintingTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @location = Location.create!(name: "Main Store")
    @register = CashRegister.create!(
      name: "Empfang",
      status: "active",
      amount: 200.0,
      stock_location: @location,
      printer_ip: "127.0.0.1",
      printer_port: 8081
    )
    @other_register = CashRegister.create!(
      name: "Cafe",
      status: "active",
      amount: 50.0,
      stock_location: @location
    )
    @user = User.create!(name: "Max Muster", pin: "1234", role: "Admin")

    post login_url, params: { user_id: @user.id, pin: "1234" }
    follow_redirect!
  end

  test "withdraw_cash and cash_count views render print slip modal" do
    get withdraw_cash_pos_url(@register)
    assert_response :success
    assert_select "form#withdraw-cash-form", count: 1
    assert_select "#print-slip-modal", count: 1

    with_stubbed_drawer do
      get cash_count_cash_register_url(@register)
    end
    assert_response :success
    assert_select "form#cash-count-form", count: 1
    assert_select "#print-slip-modal", count: 1
  end

  test "process_withdrawal returns withdrawal slip data as JSON" do
    with_stubbed_drawer do
      post process_withdrawal_pos_url(@register),
           params: { amount: 45.50, reason: "Abschöpfen" },
           headers: { "Accept" => "application/json" }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body["success"]
    assert_equal pos_path(@register), body["redirect_url"]

    slip = body["receipt_data"]
    assert_not_nil slip
    assert_equal "withdrawal", slip["type"]
    assert_equal "BARGELD ENTNAHME", slip["title"]
    assert_equal "Empfang", slip["cash_register"]
    assert_equal "Max Muster", slip["user"]
    assert_in_delta 45.50, slip["amount"].to_f, 0.001
    assert_equal "Abschöpfen", slip["reason"]
    assert_match(/\A\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}\z/, slip["timestamp"])
  end

  test "process_withdrawal transfer returns transfer slip data as JSON" do
    with_stubbed_drawer do
      post process_withdrawal_pos_url(@register),
           params: { amount: 30.00, reason: "Nach Cafe verschieben", target_register_id: @other_register.id },
           headers: { "Accept" => "application/json" }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body["success"]

    slip = body["receipt_data"]
    assert_equal "withdrawal", slip["type"]
    assert_equal "BARGELD TRANSFER", slip["title"]
    assert_equal "Empfang", slip["cash_register"]
    assert_equal "Max Muster", slip["user"]
    assert_in_delta 30.00, slip["amount"].to_f, 0.001
    assert_equal "Transfer nach Cafe", slip["reason"]
  end

  test "save_cash_count returns slip data and creates 1000-1006 entry only when there is a difference" do
    # Exact match -> no difference -> no slip data and no Entry
    assert_no_difference("Entry.count") do
      post save_cash_count_cash_register_url(@register),
           params: { total_counted: "200.00" },
           headers: { "Accept" => "application/json" }
    end

    assert_response :success
    body_exact = JSON.parse(response.body)
    assert_equal true, body_exact["success"]
    assert_equal false, body_exact["has_difference"]
    assert_nil body_exact["receipt_data"]

    # Deficit -> has_difference true + slip data + Entry 1000 -> 1006 with negative amount
    assert_difference("Entry.count", 1) do
      post save_cash_count_cash_register_url(@register),
           params: { total_counted: "95.00" },
           headers: { "Accept" => "application/json" }
    end

    assert_response :success
    body_diff = JSON.parse(response.body)
    assert_equal true, body_diff["success"]
    assert_equal true, body_diff["has_difference"]
    assert_in_delta(-105.00, body_diff["difference"].to_f, 0.001)

    deficit_tx = Transaction.last
    deficit_entry = Entry.last
    assert_equal deficit_tx.id, deficit_entry.transaction_id
    assert_equal "1000", deficit_entry.debit_account
    assert_equal "1006", deficit_entry.credit_account
    assert_in_delta(-105.00, deficit_entry.amount.to_f, 0.001)
    assert_equal "Kassensturz", deficit_entry.description
    assert_equal "Kassensturz", deficit_entry.reference_number

    slip = body_diff["receipt_data"]
    assert_not_nil slip
    assert_equal "cash_count", slip["type"]
    assert_equal "KASSENSTURZ DIFFERENZ", slip["title"]
    assert_equal "Empfang", slip["cash_register"]
    assert_equal "Max Muster", slip["user"]
    assert_in_delta 200.00, slip["expected_amount"].to_f, 0.001
    assert_in_delta 95.00, slip["counted_amount"].to_f, 0.001
    assert_in_delta(-105.00, slip["difference"].to_f, 0.001)
    assert_includes slip["reason"], "Fehlbetrag"
    assert_match(/\A\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}\z/, slip["timestamp"])

    # Surplus -> has_difference true + positive difference + Entry 1000 -> 1006 with positive amount
    assert_difference("Entry.count", 1) do
      post save_cash_count_cash_register_url(@register),
           params: { total_counted: "200.00" },
           headers: { "Accept" => "application/json" }
    end

    assert_response :success
    body_surplus = JSON.parse(response.body)
    assert_equal true, body_surplus["has_difference"]
    assert_in_delta 105.00, body_surplus["receipt_data"]["difference"].to_f, 0.001
    assert_includes body_surplus["receipt_data"]["reason"], "Überschuss"

    surplus_tx = Transaction.last
    surplus_entry = Entry.last
    assert_equal surplus_tx.id, surplus_entry.transaction_id
    assert_equal "1000", surplus_entry.debit_account
    assert_equal "1006", surplus_entry.credit_account
    assert_in_delta 105.00, surplus_entry.amount.to_f, 0.001
  end

  test "transactions view shows reprint button for withdrawals and cash count differences only" do
    tx_removal = Transaction.create!(
      cash_register: @register,
      transaction_type: "removal",
      amount: 20.0,
      description: "Support",
      user_name: @user.name
    )
    tx_diff = Transaction.create!(
      cash_register: @register,
      transaction_type: "reconciliation",
      amount: -5.0,
      description: "Kassensturz",
      user_name: @user.name
    )
    tx_zero = Transaction.create!(
      cash_register: @register,
      transaction_type: "reconciliation",
      amount: 0.0,
      description: "Kassensturz",
      user_name: @user.name
    )

    get transactions_cash_register_url(@register)
    assert_response :success
    assert_includes response.body, "transaction_id=#{tx_removal.id}"
    assert_includes response.body, "transaction_id=#{tx_diff.id}"
    assert_not_includes response.body, "transaction_id=#{tx_zero.id}"

    printed_payloads = []
    fake_print = lambda do |ip:, port:, receipt_data:|
      printed_payloads << receipt_data
      { "success" => true, "status" => "printed", "result_message" => "Beleg erfolgreich gedruckt" }
    end

    with_stubbed_method(PrinterClient, :print, fake_print) do
      post print_receipt_pos_url(@register),
           params: { transaction_id: tx_removal.id },
           headers: { "Accept" => "application/json" }
      assert_response :success

      post print_receipt_pos_url(@register),
           params: { transaction_id: tx_diff.id, balance_after: 175.0 },
           headers: { "Accept" => "application/json" }
      assert_response :success
    end

    assert_equal 2, printed_payloads.size
    assert_equal "withdrawal", printed_payloads[0][:type]
    assert_equal "Support", printed_payloads[0][:reason]
    assert_in_delta 20.0, printed_payloads[0][:amount], 0.001

    assert_equal "cash_count", printed_payloads[1][:type]
    assert_in_delta 180.0, printed_payloads[1][:expected_amount], 0.001
    assert_in_delta 175.0, printed_payloads[1][:counted_amount], 0.001
    assert_in_delta(-5.0, printed_payloads[1][:difference], 0.001)
  end

  test "hervorholen modal allows printing parked order as rechnung and deleting parked order" do
    tax = TaxCode.create!(rate: 8.1)
    article = Article.create!(
      name: "Espresso",
      sku: "ESP-PARK-1",
      barcode: "761999000001",
      price: 4.50,
      price_type: "fixed",
      status: "active",
      tax_code: tax
    )
    parked = @register.orders.create!(status: "parked", name: "Tisch 7")
    parked.order_items.create!(
      article: article,
      quantity: 2,
      unit_price: 4.50,
      gross_price: 9.00,
      discount: 1.00,
      net_price: 8.00
    )

    get pos_url(@register)
    assert_response :success
    assert_select "#parked-orders-modal #delete-parked-btn-#{parked.id}", count: 1
    assert_select "#parked-orders-modal #print-parked-btn-#{parked.id}", count: 1
    assert_select "#parked-orders-modal #restore-btn-#{parked.id}", count: 1
    assert_includes response.body, "payment_method=rechnung"

    printed_payloads = []
    fake_print = lambda do |ip:, port:, receipt_data:|
      printed_payloads << receipt_data
      { "success" => true, "status" => "printed", "result_message" => "Quittung erfolgreich gedruckt" }
    end

    with_stubbed_method(PrinterClient, :print, fake_print) do
      post print_receipt_pos_url(@register),
           params: { order_id: parked.id, payment_method: "rechnung" },
           headers: { "Accept" => "application/json" }
    end
    assert_response :success
    assert_equal 1, printed_payloads.size
    payload = printed_payloads.first
    assert_equal "rechnung", payload[:payment_method]
    assert_equal "Tisch 7", payload[:order_name]
    assert_equal "Max Muster", payload[:cashier]
    assert_in_delta 8.00, payload[:total_amount], 0.001
    assert_in_delta 1.00, payload[:total_discount], 0.001
    assert_equal 1, payload[:items].size

    # Delete parked order destroys the order and its items
    assert_difference("Order.count", -1) do
      assert_difference("OrderItem.count", -1) do
        delete delete_parked_order_pos_url(@register, order_id: parked.id)
      end
    end
    assert_redirected_to pos_path(@register)
    assert_nil Order.find_by(id: parked.id)
  end

  private

  def with_stubbed_drawer(&block)
    with_stubbed_method(PrinterClient, :try_open_drawer, ->(_reg) { nil }, &block)
  end

  def with_stubbed_method(target, method_name, replacement)
    singleton = target.singleton_class
    original = singleton.instance_method(method_name)
    singleton.define_method(method_name) { |*args, **kwargs, &blk| replacement.call(*args, **kwargs, &blk) }
    yield
  ensure
    singleton.define_method(method_name, original)
  end
end
