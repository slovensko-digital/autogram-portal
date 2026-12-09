# Builds an organization with documents to export (TenantExportPacker) and reads the exported ZIP parts.
module TenantExportHelper
  # A PRO organization owned by users(:one) with a bundle of two contracts (the first signed by one of its two
  # recipients through AdES with evidence, then extended), a standalone contract with an archive record, and a
  # contract of tenants(:two) that must stay out of the export.
  def build_export_tenant
    tenant = Tenant.create!(name: "Export s.r.o.", plan: :pro)
    tenant.memberships.create!(user: users(:one), role: :owner)

    first = export_contract("zmluva.pdf", "%PDF-1.4 zmluva")
    second = export_contract("príloha č. 1.pdf", "%PDF-1.4 príloha")
    bundle = Bundle.create!(tenant: tenant, name: "Zmluvy 2026", contracts: [ first, second ])
    signed_recipient = bundle.recipients.create!(email: "podpisany@example.com", name: "Ján Podpísaný")
    awaiting_recipient = bundle.recipients.create!(email: "caka@example.com", name: "Eva Čakajúca")

    v1 = first.add_signed_content_version!(
      content: "%PDF-1.4 zmluva podpisana", filename: "zmluva-podpisana.pdf", content_type: "application/pdf", origin: "signing"
    )
    evidence = sign_with_evidence(signed_recipient, first, v1)
    v2 = first.add_signed_content_version!(
      content: "%PDF-1.4 zmluva predlzena", filename: "zmluva-podpisana.pdf", content_type: "application/pdf", origin: "extension"
    )

    standalone = export_contract("faktúra.pdf", "%PDF-1.4 faktura", tenant: tenant)
    signed_invoice = standalone.add_signed_content_version!(
      content: "%PDF-1.4 faktura podpisana", filename: "faktúra.pdf", content_type: "application/pdf", origin: "uploaded_signed"
    )
    ContractValidationRecord.create!(
      tenant: tenant,
      contract: standalone,
      contract_content_version: signed_invoice,
      source_contract_uuid: standalone.uuid,
      source_version_number: signed_invoice.version_number,
      filename: signed_invoice.filename,
      document_hash: Digest::SHA256.hexdigest("%PDF-1.4 faktura podpisana"),
      signature_levels: [ "BASELINE_T" ],
      signatures_count: 1,
      expires_at: 2.years.from_now,
      validation_details: { "signatures" => [ { "signer_name" => "Ján Podpísaný", "valid" => true } ] }
    )

    foreign = export_contract("cudzia.pdf", "%PDF-1.4 cudzia", tenant: tenants(:two))

    { tenant:, bundle:, first:, second:, standalone:, foreign:, v1:, v2:, evidence:, signed_recipient:, awaiting_recipient: }
  end

  # Entry path => content of a ZIP part, both read as UTF-8.
  def zip_entries(attachment)
    attachment.blob.open do |file|
      Zip::File.open(file.path) do |zip|
        zip.entries.to_h do |entry|
          [ entry.name.dup.force_encoding(Encoding::UTF_8), entry.get_input_stream.read.force_encoding(Encoding::UTF_8) ]
        end
      end
    end
  end

  # A contract with one PDF; without +tenant+ it stays unsaved for a bundle.
  def export_contract(filename, content, tenant: nil)
    attributes = {
      documents_attributes: [ { blob: export_blob(filename, content) } ],
      signature_parameters_attributes: { level: "BASELINE_B", format: "PAdES" }
    }
    tenant ? Contract.create!(tenant: tenant, **attributes) : Contract.new(attributes)
  end

  def export_blob(filename, content)
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new(content), filename: filename, content_type: "application/pdf")
  end

  private

  def sign_with_evidence(recipient, contract, version)
    signer_contract = recipient.recipient_signer.signer_contracts.find_by!(contract: contract)
    session = signer_contract.sessions.create!(
      type: "AdesEvidenceSession", signing_started_at: Time.current, status: :signed, options: { "verification_channel" => "sms" }
    )
    signer_contract.update!(signed_at: Time.current)

    evidence = session.create_signature_evidence_record!(
      signer_contract: signer_contract,
      state: "signed",
      contract_content_version: version,
      canonical_payload: { "verification_channel" => "sms", "events" => [] }
    )
    manifest = JSON.generate("reference" => evidence.public_reference, "signed_by" => recipient.name)
    evidence.update!(signed_manifest: manifest)
    evidence.attach_sealed_evidence!(manifest)
    evidence.attach_private_evidence_package!("private-evidence-package")
    evidence
  end
end
