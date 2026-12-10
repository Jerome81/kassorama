require "test_helper"

class Api::V1::PosControllerTest < ActionDispatch::IntegrationTest
  # Avoid loading stale legacy fixtures (e.g., articles.yml referencing removed mwst column)
  self.fixture_table_names = []

  setup do
    @location = Location.create!(name: "Main Store")
    @tax = TaxCode.create!(rate: 8.1)
    @category = ArticleCategory.create!(name: "Drinks")
    @register = CashRegister.create!(
      name: "Empfang",
      status: "active",
      amount: 150.0,
      stock_location: @location,
      precreated_tabs: "Tisch 1, Tisch 2",
      terminal_ip: "127.0.0.1",
      terminal_port: 4100,
      printer_ip: "127.0.0.1",
      printer_port: 8081
    )
    @other_register = CashRegister.create!(
      name: "Cafe",
      status: "active",
      amount: 50.0,
      stock_location: @location
    )
    @section = Section.create!(name: "Drinks", cash_register: @register)
    @article = Article.create!(
      name: "Espresso",
      sku: "ESP-001",
      barcode: "761000000001",
      price: 4.50,
      price_type: "fixed",
      status: "active",
      tax_code: @tax,
      article_category: @category,
      booking_account: "3200",
      sales_count: 0
    )
    @tip_article = Article.create!(
      name: "Trinkgeld",
      sku: "TIP-001",
      barcode: "tip",
      price: 0.0,
      price_type: "free",
      status: "active",
      tax_code: @tax,
      booking_account: "3299",
      sales_count: 0
    )
    @variant = Variant.create!(
      article: @article,
      name: "Double",
      sku: "ESP-001-DBL",
      barcode: "761000000002",
      price: 6.00
    )
    ArticleSection.create!(article: @article, section: @section, sort_order: 1)
    Stock.create!(article: @article, variant: nil, location: @location, quantity: 10)
    @user = User.create!(name: "Alice Tester", pin: "1234", role: "Front")
  end

  test "health endpoint returns ok" do
    get "/api/v1/pos/health"
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body["ok"]
    assert body["server_time"].present?
  end

  test "token authentication enforces X-API-Token when POS_API_TOKEN is set" do
    old_token = ENV["POS_API_TOKEN"]
    ENV["POS_API_TOKEN"] = "secret-pos-token"
    begin
      get "/api/v1/pos/registers"
      assert_response :unauthorized

      get "/api/v1/pos/registers", headers: { "X-API-Token" => "wrong" }
      assert_response :unauthorized

      get "/api/v1/pos/registers", headers: { "X-API-Token" => "secret-pos-token" }
      assert_response :success

      get "/api/v1/pos/registers", headers: { "Authorization" => "Bearer secret-pos-token" }
      assert_response :success
    ensure
      ENV["POS_API_TOKEN"] = old_token
    end
  end

  test "bootstrap returns register, sections, articles, variants, users, and other registers" do
    get "/api/v1/pos/bootstrap", params: { cash_register_id: @register.id }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body["ok"]
    assert_equal "Empfang", body["cash_register"]["name"]
    assert_equal 150.0, body["cash_register"]["amount"]
    assert_equal "Tisch 1, Tisch 2", body["cash_register"]["precreated_tabs"]
    assert body["other_registers"].any? { |r| r["id"] == @other_register.id }
    assert_equal 1, body["sections"].length
    assert body["articles"].any? { |a| a["id"] == @article.id && a["tax_rate"] == 8.1 }
    assert body["articles"].any? { |a| a["barcode"] == "tip" }
    assert body["variants"].any? { |v| v["id"] == @variant.id }
    assert body["users"].any? { |u| u["name"] == "Alice Tester" && u["pin"] == "1234" }
  end

  test "sync processes order idempotently and updates stock, entries, sales_count, and cash register" do
    uuid = "order-uuid-001"
    payload = {
      cash_register_id: @register.id,
      events: [
        {
          client_uuid: uuid,
          event_type: "order",
          occurred_at: "2026-12-03T10:00:00+01:00",
          payload: {
            name: "Tisch 1",
            payment_method: "cash",
            voucher_amount: 2.00,
            voucher_code: "GUT10",
            user_name: "Alice Tester",
            items: [
              {
                article_id: @article.id,
                variant_id: nil,
                quantity: 2,
                unit_price: 4.50,
                gross_price: 9.00,
                discount: 0.50,
                net_price: 8.50
              }
            ]
          }
        }
      ]
    }

    assert_difference("Order.count", 1) do
      assert_difference("Entry.count", 2) do
        post "/api/v1/pos/sync", params: payload, as: :json
      end
    end
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "synced", body["results"][0]["status"]

    @register.reload
    # 150.0 + (8.50 - 2.00) = 156.50
    assert_in_delta 156.50, @register.amount.to_f, 0.001

    stock = Stock.find_by(article: @article, variant: nil, location: @location)
    assert_equal 8, stock.quantity
    assert_equal 2, @article.reload.sales_count

    # Second identical sync must be idempotent
    assert_no_difference("Order.count") do
      assert_no_difference("Entry.count") do
        post "/api/v1/pos/sync", params: payload, as: :json
      end
    end
    assert_response :success
    body2 = JSON.parse(response.body)
    assert_equal "already_synced", body2["results"][0]["status"]
    assert_in_delta 156.50, @register.reload.amount.to_f, 0.001
  end

  test "sync processes withdrawal, transfer, and cash_count in order idempotently" do
    payload = {
      cash_register_id: @register.id,
      events: [
        {
          client_uuid: "wd-uuid-001",
          event_type: "withdrawal",
          occurred_at: "2026-12-03T10:10:00+01:00",
          payload: { amount: 20.0, reason: "Abschöpfen", user_name: "Alice Tester" }
        },
        {
          client_uuid: "tr-uuid-001",
          event_type: "transfer",
          occurred_at: "2026-12-03T10:15:00+01:00",
          payload: { amount: 30.0, target_register_id: @other_register.id, user_name: "Alice Tester" }
        },
        {
          client_uuid: "cc-uuid-001",
          event_type: "cash_count",
          occurred_at: "2026-12-03T10:20:00+01:00",
          payload: { total_counted: 98.50, user_name: "Alice Tester" }
        }
      ]
    }

    post "/api/v1/pos/sync", params: payload, as: :json
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal %w[synced synced synced], body["results"].map { |r| r["status"] }

    # Register started at 150 -> -20 (130) -> -30 (100) -> counted 98.50 (diff -1.50)
    assert_in_delta 98.50, @register.reload.amount.to_f, 0.001
    # Other register started at 50 -> +30 = 80
    assert_in_delta 80.00, @other_register.reload.amount.to_f, 0.001

    reconciliation = Transaction.find_by(client_uuid: "cc-uuid-001")
    assert_not_nil reconciliation
    assert_equal @register.id, reconciliation.cash_register_id
    assert_in_delta(-1.50, reconciliation.amount.to_f, 0.001)

    cc_entry = Entry.find_by(transaction_id: reconciliation.id)
    assert_not_nil cc_entry
    assert_equal "1000", cc_entry.debit_account
    assert_equal "1006", cc_entry.credit_account
    assert_in_delta(-1.50, cc_entry.amount.to_f, 0.001)
    assert_equal Date.new(2026, 12, 3), cc_entry.booking_date

    # Zero-difference cash_count should NOT create an Entry
    assert_no_difference("Entry.count") do
      post "/api/v1/pos/sync", params: {
        cash_register_id: @register.id,
        events: [
          {
            client_uuid: "cc-uuid-zero",
            event_type: "cash_count",
            occurred_at: "2026-12-03T10:25:00+01:00",
            payload: { total_counted: 98.50, user_name: "Alice Tester" }
          }
        ]
      }, as: :json
    end
    assert_response :success

    # Replay must be idempotent
    assert_no_difference("Entry.count") do
      post "/api/v1/pos/sync", params: payload, as: :json
    end
    assert_response :success
    body2 = JSON.parse(response.body)
    assert_equal %w[already_synced already_synced already_synced], body2["results"].map { |r| r["status"] }
    assert_in_delta 98.50, @register.reload.amount.to_f, 0.001
    assert_in_delta 80.00, @other_register.reload.amount.to_f, 0.001
  end
end
