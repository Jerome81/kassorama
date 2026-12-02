class ArticlesController < ApplicationController
  before_action :set_article, only: %i[ show edit update destroy ]

  def index
    @query = params[:query].to_s.strip
    @articles = Article.includes(:tax_code)

    if @query.present?
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      @articles = @articles
        .left_joins(:variants)
        .where(
          "articles.name LIKE :q OR articles.sku LIKE :q OR articles.barcode LIKE :q OR variants.name LIKE :q OR variants.barcode LIKE :q",
          q: pattern
        )
        .distinct
    end

    @articles = @articles.order(:name)
  end

  def show
  end

  def new
    @article = Article.new
    @article.tax_code = TaxCode.find_by(rate: 8.1)
  end

  def edit
  end

  def create
    @article = Article.new(article_params)

    if @article.save
      redirect_to article_url(@article), notice: "Artikel wurde erfolgreich erstellt."
    else
      render :new, status: :unprocessable_entity
    end
  end

  def update
    if @article.update(article_params)
      redirect_to params[:return_to] || articles_url, notice: "Artikel wurde erfolgreich aktualisiert."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @article.destroy!

    redirect_to articles_url, notice: "Artikel wurde erfolgreich gelöscht."
  end

  private
    def set_article
      @article = Article.find(params[:id])
    end

    def article_params
      params.require(:article).permit(:name, :sku, :barcode, :price, :cost, :tax_code_id, :picture, :status, :price_type, :is_voucher, :article_category_id, :supplier_id, :booking_account, :image, variants_attributes: [:id, :name, :barcode, :price, :cost, :picture, :image, :_destroy])
    end
end
