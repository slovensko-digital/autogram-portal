# 01 Overview

## System map

```mermaid
flowchart TD
  author([Author in a tenant])
  signer([Signer / recipient])
  integ([Integrator<br/>API, embedded SDK])
  other([Another Autogram Portal])

  subgraph AGP["autogram-portal (Rails 8)"]
    web[Web UI<br/>upload, send, sign, validate]
    sdk[Embedded signing<br/>/sdk.js iframes]
    api[API /api/v1<br/>tenant JWT]
    fed[Federation API<br/>/api/federation/v1]
    jobs[[GoodJob jobs + cron]]
  end

  autogram[Autogram service<br/>AUTOGRAM_SERVICE_URL<br/>validation]
  avm[Autogram v mobile<br/>AVM_URL]
  eid[eIdentita]
  ades[AdES server signing]
  hooks[Integrator webhooks]
  mail[Email]
  metabase[(Metabase<br/>ActivityEvent)]

  author --> web
  signer --> web
  signer --> sdk
  integ --> api
  integ --> sdk
  other <--> fed
  web --> jobs
  api --> jobs
  jobs -- poll, download signed file --> avm
  web --> autogram
  web --> eid
  web --> ades
  jobs --> hooks
  jobs --> mail
  web -. events .-> metabase
```

External services are behind `AutogramEnvironment` (`autogram_service`, `avm_service`, `eidentita_service`,
`ades_signing_service`). Federation is described in `docs/federation.md`, authorization in
[02-authorization.md](02-authorization.md) and `docs/authorization.md`.

## Domain model

- **Tenant** (UI name: "Organizácia") owns all data: `bundles`, `contracts`, `contract_validation_records`. Plans: `basic` (1 member) and `pro` (unlimited, `Tenant::MAX_MEMBERS`). Features on the tenant: `archivation`, `api`. Plan, features and name are changed only by admins (`Admin::TenantsController`).
- **Membership** joins users and tenants with role `owner` / `member`. All members see all tenant data; owners manage members and the API key. A tenant must keep an owner.
- **User** is only a person: login, recipients, signers, consents, identities. User features are only `admin` and `federation`. Users have no password (magic link via devise-passwordless, Google or a Microsoft work/school account: Entra with `tenant_id: "common"`, the Azure registration admits only organizational accounts, linking by email needs `xms_edov`) and there is no "remember me": a sign-in lasts the browser session.
  - Magic links are single-use (`SingleUseMagicLinkTokenizer`, `users.magic_link_used_at`): the link opens a confirmation page and only its POST signs in, so mail scanners that open links do not use them up. Tests sign in by `post user_magic_link_path`.
  - Every user has a personal Basic tenant (`Tenant.create_personal_for!`, named after the email, not editable by the user), created with the user (also for users invited via `User.find_or_invite!`) and kept when they join organizations. Organization members therefore always pick a tenant after signing in; the UI recognizes it by the Basic plan: the selection page labels Basic tenants "Personal" and the sidebar shows "Personal organization" instead of the name.
- **Bundle** has one or more **Contracts**; a contract has one or more **Documents** (several documents = one ASiC-E container, XAdES/CAdES). Bundles and contracts are owned by the tenant, which is always the sender (`sender_display_name`); their optional `author` (the user who uploaded the contract / sent the bundle on the web) only routes author notifications and never grants access. A bundled contract always has its bundle's tenant (validated); a contract without a tenant is anonymous. The web UI creates a bundle from one uploaded document ("Poslať na podpis"); bundles with several contracts come only from the API.
- **Recipient** = invited signer of a bundle (linked to a `User` by email when one exists). Signing goes through `Signer` (STI: `RecipientSigner`, `UserSigner`, `AnonymousSigner`) → `SignerContract` (signed/declined/superseded) → `Session` (STI per signing app). Bundle `signing_rule`: `all`, `any`, `threshold`. Superseded or withdrawn recipients must not be able to sign.
- Recipients are emailed only by the explicit notify action (web "Odoslať e-mail"); adding a recipient, including via the API, sends nothing.
- Signing methods come from ENV `ALLOWED_METHODS` (default `qes,ades`), read once into `Contract::ALLOWED_METHODS` when the class loads, so tests cannot change them through ENV. `qes` implies `standalone_qes` (Podpisuj and other standalone apps), which recipients get only when the author allows it.
- **Paper signatures** (`scan` in `ALLOWED_METHODS`, signer-facing method `paper`): `PaperSignature` (draft → submitted → approved/returned/canceled, pages in `PaperSignaturePage`) belongs to a `SignerContract`. Offered only to an active, visible (not author proxy), non-federated bundle recipient outside iframes, for a contract with exactly one PDF document that allows `scan`. The scan is evidence of that signer's signature, never a `ContractContentVersion`; only an approved paper signature counts. The author's approval goes through `SignerContract#complete_signature!`, the completion shared with sessions. Scans and page images are served only through authorized actions (`send_data`), never blob URLs; the phone upload link uses `PaperSignatureAccessToken`.
- Signatures made with the Autogram test certificate (CN "Autogram Test", validation result `INDETERMINATE`) count as valid only in development/test and on staging with `ALLOW_TEST_SIGNATURES=true` (`AutogramService#accepted_signature_result?`).
- When the tenant itself signs its bundle, an **author proxy** recipient is created (`Recipient.find_or_create_author_proxy_for!`); it is not a visible recipient.
- Author notifications go to the record's `author` while they are a member of the tenant, otherwise (API, older records, author left) to the tenant owners; never to the user who caused them, so an author signing their own document gets no email (`Tenant#notification_recipients`).
- Plan limits come from ENV through `PlanLimits` (blank = unlimited); `Tenant::Usage` checks them and records monthly usage (documents sent for signature, timestamps) in `UsageRecord`, which also is the PRO billing basis. A document sent for signature counts once, when anyone but its `author` is asked to sign it (`Recipient#notify!`, the whole bundle) or signs it (`Contract#record_signature_request_on_signing!`, also colleagues and standalone contracts); documents without an author (API) count for everyone, signing one's own document is free. `UsageRecord#signed_at` remembers the first such signature. Raise/rescue `PlanLimits::Exceeded`; retention runs in `TenantRetentionJob` and `AnonymousContractsCleanupJob`.
- `TermsChangeNotice` emails a change of the terms and the price list, started by hand from the console (`deliver_all(dry_run: true)` first): `TermsChangeMailer` in a Basic variant to users who signed up (confirmed, accepted the terms) and have a Basic organization, and a PRO variant to PRO owners, once per user and `EFFECTIVE_ON`. The texts in the locales describe that one change; a later change rewrites them.
- `ActivityEvent` records every document upload (`Contract` create) and signature (`Session` signed) for usage statistics in Metabase: plan at the time, channel (`web`/`api` from `Current.channel`, set in `ApiController`; `embedded` for signing in the SDK iframe) and signing method. It holds no personal data and no foreign keys, so events outlive retention.

