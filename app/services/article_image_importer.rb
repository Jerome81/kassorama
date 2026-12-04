class ArticleImageImporter
  DEFAULT_DIRECTORY = "/home/outpost/Produktbilder"
  SUPPORTED_FORMATS = {
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".webp" => "image/webp",
    ".gif" => "image/gif",
    ".avif" => "image/avif",
    ".bmp" => "image/bmp"
  }.freeze

  Result = Struct.new(
    :uploaded,
    :not_found,
    :errors,
    keyword_init: true
  ) do
    def success?
      errors.empty?
    end
  end

  def initialize(directory: DEFAULT_DIRECTORY)
    @directory = directory.to_s
  end

  def call
    unless Dir.exist?(@directory)
      raise ArgumentError, "Directory does not exist: #{@directory}"
    end

    result = Result.new(
      uploaded: [],
      not_found: [],
      errors: []
    )

    image_files.each do |file_path|
      filename = File.basename(file_path)
      article_name = File.basename(filename, File.extname(filename))
      article = find_article_by_name(article_name)

      if article.nil?
        result.not_found << article_name
        next
      end

      begin
        renamed_path = attach_and_rename!(article, file_path, filename)
        result.uploaded << {
          name: article_name,
          article_id: article.id,
          from: file_path,
          to: renamed_path
        }
      rescue StandardError => e
        result.errors << "#{filename}: #{e.message}"
      end
    end

    result
  end

  private

  def image_files
    Dir.children(@directory)
      .select { |entry| SUPPORTED_FORMATS.key?(File.extname(entry).downcase) }
      .sort
      .map { |entry| File.join(@directory, entry) }
      .select { |path| File.file?(path) }
  end

  def find_article_by_name(name)
    article = Article.find_by(name: name)
    return article if article

    normalized = name.unicode_normalize(:nfc)
    return Article.find_by(name: normalized) if normalized != name

    nil
  end

  def attach_and_rename!(article, file_path, filename)
    raise "File is empty" if File.zero?(file_path)

    raw_ext = File.extname(filename)
    ext = raw_ext.downcase
    content_type = SUPPORTED_FORMATS.fetch(ext)
    previous_blob_id = article.image.attached? ? article.image.blob_id : nil

    attached = File.open(file_path, "rb") do |io|
      article.image.attach(
        io: io,
        filename: filename,
        content_type: content_type
      )
    end

    article.reload
    new_blob = article.image.blob

    unless attached && article.errors.empty? && article.image.attached? &&
           new_blob.present? && new_blob.id != previous_blob_id &&
           new_blob.service.exist?(new_blob.key)
      details = article.errors.full_messages.presence&.join(", ") || "image attachment did not persist"
      raise "Failed to attach image to article ##{article.id} ('#{article.name}'): #{details}"
    end

    target_path = File.join(
      File.dirname(file_path),
      "#{File.basename(filename, raw_ext)}#{processed_extension_for(ext)}"
    )
    File.rename(file_path, target_path)
    target_path
  end

  def processed_extension_for(ext)
    ".#{ext.delete_prefix(".").reverse}"
  end
end

