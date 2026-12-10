class CashRegistersController < ApplicationController
  before_action :set_cash_register, only: %i[ edit update destroy ]

  def index
    @cash_registers = CashRegister.all
    
    # Prepare sales stats
    @sales_today = {}
    @sales_yesterday = {}
    
    today = Date.current
    yesterday = Date.yesterday
    
    # Fetch orders for today and yesterday
    orders = Order.where(status: 'completed', created_at: yesterday.beginning_of_day..today.end_of_day)
                  .select(:cash_register_id, :created_at, :total_amount)
    
    grouped = orders.group_by { |o| [o.cash_register_id, o.created_at.to_date] }
    
    @cash_registers.each do |cr|
        @sales_today[cr.id] = (grouped[[cr.id, today]] || []).sum(&:total_amount)
        @sales_yesterday[cr.id] = (grouped[[cr.id, yesterday]] || []).sum(&:total_amount)
    end
  end



  def new
    @cash_register = CashRegister.new
    @cash_register.sections.build
  end

  def edit
    @cash_register.sections.build
  end

  def create
    @cash_register = CashRegister.new(cash_register_params)

    if @cash_register.save
      redirect_to cash_registers_url, notice: "Kasse wurde erfolgreich erstellt."
    else
      render :new, status: :unprocessable_entity
    end
  end

  def update
    if @cash_register.update(cash_register_params)
      redirect_to cash_registers_url, notice: "Kasse wurde erfolgreich aktualisiert."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @cash_register.destroy!

    redirect_to cash_registers_url, notice: "Kasse wurde erfolgreich gelöscht."
  end

  def transactions
    @cash_register = CashRegister.find(params[:id])
    
    orders = @cash_register.orders.where(status: 'completed').includes(order_items: :article)
    manual_transactions = Transaction.where(cash_register_id: @cash_register.id) 

    exported_order_ids = Order.exported_ids_for(orders)
    exported_tx_ids = Transaction.exported_ids_for(manual_transactions)

    # Combining list:
    timeline_items = []
    
    orders.each do |o|
      timeline_items << { type: 'order', object: o, timestamp: o.updated_at }
    end
    
    manual_transactions.each do |t|
      timeline_items << { type: 'transaction', object: t, timestamp: t.created_at }
    end
    
    # Sort DESC
    timeline_items.sort_by! { |item| item[:timestamp] }.reverse!
    
    current_balance = @cash_register.amount || 0
    
    @history = []
    
    timeline_items.each do |item|
       obj = item[:object]
       can_delete = if item[:type] == 'order'
                      !exported_order_ids.include?(obj.id)
                    else
                      obj.transaction_type == 'removal' && !exported_tx_ids.include?(obj.id)
                    end
       row = {
         type: item[:type],
         data: obj,
         balance: current_balance,
         timestamp: item[:timestamp],
         can_delete: can_delete
       }
       @history << row
       
       # Reverse calculation of balance BEFORE this event
       if item[:type] == 'order'
         if obj.payment_method == 'cash'
           cash_paid = [(obj.total_amount || 0).to_f - obj.voucher_amount, 0.0].max
           current_balance -= cash_paid
         end
       elsif item[:type] == 'transaction'
         if obj.transaction_type == 'removal' || obj.transaction_type == 'transfer to'
            # Removal / transfer out reduced balance, so we add it back
            current_balance += (obj.amount || 0)
         elsif obj.transaction_type == 'reconciliation' || obj.transaction_type == 'transfer from'
            # Reconciliation / transfer in adjusted balance. old = new - diff.
            current_balance -= (obj.amount || 0)
         end
       end
    end
    
    @history_by_day = @history.group_by { |h| h[:timestamp].to_date }
  end

  def undo_order
    @cash_register = CashRegister.find(params[:id])
    order = @cash_register.orders.find(params[:order_id])

    TransactionUndoService.undo_order!(cash_register: @cash_register, order: order)
    redirect_to transactions_cash_register_path(@cash_register), notice: "Bestellung wurde erfolgreich rückgängig gemacht."
  rescue TransactionUndoService::Error => e
    redirect_to transactions_cash_register_path(@cash_register), alert: e.message
  rescue ActiveRecord::RecordNotFound
    redirect_to transactions_cash_register_path(@cash_register), alert: "Bestellung wurde nicht gefunden."
  end

  def undo_transaction
    @cash_register = CashRegister.find(params[:id])
    tx = @cash_register.transactions.find(params[:transaction_id])

    TransactionUndoService.undo_transaction!(cash_register: @cash_register, transaction: tx)
    redirect_to transactions_cash_register_path(@cash_register), notice: "Transaktion wurde erfolgreich rückgängig gemacht."
  rescue TransactionUndoService::Error => e
    redirect_to transactions_cash_register_path(@cash_register), alert: e.message
  rescue ActiveRecord::RecordNotFound
    redirect_to transactions_cash_register_path(@cash_register), alert: "Transaktion wurde nicht gefunden."
  end

  def cash_count
    @cash_register = CashRegister.find(params[:id])
    is_prefetch = [
      request.headers["X-Sec-Purpose"],
      request.headers["Sec-Purpose"],
      request.headers["Purpose"]
    ].compact.any? { |v| v.to_s.downcase.include?("prefetch") }
    PrinterClient.try_open_drawer(@cash_register) unless is_prefetch
  end

  def save_cash_count
    @cash_register = CashRegister.find(params[:id])
    counted_amount = params[:total_counted].to_s.gsub(",", ".").to_f.round(2)
    expected_amount = (@cash_register.amount || 0).to_f.round(2)
    difference = (counted_amount - expected_amount).round(2)
    has_difference = difference.abs >= 0.005

    reconciliation_tx = nil
    ActiveRecord::Base.transaction do
      @cash_register.update!(amount: counted_amount)
      
      reconciliation_tx = Transaction.create!(
        cash_register: @cash_register,
        transaction_type: 'reconciliation',
        amount: difference, # This will be negative if money is missing, positive if extra
        description: "Kassensturz",
        user_name: current_user&.name
      )

      if has_difference
        Entry.create!(
          transaction_id: reconciliation_tx.id,
          booking_date: Date.current,
          debit_account: "1000",
          credit_account: "1006",
          amount: difference,
          description: "Kassensturz",
          tax_code: "",
          reference_number: "Kassensturz"
        )
      end
    end

    notice_msg = "Kassensturz erfolgreich verbucht. Neuer Stand: #{helpers.number_to_currency(counted_amount)}"
    slip_data = if has_difference
                  {
                    type: "cash_count",
                    title: "KASSENSTURZ DIFFERENZ",
                    cash_register: @cash_register.name,
                    user: current_user&.name,
                    timestamp: (reconciliation_tx&.created_at || Time.current).strftime("%d.%m.%Y %H:%M"),
                    currency: "CHF",
                    expected_amount: expected_amount,
                    counted_amount: counted_amount,
                    difference: difference,
                    reason: difference < 0 ? "Kassensturz Differenz (Fehlbetrag)" : "Kassensturz Differenz (Überschuss)"
                  }
                end

    respond_to do |format|
      format.json do
        flash[:notice] = notice_msg
        render json: {
          success: true,
          result_message: notice_msg,
          redirect_url: pos_path(@cash_register),
          has_difference: has_difference,
          difference: difference,
          receipt_data: slip_data
        }, status: :ok
      end
      format.html { redirect_to pos_path(@cash_register), notice: notice_msg }
    end
  end

  private
    def set_cash_register
      @cash_register = CashRegister.find(params[:id])
    end

    def cash_register_params
      params.require(:cash_register).permit(:name, :status, :stock_location_id, :amount, :precreated_tabs, :terminal_ip, :terminal_port, :printer_ip, :printer_port, sections_attributes: [:id, :name, :_destroy])
    end
end
