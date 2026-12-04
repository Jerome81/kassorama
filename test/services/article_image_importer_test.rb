require "test_helper"
require "tmpdir"

class ArticleImageImporterTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  # Minimal valid 1x1 PNG
  SAMPLE_PNG = [
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82
  ].pack("C*")

  # Minimal valid JPEG header + EOI
  SAMPLE_JPEG = [
    0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46,
    0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
    0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9
  ].pack("C*")

  # Minimal valid RIFF/WEBP header
  SAMPLE_WEBP = "RIFF\x1A\x00\x00\x00WEBPVP8L\x0D\x00\x00\x00\x2F\x00\x00\x00\x10\x07\x10\x11\x11\x88\x88\xFE\x07\x00".b

  # Minimal valid 1x1 GIF
  SAMPLE_GIF = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xFF\xFF\xFF!\xF9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;".b

  setup do
    @tax_code = TaxCode.create!(rate: 8.1)
    @article = Article.create!(
      name: "Pokemon Plüschtiere",
      sku: "sku_pokemon_plush",
      price: 20.00,
      price_type: "fixed",
      tax_code: @tax_code
    )
    @other_article = Article.create!(
      name: "Lacuna",
      sku: "sku_lacuna",
      price: 25.00,
      price_type: "fixed",
      tax_code: @tax_code
    )
  end

  test "uploads matching png images, renames them to gnp, ignores non-image and processed files, and reports missing articles" do
    Dir.mktmpdir do |dir|
      matching_path = File.join(dir, "Lacuna.png")
      missing_path = File.join(dir, "Unknown Product.png")
      already_done_png = File.join(dir, "Pokemon Plüschtiere.gnp")
      already_done_jpg = File.join(dir, "Pokemon Plüschtiere.gpj")
      ignored_txt_path = File.join(dir, "notes.txt")

      File.binwrite(matching_path, SAMPLE_PNG)
      File.binwrite(missing_path, SAMPLE_PNG)
      File.binwrite(already_done_png, SAMPLE_PNG)
      File.binwrite(already_done_jpg, SAMPLE_JPEG)
      File.binwrite(ignored_txt_path, "not an image")

      result = ArticleImageImporter.new(directory: dir).call

      assert result.success?, result.errors.join("\n")
      assert_equal 1, result.uploaded.size
      assert_equal "Lacuna", result.uploaded.first[:name]
      assert_equal @other_article.id, result.uploaded.first[:article_id]
      assert_equal ["Unknown Product"], result.not_found

      @other_article.reload
      assert @other_article.image.attached?
      assert_equal "Lacuna.png", @other_article.image.filename.to_s
      assert_equal "image/png", @other_article.image.content_type
      assert_equal SAMPLE_PNG, @other_article.image.download

      assert_not File.exist?(matching_path)
      assert File.exist?(File.join(dir, "Lacuna.gnp"))

      # Unmatched, already-processed, and non-image files remain untouched
      assert File.exist?(missing_path)
      assert File.exist?(already_done_png)
      assert File.exist?(already_done_jpg)
      assert File.exist?(ignored_txt_path)
      assert_not @article.reload.image.attached?
    end
  end

  test "supports jpg, jpeg, webp, and gif formats and renames each with reversed extension" do
    webp_article = Article.create!(
      name: "Azul Mini",
      sku: "sku_azul_mini",
      price: 18.00,
      price_type: "fixed",
      tax_code: @tax_code
    )
    gif_article = Article.create!(
      name: "Jaipur",
      sku: "sku_jaipur",
      price: 22.00,
      price_type: "fixed",
      tax_code: @tax_code
    )

    Dir.mktmpdir do |dir|
      jpg_path = File.join(dir, "Lacuna.jpg")
      jpeg_path = File.join(dir, "Pokemon Plüschtiere.JPEG")
      webp_path = File.join(dir, "Azul Mini.webp")
      gif_path = File.join(dir, "Jaipur.gif")
      missing_jpg = File.join(dir, "Missing Card.jpg")

      File.binwrite(jpg_path, SAMPLE_JPEG)
      File.binwrite(jpeg_path, SAMPLE_JPEG)
      File.binwrite(webp_path, SAMPLE_WEBP)
      File.binwrite(gif_path, SAMPLE_GIF)
      File.binwrite(missing_jpg, SAMPLE_JPEG)

      result = ArticleImageImporter.new(directory: dir).call

      assert result.success?, result.errors.join("\n")
      assert_equal 4, result.uploaded.size
      assert_equal ["Missing Card"], result.not_found

      @other_article.reload
      assert @other_article.image.attached?
      assert_equal "Lacuna.jpg", @other_article.image.filename.to_s
      assert_equal "image/jpeg", @other_article.image.content_type
      assert_not File.exist?(jpg_path)
      assert File.exist?(File.join(dir, "Lacuna.gpj"))

      @article.reload
      assert @article.image.attached?
      assert_equal "Pokemon Plüschtiere.JPEG", @article.image.filename.to_s
      assert_equal "image/jpeg", @article.image.content_type
      assert_not File.exist?(jpeg_path)
      assert File.exist?(File.join(dir, "Pokemon Plüschtiere.gepj"))

      webp_article.reload
      assert webp_article.image.attached?
      assert_equal "image/webp", webp_article.image.content_type
      assert_not File.exist?(webp_path)
      assert File.exist?(File.join(dir, "Azul Mini.pbew"))

      gif_article.reload
      assert gif_article.image.attached?
      assert_equal "image/gif", gif_article.image.content_type
      assert_not File.exist?(gif_path)
      assert File.exist?(File.join(dir, "Jaipur.fig"))

      assert File.exist?(missing_jpg)
    end
  end

  test "matches NFD unicode filenames against NFC article names and handles uppercase PNG extension" do
    Dir.mktmpdir do |dir|
      nfd_name = "Pokemon Plüschtiere".unicode_normalize(:nfd)
      nfd_path = File.join(dir, "#{nfd_name}.PNG")
      File.binwrite(nfd_path, SAMPLE_PNG)

      result = ArticleImageImporter.new(directory: dir).call

      assert result.success?, result.errors.join("\n")
      assert_equal 1, result.uploaded.size
      assert_empty result.not_found

      @article.reload
      assert @article.image.attached?
      assert_equal SAMPLE_PNG, @article.image.download

      assert_not File.exist?(nfd_path)
      assert File.exist?(File.join(dir, "#{nfd_name}.gnp"))
    end
  end

  test "replaces an existing image on an article and verifies new blob persisted" do
    @other_article.image.attach(
      io: StringIO.new(SAMPLE_PNG),
      filename: "old.png",
      content_type: "image/png"
    )
    old_blob_id = @other_article.reload.image.blob_id

    Dir.mktmpdir do |dir|
      matching_path = File.join(dir, "Lacuna.png")
      File.binwrite(matching_path, SAMPLE_PNG)

      result = ArticleImageImporter.new(directory: dir).call

      assert result.success?, result.errors.join("\n")
      assert_equal 1, result.uploaded.size
      assert_not_equal old_blob_id, @other_article.reload.image.blob_id
      assert_not File.exist?(matching_path)
      assert File.exist?(File.join(dir, "Lacuna.gnp"))
    end
  end

  test "does not rename file when file is empty" do
    Dir.mktmpdir do |dir|
      empty_path = File.join(dir, "Lacuna.png")
      File.binwrite(empty_path, "")

      result = ArticleImageImporter.new(directory: dir).call

      assert_not result.success?
      assert_empty result.uploaded
      assert_equal 1, result.errors.size
      assert_match(/File is empty/, result.errors.first)
      assert File.exist?(empty_path)
      assert_not File.exist?(File.join(dir, "Lacuna.gnp"))
      assert_not @other_article.reload.image.attached?
    end
  end

  test "does not rename file when attaching fails" do
    # Make article invalid in DB (bypassing validations) so record.save during attach fails
    @other_article.update_column(:price, -5)

    Dir.mktmpdir do |dir|
      matching_path = File.join(dir, "Lacuna.png")
      File.binwrite(matching_path, SAMPLE_PNG)

      result = ArticleImageImporter.new(directory: dir).call

      assert_not result.success?
      assert_empty result.uploaded
      assert_equal 1, result.errors.size
      assert File.exist?(matching_path)
      assert_not File.exist?(File.join(dir, "Lacuna.gnp"))
      assert_not @other_article.reload.image.attached?
    end
  end

  test "raises ArgumentError when directory does not exist" do
    assert_raises(ArgumentError) do
      ArticleImageImporter.new(directory: "/tmp/does-not-exist-produktbilder-xyz").call
    end
  end
end
