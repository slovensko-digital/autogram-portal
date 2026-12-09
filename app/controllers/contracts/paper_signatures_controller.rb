module Contracts
  class PaperSignaturesController < ApplicationController
    include PaperSignerResolution

    def show
      @paper_signature = current_paper_signature(open_draft: true)
      render :phone if phone_link?
    end

    def submit
      paper_signature = current_paper_signature
      submitted = paper_signature&.submit!

      redirect_to paper_signature_page_path, alert: (not_submitted_alert(paper_signature) unless submitted), status: :see_other
    rescue PaperSignature::InvalidUpload => e
      redirect_to paper_signature_page_path, alert: e.message, status: :see_other
    end

    def destroy
      @signer_contract.paper_signatures.open.find_each(&:cancel!)

      if params[:restart].present?
        redirect_to paper_signature_page_path, status: :see_other
      else
        redirect_to helpers.signing_page_path(@contract, recipient: @recipient), notice: t("paper_signatures.notices.discarded"), status: :see_other
      end
    end

    private

    def discarding_paper_signature?
      action_name == "destroy"
    end

    def not_submitted_alert(paper_signature)
      return t("paper_signatures.alerts.no_pages") unless paper_signature
      return if paper_signature.reload.submitted?

      paper_signature.pages.exists? ? t("paper_signatures.alerts.pages_changed") : t("paper_signatures.alerts.no_pages")
    end
  end
end
