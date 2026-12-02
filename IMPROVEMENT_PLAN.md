# Project improvement plan — 2026-10-14

Order is by urgency (live security exposure first). Each project is done in one
sitting, verified with its own tests, and committed locally on `main`. Nothing
needing an owner decision is done automatically — those are listed at the end.

## 1. tpw (The Purple Wings) — live PII leak
- Require admin auth on `/api/analytics/leads` (currently returns subscriber emails to anyone).
- `admin/crm-verify`: drop hard-coded `'admin-token'`; `admin/crm-replay`: trust only `app_metadata.role`.
- Email click tracker: allow only http(s) + own-site hosts (open redirect).
- `leads/profile`: `encodeURIComponent` the email in the CRM query.
- Calculators: 0% APR debt payoff, exact total interest, honest budget-split label; unit-test the pure math.

## 2. EvenHalf — database permission holes
- New migration: `cycle_task_status` uses `auth.uid()` and checks pair membership.
- New migration: `REVOKE EXECUTE` on `get_daily_email_data/_tasks` from public/anon/authenticated.
- Undo of a recurring task deletes the auto-created next occurrence; `completedAt` can be cleared. Unit test.
- (Migrations are written and committed, **not** applied to the live Supabase DB.)

## 3. FinAxis — cron auth bypass
- Shared `requireCronAuth` helper (rejects when `CRON_SECRET` unset, constant-time compare) used by all 7 cron routes; Vitest test.
- Exempt `/api/webhooks/stripe` from IP rate limiting.
- Fix 2 lint errors; README port/env drift; add `CRON_SECRET` to `.env.example`.

## 4. nb (Namaste Boston Homes)
- Remove unauthenticated, unused `/api/contacts` route + orphan `ContactsTable`.
- 404 the diag routes in production.
- Lint green (`Date.now()` in render), tsc test-type fixes, repair `crm-actions` test mock.
- README: Next 16, `.env.example`.

## 5. JanaGana
- Enforce `canWrite` on contact import (view-only members can currently bulk-import).
- CSV formula-injection guard in exports.
- Replace committed real-person CSV fixture with synthetic data; ignore `data/`.
- `prisma generate` + fix remaining real type errors.

## 6. iGrow
- Origin check on all POSTs (CSRF — could redirect family financial digest).
- Debug mode off by default.
- Policy form: validate numeric input instead of 500.
- Test for `$`-prefixed symbol skipping.

## 7. homewiki (local only — stays off GitHub)
- Host/Origin check (CSRF + DNS rebinding).
- `save_page` only rewrites `updated:` inside frontmatter.
- Markdown links: single escaping, block `javascript:`.
- Family view can't open private pages via edit/history.
- First `unittest` suite.

## 8. Rentool
- Include insurance in lender DSCR (PITIA) and tax deductions — **changes quoted numbers** (correctly).
- Refi path uses reassessed tax bill.
- `test_core_math.py` for amortization, depreciation, IRR, DSCR parity.
- Don't log lead email on CRM failure.

## 9. n-needham
- Unify canonical origin across SEO component, sitemap, JSON-LD, robots.txt.
- Explicit case-study slugs (no duplicate URLs).
- Render the skip link; stub `/api/contact` in the e2e test.
- Remove unreferenced components.

## Needs your decision (not done automatically)
| Project | Item |
|---|---|
| iGrow | **Rotate** the Google OAuth client secret in git history (project igrow-504314); optional history purge. |
| nb | Client PII CSVs/zip committed to GitHub `jhasavi/NB` — remove + purge history? Is the repo public? |
| JanaGana | Purge real-person CSV from history; move prod env files out of repo dir; `vercel.json` runs `prisma db push --accept-data-loss` on deploy. |
| EvenHalf | Confirm Resend/Discord keys were rotated; nudge policy to non-partners; apply new migrations to live DB. |
| n-needham | `/website-builder` fake checkout that simulates payment — remove, gate, or wire up? |
| tpw | Should `crm-verify` exist in prod at all? How are admins defined? |
| FinAxis | Are both Stripe webhook routes live (double-processing risk)? |
| homewiki | Keep off GitHub (sensitive household data in history). |
