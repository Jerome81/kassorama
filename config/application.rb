require_relative "boot"

require "rails/all"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

# Auto-load .env.production when running in production (without overwriting
# environment variables already provided by systemd or the shell).
if Rails.env.production?
  env_file = File.expand_path("../.env.production", __dir__)
  if File.readable?(env_file)
    File.foreach(env_file, encoding: "UTF-8") do |line|
      line = line.strip
      next if line.empty? || line.start_with?("#")

      key, value = line.sub(/\Aexport\s+/, "").split("=", 2)
      next if key.nil? || value.nil?

      key = key.strip
      value = value.strip
      if value.length >= 2 && ((value.start_with?('"') && value.end_with?('"')) || (value.start_with?("'") && value.end_with?("'")))
        value = value[1..-2]
      end

      ENV[key] ||= value unless key.empty?
    end
  end
end

module Kassorama
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 7.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w(assets tasks))

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    config.i18n.default_locale = :de
    config.time_zone = "Bern"
  end
end
