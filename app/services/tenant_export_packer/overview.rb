require "csv"

class TenantExportPacker
  # The overview of an export (prehlad.csv): a row per signer of each contract, with the folder and the part it was
  # packed into. Read from the database, so it covers the parts finished before a resume as well.
  class Overview
    COLUMNS = %w[
      bundle_name bundle_uuid contract_uuid created_at author_email folder part documents
      signer_name signer_email state signed_at signing_method missing_files
    ].freeze
    ARCHIVE_FOLDER = "archiv".freeze
    # A spreadsheet runs a cell starting with one of these as a formula (names and file names come from signers'
    # accounts and from the API), so such a cell gets an apostrophe in front and stays text.
    FORMULA_START = /\A[=+\-@\t\r]/

    # +missing_files+ defaults to those saved with the finished parts; the packer adds those of the open part.
    def initialize(export, locale:, missing_files: export.missing_files, archive_part: export.parts.count + 1)
      @export = export
      @locale = locale
      @missing_files = missing_files.group_by { |missing| missing["contract_id"] }
      @archive_part = archive_part
    end

    def to_csv
      csv = CSV.generate(col_sep: ";") do |rows|
        rows << COLUMNS.map { |column| I18n.t("tenant_exports.overview.columns.#{column}", locale: @locale) }
        contracts.find_each { |contract| contract_rows(contract).each { |row| rows << as_text(row) } }
        archive_records.each { |record| rows << as_text(archive_row(record)) }
      end
      "\uFEFF#{csv}"
    end

    private

    def as_text(row)
      row.map { |cell| cell.is_a?(String) && cell.match?(FORMULA_START) ? "'#{cell}" : cell }
    end

    # The bundles with their contracts and documents name the folders (Paths.contract_folder).
    def contracts
      Contract.where(tenant: @export.tenant).includes(
        :author, bundle: { contracts: { documents: { blob_attachment: :blob } } }, documents: { blob_attachment: :blob },
        signer_contracts: [ :sessions, { signer: [ :user, :recipient ] } ]
      )
    end

    def archive_records
      ContractValidationRecord.where(tenant: @export.tenant, contract_id: nil).order(:id)
    end

    def contract_rows(contract)
      bundle = contract.bundle
      base = [
        bundle&.name, bundle&.uuid, contract.uuid, contract.created_at&.iso8601, contract.author&.email,
        Paths.contract_folder(contract), @export.part_number_for(contract.id),
        contract.documents.filter_map { |document| document.filename.to_s if document.blob.attached? }.join(", ")
      ]
      missing = @missing_files.fetch(contract.id, []).map { |entry| entry["path"] }.join(", ")
      signer_contracts = contract.signer_contracts.sort_by(&:id)
      return [ base + [ nil, nil, nil, nil, nil, missing ] ] if signer_contracts.empty?

      signer_contracts.map { |signer_contract| base + signer_columns(signer_contract) + [ missing ] }
    end

    def signer_columns(signer_contract)
      signer = signer_contract.signer
      person = case signer
      when RecipientSigner then signer.recipient
      when UserSigner then signer.user
      end
      [ person&.name.presence, person&.email, state(signer_contract), signer_contract.signed_at&.iso8601, signing_method(signer_contract) ]
    end

    def state(signer_contract)
      key =
        if signer_contract.signed? then "signed"
        elsif signer_contract.declined? then "declined"
        elsif signer_contract.superseded? then "superseded"
        elsif signer_contract.recipient&.withdrawn_at then "withdrawn"
        else "awaiting"
        end
      I18n.t("tenant_exports.overview.states.#{key}", locale: @locale)
    end

    def signing_method(signer_contract)
      return unless signer_contract.signed?

      session = signer_contract.sessions.select(&:signed?).max_by(&:id)
      ActivityEvent.signing_method_for(session) if session
    end

    def archive_row(record)
      [ nil, nil, nil, record.created_at&.iso8601, nil, ARCHIVE_FOLDER, @archive_part, record.filename, nil, nil, nil, nil, nil, nil ]
    end
  end
end
