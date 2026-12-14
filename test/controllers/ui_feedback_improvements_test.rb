require "test_helper"

class UiFeedbackImprovementsTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  TINY_PNG = [
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82
  ].pack("C*").freeze

  setup do
    @user = User.create!(name: "Admin Tester", pin: "1234", role: "Admin")
    @tax = TaxCode.create!(rate: 8.1)
    @loc1 = Location.create!(name: "Lager")
    @loc2 = Location.create!(name: "Shop")
    @register = CashRegister.create!(
      name: "Kasse 1",
      status: "active",
      amount: 100.0,
      stock_location: @loc2
    )
    @section = Section.create!(name: "Merch", cash_register: @register)
    @article = Article.create!(
      name: "Super Mario Tassen",
      sku: "THALI_MERCH_MARIO",
      barcode: "400000000001",
      price: 15.0,
      price_type: "fixed",
      status: "active",
      tax_code: @tax
    )
    @article.image.attach(
      io: StringIO.new(TINY_PNG),
      filename: "mario_article.png",
      content_type: "image/png"
    )
    @variant_without_img = Variant.create!(
      article: @article,
      name: "Mario Red",
      barcode: "400000000002",
      price: 15.0
    )
    @variant_with_img = Variant.create!(
      article: @article,
      name: "Mario Peach",
      barcode: "400000000003",
      price: 16.0
    )
    @variant_with_img.image.attach(
      io: StringIO.new(TINY_PNG),
      filename: "mario_peach.png",
      content_type: "image/png"
    )
    @inventory = Inventory.create!(name: "Jahresinventar")

    post login_path, params: { user_id: @user.id, pin: "1234" }
    follow_redirect!
  end

  test "layout guards against Enter form submission and only search boxes allow Enter" do
    get pos_path(@register)
    assert_response :success
    assert_includes response.body, "__kassoramaEnterGuardAttached"
    assert_select "form[data-allow-enter-submit='true'][action='#{add_item_pos_path(@register)}']"

    get articles_path
    assert_response :success
    assert_select "form[data-allow-enter-submit='true'][action='#{articles_path}']"

    get new_article_path
    assert_response :success
    assert_select "form[data-allow-enter-submit='true']", count: 0

    get cash_count_cash_register_path(@register)
    assert_response :success
    assert_select "form#cash-count-form[data-allow-enter-submit='true']", count: 0
    assert_select "form#cash-count-form", count: 1

    get stock_additions_path, params: { add_article_id: @article.id }
    assert_response :success
    assert_select "form[data-allow-enter-submit='true'][action='#{stock_additions_path}'][method='get']", count: 1
    assert_select "form#stock-additions-form[data-allow-enter-submit='true']", count: 0

    get location_path(@loc1)
    assert_response :success
    assert_select "form[data-allow-enter-submit='true'][action='#{location_path(@loc1)}'][method='get']", count: 1

    get edit_section_path(@section)
    assert_response :success
    assert_select "form[data-allow-enter-submit='true'][action='#{add_article_section_path(@section)}']", count: 1
  end

  test "variants popup displays only variant images and does not fall back to parent article image" do
    post add_item_pos_path(@register),
         params: { query: @article.sku },
         headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :success
    assert_includes response.body, "variant-selection-modal"
    assert_includes response.body, "mario_peach.png"
    assert_not_includes response.body, "mario_article.png"
    assert_includes response.body, "Mario Red"
    assert_includes response.body, "h-28 sm:h-32"
  end

  test "stock transfers, stock additions, and inventory pages show article and variant images" do
    get stock_transfers_path
    assert_response :success
    assert_includes response.body, "mario_article.png"
    assert_includes response.body, "mario_peach.png"

    get stock_additions_path, params: { add_article_id: @article.id }
    assert_response :success
    assert_includes response.body, "mario_article.png"
    assert_includes response.body, "mario_peach.png"

    get inventory_path(@inventory)
    assert_response :success
    assert_includes response.body, "mario_article.png"
    assert_includes response.body, "mario_peach.png"
  end

  test "variant edit form allows uploading a variant image" do
    get edit_variant_path(@variant_without_img)
    assert_response :success
    assert_select "input[type='file'][name='variant[image]']", count: 1
  end

  test "login PIN and POS search input allow Enter submission" do
    get login_path
    assert_response :success
    assert_select "input#pin_input[data-allow-enter-submit='true']", count: 1
    assert_includes response.body, "validatePin();"

    get pos_path(@register)
    assert_response :success
    assert_select "form#pos-search-form[data-allow-enter-submit='true']", count: 1
    assert_select "input#pos-search-input[data-allow-enter-submit='true']", count: 1
  end

  test "articles index remembers last search across visits and resets on clear_search" do
    other = Article.create!(
      name: "Sonic Cap",
      sku: "THALI_MERCH_SONIC",
      barcode: "400000000099",
      price: 20.0,
      price_type: "fixed",
      status: "active",
      tax_code: @tax
    )

    # Perform a search
    get articles_path, params: { query: "Mario" }
    assert_response :success
    assert_includes response.body, @article.name
    assert_not_includes response.body, other.name
    assert_select "input[name='query'][value='Mario']"

    # Navigate away and return to /articles without params -> search stays active
    get article_path(@article)
    assert_response :success
    get articles_path
    assert_response :success
    assert_includes response.body, @article.name
    assert_not_includes response.body, other.name
    assert_select "input[name='query'][value='Mario']"

    # Reset search -> shows all articles again
    get articles_path, params: { clear_search: 1 }
    assert_redirected_to articles_path
    follow_redirect!
    assert_response :success
    assert_includes response.body, @article.name
    assert_includes response.body, other.name
  end

  test "POS order list allows clicking quantity to edit directly via keyboard" do
    simple_article = Article.create!(
      name: "Kaffee",
      sku: "KAF-QTY-1",
      barcode: "400000000123",
      price: 4.50,
      price_type: "fixed",
      status: "active",
      tax_code: @tax
    )
    free_article = Article.create!(
      name: "Spezialpreis",
      sku: "FREE-QTY-1",
      barcode: "400000000124",
      price: 10.0,
      price_type: "free",
      status: "active",
      tax_code: @tax
    )

    post add_item_pos_path(@register), params: { query: simple_article.sku }
    assert_redirected_to pos_path(@register)

    order = @register.orders.pending.last
    item = order.order_items.find_by!(article: simple_article)
    assert_equal 1, item.quantity

    get pos_path(@register)
    assert_response :success
    assert_select "span[data-qty-display='true'][data-item-id='#{item.id}'][data-current-qty='1'][onclick='startInlineQtyEdit(this)']", text: "1"
    assert_select "form#item-quantity-form[action='#{update_item_quantity_pos_path(@register)}']", count: 1
    assert_includes response.body, "window.startInlineQtyEdit"

    # Set explicit quantity to 7
    patch update_item_quantity_pos_path(@register), params: { item_id: item.id, quantity: "7" }
    assert_redirected_to pos_path(@register)
    item.reload
    assert_equal 7, item.quantity
    assert_in_delta 31.50, item.gross_price.to_f, 0.001
    assert_in_delta 31.50, item.net_price.to_f, 0.001

    # Invalid quantity is ignored
    patch update_item_quantity_pos_path(@register), params: { item_id: item.id, quantity: "-3" }
    assert_redirected_to pos_path(@register)
    assert_equal 7, item.reload.quantity

    patch update_item_quantity_pos_path(@register), params: { item_id: item.id, quantity: "abc" }
    assert_redirected_to pos_path(@register)
    assert_equal 7, item.reload.quantity

    # Setting quantity to 0 removes the item
    patch update_item_quantity_pos_path(@register), params: { item_id: item.id, quantity: "0" }
    assert_redirected_to pos_path(@register)
    assert_nil OrderItem.find_by(id: item.id)

    # Free-price item stays fixed at 1 and is not inline-editable
    post save_free_price_item_pos_path(@register), params: { article_id: free_article.id, price: 12.0 }
    free_item = order.order_items.find_by!(article: free_article)
    get pos_path(@register)
    assert_response :success
    assert_select "span[data-qty-display='true'][data-item-id='#{free_item.id}']", count: 0

    patch update_item_quantity_pos_path(@register), params: { item_id: free_item.id, quantity: "5" }
    assert_equal 1, free_item.reload.quantity
  end
end

