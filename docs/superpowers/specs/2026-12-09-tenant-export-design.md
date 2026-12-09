# Bulk export of an organization's documents – design

Issue: #496.

## Intent

The owner of a PRO organization can download all documents of the organization at once, as a ZIP split into parts.
It is one of the requirements or recommendations of DORA: an organization must be able to take its data out of the
service.

## Goals

- An owner of a PRO tenant requests an export in the organization settings. It is prepared in the background, the
  owner gets an e-mail when it is ready and downloads its parts from the settings for a limited time.
- The export is complete: every contract the tenant owns (standalone and in bundles) with its uploaded originals,
  all its content versions, all its signature evidence, and a CSV overview of who signed what and when.

## Non-goals

- Basic tenants (except during the grace period after leaving PRO); members who are not owners.
- Bundles the organization received for signing from other organizations (they belong to the sender).
- Export through the API, scheduled or automatic exports, importing an export back.
- Visual stamps (`VisualStamp`): signature pictures of users, not documents.

## Anti-goals

- A file of the export reachable without the owner's sign-in, or through a link that does not expire.
- An export that silently leaves files out: a file missing in the storage is listed in the CSV, never just skipped.
- Web requests busy for the duration of packing.

## Approaches

1. **Chosen – export prepared in the background.** A GoodJob job packs the ZIP parts into the storage (S3 in
   production), the owner downloads them from the settings. Works for an organization of any size; downloads go
   straight from the storage and can be resumed. Costs a table, a job, an e-mail and a cleanup.
2. Rejected – a ZIP streamed while it downloads (gem zip_kit), e.g. one per year. No table or job, but every byte
   goes through the app server, a Puma thread is busy for minutes, the proxy timeout of the response applies and an
   interrupted download starts over. Too fragile once all versions and evidence are included.
3. Rejected – listing and downloading through the API: an owner without a developer could not use it.

## What the user decided

- Contents: originals, all content versions (also those an extension or another signature superseded), all
  signature evidence (public and private evidence packages), CSV overview.
- Only the owner of a PRO organization, as the issue says, and also during the grace period after the organization
  leaves PRO (leaving is the main case of DORA); a ready export stays downloadable until it expires.
- Approach 1, files downloaded straight from S3 through signed links; an export is kept 2 days.

## Design

### Request and status (organization settings)

- A section "Export dokumentov" in the organization settings (`tenants/_settings`, on
  `edit_user_registration_path(anchor: "organization")`), shown to owners. Pundit: `TenantPolicy#export?` =
  `update?` (selected tenant, owner) and the tenant is PRO or is in the grace period after leaving PRO (Basic with
  `plan_changed_at + PlanLimits.plan_change_grace` in the future, see `Tenant::Retention`).
  `TenantPolicy#download_export?` = `update?`: a ready export stays downloadable until it expires, whatever the plan.
- A button "Pripraviť export". While an export is being prepared, the section shows that instead of the button.
  When it is ready, it lists the parts (name, size), when it was made and until when it can be downloaded.
  A failed export says so and offers the button again.
- One export per tenant at a time. Requesting a new one deletes the files of the previous one.
- When the export is ready (or failed), the owner who requested it gets an e-mail linking to the settings section,
  never to the files.

### Model

- `TenantExport`: `tenant`, `requested_by` (user, nullable once the user is deleted), `status`
  (`pending`, `processing`, `ready`, `failed`, `expired`), `finished_at`, `expires_at`, counts (contracts, files)
  and total byte size, `has_many_attached :parts` and `has_one_attached :overview` (the CSV). The row stays after
  the files expire, as a record of who exported when. `Tenant has_many :exports, dependent: :destroy`.

### Packing (`TenantExportJob`)

- Goes through `Contract.where(tenant:)` in batches, oldest first, with the attachments preloaded.
- Writes the entries with rubyzip (already in the bundle) to a temp file, Zip64 on, entries stored without
  compression (PDFs and ASiC containers are compressed already).
- Parts split only between contracts: a new part starts when the next contract would make the part larger than
  the part size, so all files of a contract are in one part. The part size is 500 MB by default (it also bounds the
  temp disk the job needs), `TENANT_EXPORT_PART_MB` overrides it. A contract larger than the part size gets a part
  of its own. Every part is a complete ZIP by itself (not a multi-volume ZIP), named
  `autogram-portal-export-<YYYY-MM-DD>-cast-<NN>.zip`.
- Sizes are bounded: one document is at most `MAX_DOCUMENT_SIZE_MB` (25 MB on staging and in `.env.sample`) and the
  stored files of a PRO tenant at most `PRO_STORAGE_GB` (`Tenant::Usage#storage_bytes` counts the originals and the
  content versions, which are nearly the whole export). A contract therefore stays far below the part size; the "own
  part" rule is only a safety net. An export has about `storage_bytes / part size` parts (at most 100 with 50 GB and
  500 MB parts); the settings section shows that estimate before the owner requests the export.
