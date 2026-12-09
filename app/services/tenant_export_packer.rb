# Packs the documents of an organization into the ZIP parts of a TenantExport: per contract its originals, its
# content versions with their archive validation and its signature evidence, in the folders of Paths.
#
# Parts split only between contracts: a part is finished when the next contract would make it larger than the part
# size, so a contract larger than the part size gets a part of its own. Each finished part is attached together
# with the cursor (the last contract packed) and the count of its files, so an interrupted export resumes after its
# last finished part. The closing part is attached together with the overview, so an export interrupted after it is
# not packed again.
class TenantExportPacker
  BATCH_SIZE = 100
  OVERVIEW_PATH = "prehlad.csv".freeze

  Entry = Data.define(:path, :blob, :content) do
    def byte_size
      blob ? blob.byte_size : content.bytesize
    end
  end

  attr_reader :export, :part_size

  def initialize(export, part_size: TenantExport.part_size)
    @export = export
    @part_size = part_size
  end

  def call
    return export if export.overview.attached?

    Dir.mktmpdir("tenant-export") do |dir|
      @dir = dir
      pack_contracts
      finish_packing
    ensure
      @zip&.close
    end
    export
  end

  private

  def pack_contracts
    contracts.find_in_batches(start: export.packed_contract_id.to_i + 1, batch_size: BATCH_SIZE) do |batch|
      evidence_by_session = evidence_records_by_session(batch)
      batch.each { |contract| pack_contract(contract, evidence_by_session) }
    end
  end

  # The archive records without a contract and the overview go into the open part (a part of its own when the
  # contracts filled none), which is finished last.
  def finish_packing
    start_part unless @zip
    pack_archive_records
    csv = overview_csv
    put_next_entry(OVERVIEW_PATH)
    @zip.write(csv)
    finish_part(overview_csv: csv)
  end

  def pack_archive_records
    ContractValidationRecord.where(tenant: export.tenant, contract_id: nil).order(:id).each do |record|
      path = "archiv/#{Paths.safe_name("#{record.created_at.to_date.iso8601} #{record.filename} (#{record.id}).json")}"
      write_content(path, validation_json(record))
    end
  end

  def overview_csv
    locale = export.requested_by&.locale.presence || I18n.default_locale
    Overview.new(export, locale:, missing_files: export.missing_files + @part_missing_files, archive_part: export.parts.count + 1).to_csv
  end

  def contracts
    Contract.where(tenant: export.tenant).includes(
      bundle: { contracts: { documents: { blob_attachment: :blob } } },
      documents: { blob_attachment: :blob },
      content_versions: [ :contract_validation_record, { file_attachment: :blob } ],
      signer_contracts: :sessions
    )
  end

  def evidence_records_by_session(contracts)
    sessions = contracts.flat_map(&:signer_contracts).flat_map(&:sessions)
    SignatureEvidenceRecord.where(session_id: sessions.map(&:id))
      .with_attached_sealed_evidence
      .with_attached_private_evidence_package
      .group_by(&:session_id)
  end

  def pack_contract(contract, evidence_by_session)
    evidence_records = contract.signer_contracts.flat_map(&:sessions).flat_map { |session| evidence_by_session.fetch(session.id, []) }
    entries = contract_entries(contract, evidence_records.sort_by(&:id))
    bytes = entries.sum(&:byte_size)

    finish_part if @zip && @part_bytes + bytes > part_size
    start_part unless @zip
    entries.each { |entry| write_entry(contract, entry) }
    @part_bytes += bytes
    @part_last_contract_id = contract.id
  end

  # The files of a contract with their paths, made safe and unique within their folder.
  def contract_entries(contract, evidence_records)
    folder = Paths.contract_folder(contract)
    taken = Hash.new { |names, subfolder| names[subfolder] = Set.new }
    entries = []
    add = lambda do |subfolder, name, blob: nil, content: nil|
      entries << Entry.new(path: "#{folder}/#{subfolder}/#{Paths.unique_in(taken[subfolder], Paths.safe_name(name))}", blob:, content:)
    end

    contract.documents.each do |document|
      add.("originaly", document.filename, blob: document.blob.blob) if document.blob.attached?
    end

    contract.content_versions.sort_by(&:version_number).each do |version|
      prefix = "v#{version.version_number}"
      add.("verzie", "#{prefix}-#{version.origin}-#{version.filename}", blob: version.file.blob) if version.file.attached?
      record = version.contract_validation_record
      add.("verzie", "#{prefix}-overenie.json", content: validation_json(record)) if record
    end

    evidence_records.each do |record|
      reference = record.public_reference
      sealed = record.sealed_evidence
      if sealed.attached?
        add.("dokazy", "#{reference}-verejny#{File.extname(sealed.filename.to_s).presence || '.json'}", blob: sealed.blob)
      elsif record.signed_manifest.present?
        add.("dokazy", "#{reference}-verejny.json", content: record.signed_manifest)
      end
      package = record.private_evidence_package
      add.("dokazy", "#{reference}-neverejny#{File.extname(package.filename.to_s)}", blob: package.blob) if package.attached?
    end

    entries
  end

  def validation_json(record)
    summary = {
      "filename" => record.filename,
      "document_hash" => record.document_hash,
      "signature_levels" => record.signature_levels,
      "signatures_count" => record.signatures_count,
      "created_at" => record.created_at&.iso8601,
      "expires_at" => record.expires_at&.iso8601
    }
    JSON.pretty_generate(summary.merge(record.validation_details.to_h.except(*summary.keys)))
  end

  def start_part
    number = export.parts.count + 1
    @part_path = File.join(@dir, "autogram-portal-export-#{export.created_at.to_date.iso8601}-cast-#{format('%02d', number)}.zip")
    @zip = Zip::OutputStream.new(@part_path)
    @part_bytes = 0
    @part_last_contract_id = nil
    @part_missing_files = []
    @part_files = 0
  end

  # The part, the cursor, the part's missing files and the count of its files are saved together, so a resumed export
  # never packs the contracts of a finished part again. The closing part also brings the overview and the totals.
  def finish_part(overview_csv: nil)
    @zip.close
    @zip = nil
    blob = upload(@part_path)
    File.delete(@part_path)
    parts = export.parts.blobs + [ blob ]

    attributes = {
      parts: parts,
      packed_contract_id: @part_last_contract_id || export.packed_contract_id,
      part_last_contract_ids: export.part_last_contract_ids + [ @part_last_contract_id ].compact,
      missing_files: export.missing_files + @part_missing_files,
      files_count: export.files_count.to_i + @part_files
    }
    if overview_csv
      attributes[:overview] = ActiveStorage::Blob.create_and_upload!(io: StringIO.new(overview_csv), filename: OVERVIEW_PATH, content_type: "text/csv", identify: false)
      attributes[:contracts_count] = contracts.count
      attributes[:byte_size] = parts.sum(&:byte_size)
    end
    export.update!(attributes)
  end

  def upload(path)
    File.open(path, "rb") do |file|
      ActiveStorage::Blob.create_and_upload!(io: file, filename: File.basename(path), content_type: "application/zip", identify: false)
    end
  end

  def write_entry(contract, entry)
    return write_blob(contract, entry) if entry.blob

    write_content(entry.path, entry.content)
  end

  def write_content(path, content)
    put_next_entry(path)
    @zip.write(content)
    @part_files += 1
  end

  # The entry starts with the first chunk, so a file missing in the storage leaves no empty entry behind.
  def write_blob(contract, entry)
    started = false
    entry.blob.download do |chunk|
      put_next_entry(entry.path) unless started
      started = true
      @zip.write(chunk)
    end
    put_next_entry(entry.path) unless started
    @part_files += 1
  rescue ActiveStorage::FileNotFoundError
    @part_missing_files << { "contract_id" => contract.id, "path" => entry.path }
  end

  # Stored without compression (PDFs and ASiC containers are compressed already), with the name flagged as UTF-8
  # so unpacking keeps the diacritics.
  def put_next_entry(path)
    entry = Zip::Entry.new(@part_path, path, compression_method: Zip::Entry::STORED)
    entry.gp_flags |= Zip::Entry::EFS
    @zip.put_next_entry(entry)
  end
end
