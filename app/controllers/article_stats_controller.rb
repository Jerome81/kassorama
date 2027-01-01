class ArticleStatsController < ApplicationController
  def index
    @categories_data = []
    range = 30.days.ago.beginning_of_day..Time.current.end_of_day
    
    # 1. Categories with ID
    ArticleCategory.all.each do |cat|
        top_articles = get_top_articles_for_category(cat.id, range).to_a
        if top_articles.any?
          total_rev = get_category_total_revenue(cat.id, range)
          variant_stats = get_variant_stats_for_articles(top_articles.map(&:id), range)
          @categories_data << { category_name: cat.name, articles: top_articles, variant_stats: variant_stats, total_revenue: total_rev } 
        end
    end

    # 2. Articles without category (nil)
    uncategorized = get_top_articles_for_category(nil, range).to_a
    if uncategorized.any?
      total_rev = get_category_total_revenue(nil, range)
      variant_stats = get_variant_stats_for_articles(uncategorized.map(&:id), range)
      @categories_data << { category_name: "Unkategorisiert", articles: uncategorized, variant_stats: variant_stats, total_revenue: total_rev } 
    end
  end

  private

  def get_top_articles_for_category(category_id, range)
    Article.joins(order_items: :order)
           .where(orders: { status: 'completed', created_at: range })
           .where(article_category_id: category_id)
           .group('articles.id')
           .select('articles.*, SUM(order_items.quantity) as total_quantity, SUM(order_items.quantity * order_items.unit_price) as total_revenue')
           .order('total_quantity DESC')
           .limit(10)
  end

  def get_variant_stats_for_articles(article_ids, range)
    return {} if article_ids.empty?

    rows = OrderItem.joins(:order)
                    .left_joins(:variant)
                    .where(orders: { status: 'completed', created_at: range })
                    .where(article_id: article_ids)
                    .where.not(variant_id: nil)
                    .group('order_items.article_id', 'order_items.variant_id', 'variants.name', 'variants.price')
                    .select(
                      'order_items.article_id',
                      'order_items.variant_id',
                      'variants.name AS variant_name',
                      'variants.price AS variant_price',
                      'SUM(order_items.quantity) AS total_quantity',
                      'SUM(order_items.quantity * order_items.unit_price) AS total_revenue'
                    )
                    .order('total_quantity DESC')

    rows.group_by(&:article_id)
  end

  def get_category_total_revenue(category_id, range)
    Article.joins(order_items: :order)
           .where(orders: { status: 'completed', created_at: range })
           .where(article_category_id: category_id)
           .sum('order_items.quantity * order_items.unit_price')
  end
end