- Each finished part is attached and its temp file deleted before the next part starts, so the disk holds one part
  at a time.
- A file missing in the storage (`ActiveStorage::FileNotFoundError`) does not stop the export; it goes to the CSV.
- An interrupted job (deploy, restart) resumes instead of starting over: finished parts stay attached and the job
  continues after the last contract of the last finished part (Rails 8.1 `ActiveJob::Continuable` with that cursor,
  or the cursor kept on `TenantExport` if GoodJob 4.24 does not support continuations). An error marks the export
  failed and is reported to Rollbar (`Rails.error.report`).
- At most one export is packed at a time in the whole app (GoodJob concurrency limit on the job), so exports do not
  compete with each other for the jobs' process, disk and bandwidth; others wait as `pending`.

### Layout of the ZIP

```
<YYYY-MM-DD> <bundle name, else the first document's file name> (<first 8 chars of uuid>)/
  <for a bundle with several contracts: first document's file name (<uuid8>)>/
    originaly/<file name>
    verzie/v<N>-<origin>-<file name>
    verzie/v<N>-overenie.json          # validation details of the archive (contract_validation_record), if any
    dokazy/<public_reference>-verejny.<ext>
    dokazy/<public_reference>-neverejny.<ext>
```

A standalone contract is its own top folder. Names are made filesystem-safe and unique within their folder.
Scans of paper signatures (#473) go to `dokazy/` too if that feature is on main by then.

Archive records (`contract_validation_records`) whose contract was deleted stay in the archive without a document
(`dependent: :nullify`). They go to `archiv/<YYYY-MM-DD> <file name> (<id>).json` with their validation details,
and have rows in the CSV too.

### CSV overview (`prehlad.csv`)

- UTF-8 with BOM and `;` as the separator, so Slovak Excel opens it.
- One row per contract and signer (a contract without signers has one row with the signer columns empty): bundle
  name and uuid, contract uuid, created at, author e-mail, the folder in the ZIP and the number of the part,
  document file names, signer name and e-mail, signer state (signed, declined, awaiting, withdrawn, superseded),
  signed at, signing method, files missing in the storage.
- Each contract is in exactly one part, so its row names one part number.
- Downloadable next to the parts and included in the last part.

### Download and expiry

- A download action authorizes the owner (`TenantPolicy#download_export?`) and redirects to a signed S3 URL made at
  that moment (`blob.url(expires_in: 5.minutes, disposition: :attachment)`), never to a permanent `rails_blob` link.
  Production otherwise serves files through Rails (`resolve_model_to_route = :rails_storage_proxy`, because of PDF
  previews in iframes); the export is the one place that redirects to S3, so the parts do not go through Puma.
- An export is kept 2 days after it is ready (`expires_at`). A GoodJob cron job (hourly) purges the files of exports
  past `expires_at` and marks them expired.

### Texts and guide

- Every new string in `sk.yml` and `en.yml`; the user guide (`docs.index`) describes the export in the
  organization settings and the screenshot of that section is retaken.

## Tests (to cover)

- Packing a tenant with a bundle of two contracts and a standalone contract, several content versions, public and
  private evidence: unzip the parts and check the layout and the CSV rows.
- Splitting into parts with a tiny part size keeps each contract in one part; a contract bigger than the part size
  gets its own part; a missing blob is listed in the CSV.
- An interrupted job resumes after the last finished part without packing its contracts again.
- An archive record of a deleted contract is exported to `archiv/`.
- A foreign tenant's contracts and bundles received from others are not in the export.
- Policy: a member who is not the owner, a Basic tenant that never left PRO or whose grace period ended, and another
  tenant are refused the request; an owner of a tenant in the grace period after leaving PRO may request one; a
  ready export stays downloadable after the plan changes; a non-owner is refused the download.
- The download redirects to an expiring storage URL; the cleanup job purges expired exports; the e-mail goes to the
  requesting owner.

## Left to the builder

The exact names of routes, partials and methods; the CSV column headers; the GoodJob queue the job runs on (it may
run for many minutes; check that it does not hold up the queue of other jobs); progress shown while processing
(optional).

## Calls made without the user (check them)

- Parts split only between contracts; default part size 500 MB, set by ENV.
- The job resumes after an interruption instead of starting over; one export packs at a time in the whole app.
- Archive records of deleted contracts are exported to `archiv/`.
- "2 days" is read as how long an export is kept; each signed S3 link itself is valid 5 minutes and made anew on every
  click after the owner's sign-in is checked.
