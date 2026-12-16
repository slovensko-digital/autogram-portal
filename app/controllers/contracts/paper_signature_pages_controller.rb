module Contracts
  class PaperSignaturePagesController < ApplicationController
    include PaperSignerResolution

    before_action :set_page, only: [ :show, :update, :destroy ]

    def create
      current_paper_signature(open_draft: true).add_pages!(params[:files])

      return head :no_content if request.format.json?

      redirect_to paper_signature_page_path, status: :see_other
    rescue PaperSignature::InvalidUpload => e
      return render json: { error: e.message }, status: :unprocessable_entity if request.format.json?

      redirect_to paper_signature_page_path, alert: e.message, status: :see_other
    end

    def show
      send_data @page.file.download, type: @page.file.content_type, disposition: "inline", filename: @page.file.filename.to_s
    rescue ActiveStorage::FileNotFoundError
      head :not_found
    end

    def update
      @paper_signature.move_page!(@page, params[:position].to_i)

      redirect_to paper_signature_page_path, status: :see_other
    end

    def destroy
      @paper_signature.remove_page!(@page)

      redirect_to paper_signature_page_path, status: :see_other
    end

    private

    def set_page
      @paper_signature = current_paper_signature
      raise ActiveRecord::RecordNotFound unless @paper_signature

      @page = @paper_signature.pages.find(params[:id])
    end
  end
end
