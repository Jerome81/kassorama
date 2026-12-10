class Entry < ApplicationRecord
  belongs_to :order, optional: true
  belongs_to :source_transaction, class_name: "Transaction", foreign_key: :transaction_id, optional: true
end
