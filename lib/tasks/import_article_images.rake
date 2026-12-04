namespace :articles do
  desc "Upload images (png, jpg, jpeg, webp, gif, avif, bmp) from a folder to matching articles by name and rename uploaded files"
  task :import_images, [:directory] => :environment do |_task, args|
    directory = args[:directory].presence || ENV["IMAGE_DIR"].presence || ArticleImageImporter::DEFAULT_DIRECTORY
    puts "Importing article images from: #{directory}"

    result = ArticleImageImporter.new(directory: directory).call

    if result.uploaded.any?
      puts "\nUploaded (#{result.uploaded.size}):"
      result.uploaded.each do |entry|
        puts "  - #{entry[:name]} (Article ##{entry[:article_id]}) -> #{File.basename(entry[:to])}"
      end
    end

    if result.not_found.any?
      puts "\nArticles not found (#{result.not_found.size}):"
      result.not_found.each do |name|
        puts "  - #{name}"
      end
    end

    puts "\nImage import finished:"
    puts "  Uploaded:  #{result.uploaded.size}"
    puts "  Not found: #{result.not_found.size}"
    puts "  Errors:    #{result.errors.size}" if result.errors.any?

    if result.errors.any?
      warn "\nErrors (#{result.errors.size}):"
      result.errors.each { |err| warn "  - #{err}" }
      exit 1
    end
  end
end