## Current tenant (web)

- `current_tenant` comes from `session[:current_tenant_id]` (`ApplicationController#resolve_current_tenant`). A user with exactly one tenant gets it automatically.
- A user with several tenants picks one after signing in: `ensure_tenant_selected` redirects signed-in users without a tenant to `TenantSelectionsController` (except Devise pages and embedded `iframe` signing actions, which skip it explicitly). The tenant cannot be switched without signing out.
- Authorization uses Pundit: collections via `policy_scope`, operations via `authorize`. Model ownership predicates are used by policies. Preserve other-own-tenant redirects through `render_tenant_record_denial` / `redirect_for_other_tenant`; `tenant_manages?` was removed.
- Consent with the current terms and privacy policy (`enforce_current_policy_consent`) is checked after tenant selection and skipped in PRO tenants, whose signed contract already covers it; Basic tenants and embedded signing before a tenant is chosen still require it.
- Policy versions come from `TERMS_VERSION` / `PRIVACY_VERSION` (`PolicyVersions`). A version that is a time (the document's `<meta name="version">`) takes effect at that time; until then `User#accepted_current_policies?` accepts consent with any earlier version, while new consents record the configured version.
- Organization settings live on the user settings page (`edit_user_registration_path(anchor: "organization")`, partial `tenants/_settings`).

## API

- `/api/v1/*`, RS256 JWT with `sub` = tenant id, verified by the tenant's `api_token_public_key`; the tenant needs the `api` feature (`app/lib/api_environment.rb`). Each token's `jti` is accepted once per tenant (`ApiTokenUse`, expired rows deleted hourly by `ApiTokenUsesCleanupJob`), so tests need a new token for every request. Spec: `public/openapi.yaml` — update it with API changes. Contract details list `paper_signatures` (submitted/approved, scan via `/api/v1/contracts/:id/paper_signatures/:uuid/scan`); `signed_document` is `null` for a contract signed only on paper.
- Federation API under `/api/federation/v1` uses portal-to-portal assertions, not tenant tokens.

## Embedding (SDK)

- Integrators embed bundle and contract signing pages with `/sdk.js` (`?iframe=`, example in `public/sdk-example.html`). Those actions call `allow_iframe`, which removes `X-Frame-Options` and adds `https:` to `frame-ancestors` (`AllowsCrossOriginFraming`); all other responses allow only the origins in `config/initializers/content_security_policy.rb`. Active Storage file responses allow cross-origin framing too (`config/initializers/active_storage.rb`), because embedded pages show PDFs in nested iframes.
- Embedded pages tell touch devices apart with Tailwind `pointer-coarse:`, not breakpoints: breakpoints measure the iframe, not the device, and headless Chrome in CI reports `pointer: none`.

## Scheduled jobs (`good_job.cron` in `config/application.rb`)

| When | Job |
|---|---|
| every 5 minutes | `AnonymousContractsCleanupJob` |
| every hour | `ApiTokenUsesCleanupJob`, `TenantExportsCleanupJob` |
| every 2 hours | `Eidentita::SessionCleanupJob` |
| every day at 02:00 | `TenantRetentionJob` |
| every Monday at 03:00 | `ContractValidationRecordsMaintenanceJob` |

## Running locally and environments

- PDF scans of paper signatures are rendered into page pictures with `pdftoppm` (poppler-utils), which the Docker image and CI install; install it locally too (`apt install poppler-utils`, `brew install poppler`).
- Run the server for other devices with `bin/rails server -b 0.0.0.0`. `bin/dev` exits without a TTY because the tailwind watcher quits; run `bin/rails tailwindcss:watch[always]` separately in that case.
- Mail in development: `/letter_opener`. Jobs (GoodJob): `/admin/good_job`. In tests GoodJob runs jobs inline.
- `API_SKIP_AUTH=true` in `.env` skips API JWTs locally (uses `Tenant.second`).
- Staging (agp.dev.slovensko.digital, `config/deploy.staging.yml`) runs with `RAILS_ENV=staging`, so `Rails.env.production?` checks do not cover it. Its `PRODUCTION_URL` (the live agp.slovensko.digital) makes it a test instance (`StagingInstance`): a notice with a link to production on every page except embedded iframes and in every email (subject prefixed `[TEST]`), and sign-up (email and new Google or Microsoft accounts) only for `SIGNUP_ALLOWED_DOMAINS` (default `slovensko.digital`). `config/environments/staging.rb` sends `X-Robots-Tag: noindex, nofollow`, so keep crawlers allowed in `robots.txt`.
