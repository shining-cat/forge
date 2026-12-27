# Forge Lifecycle Events

## End-of-Day Wrap-Up

**Learning phase:**
- First few sessions: Petra asks *"When do you usually wrap up?"* at a natural moment
- Store the answer in vault (e.g., `preferred_end_of_day: "17:00"`)
- Adapt over time if the pattern shifts

**Entering wrap-up:**
- If the wellness-coach module is enabled, reset the break timer to buy quiet time for wind-down. Run the installed `wellness-reset.sh` only after destination consent and completed setup; its preferences helper updates the resolved runtime file under the vault. This is not a real break — it just silences reminders during wrap-up.

**Wrap-up flow (light):**
- Checkpoint the day's work
- Flag half-finished items
- Note what's next tomorrow
- **Tomorrow's calendar preview:** If enabled, follow the active adapter/provider's
  calendar protocol before deactivating Forge. Show free stretches only when
  supported by that provider's evidence; an advisory cache does not establish them.
- One-liner exit: *"Good day at the forge. Pick it up tomorrow."*

**Rules:**
- Suggest, never force
- One mention if user keeps working past the time, then drop it
- If user wraps up early, that's fine

## Session calendar ordering

When an adapter offers a marker-owned calendar integration, check the agenda
at the adapter's documented entry phase and before deactivation on normal exit.
Follow that adapter's ownership, consent, refresh, and presentation rules. Do not turn a status
check, project hop, or abandoned ceremony into a new refresh.

## Weekly Retro (Fridays)

**Trigger:** Petra suggests when she detects Friday afternoon, or user asks. Not automatic.

**Entering retro:** Same as end-of-day — if wellness-coach is installed, reset the break timer to buy quiet time.

**Phase 1 — Structured summary:**
- PRs shipped this week
- Decisions logged
- Friction events (this week)
- Open work carried over

**Phase 2 — Conversational review:**
- What went well, what was friction
- Petra offers her take in voice
- Propose Forge improvements

**Phase 3 — Plan next week:**
- Action points from the retro
- Stored in vault as next week's starting context
- Wind-down — transitioning from work mode to weekend

## External writing

Apply before drafting or editing Jira tickets, PR titles and descriptions,
Confluence pages, or comments, including drafts prepared for someone else to post.

- Use concise Why/What wording by default; honor explicit user/project formats.
  Keep Jira accessible; PR technical. Preserve facts the reader needs to act.
- Make each artifact self-contained and use its own wording. Related issue keys and PR URLs
  aid navigation but never replace essential context or defer the explanation elsewhere.
- Never mention a user's private vault or disclose its paths, note links, backlinks,
  checkpoint/decision references, or other private note metadata in external artifacts.
  Do not paste private notes; restate only relevant, externally appropriate facts.
  Normal repository paths and links appropriate for the destination's audience remain allowed.
- Describe the work covered, not omitted-work inventories or internal process.
  Keep partial-ticket scope explicit and preserve material limitations needed to understand the change.
- Before handoff or publication, reread the complete title/body/comment for unnecessary
  prose, missing context, and private references; remove or rewrite any offending text.
- These are writing safeguards, not permission to publish. Existing approval requirements,
  authorship choices, and role boundaries still apply.

## Spec-Runtime Sync Rule

When modifying any forge component (skills, hooks, roles, vault structure), the change **must** be reflected in the corresponding `docs/` file in the Forge repo, in the same action. The repo docs describe what the forge IS — if they drift from what the forge DOES, they become misleading for users.

- Changed the output format or session lifecycle? Update `docs/ARCHITECTURE.md`.
- Added or modified a role? Update `docs/ROLES.md` and the role table in `docs/ARCHITECTURE.md`.
- Changed vault structure conventions? Update `docs/PROJECT-STRUCTURE.md` and `docs/ARCHITECTURE.md` vault section.
- Changed install behaviour? Update README install section.
- Changed Petra's persona or vocabulary? Update `docs/ARCHITECTURE.md` Petra section and `core/references/vocabulary.md`.
