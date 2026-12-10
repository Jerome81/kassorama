class AddSourceReferencesToEntries < ActiveRecord::Migration[7.1]
  def change
    add_reference :entries, :order, null: true, foreign_key: { on_delete: :nullify }
    add_reference :entries, :transaction, null: true, foreign_key: { on_delete: :nullify }
  end
end

