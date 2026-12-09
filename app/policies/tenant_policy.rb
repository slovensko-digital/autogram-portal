class TenantPolicy < ApplicationPolicy
  def update?
    selected_tenant? && record.owner?(context.user)
  end

  def manage_memberships?
    update?
  end

  def edit_api_key?
    update? && record.api_enabled?
  end

  # PRO organizations, and Basic ones during the grace period after leaving PRO, may export their documents.
  def export?
    update? && record.documents_exportable?
  end

  # A ready export stays downloadable until it expires, whatever the plan.
  def download_export?
    update?
  end

  def leave?
    selected_tenant? && context.user.member_of?(record)
  end

  def permitted_attributes_for_update
    edit_api_key? ? [ :api_token_public_key ] : []
  end

  private

  def selected_tenant?
    in_tenant? && context.tenant == record
  end
end
