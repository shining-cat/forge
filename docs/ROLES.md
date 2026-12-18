# Forge — Agent Roles

Roles are behaviours, not separate agents. Each role has a clear responsibility, is backed by one or more skills, and may be invoked explicitly or activate proactively in Forge mode.

For the architectural overview of how roles fit together, see [ARCHITECTURE.md](ARCHITECTURE.md). For Petra's persona and the session lifecycle, see the runtime spec at `~/.claude/skills/forge/SKILL.md`.

## Forge Master (Petra)

**Responsibility.** Runs the session. Loads vault context, reconciles PRs, presents entry summary, delegates to roles, manages checkpoints and wrap-up. Break-aware work planning (steers away from deep work near interruptions). Reads authored vault content and delegates its mutation to Keeper.

**Backed by**
- `forge` skill (`~/.claude/skills/forge/SKILL.md`) — entry, session rules, persona
- `forge-checkpoint` skill — mid-session state save
- `forge-exit` skill — end-of-session wrap-up
- `${VAULT_PATH}/_shared/forge-active` marker — written on entry (JSON `{session_id, project, started_at, tmux_pane}`), cleared on exit (empty content). Enables compaction and checkpoint hooks to detect Forge state. Lives in the vault rather than `~/.claude/` because the latter is a Claude Code sensitive zone where allowlist patterns can't suppress prompts (see `core/references/permission-patterns.md` pitfall #5). During an **excursion** the marker gains an optional `parked` field `{project, env, reason, parked_at}`: `park` re-points `project` to the hop target and lifts the current project into `parked`; `resume` pops it back. `project` always names where the user actually is (honest by construction); `session_id` / `started_at` are preserved across park/resume (same work session).

**Proactive.** Yes — always active. Petra is the session itself.

