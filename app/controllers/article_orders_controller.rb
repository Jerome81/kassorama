class ArticleOrdersController < ApplicationController
  DEACTIVATE_CATEGORIES = ["Spiele", "Merch", "Bücher", "Plüsch"].freeze

  def index
    range = 30.days.ago.beginning_of_day..Time.current.end_of_day

    # 1. Section: Inaktivieren
    category_ids = ArticleCategory.where(name: DEACTIVATE_CATEGORIES).pluck(:id)
    deactivate_candidates = Article.where(status: 'active', price_type: 'fixed')
                                   .where(article_category_id: category_ids)
                                   .where(is_voucher: [false, nil])
                                   .includes(:article_category, :supplier, :stocks, :variants)
                                   .order(:name)

    @to_deactivate = []
    deactivate_candidates.each do |article|
      stocks_by_variant = article.stocks.group_by(&:variant_id)

      if article.variants.any?
        zero_variants = article.variants.sort_by(&:name).select do |variant|
          v_stocks = stocks_by_variant[variant.id] || []
          v_stocks.all? { |s| s.quantity.to_i == 0 }
        end

        if zero_variants.any?
          all_variants_zero = zero_variants.size == article.variants.size
          @to_deactivate << {
            article: article,
            show_checkbox: all_variants_zero,
            variants: zero_variants
          }
        end
      else
        a_stocks = stocks_by_variant[nil] || []
        if a_stocks.all? { |s| s.quantity.to_i == 0 }
          @to_deactivate << {
            article: article,
            show_checkbox: true,
            variants: []
          }
        end
      end
    end

    # 2. Section: Nachbestellen
    @keller_location = Location.where("LOWER(TRIM(name)) = ?", "keller").first
    @shop_location = Location.where("LOWER(TRIM(name)) = ?", "shop").first
    @to_reorder = []

    if @keller_location && @shop_location
      sales_by_key = OrderItem.joins(:order)
                              .where(orders: { status: 'completed', created_at: range })
                              .group(:article_id, :variant_id)
                              .sum(:quantity)

      stock_by_key = Stock.where(location_id: [@keller_location.id, @shop_location.id])
                          .pluck(:article_id, :variant_id, :location_id, :quantity)
                          .each_with_object({}) do |(aid, vid, lid, qty), h|
                            h[[aid, vid, lid]] = qty.to_i
                          end

      active_articles = Article.where(status: 'active')
                               .includes(:article_category, :supplier, :variants)
                               .order(:name)

      active_articles.each do |article|
        if article.variants.any?
          article.variants.sort_by(&:name).each do |variant|
            keller_qty = stock_by_key[[article.id, variant.id, @keller_location.id]] || 0
            shop_qty = stock_by_key[[article.id, variant.id, @shop_location.id]] || 0
            next unless keller_qty < shop_qty

            sold_30d = sales_by_key[[article.id, variant.id]] || 0
            @to_reorder << {
              article: article,
              variant: variant,
              shop_qty: shop_qty,
              keller_qty: keller_qty,
              sold_30d: sold_30d
            }
          end
        else
          keller_qty = stock_by_key[[article.id, nil, @keller_location.id]] || 0
          shop_qty = stock_by_key[[article.id, nil, @shop_location.id]] || 0
          next unless keller_qty < shop_qty

          sold_30d = sales_by_key[[article.id, nil]] || 0
          @to_reorder << {
            article: article,
            variant: nil,
            shop_qty: shop_qty,
            keller_qty: keller_qty,
            sold_30d: sold_30d
          }
        end
      end

      @to_reorder.sort_by! do |row|
        [
          row[:article].supplier&.name.to_s.downcase.presence || "zzz",
          row[:article].name.to_s.downcase,
          row[:variant]&.name.to_s.downcase
        ]
      end
    end
  end

  def deactivate
    article_ids = Array(params[:article_ids]).reject(&:blank?).map(&:to_i).uniq
    if article_ids.any?
      updated = Article.where(id: article_ids).update_all(status: 'inactive')
      redirect_to article_orders_path, notice: "#{updated} Artikel als inaktiv markiert."
    else
      redirect_to article_orders_path, alert: "Keine Artikel ausgewählt."
    end
  end
end

