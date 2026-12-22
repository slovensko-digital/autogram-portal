# Autogram Portal

Rails 8 app for eIDAS electronic signatures: upload, sign, validate, request signatures, API for
integrators, federation between portals. How it works: [`docs/how-it-works/`](docs/how-it-works/);
testing rules: [`docs/TESTING.md`](docs/TESTING.md).

## Commands

```bash
bin/dev                          # web + tailwind watcher
bin/rails test                   # whole Minitest suite; system tests: bin/rails test:system
bin/rails test test/integration/signature_request_flows_test.rb:42
bin/rubocop && bin/brakeman      # must stay clean
bin/rails zeitwerk:check         # after adding or renaming classes
bin/rails db:migrate && bundle exec annotaterb models   # after schema changes
```

## Rules

- Every user-facing string goes to both `config/locales/sk.yml` and `en.yml` with identical keys.
- No personal data or document names in exception messages, Rollbar extras or request logs
  (`config/initializers/rollbar.rb`, `filter_parameter_logging.rb`).
- Authorize with Pundit namespace arrays; keep the rules in `docs/how-it-works/02-authorization.md`.
- API changes update `public/openapi.yaml` in the same PR.
- Never change: `.github/`, `config/credentials*`, `config/deploy*`, `AGENTS.md`, `CODEOWNERS`.
- This repo is public. No real documents, certificates or signer data in code, fixtures or PRs.

## Docs to update with the code

| When you change | Update |
|---|---|
| models, signing sessions, bundles, recipients, paper signatures | `docs/how-it-works/01-overview.md` (Domain model) |
| `app/policies/*`, authorization in controllers | `02-authorization.md`, `docs/authorization.md` |
| `/api/v1/*` | `01-overview.md` (API), `public/openapi.yaml` |
| federation (`app/services/federation*`, `/api/federation/v1`) | `docs/federation.md` |
| `good_job.cron` in `config/application.rb` | `01-overview.md` (Scheduled jobs) |
| a documented screen | user guide texts in both locales + screenshots |
