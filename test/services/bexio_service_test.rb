require "test_helper"
require "ostruct"

class BexioServiceTest < ActiveSupport::TestCase
  fixtures []

  setup do
    @service = BexioService.new
    Setting[:bexio_access_token] = "test-token"
    BexioAccount.find_or_create_by!(account_number: "1000") { |a| a.bexio_id = 10; a.name = "Kasse" }
    BexioAccount.find_or_create_by!(account_number: "3200") { |a| a.bexio_id = 20; a.name = "Warenertrag" }
  end

  test "fetch_next_ref_nr returns next_ref_nr from Bexio API" do
    requested = nil
    response = OpenStruct.new(code: "200", body: { next_ref_nr: "MB10001" }.to_json)

    @service.define_singleton_method(:request) do |method, url, payload = nil|
      requested = [method, url, payload]
      response
    end

    assert_equal "MB10001", @service.fetch_next_ref_nr
    assert_equal [:get, "#{BexioService::BEXIO_API_URL_30}/accounting/manual_entries/next_ref_nr", nil], requested
  end

  test "fetch_next_ref_nr raises on non-200 response or blank value" do
    @service.define_singleton_method(:request) do |_method, _url, _payload = nil|
      OpenStruct.new(code: "500", body: "Server error")
    end

    assert_raises(RuntimeError) { @service.fetch_next_ref_nr }

    @service.define_singleton_method(:request) do |_method, _url, _payload = nil|
      OpenStruct.new(code: "200", body: { next_ref_nr: "" }.to_json)
    end

    assert_raises(RuntimeError) { @service.fetch_next_ref_nr }
  end

  test "send_manual_entry uses fetched next_ref_nr as reference_nr and keeps line description" do
    next_refs = ["MB10001", "MB10002"]
    requests = []

    @service.define_singleton_method(:request) do |method, url, payload = nil|
      requests << { method: method, url: url, payload: payload }
      if method == :get && url.end_with?("/next_ref_nr")
        OpenStruct.new(code: "200", body: { next_ref_nr: next_refs.shift }.to_json)
      else
        OpenStruct.new(code: "201", body: { id: requests.size, reference_nr: payload[:reference_nr] }.to_json)
      end
    end

    lines = [
      { description: "Tagesumsatz 29.12.2026", amount: 100.0, debit_account: "1000", credit_account: "3200", tax_code: nil },
      { description: "Tagesumsatz 29.12.2026", amount: 50.0, debit_account: "1000", credit_account: "3200", tax_code: nil }
    ]

    @service.send_manual_entry(Date.new(2026, 12, 29), "Tagesumsatz 29.12.2026", lines)

    posts = requests.select { |r| r[:method] == :post }
    assert_equal 2, posts.size
    assert_equal "MB10001", posts[0][:payload][:reference_nr]
    assert_equal "Tagesumsatz 29.12.2026", posts[0][:payload][:entries].first[:description]
    assert_equal "MB10002", posts[1][:payload][:reference_nr]
    assert_equal "Tagesumsatz 29.12.2026", posts[1][:payload][:entries].first[:description]
  end
end

