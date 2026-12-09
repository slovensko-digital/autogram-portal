require "test_helper"
require_relative "../support/tenant_export_helper"

class TenantExportPackerTest < ActiveSupport::TestCase
  include TenantExportHelper

  test "packs the originals, every content version and the evidence of each contract into its folder" do
    data = build_export_tenant
    export = data[:tenant].exports.create!(requested_by: users(:one))

    TenantExportPacker.new(export).call

    entries = zip_entries(export.reload.parts.sole)
    bundle_folder = "#{data[:bundle].created_at.to_date.iso8601} Zmluvy 2026 (#{data[:bundle].uuid.first(8)})"
    contract_folder = "#{bundle_folder}/zmluva.pdf (#{data[:first].uuid.first(8)})"
    assert_equal "%PDF-1.4 zmluva", entries["#{contract_folder}/originaly/zmluva.pdf"]
    assert entries.key?("#{contract_folder}/verzie/v1-signing-#{data[:v1].filename}")
    assert entries.key?("#{contract_folder}/verzie/v2-extension-#{data[:v2].filename}")
    assert_equal data[:evidence].signed_manifest, entries["#{contract_folder}/dokazy/#{data[:evidence].public_reference}-verejny.json"]
    assert_equal "private-evidence-package", entries["#{contract_folder}/dokazy/#{data[:evidence].public_reference}-neverejny.asice"]
    assert entries.key?("#{bundle_folder}/príloha č. 1.pdf (#{data[:second].uuid.first(8)})/originaly/príloha č. 1.pdf")

    standalone = "#{data[:standalone].created_at.to_date.iso8601} faktúra.pdf (#{data[:standalone].uuid.first(8)})"
    assert entries.key?("#{standalone}/originaly/faktúra.pdf")
    assert entries.key?("#{standalone}/verzie/v1-uploaded_signed-faktúra.pdf")
    validation = JSON.parse(entries["#{standalone}/verzie/v1-overenie.json"])
    assert_equal "faktúra.pdf", validation["filename"]
    assert_equal Digest::SHA256.hexdigest("%PDF-1.4 faktura podpisana"), validation["document_hash"]
    assert_equal [ "BASELINE_T" ], validation["signature_levels"]
    assert_equal 1, validation["signatures_count"]
    assert validation["created_at"].present?
    assert validation["expires_at"].present?
    assert_equal "Ján Podpísaný", validation.dig("signatures", 0, "signer_name")

    assert_equal "autogram-portal-export-#{export.created_at.to_date.iso8601}-cast-01.zip", export.parts.sole.filename.to_s
    assert_equal "application/zip", export.parts.sole.content_type
    assert_equal [ data[:standalone].id ], export.part_last_contract_ids
    assert_equal data[:standalone].id, export.packed_contract_id
  end

  test "leaves out the contracts of other organizations" do
    data = build_export_tenant
    export = data[:tenant].exports.create!(requested_by: users(:one))

    TenantExportPacker.new(export).call

    paths = zip_entries(export.reload.parts.sole).keys
    assert paths.any?
    assert paths.none? { |path| path.include?(data[:foreign].uuid.first(8)) || path.include?("cudzia") }
  end

  test "starts a new part between contracts and never splits a contract" do
    data = build_export_tenant
    export = data[:tenant].exports.create!(requested_by: users(:one))

    TenantExportPacker.new(export, part_size: 1).call

    export.reload
    contracts = data.values_at(:first, :second, :standalone)
    parts = export.parts.sort_by { |part| part.filename.to_s }
    date = export.created_at.to_date.iso8601
    assert_equal [ 1, 2, 3 ].map { |number| "autogram-portal-export-#{date}-cast-0#{number}.zip" }, parts.map { |part| part.filename.to_s }
    parts.zip(contracts).each do |part, contract|
      folder = TenantExportPacker::Paths.contract_folder(contract)
      entries = zip_entries(part).except("prehlad.csv")
      assert entries.keys.all? { |path| path.start_with?("#{folder}/") }, "part #{part.filename} holds another contract"
      assert entries.key?("#{folder}/originaly/#{contract.documents.first.filename}")
    end
    assert_equal 5, zip_entries(parts.first).size
    assert_equal contracts.map(&:id), export.part_last_contract_ids
    assert_equal data[:standalone].id, export.packed_contract_id
  end

  test "fills a part with as many contracts as fit and counts the files without downloading the parts again" do
    data = build_export_tenant
    whole = data[:tenant].exports.create!(requested_by: users(:one))
    TenantExportPacker.new(whole).call
    bundle_folder = TenantExportPacker::Paths.contract_folder(data[:first]).split("/").first
    bundle_bytes = zip_entries(whole.reload.parts.sole).sum { |path, content| path.start_with?("#{bundle_folder}/") ? content.bytesize : 0 }
    whole.update!(status: :ready)
    export = data[:tenant].exports.create!(requested_by: users(:one))
    downloaded = []
    subscriber = ActiveSupport::Notifications.subscribe(/\Aservice_(streaming_)?download(_chunk)?\.active_storage\z/) do |event|
      downloaded << event.payload[:key]
    end

    TenantExportPacker.new(export, part_size: bundle_bytes).call

    ActiveSupport::Notifications.unsubscribe(subscriber)
    export.reload
    parts = export.parts.sort_by { |part| part.filename.to_s }
    assert_equal 2, parts.size
    assert_empty downloaded & parts.map(&:key)
    first, last = parts.map { |part| zip_entries(part) }
    assert first.keys.all? { |path| path.start_with?("#{bundle_folder}/") }
    assert first.key?("#{TenantExportPacker::Paths.contract_folder(data[:second])}/originaly/príloha č. 1.pdf")
    assert last.key?("#{TenantExportPacker::Paths.contract_folder(data[:standalone])}/originaly/faktúra.pdf")
    assert_equal data.values_at(:second, :standalone).map(&:id), export.part_last_contract_ids
    assert_equal first.size + last.size - 1, export.files_count
    assert_equal whole.files_count, export.files_count
    assert_equal parts.sum(&:byte_size), export.byte_size
  end

  test "a finished export packed again keeps its parts and counts" do
    data = build_export_tenant
    export = data[:tenant].exports.create!(requested_by: users(:one))
    TenantExportPacker.new(export, part_size: 1).call
    export.reload
    finished = export.slice(:part_last_contract_ids, :packed_contract_id, :files_count, :contracts_count, :byte_size)
    blob_ids = export.parts.map(&:blob_id).sort
    overview_blob_id = export.overview.blob_id

    TenantExportPacker.new(TenantExport.find(export.id), part_size: 1).call

    export.reload
    assert_equal blob_ids, export.parts.map(&:blob_id).sort
    assert_equal overview_blob_id, export.overview.blob_id
    assert_equal finished, export.slice(*finished.keys)
  end

  test "lists a file missing in the storage and packs the rest" do
    data = build_export_tenant
    blob = data[:first].documents.first.blob.blob
    blob.service.delete(blob.key)
    export = data[:tenant].exports.create!(requested_by: users(:one))

    TenantExportPacker.new(export).call

    folder = TenantExportPacker::Paths.contract_folder(data[:first])
    missing_path = "#{folder}/originaly/zmluva.pdf"
    entries = zip_entries(export.reload.parts.sole)
    assert_equal [ { "contract_id" => data[:first].id, "path" => missing_path } ], export.missing_files
    assert_not entries.key?(missing_path)
    assert_equal entries.size - 1, export.files_count
    assert entries.key?("#{folder}/verzie/v1-signing-#{data[:v1].filename}")
    assert entries.key?(TenantExportPacker::Paths.contract_folder(data[:standalone]) + "/originaly/faktúra.pdf")
  end

  test "resumes after the last finished part" do
    data = build_export_tenant
    interrupted = data[:tenant].exports.create!(requested_by: users(:one))
    TenantExportPacker.new(interrupted, part_size: 1).call
    interrupted.update!(status: :failed)
    first_part = interrupted.parts.find { |part| part.filename.to_s.end_with?("cast-01.zip") }
    export = data[:tenant].exports.create!(
      requested_by: users(:one), packed_contract_id: data[:first].id, part_last_contract_ids: [ data[:first].id ]
    )
    export.parts.attach(first_part.blob)

    TenantExportPacker.new(export, part_size: 1).call

    export.reload
    parts = export.parts.sort_by { |part| part.filename.to_s }
    assert_equal 3, parts.size
    assert_equal first_part.blob_id, parts.first.blob_id
    first_folder = TenantExportPacker::Paths.contract_folder(data[:first])
    parts.drop(1).each do |part|
      assert zip_entries(part).keys.none? { |path| path.start_with?("#{first_folder}/") }
    end
    assert_equal data.values_at(:first, :second, :standalone).map(&:id), export.part_last_contract_ids
  end

  test "makes file names safe and unique within their folder" do
    tenant = Tenant.create!(name: "Názvy s.r.o.", plan: :pro)
    contract = Contract.create!(
      tenant: tenant,
      documents_attributes: [ "zmluva.pdf", "zmluva.pdf", "../tajné/plán.pdf" ].map { |name| { blob: export_blob(name, "%PDF-1.4 #{name}") } },
      signature_parameters_attributes: { level: "BASELINE_B", format: "XAdES" }
    )
    export = tenant.exports.create!

    TenantExportPacker.new(export).call

    folder = "#{contract.created_at.to_date.iso8601} zmluva.pdf (#{contract.uuid.first(8)})"
    entries = zip_entries(export.reload.parts.sole)
    assert entries.key?("#{folder}/originaly/zmluva.pdf")
    assert entries.key?("#{folder}/originaly/zmluva (2).pdf")
    secret = entries.keys - [ "prehlad.csv", "#{folder}/originaly/zmluva.pdf", "#{folder}/originaly/zmluva (2).pdf" ]
    assert_equal 1, secret.size
    assert_equal "#{folder}/originaly", File.dirname(secret.sole)
    assert_not_includes secret.sole.split("/"), ".."
    assert_includes File.basename(secret.sole), "tajné"
    assert_includes File.basename(secret.sole), "plán"
    assert_equal "%PDF-1.4 ../tajné/plán.pdf", entries[secret.sole]
  end

  test "flags the entry names as UTF-8" do
    tenant = Tenant.create!(name: "Názvy s.r.o.", plan: :pro)
    Contract.create!(tenant: tenant, documents_attributes: [ { blob: export_blob("plán.pdf", "%PDF-1.4 plán") } ])
    export = tenant.exports.create!

    TenantExportPacker.new(export).call

    export.reload.parts.sole.blob.open do |file|
      Zip::File.open(file.path) do |zip|
        assert zip.entries.all? { |entry| entry.gp_flags.anybits?(Zip::Entry::EFS) }
      end
    end
  end

  test "shortens long names but keeps their extension" do
    name = TenantExportPacker::Paths.safe_name("#{'á' * 150}.pdf")

    assert_equal 100, name.length
    assert name.end_with?("á.pdf")
    assert_equal "súbor", TenantExportPacker::Paths.safe_name("..")
  end

  test "names the folder of a bundle with one contract after the bundle or its document" do
    tenant = Tenant.create!(name: "Názvy s.r.o.", plan: :pro)
    named = Bundle.create!(tenant: tenant, name: "Nájomná zmluva", contracts: [ export_contract("nájom.pdf", "%PDF-1.4 nájom") ])
    unnamed = Bundle.create!(tenant: tenant, contracts: [ export_contract("kúpa.pdf", "%PDF-1.4 kúpa") ])

    assert_equal "#{named.created_at.to_date.iso8601} Nájomná zmluva (#{named.uuid.first(8)})",
                 TenantExportPacker::Paths.contract_folder(named.contracts.sole)
    assert_equal "#{unnamed.created_at.to_date.iso8601} kúpa.pdf (#{unnamed.uuid.first(8)})",
                 TenantExportPacker::Paths.contract_folder(unnamed.contracts.sole)
  end
end
