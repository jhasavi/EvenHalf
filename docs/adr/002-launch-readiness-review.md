# ADR-002: Launch readiness review, and fix pairing access before the first `db push`

**Status:** Proposed
**Date:** 2026-11-17
**Deciders:** Sanjeev Jha

## Context

EvenHalf (Flutter web + Supabase + Vercel, Stripe for Premium) is on
`feat/launch-readiness` (PR 11). PR 11 is mergeable and its checks are green:
analyze/test/build, live-backend integration tests, secret scan. ADR-001 set
"first green CI deploy" as the milestone; `docs/NEXT_ACTIONS.md` lists the
owner steps (key rotation, secrets, staging, rename).

This review asked whether the product is ready to promote. Each area was
checked against the code, not only against the docs.

### Scorecard

| Area | State | Notes |
|---|---|---|
| App code and layering | Ready | Services own all data access; widgets don't touch Supabase. |
| Tests and CI | Ready | Hermetic suite, live-backend integration suite, format and secret scan all green on PR 11. |
| Billing (Stripe webhook) | Ready for test mode | Manual signature check with a timing-safe compare and 300 s tolerance; re-reads the subscription from Stripe so out-of-order events are safe; `guard_billing_columns` trigger stops users granting themselves premium. |
| Account deletion | Ready | Password check throttled (ADR-001 finding 1). |
| **Pairing access control** | **Blocking (new)** | See finding 1 below. |
| Nudge access control | Should fix | See finding 2. |
| Secrets | Blocking | Leaked legacy `service_role` key still valid (NEXT_ACTIONS §1). |
| Release pipeline | Blocking | Six deploy secrets missing; no staging; 17 migrations unapplied in production (NEXT_ACTIONS §2–5). |
| Brand, domain, legal | Blocks marketing | Domains not yet bought; two sets of legal pages; support mailboxes not routed (NEXT_ACTIONS §0, §6). |
| Push notifications | Not shipped | Firebase options are placeholders; nudges reach only open sessions. Acceptable for a web launch. |
| Mobile stores | Deferred on purpose | LAUNCH_PLAN: after about 100 active pairs. |

## Findings

### 1. Strangers can join or forge a pairing (High)

Both policies are in `supabase/migrations/00000000000000_baseline_schema.sql`
and no later migration changes them.

- **Every pending pairing is readable by anyone.** The SELECT policy on
  `pairings` (line 213) allows any row with `status = 'pending'`, and has no
  `TO authenticated`. Any visitor holding the public anon key can list every
  open pairing code and the requester's user id. Any account can then call
  `accept_pairing` with one of those codes and become a stranger's partner,
  and will see the group tasks that person creates afterwards. The clause was
  there for the old "look up a code from the client" flow. Since
  `accept_pairing` and `pair_invite_preview` are `SECURITY DEFINER`, and the
  client only reads its own pending row (`pairing_service.dart:219`), the
  clause is no longer needed.
- **Anyone can insert an `active` pairing with any recipient.** The INSERT
  policy (line 224) checks only `requester_id = auth.uid()`. It doesn't check
  the status, the recipient, or whether either user is already paired. The
  "Re-pair" button uses this on purpose (`pairing_service.dart:75`,
  `repairWithUser`): it creates an active pairing without asking the other
  person. Combined with the leaked user ids above, an attacker can attach an
  active pairing to a victim without their consent. The
  `accept_pairing_already_paired_guard` added in November is bypassed,
  because this path never calls the RPC.

  `sync_pairing_status` is `BEFORE UPDATE` only and not `SECURITY DEFINER`,
  so a forged insert doesn't update the victim's `users.paired_with_id`. Re-pair
  is probably half-broken for honest users as well: the partner's profile
  never gets updated.

**Fix (one migration plus a small client change, before PR 11 merges):**
1. Recreate the SELECT policy as "involved in this pairing" only, with
   `TO authenticated`.
2. Recreate the INSERT policy so it also requires `status = 'pending'` and
   `recipient_id IS NULL`.
3. Move re-pair into a `SECURITY DEFINER` RPC that creates a *pending* invite
   addressed to the past partner, for them to accept. If that's too much for
   launch, hide the button.
4. Add cases to `test/integration/rpc_permissions_test.dart`: anon and a
   stranger can't list pending pairings, and a client can't insert an
   `active` pairing.

Because production hasn't applied the 17 newer migrations yet, this fix
deploys in the same first `db push` and is never live in a vulnerable
"new features" state.

### 2. Anyone can nudge any user (Medium)

