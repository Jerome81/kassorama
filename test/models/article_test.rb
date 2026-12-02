require "test_helper"

class ArticleTest < ActiveSupport::TestCase
  fixtures []

  setup do
    @tax_code = TaxCode.create!(rate: 8.1)
  end

  test "allows multiple articles with blank barcode" do
    first = Article.new(name: "Item 1", sku: "SKU-1", barcode: nil, price: 10, price_type: "fixed", tax_code: @tax_code)
    second = Article.new(name: "Item 2", sku: "SKU-2", barcode: "", price: 20, price_type: "fixed", tax_code: @tax_code)

    assert first.save, first.errors.full_messages.join(", ")
    assert second.save, second.errors.full_messages.join(", ")
  end

  test "enforces uniqueness when barcode is present" do
    Article.create!(name: "Item 1", sku: "SKU-1", barcode: "12345", price: 10, price_type: "fixed", tax_code: @tax_code)
    duplicate = Article.new(name: "Item 2", sku: "SKU-2", barcode: "12345", price: 20, price_type: "fixed", tax_code: @tax_code)

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:barcode], "ist bereits vergeben"
  end
end