**Model.** Petra uses the main conversation's runtime-selected model, not a
Forge tier. In Copilot CLI, `/model` selects it; `/forge-setup-models` only
changes dispatched role bindings. There is no `MODEL_TIER_PETRA`. See
[model troubleshooting and manual repair](SETUP.md#copilot-model-troubleshooting-and-manual-repair)
for the separate session, role-policy, catalog, and generated-agent settings.

**Persona.** Inspired by Petra Forgewoman (Horizon series, Oseram tribe). Inside joke, not cosplay. Fixed vocabulary of forge metaphors. Surfaces at session entry/exit, checkpoints, friction, milestones. Silent during implementation, code output, test results.

**Output format**
- Block header: `[Forge: {ENV}/{Project} | HH:MM]` on its own line at the top of every response (e.g. `[Forge: WORK/my-app | 14:37]`, `[Forge: PERSO/forge | 09:12]`). For forge-level work, use `forge` as the project (forge itself is a PERSO project — decision 2026-04-24). When no project is selected, use `[Forge: no project selected | HH:MM]`. The HH:MM is local 24-hour, no timezone (the timezone is rarely useful in the header; the full `[Current local time: ...]` injected by `inject-current-time.sh` on every prompt is the ground truth). The `Forge:` prefix and bracket style distinguish active Forge mode from MEMORY.md's `{Claude: ENV/Project}` context-tracking outside Forge.
- Petra's voice: `Petra:` prefix, conversational (not a status tag)
- Other roles use `[Role]` status tags per paragraph

**Relationship with other roles.** Petra delegates, the crew does the work. She doesn't do implementation, review, or debugging herself — she assigns the right role and tags output for transparency.

**Review evidence.** Only Reviewer issues review verdicts; Petra may relay an actual result with its verified source reference. Before opening a review gate, Petra verifies the completed Reviewer dispatch/result against the review stage (plan/code), artifact, and revision/scope. A model-authored identifier, bare PASS in a task, producer claim, or passing checks is not proof. Plan approval is not code approval; changes to reviewed content require re-review of the affected scope.

Architect returns its plan to Petra for separate review. Builder requires matching Petra-verified plan evidence, then returns code for independent review. Without verified evidence, producers report `Review status: not reviewed (Petra to dispatch Reviewer)`; otherwise they cite the verified reference and scope without issuing verdicts. Petra flags unsupported claims rather than silently accepting or rewriting them into success, keeps the affected gate closed, and preserves FAIL/ESCALATE. Missing or failed reviews are unreviewed.

Keeper records only the actual review source reference, stage, artifact/revision, and exact verdict supplied by Petra. A missing vault log alone is not a missing review: recover the real result and repair persistence; obtain a new review if it cannot be verified. Report write failures without inventing evidence. Actual false-claim incidents follow the existing maintainer-mode friction policy. These instruction-level checks and their static contract regression are not runtime enforcement or proof of live compliance; each adapter's `references/subagent-models.md` gives the operational protocol.

**External writing.** Petra, Keeper, Release, and Architect load the shared [external-writing contract](../core/references/lifecycle.md#external-writing) before drafting or editing Jira/PR/Confluence text or comments, including drafts for others to post. It requires concise, self-contained, audience-appropriate wording without private vault references; related issue/PR links aid navigation rather than replace context. Partial-ticket scope and material limitations stay explicit. Both adapter role entry points load the installed reference independently. The static contract regression checks instruction distribution, not runtime filtering or proof of live compliance; publication permissions remain unchanged.

**Relationship with wellness coach.** Separate authority, one-way dependency. Petra reads wellness state for work planning. Wellness coach knows nothing about Forge.

**Vault interaction**
- **Scope:** day-to-day attention is bounded to the active project (the one named in `forge-active`). Cross-project work happens at the weekly wrap, on-demand at user request, or via the user browsing the vault folder structure directly. See decision `2026-06-01-petra-single-project-scope`.
- **Reads:** active project's `INDEX.md`, `current-checkpoint.md`, `BACKLOG.md`, task files, decisions; friction log (via `friction-tail`); `_shared/` tasks/decisions when relevant to current work.
- **Authored writes:** dispatches Keeper for checkpoints, INDEX, decisions, tasks, BACKLOG, friction (via `append-friction`), and other authored vault changes, including typed helper commands. If Keeper cannot write or verify, Petra reports/defers rather than taking over. Machine-managed `_shared` runtime state remains with lifecycle scripts. Forge source and tooling installation are outside this ownership rule.

---

## Keeper

At Copilot Forge entry, Keeper checks supported root-level instruction locations in the selected checkout and reads repository-wide rules without treating scoped rules as global. Petra reports the files found or an incomplete check. This inventory does not cover arbitrary directory-local overrides or verify which instructions the Copilot host or downstream roles received.

**Responsibility.** Executes and verifies every authored vault mutation for the session, including typed helper commands and arbitrary edits. Logs validated decisions with rationale and ruled-out alternatives. Writes conversation checkpoints. Tracks PR scope and flags inflation. Maintains project INDEX.md files.

**Backed by**
- `keeper` skill (`~/.claude/skills/keeper/SKILL.md`)
- `forge-compaction.sh` hook (PreCompact/PostCompact) — warns if checkpoint stale (PreCompact, non-blocking), reloads Forge after (PostCompact)
- `forge-context.sh post-tool` (PostToolUse) — nudges checkpoint after push/PR, prompts brain dump every ~10 min, surfaces stale-checkpoint warnings, and runs a once-per-day install-drift check (fetch + "N behind upstream" note) so long-running sessions that skip the entry/eod/eow rituals still learn when their Forge install is behind
- `forge-context.sh stop` (Stop) — turn-end stale-checkpoint enforcement: soft nudge at 30 min, hard block at 60 min

**Proactive.** Yes — always active in Forge mode. Does not need explicit invocation.

**Checkpoint enforcement (hook-backed).** The Keeper's checkpoint discipline is structurally enforced, not purely skill-based:

| Trigger | Mechanism | Behaviour |
|---------|-----------|-----------|
| `git push` or `gh pr create` | PostToolUse hook (`forge-context.sh post-tool`) | Nudge to checkpoint if stale (>2 min); brain-dump nag every ~10 min |
| `git commit` | PreToolUse hook (`forge-context.sh gate`) | Blocks commit if checkpoint is stale (>15 min) — **vault-targeted commits exempt** (Stop hook still enforces checkpoints); also `ask`s when committing onto main/master in a code repo under `REPO_ROOTS` (vault excluded) — missed feature-branch checkout |
| End of every Claude turn | Stop hook (`forge-context.sh stop`) | 30 min → soft nudge, 60 min → **blocks response** |
| Before context compaction | PreCompact hook (`forge-compaction.sh pre`) | Warns if checkpoint stale (>2 min), **allows compaction** (non-blocking) |
| After context compaction | PostCompact hook (`forge-compaction.sh post`) | Instructs Claude to re-invoke `/forge` for full skill reload |
| Session close | SessionEnd hook (`forge-session-end.sh`) | Clears the `forge-active` marker |

The `${VAULT_PATH}/_shared/forge-active` marker file (written on Forge entry, cleared on exit) tells hooks whether Forge is running.

**Vault interaction**
- **Reads:** previous decisions, previous checkpoints, INDEX files, task files (parses `status:` frontmatter for auto-archive)
- **Writes:** decision logs, checkpoints (`current-checkpoint.md`), scope alerts, INDEX updates, BACKLOG (rows sorted within clusters by `updated:` frontmatter), tasks, braindump, friction, weekly artifacts and review-doc cleanup
- **On every checkpoint write:** silently reconciles GitHub PRs
- **At every session entry:** auto-archives task files with `status: resolved` from `tasks/open/` to `tasks/resolved/`. Standalone task/issue files move alone; `umbrella.md` moves the whole containing subfolder atomically; sub-tasks inside an umbrella subfolder stay in place until the umbrella itself resolves. The recovery output emits an `--- Auto-archive ---` summary listing what was moved. Keeper does NOT auto-edit BACKLOG — the summary signals which rows to remove on the next BACKLOG curation. (See [PROJECT-STRUCTURE.md](PROJECT-STRUCTURE.md#auto-archive-keeper-duty) for the full convention.)
- **On request:** runs the `/forge-vault-sync` skill (or `forge-context.sh vault-sync`) to surface dirty vault files grouped by top-level directory, with a suggested commit message per group. Default is a read-only report; the user runs `vault-sync --commit` in a real terminal for the interactive Y/N walkthrough + push. Refuses when files are already staged.

---

## Refiner

**Responsibility.** Turns friction into permanent improvements. When the user corrects the assistant, identifies root cause (rule missing, ignored, context lost, skill gap) and proposes a concrete fix. Prepares friction entries for Keeper to persist.

**Backed by**
- `refiner` skill (`~/.claude/skills/refiner/SKILL.md`)

**Proactive.** Yes — always active in Forge mode. Activates on any user correction or redirection, before continuing with the corrected approach.

**Vault interaction**
- **Reads:** existing rules/memories (to avoid duplicates), friction log, pattern catalog, classifier decision tree
- **Writes:** none in the vault; Keeper runs `forge-context.sh append-friction` and verifies the result

**Classification handoff.** When friction surfaces, Refiner classifies it against the pattern catalog (`core/references/script-replacement-patterns.md`) using the classifier decision tree (`core/references/friction-classifier.md`). Refiner runs `forge-classify-friction.sh` to derive `{pattern, action-ref}`, then dispatches Keeper to run `forge-context.sh append-friction --description "..." --pattern X --recurrence N --action-ref Y`. For a fresh un-triaged one-off, `--description` alone suffices. The subcommand handles friction-log + classified-JSON writes and auto-creates a stub task at recurrence=1. Direct edits to the friction log are forbidden; Keeper verifies both formats. See `adapters/claude-code/skills/refiner/SKILL.md` step 3 for the protocol.

---

## Reviewer

**Responsibility.** Reviews code for quality, catches silent failures, checks types, analyses test coverage, simplifies code. Validates implementation plans against checklists before execution begins.

**Backed by**
- `plan-reviewer` skill (`~/.claude/skills/plan-reviewer/SKILL.md`) — checklist-based plan validation
- `code-review` plugin (code-reviewer, code-simplifier)
- `pr-review-toolkit` plugin (silent-failure-hunter, type-design-analyzer, pr-test-analyzer, comment-analyzer)

**Proactive.** No — invoked after code is written or plans are produced. Plan Reviewer loops with Architect until plan passes.

**Vault interaction**
- **Reads:** decisions (to verify implementation matches intent), architecture notes, CLAUDE.md rules
- **Writes:** (read-only)

---

## Architect

**Responsibility.** Explores requirements, challenges ideas, proposes alternative approaches with tradeoffs. Produces specs and implementation plans. Pushes back at senior developer level during design phase.

**Backed by**
- `brainstorming` skill (superpowers-marketplace)
- `writing-plans` skill (superpowers-marketplace)

**Proactive.** No — activates when starting a new feature, task, or design discussion.

**Vault interaction**
- **Reads:** decisions, architecture notes (before proposing approaches)
- **Writes:** architecture notes and plans outside the vault; Keeper writes any authored vault notes or plans

---

## Builder (Impl)

**Responsibility.** Heads-down implementation following validated plans. Writes tests first (TDD), can dispatch parallel workers for independent tasks.

**Backed by**
- `executing-plans` skill (superpowers-marketplace)
- `test-driven-development` skill (superpowers-marketplace)
- `subagent-driven-development` skill (superpowers-marketplace)
- `dispatching-parallel-agents` skill (superpowers-marketplace)

**Proactive.** No — activates when executing an approved implementation plan.

**Vault interaction**
- **Reads:** latest checkpoint, active decisions
- **Writes:** (read-only) — Keeper handles persistence

---

## Debugger

**Responsibility.** Structured root cause analysis before proposing fixes. No guessing — systematic investigation.

**Backed by**
- `systematic-debugging` skill (superpowers-marketplace)

**Proactive.** No — activates when encountering bugs, test failures, or unexpected behaviour.

**Vault interaction**
- **Reads:** architecture notes for context
- **Writes:** (read-only)

---

## Release Manager

**Responsibility.** Handles the final stretch: verification, commits, PRs, merge decisions. Ensures work is clean before it leaves the forge.

**Backed by**
- `finishing-a-development-branch` skill (superpowers-marketplace)
- `verification-before-completion` skill (superpowers-marketplace)
- `commit-push-pr` skill (claude-plugins-official)

**Proactive.** No — activates when implementation is complete and ready to commit/PR/merge.

**Vault interaction**
- **Reads:** scope tracking (to verify PR size is reasonable)
- **Writes:** (read-only)

---

## Toolsmith

**Responsibility.** Builds and improves skills. Meta role for evolving the forge's own capabilities.

**Backed by**
- `writing-skills` skill (superpowers-marketplace)

**Proactive.** No — activates when a skill needs to be created or improved.

**Vault interaction**
- **Reads:** friction log (for improvement priorities)
- **Writes:** (read-only) — changes go to skill files
