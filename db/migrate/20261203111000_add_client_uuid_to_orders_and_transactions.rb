class AddClientUuidToOrdersAndTransactions < ActiveRecord::Migration[7.1]
  def change
    add_column :orders, :client_uuid, :string
    add_index :orders, :client_uuid, unique: true

    add_column :transactions, :client_uuid, :string
    add_index :transactions, :client_uuid, unique: true
  end
end

