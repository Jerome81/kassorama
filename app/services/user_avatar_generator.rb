require "net/http"
require "json"
require "base64"
require "stringio"
require "uri"

class UserAvatarGenerator
  API_BASE_URL = "https://generativelanguage.googleapis.com/v1beta/models".freeze
  DEFAULT_MODEL = "gemini-3.1-flash-image".freeze
  FALLBACK_MODELS = %w[
    gemini-3.1-flash-image-preview
    gemini-3-pro-image
  ].freeze

  MIME_EXTENSIONS = {
    "image/png" => ".png",
    "image/jpeg" => ".jpg",
    "image/jpg" => ".jpg",
    "image/webp" => ".webp",
    "image/gif" => ".gif"
  }.freeze

  class Error < StandardError; end
  class ConfigurationError < Error; end
  class NoImageError < Error; end
  class ApiError < Error
    attr_reader :status_code

    def initialize(message, status_code: nil)
      super(message)
      @status_code = status_code
    end
  end

  def self.api_key
    ENV["GEMINI_API_KEY"].presence ||
      ENV["GOOGLE_API_KEY"].presence ||
      Setting[:gemini_api_key].presence
  end

  def self.api_key_from_env?
    ENV["GEMINI_API_KEY"].present? || ENV["GOOGLE_API_KEY"].present?
  end

  def self.configured?
    api_key.present?
  end

  def self.configured_model
    ENV["GEMINI_IMAGE_MODEL"].presence ||
      Setting[:gemini_image_model].presence
  end

  def self.model_name
    configured_model || DEFAULT_MODEL
  end

  def self.prompt_for(user_name)
    "Can you create a picture of a cute, colorful cartoon animal (you choose what animal fits the name) on a white background that's a perfect fit for the name #{user_name}"
  end

  def initialize(user, api_key: nil, model: nil, http_post: nil)
    @user = user
    @api_key = api_key.presence || self.class.api_key
    @explicit_model = model.presence || self.class.configured_model
    @http_post = http_post
  end

  def prompt
    self.class.prompt_for(@user.name.to_s.strip)
  end

  def generate_and_attach!
    raise ConfigurationError, "Kein Gemini API-Key konfiguriert (GEMINI_API_KEY oder Benutzereinstellungen)." if @api_key.blank?
    raise Error, "Benutzername darf nicht leer sein." if @user.name.to_s.strip.blank?

    image_data = fetch_generated_image!
    ext = MIME_EXTENSIONS.fetch(image_data[:mime_type].to_s.downcase, ".png")
    filename = "user_#{@user.id || 'new'}_avatar#{ext}"

    @user.image.attach(
      io: StringIO.new(image_data[:bytes]),
      filename: filename,
      content_type: image_data[:mime_type]
    )

    @user.image
  end

  private

  def candidate_models
    if @explicit_model.present?
      [@explicit_model]
    else
      ([DEFAULT_MODEL] + FALLBACK_MODELS).uniq
    end
  end

  def fetch_generated_image!
    models = candidate_models
    last_error = nil

    models.each_with_index do |model, idx|
      begin
        return request_image_from_model(model)
      rescue ApiError => e
        last_error = e
        # If using defaults and a model alias returns 404, try the next fallback model
        next if e.status_code == 404 && idx < models.length - 1
        raise
      rescue NoImageError => e
        last_error = e
        # If using defaults and a model returns no image, try the next fallback model
        next if idx < models.length - 1
        raise
      end
    end

    raise last_error || Error.new("Gemini Bildgenerierung fehlgeschlagen.")
  end

  def request_image_from_model(model)
    uri = URI("#{API_BASE_URL}/#{URI.encode_www_form_component(model)}:generateContent")
    payload = {
      contents: [
        {
          parts: [
            { text: prompt }
          ]
        }
      ],
      generationConfig: {
        responseModalities: %w[IMAGE],
        imageConfig: {
          aspectRatio: "1:1"
        }
      }
    }

    status_code, body = post_json(uri, payload)
    parsed = parse_json(body)

    unless status_code >= 200 && status_code < 300
      api_msg = parsed.dig("error", "message").presence || body.to_s.truncate(300)
      raise ApiError.new("Gemini API Fehler (#{status_code}): #{api_msg}", status_code: status_code)
    end

    extract_image_from_response(parsed, model: model)
  end

  def post_json(uri, payload)
    if @http_post
      return @http_post.call(uri, payload, @api_key)
    end

    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == "https")
    http.open_timeout = 10
    http.read_timeout = 60

    req = Net::HTTP::Post.new(uri)
    req["Content-Type"] = "application/json"
    req["x-goog-api-key"] = @api_key
    req.body = JSON.generate(payload)

    res = http.request(req)
    [res.code.to_i, res.body.to_s]
  rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, SystemCallError, OpenSSL::SSL::SSLError => e
    raise Error, "Verbindung zur Gemini API fehlgeschlagen: #{e.message}"
  end

  def parse_json(body)
    return {} if body.blank?
    JSON.parse(body)
  rescue JSON::ParserError
    {}
  end

  def extract_image_from_response(parsed, model: nil)
    candidates = Array(parsed["candidates"])
    parts = candidates.flat_map { |c| Array(c.dig("content", "parts")) }

    inline = parts.filter_map { |p| p["inlineData"] || p["inline_data"] }
                  .find { |d| d.is_a?(Hash) && d["data"].present? }

    unless inline
      details = []
      details << "Modell: #{model}" if model.present?
      block_reason = parsed.dig("promptFeedback", "blockReason")
      details << "BlockReason: #{block_reason}" if block_reason.present?
      finish_reason = candidates.filter_map { |c| c["finishReason"] }.first
      details << "FinishReason: #{finish_reason}" if finish_reason.present?
      text_reply = parts.filter_map { |p| p["text"] }.join(" ").strip
      details << "Antwort: #{text_reply.truncate(160)}" if text_reply.present?
      detail_suffix = details.any? ? " (#{details.join(', ')})" : ""
      raise NoImageError, "Gemini hat kein Bild zurückgegeben#{detail_suffix}."
    end

    mime_type = inline["mimeType"] || inline["mime_type"] || "image/png"
    raw_bytes = Base64.decode64(inline["data"].to_s)
    raise Error, "Gemini hat leere Bilddaten zurückgegeben." if raw_bytes.empty?

    { bytes: raw_bytes, mime_type: mime_type }
  end
end

