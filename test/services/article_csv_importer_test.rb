require "test_helper"
require "tempfile"

class ArticleCsvImporterTest < ActiveSupport::TestCase
  fixtures []

  SAMPLE_CSV = <<~CSV
    Name,Barcode,ArticleCategory,Supplier,Price,Cost,BookingAccount,TaxCode,PriceType,Is_Voucher,Variants
    Pokemon Plüschtiere,,Shop,Thali_Max Bersinger_1,20.00,12.50,4200,8.10,Fixpreis,FALSE,
    ,,,Thali_Max Bersinger_1.1,,,4200,,Fixpreis,FALSE,Glumanda
    ,,,Thali_Max Bersinger_1.7,40.00,25.00,4200,,Fixpreis,FALSE,Glurak
    Alter Eintritt Kind,,Museum,museum_2.2,15.00,,4200,2.60,Fixpreis,FALSE,
    Gutschein,,Shop,shop_voucher,0.00,,4200,0.00,Freier Preis,TRUE,
  CSV

  setup do
    @tax_high = TaxCode.create!(rate: 8.1)
    @tax_low = TaxCode.create!(rate: 2.6)
  end

  test "imports articles, variants, suppliers, categories, and inherits variant price" do
    result = ArticleCsvImporter.new.import_csv(SAMPLE_CSV)

    assert result.success?, result.errors.join("\n")
    assert_equal 3, result.articles_created
    assert_equal 0, result.articles_updated
    assert_equal 2, result.variants_created
    assert_equal 0, result.variants_updated
    assert_equal 3, result.suppliers_created
    assert_equal 2, result.categories_created
    assert_equal 1, result.tax_codes_created # 0.00 was created

    plush = Article.find_by!(sku: "Thali_Max Bersinger_1_Shop_Pokemon Plüschtiere")
    assert_equal "Pokemon Plüschtiere", plush.name
    assert_nil plush.barcode
    assert_equal "Shop", plush.article_category.name
    assert_equal "Thali_Max Bersinger_1", plush.supplier.name
    assert_equal BigDecimal("20.00"), plush.price
    assert_equal BigDecimal("12.50"), plush.cost
    assert_equal "4200", plush.booking_account
    assert_equal @tax_high.id, plush.tax_code_id
    assert_equal "fixed", plush.price_type
    assert_equal false, plush.is_voucher
    assert_equal "active", plush.status

    glumanda = plush.variants.find_by!(name: "Glumanda")
    assert_equal BigDecimal("20.00"), glumanda.price
    assert_nil glumanda.cost

    glurak = plush.variants.find_by!(name: "Glurak")
    assert_equal BigDecimal("40.00"), glurak.price
    assert_equal BigDecimal("25.00"), glurak.cost

    voucher = Article.find_by!(sku: "shop_voucher_Shop_Gutschein")
    assert_equal "free", voucher.price_type
    assert_equal true, voucher.is_voucher
    assert_equal BigDecimal("0"), voucher.tax_code.rate
  end

  test "upserts existing articles and variants on re-run without duplicating suppliers or categories" do
    importer = ArticleCsvImporter.new
    first_result = importer.import_csv(SAMPLE_CSV)
    assert first_result.success?

    updated_csv = SAMPLE_CSV.sub("20.00,12.50", "22.00,13.00").sub("40.00,25.00", "45.00,26.00")
    second_result = importer.import_csv(updated_csv)

    assert second_result.success?, second_result.errors.join("\n")
    assert_equal 0, second_result.articles_created
    assert_equal 3, second_result.articles_updated
    assert_equal 0, second_result.variants_created
    assert_equal 2, second_result.variants_updated
    assert_equal 0, second_result.suppliers_created
    assert_equal 0, second_result.categories_created
    assert_equal 0, second_result.tax_codes_created

    plush = Article.find_by!(sku: "Thali_Max Bersinger_1_Shop_Pokemon Plüschtiere")
    assert_equal BigDecimal("22.00"), plush.price
    assert_equal BigDecimal("13.00"), plush.cost
    assert_equal BigDecimal("22.00"), plush.variants.find_by!(name: "Glumanda").price
    assert_equal BigDecimal("45.00"), plush.variants.find_by!(name: "Glurak").price
  end

  test "imports from a local CSV file path" do
    Tempfile.create(["articles", ".csv"]) do |file|
      file.write(SAMPLE_CSV)
      file.flush

      result = ArticleCsvImporter.new(source: file.path).call
      assert result.success?, result.errors.join("\n")
      assert_equal 3, result.articles_created
      assert_equal 2, result.variants_created
    end
  end

  test "reports error when variant appears without a preceding article" do
    csv = <<~CSV
      Name,Barcode,ArticleCategory,Supplier,Price,Cost,BookingAccount,TaxCode,PriceType,Is_Voucher,Variants
      ,,,sup_1,10.00,,4200,,Fixpreis,FALSE,Orphan Variant
    CSV

    result = ArticleCsvImporter.new.import_csv(csv)
    assert_not result.success?
    assert_equal 1, result.errors.size
    assert_match(/no preceding parent article/, result.errors.first)
  end
end

