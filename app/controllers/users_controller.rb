class UsersController < ApplicationController
  before_action :set_user, only: %i[ show edit update destroy generate_image remove_image ]

  # GET /users or /users.json
  def index
    @users = User.includes(image_attachment: :blob).order(:name)
    @gemini_configured = UserAvatarGenerator.configured?
    @gemini_from_env = UserAvatarGenerator.api_key_from_env?
    @gemini_api_key = Setting[:gemini_api_key]
    @gemini_image_model = Setting[:gemini_image_model]
  end

  # GET /users/1 or /users/1.json
  def show
  end

  # GET /users/new
  def new
    @user = User.new
  end

  # GET /users/1/edit
  def edit
  end

  # POST /users or /users.json
  def create
    @user = User.new(user_params)

    respond_to do |format|
      if @user.save
        image_warning = generate_initial_avatar(@user)
        notice_msg = if @user.image.attached? && image_warning.nil?
                       "Benutzer wurde erfolgreich erstellt und Profilbild generiert."
                     else
                       "Benutzer wurde erfolgreich erstellt."
                     end

        format.html do
          flash[:alert] = image_warning if image_warning.present?
          redirect_to @user, notice: notice_msg
        end
        format.json { render :show, status: :created, location: @user }
      else
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @user.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /users/1 or /users/1.json
  def update
    respond_to do |format|
      if @user.update(user_params)
        format.html { redirect_to @user, notice: "Benutzer wurde erfolgreich aktualisiert.", status: :see_other }
        format.json { render :show, status: :ok, location: @user }
      else
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @user.errors, status: :unprocessable_entity }
      end
    end
  end

  # POST /users/1/generate_image
  def generate_image
    UserAvatarGenerator.new(@user).generate_and_attach!
    respond_to do |format|
      format.html { redirect_back fallback_location: user_path(@user), notice: "Bild für #{@user.name} wurde erfolgreich generiert.", status: :see_other }
      format.json { render :show, status: :ok, location: @user }
    end
  rescue UserAvatarGenerator::Error => e
    Rails.logger.error("User avatar generation failed for user ##{@user.id}: #{e.message}")
    respond_to do |format|
      format.html { redirect_back fallback_location: user_path(@user), alert: "Bild konnte nicht generiert werden: #{e.message}", status: :see_other }
      format.json { render json: { error: e.message }, status: :unprocessable_entity }
    end
  end

  # DELETE /users/1/remove_image
  def remove_image
    @user.image.purge if @user.image.attached?
    respond_to do |format|
      format.html { redirect_back fallback_location: user_path(@user), notice: "Bild für #{@user.name} wurde entfernt.", status: :see_other }
      format.json { render :show, status: :ok, location: @user }
    end
  end

  # POST /users/gemini_settings
  def gemini_settings
    if params.key?(:gemini_api_key)
      api_key = params[:gemini_api_key].to_s.strip
      Setting[:gemini_api_key] = api_key if api_key.present? || params[:clear_api_key] == "1"
    end
    if params.key?(:gemini_image_model)
      Setting[:gemini_image_model] = params[:gemini_image_model].to_s.strip
    end

    redirect_to users_path, notice: "Gemini Einstellungen wurden gespeichert.", status: :see_other
  end

  # DELETE /users/1 or /users/1.json
  def destroy
    @user.destroy!

    respond_to do |format|
      format.html { redirect_to users_path, notice: "Benutzer wurde erfolgreich gelöscht.", status: :see_other }
      format.json { head :no_content }
    end
  end

  private
    # Use callbacks to share common setup or constraints between actions.
    def set_user
      @user = User.find(params[:id])
    end

    # Only allow a list of trusted parameters through.
    def user_params
      params.require(:user).permit(:name, :pin, :role, :image)
    end

    def generate_initial_avatar(user)
      return nil if user.image.attached?
      return nil unless UserAvatarGenerator.configured?

      UserAvatarGenerator.new(user).generate_and_attach!
      nil
    rescue UserAvatarGenerator::Error => e
      Rails.logger.error("Initial user avatar generation failed for user ##{user.id}: #{e.message}")
      "Profilbild konnte nicht automatisch generiert werden: #{e.message}"
    end
end
