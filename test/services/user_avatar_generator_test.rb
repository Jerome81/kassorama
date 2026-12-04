require "test_helper"
require "base64"

class UserAvatarGeneratorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  self.fixture_table_names = []

  SAMPLE_PNG = Base64.decode64(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  ).freeze

  setup do
    @user = User.create!(name: "Leo Lion", pin: "1234", role: "Front")
  end

  test "builds the exact requested prompt for a user name" do
    expected = "Can you create a picture of a cute, colorful cartoon animal (you choose what animal fits the name) on a white background that's a perfect fit for the name Leo Lion"
    assert_equal expected, UserAvatarGenerator.prompt_for("Leo Lion")
    assert_equal expected, UserAvatarGenerator.new(@user, api_key: "test-key").prompt
  end

  test "generates image via Gemini REST API and attaches it to user" do
    captured = {}
    fake_post = lambda do |uri, payload, api_key|
      captured[:uri] = uri.to_s
      captured[:payload] = payload
      captured[:api_key] = api_key
      body = JSON.generate({
        candidates: [
          {
            content: {
              parts: [
                { text: "Here is a cute cartoon lion!" },
                {
                  inlineData: {
                    mimeType: "image/png",
                    data: Base64.strict_encode64(SAMPLE_PNG)
                  }
                }
              ]
            }
          }
        ]
      })
      [200, body]
    end

    generator = UserAvatarGenerator.new(@user, api_key: "secret-key", model: "gemini-3.1-flash-image", http_post: fake_post)
    generator.generate_and_attach!

    assert_equal "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent", captured[:uri]
    assert_equal "secret-key", captured[:api_key]
    assert_equal UserAvatarGenerator.prompt_for("Leo Lion"), captured[:payload][:contents][0][:parts][0][:text]
    assert_equal %w[IMAGE], captured[:payload][:generationConfig][:responseModalities]
    assert_equal "1:1", captured[:payload][:generationConfig][:imageConfig][:aspectRatio]

    @user.reload
    assert @user.image.attached?
    assert_equal "image/png", @user.image.blob.content_type
    assert_equal SAMPLE_PNG, @user.image.download
  end

  test "falls back to next model when default model returns 404" do
    attempted_urls = []
    fake_post = lambda do |uri, _payload, _api_key|
      attempted_urls << uri.to_s
      if attempted_urls.length == 1
        [404, JSON.generate({ error: { message: "Model not found" } })]
      else
        body = JSON.generate({
          candidates: [
            {
              content: {
                parts: [
                  { inlineData: { mimeType: "image/jpeg", data: Base64.strict_encode64(SAMPLE_PNG) } }
                ]
              }
            }
          ]
        })
        [200, body]
      end
    end

    old_model = ENV["GEMINI_IMAGE_MODEL"]
    ENV["GEMINI_IMAGE_MODEL"] = nil
    Setting.where(key: "gemini_image_model").delete_all
    begin
      UserAvatarGenerator.new(@user, api_key: "secret-key", http_post: fake_post).generate_and_attach!
      assert_equal 2, attempted_urls.length
      assert_includes attempted_urls[0], UserAvatarGenerator::DEFAULT_MODEL
      assert_includes attempted_urls[1], UserAvatarGenerator::FALLBACK_MODELS.first
      assert @user.reload.image.attached?
      assert @user.image.filename.to_s.end_with?(".jpg")
    ensure
      ENV["GEMINI_IMAGE_MODEL"] = old_model
    end
  end

  test "raises ConfigurationError when API key is missing" do
    old_gemini = ENV["GEMINI_API_KEY"]
    old_google = ENV["GOOGLE_API_KEY"]
    ENV["GEMINI_API_KEY"] = nil
    ENV["GOOGLE_API_KEY"] = nil
    Setting.where(key: "gemini_api_key").delete_all
    begin
      assert_raises(UserAvatarGenerator::ConfigurationError) do
        UserAvatarGenerator.new(@user).generate_and_attach!
      end
    ensure
      ENV["GEMINI_API_KEY"] = old_gemini
      ENV["GOOGLE_API_KEY"] = old_google
    end
  end

  test "raises ApiError on non-success response and Error when no image part is returned" do
    error_post = ->(_uri, _payload, _key) { [403, JSON.generate({ error: { message: "API key invalid" } })] }
    err = assert_raises(UserAvatarGenerator::ApiError) do
      UserAvatarGenerator.new(@user, api_key: "bad", http_post: error_post).generate_and_attach!
    end
    assert_includes err.message, "API key invalid"

    text_only_post = ->(_uri, _payload, _key) { [200, JSON.generate({ candidates: [{ finishReason: "NO_IMAGE", content: { parts: [{ text: "No image" }] } }] })] }
    no_img_err = assert_raises(UserAvatarGenerator::NoImageError) do
      UserAvatarGenerator.new(@user, api_key: "ok", model: "gemini-3.1-flash-image", http_post: text_only_post).generate_and_attach!
    end
    assert_includes no_img_err.message, "NO_IMAGE"
    assert_includes no_img_err.message, "No image"
  end
end
