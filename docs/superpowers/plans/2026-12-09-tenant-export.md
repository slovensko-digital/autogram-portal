# Bulk export of an organization's documents – Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An owner of a PRO organization (or of one in the grace period after leaving PRO) requests an export of all the organization's documents, a background job packs them into ZIP parts on the storage, the owner gets an e-mail and downloads the parts from the organization settings for 2 days.

**Architecture:** A `TenantExport` record per request holds the state, the resume cursor and the attached parts. `TenantExportPacker` writes the contracts into ZIP parts (rubyzip, stored entries) part by part and finishes with an overview CSV; `TenantExportJob` runs it (one at a time, resumable), `TenantExportMailer` tells the owner. `Tenants::ExportsController` requests exports and redirects downloads to signed storage URLs valid 5 minutes; an hourly cron job purges expired exports.

**Tech Stack:** Rails 8.1, Active Storage (S3 in production, Disk in test/staging), GoodJob 4.24, rubyzip 3.7, Pundit, Minitest.

**Spec:** `docs/superpowers/specs/2026-12-09-tenant-export-design.md` (issue #496).

## Global Constraints

- Commits are made as the user (git user Marek Ceľuch) with no Co-Authored-By, Claude-Session or "Generated with" lines; messages lowercase and neutral, like `explain in the user guide when a document sent for signature counts`.
- Every user-facing string goes to `config/locales/sk.yml` and `en.yml` with identical keys (compare the flattened key sets after each task that adds keys).
- `bin/rubocop` stays clean (rails-omakase, `[ "a", "b" ]`); `bin/rails zeitwerk:check` after adding classes; annotate models after the migration (`bundle exec annotaterb models`).
- Tailwind class names appear literally in the source; no interpolated class names.
- Part size: 500 MB by default, `TENANT_EXPORT_PART_MB` overrides it. An export is kept 2 days after it is ready. A download redirects to `blob.url(expires_in: 5.minutes, disposition: :attachment)`.
- ZIP layout, file names and CSV format exactly as in the spec ("Layout of the ZIP", "CSV overview"): UTF-8 with BOM, `;` separator, part names `autogram-portal-export-<YYYY-MM-DD>-cast-<NN>.zip` (`NN` zero-padded to 2 digits, the date of `TenantExport#created_at`).
- Exported: contracts with `tenant_id` of the tenant (standalone and bundled) and archive records of the tenant whose contract was deleted. Not exported: other tenants' contracts (including bundles the tenant received), visual stamps. Scans of paper signatures only if PR #473 is on `main` when this is implemented (then `dokazy/sken-<signer contract id>.pdf`); otherwise leave them out.
- In tests GoodJob runs jobs inline; for enqueue assertions switch to `ActiveJob::Base.queue_adapter = :test` and restore the previous adapter in `ensure`/`teardown` (see `test/controllers/recipients_controller_test.rb`).

## Review Focus

1. File names with diacritics, path separators or duplicates in one folder: every ZIP entry path is safe (no `..`, no empty segment) and unique, diacritics kept (Task 2).
2. A double click on "Pripraviť export": only one export is pending or processing per tenant, enforced by the database (Task 1, Task 5).
3. An organization with no contracts: the export is ready with one part holding only `prehlad.csv` (Task 3).
4. The requesting user deleted while the export is packed: the export still finishes and no e-mail is sent (Task 4).
5. A download link of one export used with another export's id, or of an expired export: refused (Task 5).

---

### Task 1: `TenantExport` model, migration and who may export

**Files:**
- Create: `db/migrate/20261209120000_create_tenant_exports.rb`, `app/models/tenant_export.rb`, `test/models/tenant_export_test.rb`
- Modify: `app/models/tenant.rb` (association, `documents_exportable?`), `app/models/tenant/retention.rb` (public `in_plan_change_grace?`), `Gemfile` (`gem "rubyzip", "~> 3.7"`, now used directly), `db/schema.rb`, `test/models/tenant_test.rb` (or a new `test/models/tenant/export_eligibility_test.rb`)

**Interfaces:**
- Produces:
  - table `tenant_exports`: `tenant_id` (FK, not null), `requested_by_id` (FK to users, `on_delete: :nullify`), `status` string not null default `"pending"`, `packed_contract_id` bigint, `part_last_contract_ids` bigint array not null default `[]`, `missing_files` jsonb not null default `[]` (array of `{ "contract_id" => Integer|nil, "path" => String }`), `contracts_count` integer, `files_count` integer, `byte_size` bigint, `started_at`, `finished_at`, `expires_at`, timestamps; index on `tenant_id`; unique partial index on `tenant_id` where `status IN ('pending','processing')`; index on `[status, expires_at]`.
  - `TenantExport` – `belongs_to :tenant`, `belongs_to :requested_by, class_name: "User", optional: true`, `enum :status, { pending:, processing:, ready:, failed:, expired: }` (string values, `validate: true`), `has_many_attached :parts`, `has_one_attached :overview`, `RETENTION = 2.days`, `self.part_size -> Integer` (bytes; `TENANT_EXPORT_PART_MB` or 500, in MB), scope `in_progress` (pending or processing), scope `due_for_expiry` (ready with `expires_at <= Time.current`), `expire!` (purges parts and overview, sets `expired`), `part_number_for(contract_id) -> Integer` (1 + number of `part_last_contract_ids` smaller than `contract_id`).
  - `Tenant has_many :exports, class_name: "TenantExport", dependent: :destroy`; `Tenant#documents_exportable? -> Boolean` = `pro? || (basic? && in_plan_change_grace?)`; `Tenant::Retention#in_plan_change_grace?(at: Time.current) -> Boolean` = `plan_changed_at.present? && retention_grace_ends_at > at`.

- [ ] **Step 1: Write the failing tests**

```ruby
# test/models/tenant_export_test.rb
test "a tenant has at most one export in progress" do
  tenant = tenants(:one)
  tenant.exports.create!(requested_by: users(:one))
  assert_raises(ActiveRecord::RecordNotUnique) { tenant.exports.create!(requested_by: users(:one)) }
  tenant.exports.first.update!(status: :ready)
  assert tenant.exports.create!(requested_by: users(:one)).pending?
end

test "the part size is 500 MB unless TENANT_EXPORT_PART_MB sets it" do
  assert_equal 500.megabytes, TenantExport.part_size
  ENV["TENANT_EXPORT_PART_MB"] = "2"
  assert_equal 2.megabytes, TenantExport.part_size
ensure
  ENV.delete("TENANT_EXPORT_PART_MB")
end

test "the part of a contract follows the last contracts of the finished parts" do
  export = TenantExport.new(part_last_contract_ids: [ 10, 25 ])
  assert_equal 1, export.part_number_for(3)
  assert_equal 1, export.part_number_for(10)
  assert_equal 2, export.part_number_for(11)
  assert_equal 3, export.part_number_for(40)
end

test "expire! purges the files and marks the export expired" # attach a part and an overview, call expire!, assert both detached, status expired

# eligibility (tenant tests)
test "a PRO tenant may export its documents"                               # tenants(:one).update!(plan: :pro) → documents_exportable?
test "a Basic tenant that never had PRO may not export"                    # plan_changed_at nil → false
test "a Basic tenant may export during the grace period after leaving PRO" # pro → basic now → true; travel PlanLimits.plan_change_grace + 1.minute → false
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/models/tenant_export_test.rb test/models/tenant_test.rb`
Expected: FAIL / ERROR (`uninitialized constant TenantExport`, `undefined method 'documents_exportable?'`).

- [ ] **Step 3: Implement the migration, `TenantExport`, the tenant methods and the Gemfile line; run `bin/rails db:migrate`, `bundle exec annotaterb models`, `bundle install`.**

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bin/rails test test/models/tenant_export_test.rb test/models/tenant_test.rb && bin/rails zeitwerk:check`
Expected: PASS, "All is good!".

- [ ] **Step 5: Commit**

```bash
git add Gemfile Gemfile.lock db/migrate/20261209120000_create_tenant_exports.rb db/schema.rb app/models/tenant_export.rb app/models/tenant.rb app/models/tenant/retention.rb test/models
git commit -m "add the export of an organization's documents and who may request it"
```

---

### Task 2: Packing the contracts into ZIP parts

**Files:**
- Create: `app/services/tenant_export_packer.rb`, `app/services/tenant_export_packer/paths.rb` (folder and file names), `test/services/tenant_export_packer_test.rb`, `test/support/tenant_export_helper.rb`

**Interfaces:**
- Consumes: `TenantExport` (Task 1): `part_size`, `packed_contract_id`, `part_last_contract_ids`, `missing_files`, `parts`.
- Produces:
  - `TenantExportPacker.new(export, part_size: TenantExport.part_size).call -> TenantExport` – packs every contract of `export.tenant` with `id > export.packed_contract_id.to_i`, ordered by `id`, in batches with documents, content versions (with `contract_validation_record`), signer contracts → sessions → signature evidence records and their attachments preloaded. Before a contract it compares `current part bytes + contract bytes` (sum of `byte_size` of its blobs) with `part_size`; when the part is not empty and it would overflow, it finishes the part. Finishing a part attaches it (`content_type: "application/zip"`), deletes the temp file and saves in one `update!` the cursor (`packed_contract_id`), `part_last_contract_ids << last contract id of the part` and the part's missing files. Task 3 adds the closing step (archive and CSV) to `call`; in this task `call` finishes the last part when the contracts run out.
  - `TenantExportPacker::Paths` – `contract_folder(contract) -> String` (spec layout: `"<YYYY-MM-DD> <bundle name, else the first document's file name> (<uuid first 8>)"`, plus `"/<first document's file name> (<contract uuid first 8>)"` for a bundle with more than one contract; standalone: `"<contract date> <first document's file name> (<uuid8>)"`), `safe_name(name) -> String` (`ActiveStorage::Filename.new(name).sanitized`, no leading dots, at most 100 characters, keeps the extension), `unique_in(folder_names_set, name) -> String` (`"zmluva.pdf"`, `"zmluva (2).pdf"`, …).
  - Entries: `originaly/<file>`, `verzie/v<N>-<origin>-<file>`, `verzie/v<N>-overenie.json` (the `contract_validation_record`'s `validation_details` with `filename`, `document_hash`, `signature_levels`, `signatures_count`, `created_at`, `expires_at`), `dokazy/<public_reference>-verejny.<ext>` (`sealed_evidence`, else `signed_manifest` as `.json`), `dokazy/<public_reference>-neverejny.<ext>` (`private_evidence_package`). Entries are written with `Zip::OutputStream`, `put_next_entry(path, "", nil, Zip::Entry::STORED)`, file content streamed with `blob.download { |chunk| zos.write(chunk) }`.
  - A blob missing in the storage (`ActiveStorage::FileNotFoundError`) is skipped and recorded as `{ "contract_id" => id, "path" => entry path }`.
  - `test/support/tenant_export_helper.rb` (require it explicitly in the tests that use it):
    - `build_export_tenant -> Hash` creates a PRO tenant owned by `users(:one)` with: bundle "Zmluvy 2026" with two contracts (`zmluva.pdf` with content `"%PDF-1.4 zmluva"`, `príloha č. 1.pdf`) and two recipients – one signed the first contract through an `AdesEvidenceSession` (signed_at set, evidence record with sealed and private evidence, as in `test/controllers/signature_evidence_verifications_controller_test.rb`), one still awaiting; content versions v1 `signing` and v2 `extension` on the first contract; a standalone contract `faktúra.pdf` with v1 `uploaded_signed` and a `ContractValidationRecord`; a contract of `tenants(:two)`.
    - It returns `{ tenant:, bundle:, first:, second:, standalone:, foreign:, v1:, v2:, evidence:, signed_recipient:, awaiting_recipient: }`.
    - `zip_entries(attachment) -> Hash{String => String}` reads a part (entry path → content).

- [ ] **Step 1: Write the failing tests**

```ruby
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
  assert entries.key?("#{contract_folder}/dokazy/#{data[:evidence].public_reference}-verejny.json")
  assert entries.key?("#{contract_folder}/dokazy/#{data[:evidence].public_reference}-neverejny.asice")
  standalone = "#{data[:standalone].created_at.to_date.iso8601} faktúra.pdf (#{data[:standalone].uuid.first(8)})"
  assert entries.key?("#{standalone}/verzie/v1-overenie.json")
  assert_equal "autogram-portal-export-#{export.created_at.to_date.iso8601}-cast-01.zip", export.parts.sole.filename.to_s
end

test "leaves out the contracts of other organizations" # no entry contains data[:foreign].uuid.first(8)

test "starts a new part between contracts and never splits a contract" do
  # part_size: 1 → one part per contract, each part holds whole folders of one contract only; names cast-01..cast-03;
  # part_last_contract_ids == contract ids in order; packed_contract_id == last contract id
end

test "lists a file missing in the storage and packs the rest" do
  # delete the blob of zmluva.pdf from the service (blob.service.delete(blob.key)) → its path in export.missing_files,
  # the other entries present
end

test "resumes after the last finished part" do
  # pack with part_size: 1 into a fresh export, then build a second export: attach the first part of the first
  # export's blob to it, set packed_contract_id/part_last_contract_ids to the first contract; call the packer →
  # parts.size == 3, part 1 is the same blob (id unchanged), the first contract is not packed again
end

test "makes file names safe and unique within their folder" do
  # a contract with documents "zmluva.pdf", "zmluva.pdf" and "../tajné/plán.pdf" →
  # entries ".../originaly/zmluva.pdf", ".../originaly/zmluva (2).pdf" and one entry for the third whose path has no
  # ".." segment and no "/" inside the file name; "tajné"/"plán" keep their diacritics
end
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/services/tenant_export_packer_test.rb`
Expected: ERROR `uninitialized constant TenantExportPacker`.

- [ ] **Step 3: Implement `TenantExportPacker` and `TenantExportPacker::Paths`** (temp files in `Dir.mktmpdir("tenant-export")`, one open part at a time).

- [ ] **Step 4: Run them to verify they pass**

Run: `bin/rails test test/services/tenant_export_packer_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/services/tenant_export_packer.rb app/services/tenant_export_packer test/services/tenant_export_packer_test.rb test/support/tenant_export_helper.rb
git commit -m "pack the documents, versions and evidence of an organization into zip parts"
```

---

### Task 3: Overview CSV and archive records without a contract

**Files:**
- Create: `app/services/tenant_export_packer/overview.rb`, `test/services/tenant_export_packer_overview_test.rb`
- Modify: `app/services/tenant_export_packer.rb` (closing step), `config/locales/sk.yml`, `config/locales/en.yml`

**Interfaces:**
- Consumes: Task 2's packer, `Paths`, `test/support/tenant_export_helper.rb`; `TenantExport#part_number_for`, `missing_files`.
- Produces:
  - Closing step of `TenantExportPacker#call`, after the contracts: into the current part (a new part 1 when there is none) it writes `archiv/<YYYY-MM-DD> <filename> (<id>).json` for each `ContractValidationRecord.where(tenant:, contract_id: nil)` (same JSON fields as `v<N>-overenie.json`) and `prehlad.csv`, finishes the part, attaches the same CSV as `export.overview` (`prehlad.csv`, `text/csv`) and sets `contracts_count`, `files_count`, `byte_size` (sum of the parts).
  - `TenantExportPacker::Overview.new(export, locale:).to_csv -> String` – `"\uFEFF"` + CSV with `col_sep: ";"`, headers from `tenant_exports.overview.columns.*` in `locale` (the requesting user's locale, `I18n.default_locale` without one). Columns: `bundle_name`, `bundle_uuid`, `contract_uuid`, `created_at`, `author_email`, `folder`, `part`, `documents` (file names joined by `", "`), `signer_name`, `signer_email`, `state`, `signed_at`, `signing_method`, `missing_files` (paths joined by `", "`). One row per signer contract (name and e-mail from the recipient for `RecipientSigner`, from the user for `UserSigner`, empty for `AnonymousSigner`); a contract without signer contracts has one row with the signer columns empty. `state` from `tenant_exports.overview.states.{signed,declined,superseded,withdrawn,awaiting}` (signed_at, declined_at, superseded_at, recipient withdrawn_at, else awaiting). `signing_method` = `ActivityEvent.signing_method_for(signed session)`. Archive records without a contract get a row with `documents` = their filename and `folder` = `archiv`. Times as `iso8601`.

- [ ] **Step 1: Write the failing tests**

```ruby
test "writes a row per contract and signer with its folder and part" do
  # build_export_tenant (signed_recipient signed the first contract, awaiting_recipient did not)
  # rows = CSV.parse(csv.delete_prefix("\uFEFF"), col_sep: ";", headers: true)
  # assert_equal I18n.t("tenant_exports.overview.columns.contract_uuid", locale: :sk), rows.headers[2]
  # the first contract has two rows: state "podpísaný" with signing_method "ades_evidence", and "čaká na podpis"
  # the standalone contract has one row with empty signer columns; every row's part == "1"
end

test "starts with a BOM and separates the columns with semicolons"   # csv.start_with?("\uFEFF"), header line contains ";"
test "puts the overview into the last part and attaches it on its own" # part_size: 1 → last part has prehlad.csv, others not; export.overview.download == that entry
test "exports archive records whose contract was deleted to archiv/" # ContractValidationRecord with contract nil → entry archiv/<date> <filename> (<id>).json + a CSV row with folder "archiv"
test "packs an organization without documents into one part with the overview only" # Review Focus 3: parts.size == 1, entries.keys == ["prehlad.csv"]
test "lists the missing files of a contract in its rows"             # as in Task 2's missing-file test, the path in missing_files column
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/services/tenant_export_packer_overview_test.rb`
Expected: ERROR `uninitialized constant TenantExportPacker::Overview`.

- [ ] **Step 3: Implement `Overview`, the closing step and the locale keys** (`tenant_exports.overview.columns.*`, `tenant_exports.overview.states.*`; Slovak states: "podpísaný", "odmietnutý", "nahradený", "stiahnutý", "čaká na podpis").

- [ ] **Step 4: Run them and Task 2's tests to verify they pass**

Run: `bin/rails test test/services/tenant_export_packer_test.rb test/services/tenant_export_packer_overview_test.rb`
Expected: PASS (Task 2's tests now see `prehlad.csv` in the last part; adjust only assertions that counted all entries).

- [ ] **Step 5: Commit**

```bash
git add app/services config/locales test/services
git commit -m "add an overview of the signers and the archive records to the export"
```

---

### Task 4: Background job and e-mails

**Files:**
- Create: `app/jobs/tenant_export_job.rb`, `app/mailers/tenant_export_mailer.rb`, `app/views/tenant_export_mailer/{ready,failed}.{html,text}.erb`, `test/jobs/tenant_export_job_test.rb`, `test/mailers/tenant_export_mailer_test.rb`, `test/mailers/previews/tenant_export_mailer_preview.rb`
- Modify: `config/locales/sk.yml`, `config/locales/en.yml`

**Interfaces:**
- Consumes: `TenantExportPacker.new(export).call` (Tasks 2–3), `TenantExport` statuses and `RETENTION`.
- Produces:
  - `TenantExportJob.perform_later(export)`: sets `processing` and `started_at` (keeps an earlier `started_at` when resumed), runs `pack(export)` (private, `TenantExportPacker.new(export).call`), then `ready`, `finished_at`, `expires_at = finished_at + TenantExport::RETENTION`, and `TenantExportMailer.with(export:).ready.deliver_later` when `requested_by` exists. On `StandardError`: `Rails.error.report(error)`, purge the attached parts and overview, `failed`, `TenantExportMailer.with(export:).failed.deliver_later` when `requested_by` exists; the error is not re-raised. `include GoodJob::ActiveJobExtensions::Concurrency` with `good_job_control_concurrency_with(perform_limit: 1, key: "tenant_export")`; `include GoodJob::ActiveJobExtensions::InterruptErrors` with `retry_on GoodJob::InterruptError, wait: 0, attempts: 10` (resumes through the packer's cursor; the extension raises before `perform`, so the `rescue StandardError` inside `perform` does not swallow it). Skips exports that are not `pending` or `processing`.
  - `TenantExportMailer.with(export:).ready` / `.failed`: to `export.requested_by.email`, locale from the user (`locale.presence || I18n.default_locale`), link `edit_user_registration_url(anchor: "organization")`, organization name `export.tenant.sender_display_name`. Subjects (sk): "Export dokumentov je pripravený" / "Export dokumentov sa nepodaril"; the ready mail says the parts can be downloaded until `expires_at` (`l(..., format: :long)`).

- [ ] **Step 1: Write the failing tests**

```ruby
test "marks the export ready, keeps it 2 days and e-mails the owner who requested it" do
  # build_export_tenant; export pending; assert_emails 1 { TenantExportJob.perform_now(export) }
  # export.reload.ready?; expires_at == finished_at + 2.days; mail.to == [users(:one).email]; mail body has
  # edit_user_registration_url(anchor: "organization")
end

test "marks a failed export failed, purges its parts, reports the error and tells the owner" do
  # class FailingJob < TenantExportJob; private def pack(export) = (export.parts.attach(...); raise "boom"); end
  # assert_error_reported(RuntimeError) { FailingJob.perform_now(export) }; failed?; parts empty; one e-mail
end

test "finishes without an e-mail when the requesting user was deleted" # Review Focus 4: requested_by nil → ready, assert_no_emails
test "leaves an expired or ready export alone"                          # status ready → perform_now does not change it
test "packs one export at a time"                                       # TenantExportJob.good_job_concurrency_config[:perform_limit] == 1

# mailer
test "the ready e-mail is in the language of the owner and names the organization" # sk and en subjects, tenant name in body
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/jobs/tenant_export_job_test.rb test/mailers/tenant_export_mailer_test.rb`
Expected: ERROR `uninitialized constant TenantExportJob`.

- [ ] **Step 3: Implement the job, the mailer, its views, preview and locale keys** (`tenant_export_mailer.ready.*`, `tenant_export_mailer.failed.*`).

- [ ] **Step 4: Run them to verify they pass**

Run: `bin/rails test test/jobs/tenant_export_job_test.rb test/mailers/tenant_export_mailer_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/jobs/tenant_export_job.rb app/mailers/tenant_export_mailer.rb app/views/tenant_export_mailer test/jobs/tenant_export_job_test.rb test/mailers config/locales
git commit -m "prepare the export in the background and e-mail the owner when it is done"
```

---

### Task 5: Requesting and downloading in the organization settings

**Files:**
- Create: `app/controllers/tenants/exports_controller.rb`, `app/views/tenants/_export.html.erb`, `test/integration/tenant_exports_test.rb`
- Modify: `app/policies/tenant_policy.rb`, `test/policies/tenant_policy_test.rb`, `config/routes.rb`, `app/views/tenants/_settings.html.erb`, `config/locales/sk.yml`, `config/locales/en.yml`

**Interfaces:**
- Consumes: `Tenant#documents_exportable?`, `Tenant#exports`, `TenantExport` (Task 1), `TenantExportJob` (Task 4), `Tenant#storage_bytes`, `TenantExport.part_size`.
- Produces:
  - `TenantPolicy#export?` = `update? && record.documents_exportable?`; `TenantPolicy#download_export?` = `update?`.
  - Routes inside `resource :tenant`: `resources :exports, only: [ :create ], controller: "tenants/exports" do get "files/:attachment_id", on: :member, action: :download, as: :download end` → `tenant_exports_path`, `download_tenant_export_path(export, attachment_id:)`.
  - `Tenants::ExportsController` (same structure as `Tenants::MembershipsController`, `include ActiveStorage::SetCurrent` so the Disk service can build URLs):
    - `create`: `authorize current_tenant, :export?`; when `current_tenant.exports.in_progress.exists?` redirect to `tenant_settings_path` with alert `tenants.exports.create.in_progress`; otherwise expire (`expire!`) every `ready` export of the tenant, create a pending export with `requested_by: current_user`, `TenantExportJob.perform_later(export)`, redirect with notice `tenants.exports.create.success`. `ActiveRecord::RecordNotUnique` (double click) → the same in-progress alert.
    - `download`: `authorize current_tenant, :download_export?`; `export = current_tenant.exports.ready.where("expires_at > ?", Time.current).find(params[:id])`; the attachment must be one of `export.parts` or `export.overview` (`find` by `attachment_id` among them, else 404); `redirect_to attachment.blob.url(expires_in: 5.minutes, disposition: :attachment), allow_other_host: true`.
    - A denial redirects to `tenant_settings_path` with `tenants.alerts.owner_required` (as memberships).
  - `tenants/_export.html.erb` (locals: `tenant:`, `export:` = latest export), rendered in `_settings` after the usage when `policy(tenant).export?` or (`policy(tenant).download_export?` and `export&.ready?`): title "Export dokumentov", intro; when exportable and nothing in progress: estimate `t(".estimate", size: number_to_human_size(tenant.storage_bytes), count: parts)` with `parts = [ (tenant.storage_bytes.to_f / TenantExport.part_size).ceil, 1 ].max`, button "Pripraviť export" (`button_to tenant_exports_path`); pending/processing: "Export sa pripravuje. Keď bude hotový, pošleme vám e-mail."; ready: list of parts and the overview with `number_to_human_size(blob.byte_size)` and download links, "Na stiahnutie do %{time}"; failed: "Export sa nepodaril. Skúste to znova." with the button.

- [ ] **Step 1: Write the failing tests**

```ruby
# test/policies/tenant_policy_test.rb
test "an owner of a PRO organization may request and download an export" # export?, download_export?
test "an owner of a Basic organization may export only during the grace period after leaving PRO"
test "a member who is not the owner may neither request nor download an export"

# test/integration/tenant_exports_test.rb
test "an owner requests an export and the job is enqueued"            # queue_adapter :test; assert_enqueued_with(job: TenantExportJob); pending export with requested_by
test "a second request while an export is prepared is refused"       # Review Focus 2: no new export, alert in_progress
test "a new export deletes the files of the previous one"            # previous ready export with a part → expired, part purged
test "a member who is not the owner cannot request or download"      # redirect with owner_required alert, nothing created
test "a Basic organization that never had PRO cannot request an export"
test "a download redirects to an expiring storage URL"               # ready export with a part; response.location includes "/rails/active_storage/disk/" and the part's filename
test "an expired export or another export's file cannot be downloaded" # Review Focus 5: 404 for expires_at in the past; 404 for attachment_id of another export
test "the settings show the estimate, the progress and the ready parts" # GET edit_user_registration_path: estimate text and button; pending → progress text, no button; ready → part file name, size and expiry
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/policies/tenant_policy_test.rb test/integration/tenant_exports_test.rb`
Expected: FAIL / ERROR (`undefined method 'export?'`, `undefined method 'tenant_exports_path'`).

- [ ] **Step 3: Implement the policy, routes, controller, partial and locale keys** (`tenants.export.*`, `tenants.exports.create.*`).

- [ ] **Step 4: Run them to verify they pass**

Run: `bin/rails test test/policies/tenant_policy_test.rb test/integration/tenant_exports_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/controllers/tenants/exports_controller.rb app/views/tenants app/policies/tenant_policy.rb config/routes.rb config/locales test/policies/tenant_policy_test.rb test/integration/tenant_exports_test.rb
git commit -m "let an owner request the export in the organization settings and download its parts"
```

---

### Task 6: Purging expired exports

**Files:**
- Create: `app/jobs/tenant_exports_cleanup_job.rb`, `test/jobs/tenant_exports_cleanup_job_test.rb`
- Modify: `config/application.rb` (`config.good_job.cron`)

**Interfaces:**
- Consumes: `TenantExport.due_for_expiry`, `TenantExport#expire!` (Task 1).
- Produces: `TenantExportsCleanupJob#perform` – `TenantExport.due_for_expiry.find_each(&:expire!)`; cron entry `delete_expired_tenant_exports: { cron: "every hour", class: "TenantExportsCleanupJob" }`.

- [ ] **Step 1: Write the failing tests**

```ruby
test "purges the files of exports past their expiry and marks them expired" # ready + expires_at 1.minute.ago with a part → expired, no parts
test "keeps exports that have not expired yet"                               # expires_at 1.hour.from_now → still ready with its part
test "runs every hour"                                                       # Rails.application.config.good_job.cron[:delete_expired_tenant_exports][:class] == "TenantExportsCleanupJob"
```

- [ ] **Step 2: Run them to verify they fail**

Run: `bin/rails test test/jobs/tenant_exports_cleanup_job_test.rb`
Expected: ERROR `uninitialized constant TenantExportsCleanupJob`.

- [ ] **Step 3: Implement the job and the cron entry.**

- [ ] **Step 4: Run them to verify they pass**

Run: `bin/rails test test/jobs/tenant_exports_cleanup_job_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/jobs/tenant_exports_cleanup_job.rb config/application.rb test/jobs/tenant_exports_cleanup_job_test.rb
git commit -m "delete the files of an export two days after it is ready"
```

---

### Task 7: User guide, screenshots and the whole suite

**Files:**
- Modify: `config/locales/sk.yml`, `config/locales/en.yml` (`docs.index.account.organization_items.export`), `test/controllers/docs_controller_test.rb`, `test/user_guide/screenshots.rb` (only if the organization screenshot needs data for the section), `public/docs/screenshots/{sk,en}/settings-organization.png`

**Interfaces:**
- Consumes: the settings section of Task 5.

- [ ] **Step 1: Write the failing test** – in `test/controllers/docs_controller_test.rb`, assert the guide shows `I18n.t("docs.index.account.organization_items.export.label")` ("Export dokumentov") and its description (who may export, PRO or the grace period after leaving PRO, parts kept 2 days).

- [ ] **Step 2: Run it to verify it fails**

Run: `bin/rails test test/controllers/docs_controller_test.rb`
Expected: FAIL (translation missing / text not found).

- [ ] **Step 3: Add the guide texts in both locales and retake the screenshots**

Run: `bin/rails test test/user_guide/screenshots.rb`
Expected: PASS; `git status` shows the changed `settings-organization.png` in both locales (look at them: the export section with the estimate and the button is visible).

- [ ] **Step 4: Run the checks**

Run: `bin/rails test && bin/rails test:system && bin/rubocop && bin/brakeman -q --no-pager && bin/rails zeitwerk:check`, and compare the flattened sk/en key sets (the 45 pre-existing "only en" keys are unrelated; no new difference).
Expected: all green, no new locale difference.

- [ ] **Step 5: Commit**

```bash
git add config/locales test/controllers/docs_controller_test.rb public/docs/screenshots test/user_guide/screenshots.rb
git commit -m "describe the export of documents in the user guide"
```
