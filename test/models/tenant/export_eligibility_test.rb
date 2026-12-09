require "test_helper"

class Tenant::ExportEligibilityTest < ActiveSupport::TestCase
  test "a PRO tenant may export its documents" do
    tenant = tenants(:one)
    tenant.update!(plan: :pro)
    assert tenant.documents_exportable?
  end

  test "a Basic tenant that never had PRO may not export" do
    tenant = tenants(:one)
    assert_nil tenant.plan_changed_at
    assert_not tenant.documents_exportable?
  end

  test "a Basic tenant may export during the grace period after leaving PRO" do
    tenant = tenants(:one)
    tenant.update!(plan: :pro)
    tenant.update!(plan: :basic)
    assert tenant.documents_exportable?

    travel PlanLimits.plan_change_grace + 1.minute do
      assert_not tenant.documents_exportable?
    end
  end
end
