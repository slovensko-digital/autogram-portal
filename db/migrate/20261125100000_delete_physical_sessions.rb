class DeletePhysicalSessions < ActiveRecord::Migration[8.1]
  def up
    execute "DELETE FROM sessions WHERE type = 'PhysicalSession'"
  end

  def down
  end
end
