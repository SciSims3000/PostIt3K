# PostIt3K v0.3.0 release candidate — verification and deployment

## Status, 27/12/2026

- Recovered and applied the saved v0.3.0 patch against v0.2.0 commit
  `8934b7184e93db034e75d4e946ce307683f45331`.
- Pages run `52043075588` reports success for that exact commit. Direct inspection
  of the live site confirms the footer and interface are v0.2.0. There is no
  longer an observed version discrepancy.
- Existing Supabase migration and auth-test page were reviewed. The repository
  documentation says Phase 1 was not applied at the time it was written; current
  hosted state is not established by that old note. The existing read-only
  Data API probe returned a non-JSON response in the development environment.
- Local JS syntax and Phase 1 extracted reveal CHECK passed. The development
  environment lacks a working Chromium binary and PostgreSQL server; the
  browser and PostgreSQL integration harnesses are provided for CI. The initial
  RC1 commit passed [both CI jobs](https://github.com/SciSims3000/PostIt3K/actions/runs/52107756108);
  the follow-up voting countdown and explicit reveal sharing require another CI pass. Hosted Auth, CAPTCHA, RLS, Realtime and
  collaboration are independently unverified. Keep main/live v0.2.0 until
  these gates pass.

## Additive migration

`20261227000000_postit3k_v030_workflow.sql` requires the existing Phase 1 schema.
It does not reapply Phase 1; inspect migration history and hosted objects first.
It adds per-question phase, server deadline, group names, private placements
and private vote records. The existing eight-note-column Realtime grants and
INSERT/UPDATE-only publication are unchanged. It adds scoped RPCs with explicit
authenticated-only execute grants. All owner mutations check the existing
permanent-account allowlist and room ownership. Guest snapshots reuse the
original membership, rate, named mode and visibility checks. New submissions
retain the original exact retry receipt acceptance after closure, but new
writes are rejected after the collection deadline or outside Collect.

The three-vote budget is per signed anonymous Auth identity and question, not a
verified human identity. Rejoining on the same tab reuses its session; a fresh
browser or cleared session can obtain another identity subject to Auth and
join limits. Votes can be changed only during Prioritise. Rejecting a note
removes its votes and placement. Group edits are scoped to the active question.
Group and vote metadata remain in an unexposed schema with RLS and no direct
client grants. Present displays aggregate vote counts; the host can see counts
during voting, but the participant cannot. Hidden held notes cannot be
approved directly; original reveal RPC validates and atomically publishes held
notes to the facilitator board. The facilitator can explicitly reveal on participant devices as well; otherwise
choosing Prioritise/Present permits participant sharing. Optional voting deadline
is also server-enforced. A revealed question is final; a new round creates a new
question rather than reopening it.

Private review and projection share one page; project only using full screen.
The approved board does not show held/pending content. Room and guest snapshots
are cleared on failed refresh/sign-out/closure. On reconnect, focus, or after
Realtime events use authoritative snapshots, not raw event payloads. Host
snapshots cap at 1,000 active ideas; participant paging caps at 500 loaded
ideas, with adaptive polling. For exceptionally large sessions, divide work
into questions; full board archival and multi-round export are future work.
CSV export uses the current approved snapshot and escapes spreadsheet formulas.
The explicit local copy omits names but stores text locally. Do not enter
sensitive information. Auth session storage is tab-scoped; an uncertain
submission ID is retained for retry while the page remains open.

## Release gates, in order

1. **CI:** successful isolated Chromium regression and PostgreSQL 17 migration
   integration. The local test database uses simulated signed claims; this is
   not a hosted validation. Review migration errors before retrying.
2. **Verify existing hosted configuration** with the project administrator:
   check migration history/schema, security advisers, API schema exclusion,
   anonymous Auth, Turnstile hostname and CAPTCHA, enrolled facilitator
   identity, no broad grants and no DELETE publication. Verify retention Cron
   and avoid deleting Auth identities. Follow PHASE1.md, especially preflight.
3. **Use a disposable test environment** before any hosted migration. Review and
   apply only missing migrations atomically via a trusted migration runner, not
   pasted piecemeal. The original SQL depends on PostgreSQL 17 and a compatible
   Realtime publication. Never rerun the initial migration against an existing
   schema. Neither source nor the frontend contains an administrative key.
4. **Real devices:** facilitator in browser A, two anonymous guest devices
   B/C, a second enrolled facilitator D. Confirm room code with leading zero,
   real QR, named room, pending/rejected/held/approved states, hidden reveal,
   owner isolation and participant direct read/write denial. Verify moderation
   actions and group placement after refresh, vote changes and cap, timer
   expiry, simultaneous reveal, focus/reconnect, active question change,
   participant content clearing on close/expiry, room resume and CSV. Verify the
   actual Realtime event does not expose private columns or another room.
   Perform the Phase 1 security, concurrency, expiry and retention checklist.
5. **Release:** only after hosted gates pass, merge the candidate into main
   using the original site. Check Actions' Pages deployment commit, then inspect
   a fresh URL and confirm the live version and asset version. Repeat the
   multi-device smoke test against the live URL. If unsuccessful, roll back the
   frontend commit without removing the additive database protections. Do not
   publish v0.3.0 as a stable release until those checks pass.

## Verification commands

```sh
node --check live-room.js
python supabase/tests/check_transitions.py
python -m pip install playwright
python -m playwright install chromium
python tests/browser_workflow.py
```

`tests/workflow_db.py` only runs with `POSTIT3K_TEST_DB=disposable` against a
fresh local PostgreSQL 17 at 127.0.0.1:54322. It refuses any existing Auth or
application schema and creates a simulated Supabase environment. Never point it
at a hosted database or tunnel. The CI fixture is disposable. For real local
Supabase use a separately reviewed copy of the existing integration test with
fresh synthetic identities. No hosted test credentials are required by CI.

Sources: repository Phase 1 review, migration and auth-test page. See the
official documentation linked in PHASE1.md for security and Realtime details.

## RC2 facilitator tools (28/12/2026)
The third migration adds owner-only counters, atomic group merging and retained
room export/listing. It does not broaden table privileges, modify the Realtime
publication or extend retention. Export returns approved, revealed/non-hidden
responses across all rounds only and excludes participant/voter/receipt IDs.
Room export is capped at 5,000 approved ideas; the 20 most recent retained
sessions can be selected for a combined CSV. Each room is exported as one
snapshot, not a transaction spanning multiple rooms. Counts mean joined
membership rather than online presence. CI tests must pass on the new revision;
hosted Auth, QR, Realtime and real-device collaboration remain release gates.

## Classroom concurrency regression
The disposable PostgreSQL test includes 31 synthetic anonymous identities
competing for 30 places, parallel submissions with exact receipt retries,
30-device snapshot visibility before/after reveal, 120 vote requests (4 per
participant, exactly 90 accepted), retained export, and actual server-clock
room expiry. This measures database correctness, not real network latency,
Supabase Auth, or Realtime throughput. No real student data or hosted keys.

## Hosted Phase 1 verification — 28/12/2026
Bill verified the existing hosted schema on PostgreSQL 17.12, RLS enabled on
all four application tables, no unauthenticated or broad notes SELECT grant,
no participant/submission ID column grants, and INSERT/UPDATE-only Realtime.
Two pre-existing rooms and one existing facilitator were present. Cron was
not installed. The v0.3 workflow and export objects were absent. Through
the existing development authentication page, Bill authenticated a facilitator
and an anonymous participant, created a synthetic room, joined by six-digit
code, observed participant room creation denied, submitted a note from a
phone and confirmed live board delivery on the Mac. The precise event vs
polling path was not captured. After an administrator shortened only the
synthetic room's expiry, the participant reported room unavailable.
No application migration or production frontend deployment occurred.
Private Data API exposure, actual Realtime payload isolation and scheduled
retention remain unverified. This evidence is Phase 1 only, not RC4.

## RC4 question plan
Apply the planner migration only after all three prior migrations. Existing
questions are considered started. New preplanned prompts remain closed until
the owner explicitly activates them. Up to 30 total questions are supported by
the planner and immediate new-question RPCs. Previous/next/select operations
lock the room, reject stale expected active IDs and reject cross-room targets.
A revisit starts Organise with collection closed, no deadline and participant
sharing disabled; notes, held/pending moderation, groups and votes remain
intact. Future prompts appear in the authenticated owner snapshot only.
The same room code and membership continue for each round. The owner may
explicitly share approved results by switching to Present.

## Local Supabase release gate
The CI-only integration job copies the four migrations into a temporary
loopback Supabase CLI project. PostgreSQL 17, Auth, PostgREST and Realtime are
real local services, not simulated JWT claims. Only synthetic accounts are
created. No Supabase link, access token, hosted database URL, or deployment
command is used. The test verifies password and anonymous authentication,
anonymous refresh, private schema rejection, owner and guest permissions,
actual INSERT delivery restricted to the owner with no private identifiers,
reveal, voting, planned rounds, server expiry and fresh retained exports.
CAPTCHA is disabled only in the disposable local fixture; hosted CAPTCHA
and hostname verification remain separate requirements. The original
browser and concurrent PostgreSQL tests continue independently.
