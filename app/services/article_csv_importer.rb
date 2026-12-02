require "csv"
require "net/http"
require "uri"
require "bigdecimal"

class ArticleCsvImporter
  DEFAULT_URL = "https://docs.google.com/spreadsheets/d/e/2PACX-1vSXFWie0GqQYCOeeMTZ-h8Rec5Y9kQfKpCmqx1pmQsxwb-kEiB8exBWeTIBlL_1WVSHXPcyegTQU-9J/pub?gid=1623061748&single=true&output=csv"
  MAX_REDIRECTS = 5

  Result = Struct.new(
    :articles_created,
    :articles_updated,
    :variants_created,
    :variants_updated,
    :suppliers_created,
    :categories_created,
    :tax_codes_created,
    :skipped_rows,
    :errors,
    keyword_init: true
  ) do
    def success?
      errors.empty?
    end
  end

  def initialize(source: DEFAULT_URL)
    @source = source
  end

  def call
    csv_content = load_source(@source)
    import_csv(csv_content)
  end

  def import_csv(csv_content)
    result = Result.new(
      articles_created: 0,
      articles_updated: 0,
      variants_created: 0,
      variants_updated: 0,
      suppliers_created: 0,
      categories_created: 0,
      tax_codes_created: 0,
      skipped_rows: 0,
      errors: []
    )

    cleaned = csv_content.to_s.dup.force_encoding("UTF-8").sub(/\A\xEF\xBB\xBF/, "")
    rows = CSV.parse(cleaned, headers: true, header_converters: ->(h) { h.to_s.strip })

    current_article = nil

    rows.each_with_index do |row, index|
      row_number = index + 2 # Account for 1-based line numbers + header row
      name = clean_string(row["Name"])

      if name.present?
        begin
          current_article = import_article_row(row, name, result)
        rescue StandardError => e
          current_article = nil
          result.errors << "Row #{row_number} (Article '#{name}'): #{e.message}"
        end
      else
        variant_name = clean_string(row["Variants"])
        if variant_name.blank?
          result.skipped_rows += 1
          next
        end

        if current_article.nil?
          result.errors << "Row #{row_number} (Variant '#{variant_name}'): no preceding parent article"
          next
        end

        begin
          import_variant_row(row, variant_name, current_article, result)
        rescue StandardError => e
          result.errors << "Row #{row_number} (Variant '#{variant_name}'): #{e.message}"
        end
      end
    end

    result
  end

  private

  def load_source(source)
    if source.to_s.match?(/\Ahttps?:\/\//i)
      fetch_url(source)
    else
      File.read(source, encoding: "bom|utf-8")
    end
  end

  def fetch_url(url, redirects_remaining = MAX_REDIRECTS)
    raise "Too many HTTP redirects while fetching #{url}" if redirects_remaining < 0

    uri = URI.parse(url)
    response = Net::HTTP.start(
      uri.host,
      uri.port,
      use_ssl: uri.scheme == "https",
      open_timeout: 15,
      read_timeout: 30
    ) do |http|
      request = Net::HTTP::Get.new(uri)
      http.request(request)
    end

    case response
    when Net::HTTPSuccess
      response.body.dup.force_encoding("UTF-8")
    when Net::HTTPRedirection
      location = response["location"]
      raise "HTTP redirect missing Location header" if location.blank?

      next_url = URI.join(uri, location).to_s
      fetch_url(next_url, redirects_remaining - 1)
    else
      raise "Failed to fetch CSV (#{response.code} #{response.message})"
    end
  end

  def import_article_row(row, name, result)
    supplier = find_or_create_supplier(clean_string(row["Supplier"]), result)
    category = find_or_create_category(clean_string(row["ArticleCategory"]), result)
    tax_code = find_or_create_tax_code(clean_string(row["TaxCode"]), result)

    sku = [supplier&.name, category&.name, name].compact_blank.join("_")
    article = Article.find_or_initialize_by(sku: sku)
    is_new = article.new_record?

    price_type = parse_price_type(clean_string(row["PriceType"]))
    price = parse_decimal(row["Price"])
    price = BigDecimal("0") if price.nil? && price_type == "free"

    article.assign_attributes(
      name: name,
      barcode: clean_string(row["Barcode"]),
      article_category: category,
      supplier: supplier,
      price: price,
      cost: parse_decimal(row["Cost"]),
      booking_account: clean_string(row["BookingAccount"]),
      tax_code: tax_code,
      price_type: price_type,
      is_voucher: parse_boolean(row["Is_Voucher"])
    )
    article.status = "active" if article.status.blank?

    article.save!

    if is_new
      result.articles_created += 1
    else
      result.articles_updated += 1
    end

    article
  end

  def import_variant_row(row, variant_name, article, result)
    variant = article.variants.find_or_initialize_by(name: variant_name)
    is_new = variant.new_record?

    variant_price = parse_decimal(row["Price"])
    variant_price = article.price if variant_price.nil?

    variant.assign_attributes(
      barcode: clean_string(row["Barcode"]),
      price: variant_price,
      cost: parse_decimal(row["Cost"])
    )

    variant.save!

    if is_new
      result.variants_created += 1
    else
      result.variants_updated += 1
    end

    variant
  end

  def find_or_create_supplier(name, result)
    return nil if name.blank?

    supplier = Supplier.find_by(name: name)
    return supplier if supplier

    result.suppliers_created += 1
    Supplier.create!(name: name)
  end

  def find_or_create_category(name, result)
    return nil if name.blank?

    category = ArticleCategory.find_by(name: name)
    return category if category

    result.categories_created += 1
    ArticleCategory.create!(name: name)
  end

  def find_or_create_tax_code(raw_rate, result)
    rate = parse_decimal(raw_rate)
    raise ArgumentError, "TaxCode is blank" if rate.nil?

    tax_code = TaxCode.find_by(rate: rate) || TaxCode.all.find { |tc| tc.rate.present? && tc.rate.to_d == rate }
    return tax_code if tax_code

    result.tax_codes_created += 1
    TaxCode.create!(rate: rate)
  end

  def clean_string(value)
    str = value.to_s.strip
    str.empty? ? nil : str
  end

  def parse_decimal(value)
    str = clean_string(value)
    return nil if str.nil?

    normalized = str.gsub(/['\s%]/, "").sub(/\ACHF/i, "")
    normalized = normalized.tr(",", ".") if normalized.include?(",") && !normalized.include?(".")
    BigDecimal(normalized)
  end

  def parse_price_type(value)
    return "fixed" if value.blank?

    case value.downcase
    when "fixpreis", "festpreis", "fixed"
      "fixed"
    when "freier preis", "freipreis", "free"
      "free"
    else
      raise ArgumentError, "Unknown PriceType '#{value}'"
    end
  end

  def parse_boolean(value)
    str = clean_string(value)
    return false if str.nil?

    %w[true 1 yes ja].include?(str.downcase)
  end
end

