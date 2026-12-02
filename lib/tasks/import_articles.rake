namespace :articles do
  desc "Import articles and variants from CSV URL or local file path"
  task :import, [:source] => :environment do |_task, args|
    source = args[:source].presence || ENV["CSV_URL"].presence || ArticleCsvImporter::DEFAULT_URL
    puts "Importing articles from: #{source}"

    result = ArticleCsvImporter.new(source: source).call

    puts "Import finished:"
    puts "  Articles created:   #{result.articles_created}"
    puts "  Articles updated:   #{result.articles_updated}"
    puts "  Variants created:   #{result.variants_created}"
    puts "  Variants updated:   #{result.variants_updated}"
    puts "  Suppliers created:  #{result.suppliers_created}"
    puts "  Categories created: #{result.categories_created}"
    puts "  Tax codes created:  #{result.tax_codes_created}"
    puts "  Skipped rows:       #{result.skipped_rows}" if result.skipped_rows > 0

    if result.errors.any?
      warn "\nErrors (#{result.errors.size}):"
      result.errors.each { |err| warn "  - #{err}" }
      exit 1
    end
  end
end

