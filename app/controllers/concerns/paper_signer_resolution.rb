module PaperSignerResolution
  extend ActiveSupport::Concern

  included do
    before_action :set_paper_signer
    before_action :ensure_paper_signing_open
    helper_method :paper_signer_link_params, :phone_link?
  end

  private

  def set_paper_signer
    @contract = Contract.includes(:bundle).find_by!(uuid: params[:contract_id])

    if phone_link?
      @phone_paper_signature = PaperSignatureAccessToken.verify(params[:token])
      return render_phone_link_expired unless @phone_paper_signature
      raise ActiveRecord::RecordNotFound unless @phone_paper_signature.contract == @contract

      @signer_contract = @phone_paper_signature.signer_contract
      @recipient = @signer_contract.recipient
    else
      @recipient = @contract.recipients.active.find_by!(uuid: params[:recipient].to_s)
    end

    authorize [ :signing, SigningBundleAccess.new(bundle: @contract.bundle, recipient: @recipient) ], :paper_sign?
    @signer_contract ||= @recipient.signer_contracts.find_by!(contract: @contract)
  end

  def ensure_paper_signing_open
    return ensure_phone_link_open if phone_link?

    if @signer_contract.superseded?
      redirect_to sign_bundle_path(@contract.bundle, recipient: @recipient.uuid, iframe: params[:iframe]),
                  notice: t("bundles.sign.signature_no_longer_required")
    elsif !@signer_contract.awaiting? || (!paper_signing_available? && !discarding?)
      redirect_to helpers.signing_page_path(@contract, recipient: @recipient, iframe: params[:iframe])
    elsif !discarding? && sign_limit_reached?
      render_sign_limit_reached
    end
  end

  def ensure_phone_link_open
    if discarding_paper_signature?
      head :forbidden
    elsif !phone_link_open?
      render_phone_link_expired
    elsif sign_limit_reached?
      render_sign_limit_reached
    end
  end

  def phone_link_open?
    @phone_paper_signature.draft? && @recipient.active? && @signer_contract.awaiting? && paper_signing_available?
  end

  def phone_link?
    params[:token].present?
  end

  def paper_signing_available?
    @contract.paper_signing_available_for?(@recipient, embedded: params[:iframe].present?)
  end

  def sign_limit_reached?
    @contract.signature_request_limit_reached_for?(@recipient.user)
  end

  def render_sign_limit_reached
    render "bundles/sign_limit_reached", locals: { sender: @contract.tenant.sender_display_name }, status: :forbidden
  end

  def render_phone_link_expired
    render "contracts/paper_signatures/link_expired", status: :gone, locals: { paper_signature: @phone_paper_signature }
  end

  def discarding?
    action_name == "destroy"
  end

  def discarding_paper_signature?
    false
  end

  def current_paper_signature(open_draft: false)
    return @phone_paper_signature if phone_link?

    open_draft ? PaperSignature.open_for!(@signer_contract) : @signer_contract.paper_signatures.open.first
  end

  def paper_signer_link_params
    phone_link? ? { token: params[:token] } : { recipient: @recipient.uuid }
  end

  def paper_signature_page_path
    contract_paper_signature_path(@contract, **paper_signer_link_params)
  end
end
