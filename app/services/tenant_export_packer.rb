# Packs the documents of an organization into the ZIP parts of a TenantExport: per contract its originals, its
# content versions with their archive validation and its signature evidence, in the folders of Paths.
#
# Parts split only between contracts: a part is finished when the next contract would make it larger than the part
# size, so a contract larger than the part size gets a part of its own. Each finished part is attached together
# with the cursor (the last contract packed), so an interrupted export resumes after its last finished part.
class TenantExportPacker
  BATCH_SIZE = 100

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

  # Finishes the last part once the contracts run out.
  def finish_packing
    finish_part if @zip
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
  end

  # The part, the cursor and the part's missing files are saved together, so a resumed export never packs the
  # contracts of a finished part again.
  def finish_part
    @zip.close
    @zip = nil
    blob = File.open(@part_path, "rb") do |file|
      ActiveStorage::Blob.create_and_upload!(io: file, filename: File.basename(@part_path), content_type: "application/zip", identify: false)
    end
    File.delete(@part_path)

    export.update!(
      parts: export.parts.blobs + [ blob ],
      packed_contract_id: @part_last_contract_id || export.packed_contract_id,
      part_last_contract_ids: export.part_last_contract_ids + [ @part_last_contract_id ].compact,
      missing_files: export.missing_files + @part_missing_files
    )
  end

  def write_entry(contract, entry)
    return write_blob(contract, entry) if entry.blob

    put_next_entry(entry.path)
    @zip.write(entry.content)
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
