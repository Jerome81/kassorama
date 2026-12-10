module Api
  module V1
    class BaseController < ActionController::Base
      protect_from_forgery with: :null_session
      before_action :authenticate_pos_token!

      rescue_from ActiveRecord::RecordNotFound do |e|
        render json: { ok: false, error: e.message }, status: :not_found
      end

      rescue_from StandardError do |e|
        Rails.logger.error("API Error: #{e.class} - #{e.message}\n#{Array(e.backtrace).first(15).join("\n")}")
        render json: { ok: false, error: e.message }, status: :internal_server_error
      end

      private

      def authenticate_pos_token!
        expected_token = ENV["POS_API_TOKEN"].presence || Setting.find_by(key: "pos_api_token")&.value.presence
        return if expected_token.blank?

        provided = request.headers["X-API-Token"].presence
        if provided.blank? && request.authorization.to_s.start_with?("Bearer ")
          provided = request.authorization.to_s.delete_prefix("Bearer ").strip
        end

        unless provided.present? && ActiveSupport::SecurityUtils.secure_compare(provided, expected_token)
          render json: { ok: false, error: "Unauthorized" }, status: :unauthorized
        end
      end
    end
  end
end

