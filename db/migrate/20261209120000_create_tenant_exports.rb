class CreateTenantExports < ActiveRecord::Migration[8.1]
  def change
    create_table :tenant_exports do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :requested_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :status, null: false, default: "pending"
      t.bigint :packed_contract_id
      t.bigint :part_last_contract_ids, array: true, null: false, default: []
      t.jsonb :missing_files, null: false, default: []
      t.integer :contracts_count
      t.integer :files_count
      t.bigint :byte_size
      t.datetime :started_at
      t.datetime :finished_at
      t.datetime :expires_at
      t.timestamps
    end
    add_index :tenant_exports, :tenant_id, unique: true, where: "status IN ('pending', 'processing')",
              name: "index_tenant_exports_one_in_progress_per_tenant"
    add_index :tenant_exports, [ :status, :expires_at ]
  end
end
