# Post-it 3K — collaborative whiteboard

The original GitHub Pages application. The main branch currently serves v0.2.0;
this v0.3.0 release candidate must not be merged until the deployment gates pass.
No additional website or repository is required.

## Local board
Open `index.html` via a static HTTP server (`python3 -m http.server 8000`).
The original facilitator/participant tabs, question lists, groups, manual tallies,
undo, fullscreen and CSV export are retained. Local mode shares data only across
tabs in the same browser and origin. It is not a secure network room.

## Live room
Choose **Start a session** with an enrolled permanent facilitator account, or
**Join a session** using the server-issued six-digit code/QR link. The local
board remains a separate, clearly labelled choice. Participants use an anonymous
Supabase Auth identity (a self-chosen name is additionally required in named
rooms). Authentication is stored only in the current tab's session storage.
Use non-sensitive test ideas only until the hosted security and retention checks
are complete.

- **Collect:** moderated submissions or a hidden, simultaneous-reveal round (optionally on participant devices);
  pause collection or set a server-enforced 1–60 minute countdown.
- **Organise:** group approved ideas, drag or use the accessible group selector.
- **Prioritise:** each participant can select three distinct ideas; remove a vote
  to change it. Optional server-controlled voting countdown. Participants cannot see totals yet.
- **Present:** approved ideas sorted by votes within groups; voting is closed.
  Full screen excludes facilitator controls and the private review queue.

Facilitators can resume open rooms after signing in again, reject ideas, create
another question, copy approved ideas (without names) to local storage, export
the active approved board, or end a room. The live board is synchronised through
the existing Supabase project with owner-only Realtime invalidations and
authoritative polling. No participant direct table access is added.

## Release verification
See [Phase 1 security review](supabase/PHASE1.md) and
[Phase 2 workflow and release gates](supabase/PHASE2.md). The release candidate
requires all four migrations. Do not deploy it ahead of the database or disable
CAPTCHA, RLS or retention controls to make a test pass.

Tests: `node --check live-room.js`, `python supabase/tests/check_transitions.py`,
`python tests/browser_workflow.py` with Playwright Chromium, and
`python tests/workflow_db.py` on a **disposable loopback PostgreSQL 17** fixture.
The browser harness uses an explicitly fake service, not production. The
database harness simulates Auth claims, not real Supabase authentication or
Realtime delivery. Hosted multi-device testing remains a separate release gate.

## RC2 facilitator tools
- Card size and scrollable group columns, including keyboard-accessible group
  selectors and atomic group merging during Organise.
- Owner-only counts for participants joined and current-question submissions,
  awaiting review and approved notes. Joined is not online presence.
- Five editable activity templates: retrieval, inquiry, exit ticket, staff
  planning and evaluate/improve.
- Approved-only CSV export across all questions in a room, or selected rooms
  among the 20 most recent retained sessions. Exports include named display
  names only for named rooms, never participant IDs or unrevealed responses.
  Each room export is one bounded snapshot; if over 5,000 approved notes,
  it fails explicitly rather than silently truncating. Sessions expire under
  the existing seven-day retention rule.
- Requires the additive facilitator-tools migration after Phase 2. Do not
  deploy until the hosted configuration and real-device test gates pass.

## RC3 welcome and access
The existing application now opens on a two-choice welcome screen, with a separate local board option. Direct QR links skip the welcome screen. Facilitator sign-in and participant joining have separate focused fields; advanced session settings are collapsed by default. No backend or permission changes.

## RC4 question planner
Prepare up to 30 questions when creating a session, one additional prompt per
line. They are stored server-side as closed planned rounds and use the chosen
collection style. During a session, add more planned questions or start a
new question immediately. Previous, Next and the question selector keep the
same room and membership. Revisiting starts in Organise, with collection,
timer and participant sharing off; existing notes, groups and votes are
preserved. Explicitly select Present to share earlier approved results.
Future prompts are owner-only. A separate additive migration is required.

The additional disposable Supabase CI job tests real local Auth, PostgREST
and Realtime separately from the mocked browser and concurrent SQL harnesses.
Its configuration is test-only and must never be linked to production.
