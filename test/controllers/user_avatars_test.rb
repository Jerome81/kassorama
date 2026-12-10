require "test_helper"
require "base64"

class UserAvatarsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  self.fixture_table_names = []

  SAMPLE_PNG = Base64.decode64(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  ).freeze

  setup do
    @admin = User.create!(name: "Admin Bear", pin: "0000", role: "Admin")
    @old_gemini_key = ENV["GEMINI_API_KEY"]
    @old_google_key = ENV["GOOGLE_API_KEY"]
    ENV["GEMINI_API_KEY"] = nil
    ENV["GOOGLE_API_KEY"] = nil
    Setting.where(key: %w[gemini_api_key gemini_image_model]).delete_all
  end

  teardown do
    ENV["GEMINI_API_KEY"] = @old_gemini_key
    ENV["GOOGLE_API_KEY"] = @old_google_key
  end

  def sign_in_as(user)
    post login_url, params: { user_id: user.id, pin: user.pin }
    assert_response :redirect
  end

  def with_stubbed_generator(handler)
    original_new = UserAvatarGenerator.method(:new)
    UserAvatarGenerator.define_singleton_method(:new) do |user, **kwargs|
      fake = Object.new
      fake.define_singleton_method(:generate_and_attach!) { handler.call(user) }
      fake
    end
    yield
  ensure
    UserAvatarGenerator.define_singleton_method(:new, original_new)
  end

  test "creating a user automatically generates and attaches an avatar when Gemini is configured" do
    sign_in_as(@admin)
    ENV["GEMINI_API_KEY"] = "test-key"

    called_for = nil
    with_stubbed_generator(->(user) {
      called_for = user.name
      user.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "fox.png", content_type: "image/png")
    }) do
      assert_difference("User.count", 1) do
        post users_url, params: { user: { name: "Felix Fox", pin: "4321", role: "Front" } }
      end
    end

    created = User.find_by!(name: "Felix Fox")
    assert_redirected_to user_url(created)
    assert_equal "Felix Fox", called_for
    assert created.image.attached?
  end

  test "creating a user still succeeds with flash alert if Gemini fails" do
    sign_in_as(@admin)
    ENV["GEMINI_API_KEY"] = "test-key"

    with_stubbed_generator(->(_user) { raise UserAvatarGenerator::ApiError.new("Quota exceeded", status_code: 429) }) do
      assert_difference("User.count", 1) do
        post users_url, params: { user: { name: "Berta Bee", pin: "5555", role: "Front" } }
      end
    end

    created = User.find_by!(name: "Berta Bee")
    assert_redirected_to user_url(created)
    assert_not created.image.attached?
    assert_includes flash[:alert].to_s, "Quota exceeded"
  end

  test "generate_image button endpoint generates and attaches image for existing user" do
    sign_in_as(@admin)
    user = User.create!(name: "Otto Otter", pin: "1111", role: "Front")

    with_stubbed_generator(->(u) {
      u.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "otter.png", content_type: "image/png")
    }) do
      post generate_image_user_url(user)
    end

    assert_redirected_to user_url(user)
    assert user.reload.image.attached?
    assert_includes flash[:notice].to_s, "Otto Otter"
  end

  test "gemini_settings saves API key and model in Settings" do
    sign_in_as(@admin)

    post gemini_settings_users_url, params: {
      gemini_api_key: "AIza-saved-key",
      gemini_image_model: "gemini-3.1-flash-image"
    }

    assert_redirected_to users_url
    assert_equal "AIza-saved-key", Setting[:gemini_api_key]
    assert_equal "gemini-3.1-flash-image", Setting[:gemini_image_model]
    assert UserAvatarGenerator.configured?
  end

  test "unauthenticated login screen displays user avatar and serves blob without login" do
    user_with_img = User.create!(name: "Paula Panda", pin: "2222", role: "Front")
    user_with_img.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "panda.png", content_type: "image/png")
    user_without_img = User.create!(name: "No Image", pin: "3333", role: "Front")

    get login_url
    assert_response :success

    blob_path = Rails.application.routes.url_helpers.rails_blob_path(user_with_img.image, only_path: true)
    assert_includes response.body, blob_path
    assert_includes response.body, "Paula Panda"
    assert_includes response.body, "No Image"
    assert_includes response.body, "NI"

    # Blob redirect and disk download must work without authentication (login screen & standalone POS)
    get blob_path
    assert_response :redirect
    follow_redirect!
    assert_response :success
    assert_equal SAMPLE_PNG, response.body
  end

  test "POS bootstrap API includes user image_path and image_checksum" do
    location = Location.create!(name: "Main")
    register = CashRegister.create!(name: "Empfang", status: "active", amount: 0, stock_location: location)
    user_with_img = User.create!(name: "Clara Cat", pin: "7777", role: "Front")
    user_with_img.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "cat.png", content_type: "image/png")

    get "/api/v1/pos/bootstrap", params: { cash_register_id: register.id }
    assert_response :success
    body = JSON.parse(response.body)

    clara = body["users"].find { |u| u["id"] == user_with_img.id }
    admin = body["users"].find { |u| u["id"] == @admin.id }

    assert_not_nil clara["image_path"]
    assert_equal user_with_img.image.blob.checksum, clara["image_checksum"]
    assert_nil admin["image_path"]
    assert_nil admin["image_checksum"]
  end

  test "users index, show, and edit pages render avatar and generate button" do
    sign_in_as(@admin)
    user_with_img = User.create!(name: "Mia Mouse", pin: "8888", role: "Front")
    user_with_img.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "mouse.png", content_type: "image/png")

    get users_url
    assert_response :success
    assert_includes response.body, generate_image_user_path(user_with_img)
    assert_includes response.body, generate_image_user_path(@admin)
    assert_includes response.body, remove_image_user_path(user_with_img)
    assert_not_includes response.body, remove_image_user_path(@admin)
    assert_includes response.body, "Gemini Bildgenerierung"

    get user_url(user_with_img)
    assert_response :success
    assert_includes response.body, generate_image_user_path(user_with_img)
    assert_includes response.body, remove_image_user_path(user_with_img)

    get edit_user_url(user_with_img)
    assert_response :success
    assert_includes response.body, generate_image_user_path(user_with_img)
    assert_includes response.body, remove_image_user_path(user_with_img)
  end

  test "remove_image purges attached user avatar" do
    sign_in_as(@admin)
    user = User.create!(name: "Tim Turtle", pin: "9999", role: "Front")
    user.image.attach(io: StringIO.new(SAMPLE_PNG), filename: "turtle.png", content_type: "image/png")
    assert user.image.attached?

    delete remove_image_user_url(user)
    assert_redirected_to user_url(user)
    assert_not user.reload.image.attached?
    assert_includes flash[:notice].to_s, "entfernt"
  end
end
