class CreateTermsChangeNotices < ActiveRecord::Migration[8.1]
  def change
    create_table :terms_change_notices do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.date :effective_on, null: false
      t.string :variant, null: false
      t.datetime :created_at, null: false
    end
    add_index :terms_change_notices, [ :user_id, :effective_on ], unique: true
  end
end
