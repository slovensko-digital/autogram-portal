class AddMagicLinkUsedAtToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :magic_link_used_at, :datetime
  end
end
