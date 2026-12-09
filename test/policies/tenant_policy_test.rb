require "test_helper"

class TenantPolicyTest < ActiveSupport::TestCase
  setup do
    @tenant = tenants(:one)
    @owner = users(:one)
  end

  test "owner can update and manage memberships without api access" do
    policy = tenant_policy(@owner)

    assert policy.update?
    assert policy.manage_memberships?
    assert_not policy.edit_api_key?
    assert_empty policy.permitted_attributes_for_update
  end

  test "api access permits only the api public key" do
    @tenant.update!(features: [ "api" ])
    policy = tenant_policy(@owner)

    assert policy.edit_api_key?
    assert_equal [ :api_token_public_key ], policy.permitted_attributes_for_update
  end

  test "member can leave but cannot manage the organization" do
    @tenant.update!(plan: :pro)
    @tenant.memberships.create!(user: users(:two))
    policy = tenant_policy(users(:two))

    assert policy.leave?
    assert_not policy.update?
    assert_not policy.manage_memberships?
    assert_not policy.edit_api_key?
  end

  test "last owner may attempt leaving so the model supplies the error" do
    assert tenant_policy(@owner).leave?
  end

  test "ownership in another selected tenant does not grant management" do
    @tenant.update!(plan: :pro)
    policy = tenant_policy(@owner, selected_tenant: tenants(:two))

    assert_not policy.update?
    assert_not policy.manage_memberships?
    assert_not policy.leave?
    assert_not policy.export?
    assert_not policy.download_export?
    assert_not policy.destroy_export?
  end

  test "an owner of a PRO organization may request, download and delete an export" do
    @tenant.update!(plan: :pro)
    policy = tenant_policy(@owner)

    assert policy.export?
    assert policy.download_export?
    assert policy.destroy_export?
  end

  test "an owner of a Basic organization may export only during the grace period after leaving PRO" do
    assert_not tenant_policy(@owner).export?, "a Basic organization that never had PRO"
    assert tenant_policy(@owner).download_export?

    @tenant.update!(plan: :pro)
    @tenant.update!(plan: :basic)
    assert tenant_policy(@owner).export?

    travel PlanLimits.plan_change_grace + 1.minute do
      assert_not tenant_policy(@owner).export?
      assert tenant_policy(@owner).download_export?, "a ready export stays downloadable after the plan changes"
      assert tenant_policy(@owner).destroy_export?, "and the owner can still delete it"
    end
  end

  test "a member who is not the owner may not request, download or delete an export" do
    @tenant.update!(plan: :pro)
    @tenant.memberships.create!(user: users(:two))
    policy = tenant_policy(users(:two))

    assert_not policy.export?
    assert_not policy.download_export?
    assert_not policy.destroy_export?
  end

  test "anonymous and missing tenant contexts grant no access" do
    [ tenant_policy(nil), tenant_policy(@owner, selected_tenant: nil) ].each do |policy|
      assert_not policy.update?
      assert_not policy.manage_memberships?
      assert_not policy.leave?
      assert_not policy.download_export?
    assert_not policy.destroy_export?
    end
  end

  test "admin is not an organization owner by default" do
    users(:two).update_column(:features, [ "admin" ])
    policy = tenant_policy(users(:two))

    assert_not policy.update?
    assert_not policy.manage_memberships?
    assert_not policy.leave?
  end

  private

  def tenant_policy(user, selected_tenant: @tenant)
    TenantPolicy.new(AuthorizationContext::Web.new(user: user, tenant: selected_tenant), @tenant)
  end
end
