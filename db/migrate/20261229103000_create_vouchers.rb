class CreateVouchers < ActiveRecord::Migration[7.1]
  def change
    create_table :vouchers do |t|
      t.references :order, null: false, foreign_key: true
      t.string :code
      t.decimal :amount, precision: 10, scale: 2, null: false
      t.datetime :redeemed_at, null: false

      t.timestamps
    end

    add_index :vouchers, :code
  end
end