The `nudges` INSERT policy (`20250625000002_ownership_nudges.sql:105`) checks
only `from_user_id = auth.uid()`. The push trigger
(`20260917000001`) then sends a push to whatever `to_user_id` was given. Once
Firebase is live, anyone who knows a user id can spam that user. Add
`AND to_user_id = (select paired_with_id from users where id = auth.uid())`,
or check for an active pairing. IMPROVEMENT_PLAN.md already lists this as
"nudge policy to non-partners".

### 3. Premium has two sources of truth (Low, already known)

`users.is_premium/premium_until` and `billing_customers.subscription_status`
are written together by the webhook (ADR-001 finding 2). This is fine for
launch. Revisit it before adding a second payment path such as RevenueCat.

### 4. The deploy uses unpinned tools (Low)

`deploy.yml` installs `supabase/setup-cli` with `version: latest` and
`vercel@latest`. CI already pins Flutter for the same reason (commit
3b6fde3). Pin both, so that a CLI release can't break, or change, the first
production `db push`.

### 5. Housekeeping (Low)

- `IMPROVEMENT_PLAN.md` (untracked) is a plan covering nine projects, and it
  names PII and secret issues in other repos. Don't commit it to this repo.
- `build/web` is still committed (ADR-001 item 8). Untrack it after the first
  green deploy.
- `deployment.log` sits in the repo root. Check that it's ignored.

## Decision

**Not ready to promote. Ready to merge once finding 1 is fixed and the
blocking steps in NEXT_ACTIONS §1–4 are done.** Fix pairing access in PR 11,
then follow ADR-001's sequence unchanged.

## Options Considered

### A: Fix pairing RLS in PR 11, then do the NEXT_ACTIONS steps and merge (chosen)
| Dimension | Assessment |
|---|---|
| Complexity | Low: one migration, a small client change, 3–4 integration cases |
| Cost | About half a day |
| Risk | Lowest: the hole is closed in the same `db push` that ships the new features |

**Pros:** production never runs the new invite-link growth loop on top of
open pairing codes. **Cons:** PR 11 gets a little bigger.

### B: Merge as is, fix in a follow-up PR
**Pros:** PR 11 stays frozen. **Cons:** the invite links (`pair_invite_links`)
and lifecycle emails drive *more* pending pairings, so the exposure grows at
exactly the moment marketing starts. Rejected.

### C: Soft-launch to friends now on the current production
**Pros:** early feedback. **Cons:** production lacks tags, recurrence and
share links (creating a tagged task likely fails), and the leaked
`service_role` key is still valid. Rejected; LAUNCH_PLAN already advises
against it.

## Trade-off Analysis

The remaining work splits into a small amount of code (finding 1, plus 2
and 4 if convenient) and a larger set of owner-only console steps (keys,
secrets, staging, domain). The code fix doesn't depend on the console work,
so do it first while the console steps proceed in parallel. Only the merge
waits on both.

## Consequences

- Easier: invite links can be promoted safely. Pairing becomes consent-only
  everywhere.
- Harder: re-pairing needs the past partner to accept, which adds one step.
- Revisit: the premium source of truth (finding 3) before mobile IAP; the
  nudge rate limit once push is live.

## Action Items

1. [x] `20261117000001_pairing_consent_and_nudge_guard.sql`: pairings are
       readable only by the two people in them; a client may insert only an
       unaddressed pending code and may only cancel (a trigger enforces this,
       but RPCs owned by postgres can still activate); nudges need an active
       pairing between sender and recipient (findings 1, 2). This also closed
       a third path found while fixing: the old UPDATE policy let a requester
       set `recipient_id` and `status = 'active'` on their own pending row.
2. [x] `repairWithUser` removed. The past-partner button is now "Invite
       again": it makes or reuses your invite code for them to accept.
3. [~] `test/integration/pairing_permissions_test.dart` covers the denials,
       cancel, `accept_pairing` and partner-only nudges. On 2026-11-17 all 24
       migrations applied to a local Postgres 17 stack and the whole
       integration suite passed (38 tests). CI's integration job
       does not run migrations, so apply this migration to the CI test
       project before pushing, or that job fails.
4. [x] `deploy.yml` pins Supabase CLI 2.39.2 and Vercel CLI 54.11.1.
5. [ ] Owner: NEXT_ACTIONS §1 (retire legacy keys), §2 (secrets), §3 (staging), §4 (production checks).
6. [ ] Merge PR 11; watch *Apply database migrations*; run the smoke test.
7. [ ] Owner: NEXT_ACTIONS §0 (domains, mail routing, URL switch), then reconcile the two sets of legal pages.
8. [ ] Stripe test mode end to end, then live. Then start the posts in LAUNCH_PLAN.
