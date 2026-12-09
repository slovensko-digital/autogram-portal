require "test_helper"
require "csv"
require_relative "../support/tenant_export_helper"

class TenantExportPackerOverviewTest < ActiveSupport::TestCase
  include TenantExportHelper

  def pack(data, **options)
    export = data[:tenant].exports.create!(requested_by: users(:one))
    TenantExportPacker.new(export, **options).call
    export.reload
  end

  def rows_of(csv)
    CSV.parse(csv.delete_prefix("\uFEFF"), col_sep: ";", headers: true)
  end

  test "writes a row per contract and signer with its folder and part" do
    data = build_export_tenant
    export = pack(data)

    rows = rows_of(zip_entries(export.parts.last)["prehlad.csv"])
    assert_equal I18n.t("tenant_exports.overview.columns.contract_uuid", locale: :sk), rows.headers[2]
    first = rows.select { |row| row[2] == data[:first].uuid }
    assert_equal 2, first.size
    signed = first.find { |row| row[8] == "Ján Podpísaný" }
    assert_equal [ "podpisany@example.com", "podpísaný", "ades_evidence" ], signed.fields.values_at(9, 10, 12)
    assert signed[11].present?
    assert_equal [ "Eva Čakajúca", "čaká na podpis", nil ], first.find { |row| row[8] == "Eva Čakajúca" }.fields.values_at(8, 10, 12)
    assert_equal "Zmluvy 2026", signed[0]
    assert_equal "zmluva.pdf", signed[7]
    standalone = rows.select { |row| row[2] == data[:standalone].uuid }
    assert_equal 1, standalone.size
    assert standalone.first.fields.values_at(8, 9, 10, 11, 12).all?(&:nil?)
    assert_equal [ "1" ], rows.map { |row| row[6] }.uniq
    assert rows.none? { |row| row[2] == data[:foreign].uuid }
  end

  test "keeps a spreadsheet from running formulas in the cells" do
    data = build_export_tenant
    formula = '=HYPERLINK("https://example.com","klik")'
    data[:signed_recipient].update_columns(name: formula)
    dashed = export_contract("-x.pdf", "%PDF-1.4 x", tenant: data[:tenant])

    rows = rows_of(zip_entries(pack(data).parts.last)["prehlad.csv"])

    assert_equal "'#{formula}", rows.find { |row| row[2] == data[:first].uuid && row[9] == "podpisany@example.com" }[8]
    assert_equal "'-x.pdf", rows.find { |row| row[2] == dashed.uuid }[7]
    assert rows.map { |row| row[5] }.none? { |folder| folder.start_with?("'") }
  end

  test "reads the rows of any number of bundles with the same number of queries" do
    tenant = Tenant.create!(name: "Počty s.r.o.", plan: :pro)
    export = tenant.exports.create!
    add_bundle = lambda do
      bundle = Bundle.create!(tenant: tenant, contracts: [ export_contract("a.pdf", "%PDF-1.4 a"), export_contract("b.pdf", "%PDF-1.4 b") ])
      bundle.recipients.create!(email: "podpisujuci@example.com", name: "Podpisujúci")
    end
    queries = lambda do
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { TenantExportPacker::Overview.new(export, locale: :sk).to_csv }
      count
    end
    add_bundle.call
    one_bundle = queries.call

    3.times { add_bundle.call }

    assert_equal one_bundle, queries.call
  end

  test "starts with a BOM and separates the columns with semicolons" do
    csv = zip_entries(pack(build_export_tenant).parts.last)["prehlad.csv"]
    assert csv.start_with?("\uFEFF")
    assert_includes csv.lines.first, ";"
  end

  test "uses the locale of the requesting user" do
    data = build_export_tenant
    users(:one).update_columns(locale: "en")
    rows = rows_of(zip_entries(pack(data).parts.last)["prehlad.csv"])
    assert_equal "Contract UUID", rows.headers[2]
    assert_includes rows.map { |row| row[10] }, "awaiting signature"
  end

  test "puts the overview into the last part and attaches it on its own" do
    export = pack(build_export_tenant, part_size: 1)

    assert_equal 3, export.parts.size
    parts = export.parts.sort_by { |part| part.filename.to_s }
    assert parts[0..1].none? { |part| zip_entries(part).key?("prehlad.csv") }
    last = zip_entries(parts.last)
    assert last.key?("prehlad.csv")
    assert_equal last["prehlad.csv"], export.overview.download.force_encoding(Encoding::UTF_8)
    assert_equal "prehlad.csv", export.overview.filename.to_s
    assert_equal "text/csv", export.overview.content_type
    assert_equal [ "1", "2", "3" ], rows_of(last["prehlad.csv"]).map { |row| row[6] }.uniq.sort
  end

  test "sets the counts of the export" do
    data = build_export_tenant
    export = pack(data)
    assert_equal 3, export.contracts_count
    assert_equal zip_entries(export.parts.sole).keys.size - 1, export.files_count
    assert_equal export.parts.sole.blob.byte_size, export.byte_size
  end

  test "exports archive records whose contract was deleted to archiv/" do
    data = build_export_tenant
    record = ContractValidationRecord.create!(
      tenant: data[:tenant], contract: nil, source_contract_uuid: SecureRandom.uuid, source_version_number: 1,
      filename: "stará zmluva.pdf", document_hash: Digest::SHA256.hexdigest("stara"), signature_levels: [ "BASELINE_B" ], signatures_count: 1,
      validation_details: {}
    )
    export = pack(data)

    entries = zip_entries(export.parts.last)
    path = "archiv/#{record.created_at.to_date.iso8601} stará zmluva.pdf (#{record.id}).json"
    assert_equal "stará zmluva.pdf", JSON.parse(entries.fetch(path))["filename"]
    row = rows_of(entries["prehlad.csv"]).find { |r| r[5] == "archiv" }
    assert_equal "stará zmluva.pdf", row[7]
  end

  test "packs an organization without documents into one part with the overview only" do
    tenant = Tenant.create!(name: "Prázdna s.r.o.", plan: :pro)
    tenant.memberships.create!(user: users(:one), role: :owner)
    export = tenant.exports.create!(requested_by: users(:one))
    TenantExportPacker.new(export).call

    assert_equal 1, export.reload.parts.size
    assert_equal [ "prehlad.csv" ], zip_entries(export.parts.sole).keys
  end

  test "lists the missing files of a contract in its rows" do
    data = build_export_tenant
    blob = data[:first].documents.first.blob.blob
    blob.service.delete(blob.key)
    export = pack(data)

    path = export.missing_files.sole["path"]
    rows = rows_of(zip_entries(export.parts.last)["prehlad.csv"]).select { |row| row[2] == data[:first].uuid }
    assert rows.all? { |row| row[13] == path }
  end
end
