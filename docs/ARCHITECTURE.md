# Forge — Architecture

What Forge IS — its components, how they fit together, and the principles that drive it. For the high-level pitch and daily workflow, see the [README](../README.md). For install / customization / rollback, see [SETUP.md](SETUP.md). For per-role details, see [ROLES.md](ROLES.md). For vault project layout conventions, see [PROJECT-STRUCTURE.md](PROJECT-STRUCTURE.md).

## Philosophy

1. **Visibility** — All accumulated knowledge is browsable in Obsidian
2. **Reliability** — Decisions persist across and within conversations
3. **Self-improvement** — Friction events feed back as permanent improvements

The human is the architect and decision-maker. Agents execute, challenge during design, and maintain knowledge.

## Components

The forge is assembled from runtime bindings in two layers: **skills** (what the
active agent runtime invokes — most user-facing) and **hooks + scripts + config**
(what the runtime layer wires up around them). Claude Code and GitHub Copilot CLI
are separate adapters over the same role-neutral core.

### Skills (11 + wellness module)

| Skill | What it does |
|-------|-------------|
| `forge` | Entry point — loads vault, syncs own + reviewed PRs, activates Petra and session rules; read-only shared-template lookup before new helpers/tools/tasks (including PRO and end-user mode), capture only on user request via Keeper |
| `forge-checkpoint` | Mid-session state save |
| `forge-exit` | End-of-session wrap-up |
| `forge-weekly` | Friday wrap ceremony — friction harvest, BACKLOG triage, draft promotion (Quartermaster persona); Keeper regenerates/checks the shared-template index in both modes; failure leaves the wrap incomplete |
| `forge-audit` | User-invocable scan for MUST/Never/always-style prose in skills/scripts (recurrence-aware) |
| `forge-audit-permissions` | Surfaces anti-patterns in `settings.json` permission rules |
| `forge-vault-sync` | Commit + push the vault when drift accumulates (categorized commits) |
| `keeper` | Decision logging, checkpoints, scope monitoring, INDEX maintenance, auto-archive |
| `refiner` | Friction detection, root cause analysis, classification; Keeper persists friction entries |
| `plan-reviewer` | Checklist-based plan validation |
| `promote-from-review` | Walks the user through extracting durable patterns from merged review docs into `patterns/`, then deletes the review doc |
| `wellness-coach` | Forge module (skill + hooks + scripts) — break reminders, escalation, strike enforcement (optional, opt-in) |

### Hooks, scripts, and config

| Component | Type | What it does |
|-----------|------|-------------|
| `wellness-timer.py` | Hook (PreToolUse + Stop) | Runtime break timer — injects reminders, blocks tools on strike. Stop tick covers workflows where PreToolUse fires too rarely (user reading long agent output). Schedule-aware defer for in-progress / imminent meetings. Lock detection selects the newest qualifying completed period, skipping later sub-threshold re-locks; existing tier-specific timestamp gates prevent repeat credit. |
| `wellness-precompact.py` | Hook (PreCompact) | Break suggestion during compaction |
| `idle-sampler.py` | Daemon (launchd, 60s) | Samples screen state when activity monitor is enabled. Marker-gated: no-ops when Forge isn't active. |
| `approval-notifier.sh` | Hook (PreToolUse) | Notification on tool approval prompts |
| `forge-compaction.sh` | Hook (PreCompact + PostCompact) | Warns if checkpoint stale (PreCompact), reminds to reload Forge after (PostCompact) |
| `forge-vault-plan-guard.sh` | Hook (PreToolUse on Write/Edit) | Blocks plan content writes outside the vault (e.g. `docs/plans/`) — enforces the single-doc workflow |
| `forge-vault-write-guard.sh` (Claude Code only) | Hook (PreToolUse on Write/Edit) | Backstop against direct main-session vault edits where `agent_id` is supplied. Copilot CLI does not register it: its documented tool payload lacks subagent identity. Keeper owns all authored vault writes in both adapters, including typed scripts; same-user Bash is not role-enforced. |
| `forge-credential-guard.sh` | Hook (PreToolUse on Bash) | Asks before a content-printing verb inspects a credential-bearing file — backstop against secret leaks into the transcript. Always-on (not marker-gated) |
| `forge-role-model-guard.sh` (Copilot CLI only) | Hook (PreToolUse on task, case-insensitive) | Asks when one of the eight Forge roles carries an explicit `model`, which overrides its baked tier binding. Non-matches and parse problems allow silently; always-on. Live task hook envelope unverified. |
| `forge-session-end.sh` | Hook (SessionEnd) | Clears the `forge-active` marker on session close |
| `inject-current-time.sh` | Hook (UserPromptSubmit) | Injects authoritative `[Current local time: ...]` + the expected block-header prefix into every prompt |
| `forge-context.sh` | Script (multi-subcommand) | The runtime workhorse — `recover`, `gate`, `post-tool`, `stop`, `vault-sync`, `review-sync`, `substrate-check`, `framework-budget`, `next-meeting`, `wrap-up-state`, `append-friction`, `resolve-task`, `render-backlog-cell`, `teammate-notice`, `rollback-install`, `vault-rm`, `run-tests` (dev suite runner), etc. ~30 subcommands |
| `forge-calendar.sh` | Script | Provider-aware wrapper — existing GWS fetch/delta and Copilot M365 cache-only commands. Underpins Petra meeting-awareness + wellness schedule-aware defer |
| `forge-calendar-m365.py` (Copilot only) | Script | Stdlib private Work IQ cache V1; deterministic structured-page validation/normalization, legacy snapshot provenance, pending/failed/success requests, atomic 0600 snapshots, two independent local-midnight boundaries (DST-safe). No shell MCP, Google fallback, or polling. |
| `forge-template.sh` | Script | Shared-template scaffold, capture, index and metadata validation (`new`, `add`, `index`, `check`). Uses configured `VAULT_PATH`; vault writes belong to Keeper. Installed by both adapters. |
| `forge-classify-friction.sh` | Script | Keyword router: friction shape → pattern slug + action-ref. Powers the Refiner's `append-friction` handoff |
| `forge-cost-snapshot.sh` | Script | Reads transcript metrics, emits `suggest_compact: true/false` for proactive `/compact` discipline |
| `forge-cost-audit.py` | Script | Retrospective cost profile. Claude adapter reads Anthropic log tokens and estimates USD; Copilot adapter additionally reads all locally recorded Copilot CLI sessions (AI credits, not full account billing), reporting the providers separately. `--cache-composition` 1h-cache-TTL analysis applies only to Anthropic |
| `forge-gap-since-last-signal.sh` | Script | Unified gap detection across checkpoints / marker / braindumps / vault git. Underpins cold-start logic |
| `forge-permission-lint.sh` | Script | Fails install when `settings.json` permissions match known anti-patterns; also surfaced via `/forge-audit-permissions` |
| `forge-shell-init.sh` | Shell wrapper | Auto-wraps interactive `claude` in tmux for agent-team substrate |
| `statusline.sh` | Script (statusline) | Status bar showing session state, drift, next break, next meeting; Copilot adapter omits the elapsed timer and estimated cost (native AI Credits are authoritative) |
| `settings.json` | Config | Hook wiring, permissions, plugin enablement |
| `forge-tmux.conf` | Config | tmux config consumed by `forge-shell-init.sh` (mouse-on for scroll-buffer correctness) |

M365 uses ignored, untracked `VAULT_PATH/_shared/calendar-cache.json` and private
lock/temporary siblings; effective Git exclusion is verified for the actual
temporary pathname before any data bytes. Negated rules are rejected. Only known
busy/tentative, classified, same-day timed events drive hooks. Empty means none
known, never confirmed free. Failed refresh retains the last valid snapshot but
hooks fail closed; status explicitly labels it stale. Age is local retrieval
time, not source freshness; coverage is always unverified. `reset` removes only
the cache, retaining the lock inode for safe concurrent waiters.

Copilot's central agent protocol is packaged from
`adapters/copilot-cli/references/calendar-m365.md` to
`${COPILOT_HOME:-$HOME/.copilot}/skills/forge/references/calendar-m365.md` by the
existing reference-copy installer rule. On opt-in entry Petra invokes
`forge_calendar_preview` with `preview: "today"` while it owns the pending
marker (`project: null`), and waits for native presentation before project
selection. Project hooks remain inactive during this phase. On
normal exit she invokes the same tool with `preview: "tomorrow"` before
deactivation. Each invocation requests fresh data. The operator's local
`CALENDAR_M365_PREVIEW_CONFIRMED=true` setting survives restarts for the
unchanged setup and is required for both lifecycle claims. Operator preflight
is not repeated.
The extension presents today or tomorrow respectively. Petra does not fetch,
import, or render event records herself. `forge_calendar_status` is a read-only
entry receipt lookup. Ordinary resumes, project hops, startup, and abrupt exit
do not start refreshes.
Only an explicit manual request uses `forge_calendar_refresh`.

Keeper and wellness do not fetch. Onboarding offers GWS, M365, or Off and
requires explicit calendar-read and title-cache consent. GWS is unchanged.
Legacy cache v1 provenance remains readable; it is not a fallback path for the
parent. Forge-authored event storage is limited to the private cache, never
notes/source/fixtures/memory. Separately, native host history can retain selected
raw results under explicit operator opt-in. Advisory coverage establishes
neither free blocks, calendar identity, recurrence, nor backend freshness.

The opt-in native helper adds `calendar-cache.json.operations`, an ignored,
untracked mode-0600 v1 ledger under the cache lock. Receipts record session, day,
purpose, operation/request IDs, status/reason, timestamps, and presentation,
not events. Pruning keeps today's records, the cache owner, and manual receipts
for at least 48 hours. Corruption or capacity (128 records/64 KiB) blocks claims.
`reset` keeps the ledger and lock. The pending receipt precedes the pending
cache write; the cache commit precedes the terminal receipt. Neither write gap
allows a replay fetch or promotion of a pending receipt.

The native wrapper is M365-only and requires current storage consent, calendar
enabled, and `CALENDAR_NATIVE_HISTORY_ALLOWED=true`. All `m365-native-*` calls
take trusted `purpose session` arguments; `claim` also takes a native tool-call
ID and the original host `external_tool.requested` timestamp for manual
refresh. The bridge must deny missing or ambiguous proof, not use a new
event's time for a replay. The helper rejects proof outside the current local
day or 48-hour window. A new claim returns the request/window/entity URL;
duplicate claims never return a fetch URL. Other commands take operation and
request IDs. `next` and `import` validate bounded Work IQ pages on stdin;
`failed` accepts a generic stage, and `cancel` records `interrupted` only
for an owned pending request, or returns `already_committed` if import won.
`insight` alone returns an advisory sanitized agenda from a matching current
success (today, or tomorrow for exit). Before logging, `presentation` persists a
`started` reservation; it then records `generated` or `failed`, not user-visible
delivery. A replay may render only when the receipt has no reservation.
Read-only `lookup` finds today's receipt by session and purpose without
creating a claim or returning events.

The optional Copilot CLI extension registers one lifecycle preview tool and
two zero-argument tools (status and manual refresh) without contacting Work
IQ at startup. Invocation checks the owning Forge session and
current consent. Before each GET, the helper revalidates the owned pending
request and returns the authorized URL. Raw JSON text goes to the strict Python
decoder over stdin, without a JavaScript parse that could collapse duplicate keys.
Only the extension logs the formatted agenda; its tool result is generic.
Manual refresh requires an unambiguous original host event from bounded history.
The installer does not enable extensions or change the CLI's history/export
policy. The opt-in native host may retain selected raw fields in local history.

### Where components live

| Location | Content |
|----------|---------|
| `~/.claude/skills/{name}/SKILL.md` | 11 skill definitions: `forge`, `forge-checkpoint`, `forge-exit`, `forge-weekly`, `forge-audit`, `forge-audit-permissions`, `forge-vault-sync`, `keeper`, `refiner`, `plan-reviewer`, `promote-from-review` (+ wellness-coach when opted in) |
| `~/.claude/skills/forge/references/` | Forge skill references — 20 files, loaded on-demand from main `SKILL.md` stubs. Lifecycle / vocabulary / wellness-awareness / wellness-cold-start / agent-teams-mode / maintainer-mode / extended-thinking-discipline / proactive-compact / plan-storage / marker-takeover / pr-sync / wrap-up-state / prose-wind-down / script-replacement-patterns / friction-classifier / credential-discipline / forge-permissions / shared-templates come from `core/references/` (vendor-neutral); model-cost-posture / subagent-models come from `adapters/claude-code/references/` (Claude-specific bindings of the neutral `core/references/model-cost-posture.md` principle). Both source dirs symlink into this one flat namespace |
| `~/.claude/skills/wellness-coach/references/` | Wellness references — 6 files: `onboarding`, `conflict-resolution`, `window-isolation`, `personas`, `auto-detected-tiers`, `strike-conversation`. Loaded on-demand from wellness `SKILL.md` stubs |
| `~/.claude/agents/` | Subagent adapter definitions (forge-architect, forge-debugger, forge-impl, forge-keeper, forge-refiner, forge-release, forge-reviewer, forge-toolsmith) — dispatched via the Agent tool with `subagent_type: "forge-{role}"` |
| `~/.claude/hooks/` | Hook scripts (`approval-notifier.sh`, `forge-compaction.sh`, `forge-vault-plan-guard.sh`, `forge-vault-write-guard.sh`, `forge-credential-guard.sh`, `forge-session-end.sh`, `inject-current-time.sh`) |
| `~/.claude/scripts/` | Maintenance + runtime scripts (`forge-context.sh`, `forge-calendar.sh`, `forge-template.sh`, `forge-classify-friction.sh`, `forge-cost-snapshot.sh`, `forge-cost-audit.py`, `forge-gap-since-last-signal.sh`, `forge-permission-lint.sh`). `forge-permission-lint.sh` runs at install end (fail-closed) and via the `/forge-audit-permissions` skill |
| `<runtime-dir>/skills/forge/templates/shared-template.md` | Packaged copy of `core/vault-templates/shared-template.md` for Keeper seeding; runtime directory is `~/.claude` or `${COPILOT_HOME:-$HOME/.copilot}`. Not a script fallback. |
| `~/.claude/statusline.sh` | Claude Code statusline component — deploys to `~/.claude/` root (not `scripts/`) to match `settings.json` `statusLine.command` path |
| `~/.claude/skills/wellness-coach/` | Wellness coach module (skill, hooks, scripts) — installed by Forge when the user opts in during onboarding |
| `~/.claude/settings.json` | Hook configuration, permissions, plugin enablement. Install defaults `teammateMode` to `"auto"` (Pattern A agent teams open as tmux split-panes) only when the key is absent — a deliberate user value is never clobbered |
| `~/.claude/forge-teammate-notice-shown` | Sentinel for the one-time Pattern A split-panes notice. Created by `forge-context.sh teammate-notice` the first time the panes notice fires; its presence keeps the notice silent forever after |
| `${VAULT_PATH}/_shared/wellness-coach/wellness-preferences.json` (or a consented `_shared` subpath selected by `wellness-location.json`) | Wellness coach runtime state — vault location to avoid `~/.claude/` sensitive-zone permission prompts |
| `~/.claude/forge.conf` | Per-install configuration (vault path, repo path, model assignments) |
| `~/.claude/forge-shell-init.sh` | Shell wrapper sourced by the user's `~/.zshrc` / `~/.bashrc`. Wraps interactive `claude` invocations in tmux so Pattern A agent teams can spawn as panes without user pre-setup. Auto-bypasses when not interactive, already inside tmux, or tmux is missing. Manual bypass: `FORGE_NO_TMUX_WRAP=1` |
| `~/.claude/forge-tmux.conf` | tmux config consumed by `forge-shell-init.sh` via `tmux -f`. Sources the user's own `~/.tmux.conf` first (if any) then forces `set -g mouse on` so wheel/trackpad events scroll tmux's own buffer — without it, xterm-family terminals translate wheel events to arrow keys on the alt-screen, which Claude Code receives as junk input |
| `${VAULT_PATH}/_shared/forge-active` | Session marker — JSON `{session_id, project, started_at, tmux_pane}` (active, owned by that session); empty (deactivated); `__pending__` (launching). Optional `parked` field `{project, env, reason, parked_at}` during an excursion — `park` re-points `project` to the hop target and lifts the current project into `parked`, `resume` pops it back; `project` stays honest and `started_at` is preserved (same work session). Hooks require an exact nonblank string `session_id` match; invalid JSON ownership is not a legacy/global marker. The id comes from `CLAUDE_CODE_SESSION_ID` (Claude Code) or explicit `COPILOT_SESSION_ID` with native `COPILOT_AGENT_SESSION_ID` fallback (Copilot CLI; SessionStart exports do not reach tool subprocesses). Each adapter reads only its own vendor's variables. Lives in the vault to avoid `~/.claude/` sensitive-zone permission prompts |
| `{vault}/` | Knowledge vault (see [Vault Structure](#vault-structure)) |

Copilot writes the same JSON shape with `project: null` during launch; Claude Code still writes the literal `__pending__`. Both adapters treat pending as projectless. Copilot's launch activation and rollback check that the current session still owns the expected phase before writing; these are not atomic takeover locks.

Copilot activation accepts the picker's `ENV/project` value and validates it against the vault. The marker stores only the canonical bare project name, so names must be unique across environments. Activation publishes the marker only after the selected checkpoint is ready, leaving an owned pending marker in place if project validation or checkpoint preparation fails.

`set-marker active` rejects a missing or blank session identity before changing the marker or reopening the checkpoint. Hook identity can also come from stdin: Claude's `session_id`, or Copilot's `session_id`/native `sessionId`. Only legacy plain-text project markers retain global compatibility; JSON objects lacking a nonblank string owner, non-object JSON, and malformed JSON-looking structures are unowned. Isolated fixture regressions exercise both adapters' actual SessionEnd hooks, proving owner cleanup and sibling/no-identity preservation there, not real installed-session behavior or race-free concurrent takeover.

### Runtime adapters

| Runtime | Adapter | Native surfaces |
|---------|---------|-----------------|
| Claude Code | `adapters/claude-code/` | Claude agents, skills, hooks, settings, and tool permissions |
| GitHub Copilot CLI | `adapters/copilot-cli/` | `.agent.md` agents, skills, Copilot hooks, and Copilot tool aliases |

The adapters own runtime-specific paths, frontmatter, lifecycle payloads,
permissions, session identity, and installation. Core role files remain the
source of behavioral intent; every role's `## Adapters` table records the
runtime copies and synchronization date. The Copilot adapter uses
`sessionStart`/`userPromptTransformed` wrappers where Copilot's payload/output
shape differs and uses Copilot's Claude-compatible PascalCase tool hooks for
guards whose semantics are shared. There is no post-compaction equivalent in
Copilot, so Forge performs the pre-compaction action and relies on the next
session-start context for recovery.

The model catalog follows the same boundary: `core/model_catalog/` owns neutral
tiers, schema, validation, persistence, and role-to-tier resolution. Both
adapters package that core and invoke it through their runtime-specific
`forge-model-catalog.sh` wrappers. The wrappers pin resolution and
coverage/onboarding to their own runtime binding; foreign binding requests
fail explicitly rather than selecting another runtime's dispatch ID. Users
choose model-to-tier mappings manually; adapters dispatch the selected model.
In Copilot CLI the binding is structural: `install.sh` and `/forge-setup-models`
resolve each role's tier through the wrapper (`render-agents`) and bake the
resulting `dispatch_id` into the installed agent definition's frontmatter
`model:`, which Copilot applies whenever a dispatch omits `model`. Roles are
dispatched with no `model` parameter (an explicit one overrides the binding); an
intentional `inherit` writes no `model:` line. Entry runs `render-agents --check`
to surface drift, and a role whose tier cannot resolve is reported and left
undispatched rather than silently inheriting.
Layer 4 is the Copilot `forge-role-model-guard.sh` PreToolUse backstop: an
explicit `model` key on any of the eight Forge roles returns `ask`, reminding
the caller to omit it unless the user explicitly requested a one-off override.
It does not compare the override with the baked model or resolve the catalog.
Other roles, omitted models, non-task tools, and parse problems allow silently
(exit 0). Session events confirm the task tool and its `agent_type` / `model`
arguments, but not the live PreToolUse envelope; the hook uses
`.tool_input.agent_type` / `.tool_input.model` with a case-insensitive task
matcher. Live hook invocation and confirmation remain to be verified.

Copilot's entry `substrate-check` reports native `/fleet` availability when the
Copilot executable is on `PATH`, regardless of `$TMUX`. It does not promise
Claude-style tmux panes or peer-coordinated teams; those remain separate
runtime-specific capabilities.

### External dependencies

Skills reference capabilities from these marketplaces:

| Marketplace | Skills used by forge roles |
|-------------|--------------------------|
| `superpowers-marketplace` | brainstorming, writing-plans, systematic-debugging, writing-skills, finishing-a-development-branch, verification-before-completion, executing-plans, test-driven-development, subagent-driven-development, dispatching-parallel-agents, requesting-code-review, receiving-code-review, using-git-worktrees |
| `claude-plugins-official` | code-review (code-simplifier, code-reviewer), commit-commands (commit, commit-push-pr), pr-review-toolkit (review-pr, silent-failure-hunter, type-design-analyzer, pr-test-analyzer, comment-analyzer) |
| Optional / org-specific | google-workspace, jira, developer-documentation (private marketplaces — not bundled with Forge) |

## Vault Structure

```
{vault}/
├── _shared/                ← shared / cross-cutting runtime work
│   ├── friction-log.md
│   ├── friction-classified.json   ← machine-readable friction (pattern + recurrence)
│   ├── forge-active                ← session marker (JSON when active, empty when off)
│   ├── wind-down-phrases.json      ← learned personal end-of-day vocabulary
│   ├── wellness-location.json      ← consented wellness subpath (tracked)
│   ├── wellness-coach/             ← default, overrideable wellness subpath
│   │   ├── wellness-preferences.json ← user answers (tracked)
│   │   └── wellness-runtime.json   ← runtime state (gitignored)
│   ├── calendar-sync-state.json    ← updatedMin token for cheap calendar delta-checks
│   ├── calendar-cache.json         ← optional private ignored M365 advisory cache
│   ├── decisions/                  ← decisions that span projects
│   ├── patterns/                   ← cross-project codebase wisdom (rare)
│   └── tasks/{open,resolved}/      ← cross-cutting tasks (_shared behaves
│                                       like another project for tasks)
├── _templates/             ← Obsidian note templates (task, umbrella, decision, pattern, ...)
└── {ENV}/{project}/        ← per-project (env optional for single-environment setups)
    ├── INDEX.md
    ├── current-checkpoint.md
    ├── braindump.md
    ├── BACKLOG.md          ← single-page prioritized view (Keeper-curated)
    ├── decisions/          ← created on demand
    ├── architecture/       ← created on demand
    ├── patterns/           ← project-specific gotchas (lifted from PR reviews via /promote-from-review)
    └── tasks/
        ├── open/           ← active tasks (single-doc workflow)
        ├── resolved/       ← completed tasks (auto-archived by Keeper)
        ├── draft/          ← 5-second Obsidian captures (triaged at weekly wrap)
        └── reviews/        ← PR review docs (lifecycled by reviewed-PR sync + /promote-from-review)
```

Cross-project synthesis (a former `_shared/OVERVIEW.md` + `_shared/current-checkpoint.md`) was explicitly removed per decision `2026-06-01-petra-single-project-scope`. Petra's day-to-day attention is bounded to one project; cross-project work happens at the weekly wrap, on-demand at user request, or via direct vault folder browsing.

Forge install state lives in `~/.claude/` (forge.conf, settings backup). The `forge-active` runtime marker lives in the vault at `${VAULT_PATH}/_shared/forge-active` instead — `~/.claude/` is a Claude Code sensitive zone where allowlist patterns can't suppress prompts (see `core/references/permission-patterns.md` pitfall #5), and the marker needs silent writes on every Forge entry/exit. Wellness preferences live under the consented `_shared` subpath selected by `wellness-location.json` (default `_shared/wellness-coach/`).

The full set of `~/.claude/settings.json` permissions that `install.sh` writes — every script, hook, vault path, and conditional wellness pattern Forge needs — is catalogued in `core/references/forge-permissions.md`. That file is the source of truth for the install-time baseline; `forge-permission-lint.sh` validates the baked patterns at install end (fail-closed).

See [PROJECT-STRUCTURE.md](PROJECT-STRUCTURE.md) for the per-project layout.

## Agent Roles

Roles are behaviours, not separate agents. Output uses two layers:

- **Block header** — `[Forge: ENV/Project | HH:MM]` on its own line at the top of every response. ENV is the vault env folder (`PRO`, `PERSO`, etc.); use the project name and `forge` for forge-level work. The `inject-current-time.sh` UserPromptSubmit hook supplies both the current HH:MM and the literal expected prefix string at every prompt, so the header doesn't depend on Claude assembling it from memory — the hook reads the active marker, resolves ENV from vault structure, and injects e.g. `[Forge active for forge — begin your response with: ​`[Forge: PERSO/forge | 16:11]​`]` as authoritative context.
- **Role voice** — lighter per-paragraph attribution. `Petra:` for conversational voice. `[Keeper]`, `[Refiner]`, etc. for role status tags. Not every paragraph needs attribution.

| Role | Backed by | Responsibility |
|------|-----------|---------------|
| **Forge Master (Petra)** | `forge`, `forge-checkpoint`, `forge-exit` skills | Runs the session — vault loading, PR sync, delegation, work planning, wrap-up |
| **Keeper** | `keeper` skill | Decisions, checkpoints, scope monitoring, INDEX maintenance; project-rule inventory at Copilot entry |
| **Refiner** | `refiner` skill | Friction → root cause → fix proposal → friction log |
| **Reviewer** | `plan-reviewer` skill, pr-review-toolkit agents, code-review | Plan validation, code review, test coverage |
| **Impl** | superpowers skills (TDD, executing-plans, subagent-driven-dev) | Implementation following validated plans |
| **Architect** | brainstorming, writing-plans | Design, tradeoff analysis, specs |
| **Debugger** | systematic-debugging | Structured root cause analysis |
| **Release Manager** | finishing-a-development-branch, commit-push-pr | Verification, commits, PRs |
| **Toolsmith** | writing-skills | Building and improving skills |

**External writing.** Both Forge session rules and the Keeper, Release, and Architect adapters explicitly load [the shared lifecycle contract](../core/references/lifecycle.md#external-writing) before preparing Jira/PR/Confluence text or comments. It keeps artifacts concise and self-contained without private vault references, preserving legitimate crosslinks, partial-ticket scope, and material limitations. The existing installers distribute this reference; these instructions do not add a runtime filter or publication authority.

**Proactive roles** (always active in Forge mode):
- **Keeper** — logs decisions when validated, writes checkpoints at natural pauses, reconciles PRs on each checkpoint
- **Refiner** — activates on any user correction, before continuing with the corrected approach

**Agent-team modes.** For work that genuinely benefits from parallel collaboration, Petra can spawn a team instead of dispatching subagents sequentially:

- **Pattern A** — pair of different roles on the same artifact (e.g. Reviewer + Refiner on a PR)
- **Pattern B** — multiple instances of the same role with competing hypotheses (e.g. 3-5 Debuggers on an unclear root cause)
- **Pattern C** — same role, scope-partitioned (e.g. Reviewers split across security / performance / test coverage)

Most Forge work doesn't need teams — sequential subagent dispatch is the default.
Claude Code agent teams require `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`
(Claude Code v2.1.32+) and tmux for panes; their full protocol lives in
`core/references/agent-teams-mode.md`. Copilot CLI instead has native `/fleet`
parallel subagents without tmux; the Copilot skill reuses only the applicable
role-pairing, relay, and synthesis guidance, not Claude's pane mechanics.

For per-role specifications (proactive flag, vault interaction, etc.), see [ROLES.md](ROLES.md).

## Friction framework

Converts recurrent friction events (permission prompts, prose-discipline failures, role drift) into named patterns with deterministic script-enforced mitigations. Aim: stop relying on prose rules ("remember to do X") for things that recur — script them instead.

**Components:**

| Component | Where | Purpose |
|---|---|---|
| Pattern catalog | `core/references/script-replacement-patterns.md` | 5 named patterns with when-to-use, how-it-works, exemplars, anti-patterns, scaffolds |
| Classifier decision tree | `core/references/friction-classifier.md` | Maps friction shape → pattern slug (or `needs_new_pattern`) |
| Classifier script | `adapters/claude-code/scripts/forge-classify-friction.sh` | Non-interactive keyword routing — emits pattern + action-ref |
| `append-friction` subcommand | `adapters/claude-code/scripts/forge-context.sh` | Writes structured entry to friction-log + classified JSON; auto-creates stub task at recurrence=1; marker-driven action-ref prefix routes forge-on-forge friction to the project subtree |
| `audit-prose-rules` subcommand | `adapters/claude-code/scripts/forge-context.sh` | Scans for MUST/Never/always-style prose in skills/scripts; cross-references friction-log for recurrence signal |
| `/forge-audit` slash command | `adapters/claude-code/skills/forge-audit/` | User-invocable wrapper over `audit-prose-rules` |
| Refiner protocol extension | `adapters/claude-code/skills/refiner/SKILL.md` step 5 | Classification handoff to `append-friction` when a friction surfaces |
| Bootstrap retro-classify | `adapters/claude-code/scripts/forge-context.sh bootstrap-classify` | One-shot retrofit of the historical friction-log into structured JSON |

**Data flow:** User correction → Refiner identifies root cause → `forge-classify-friction.sh` returns pattern + action-ref → `forge-context.sh append-friction` writes to `_shared/friction-log.md` (human-readable) + `_shared/friction-classified.json` (machine-readable) + auto-creates stub task at recurrence=1.

**Error handling:** `append-friction` uses write-then-flag — on pattern validation failure, the entry is still written with `validation_failed: true` and `pattern: unknown`, and the subcommand exits non-zero. Refiner can then surface the failure rather than swallow it.

**Spec & rationale:** the full design, decision history, and rollout walkthrough live in the maintainer's vault; the pattern catalog (`core/references/script-replacement-patterns.md`) and classifier tree (`core/references/friction-classifier.md`) are the parts shipped to users.

## Delta-aware checkpoint pressure

Three surfaces nudge the user to refresh state: the **braindump nag** (`do_post_tool`), the **checkpoint nag** (`do_stop`), and the **commit gate** (`do_gate`). Historically all three measured staleness by raw wall-clock elapsed time, so stepping away from the keyboard (coffee, meeting, lunch) advanced the clock with zero work done — returning triggered a spurious refresh nag or commit denial. Delta-aware pressure makes them track *work done since the last capture* rather than *time elapsed*.

### Heartbeat + idle accumulator

Tool-call activity is the cheap, honest pulse — `do_post_tool` already fires on every tool call, so it is the heartbeat site. Two state files live under `${VAULT_PATH}/_shared/` (neither is matched by `forge-gap-since-last-signal.sh`, so there is no signal pollution):

| File | Role |
|------|------|
| `.forge-heartbeat` | Empty file; its **mtime = epoch of the last tool call**. |
| `.forge-pressure-state` | `key=value` store, one per line: `idle_accum` (monotonic banked idle seconds), `ckpt_seen_mtime` / `ckpt_idle_base` and `bd_seen_mtime` / `bd_idle_base` (per-file last-observed mtime + the accumulator snapshot taken at that observation). |

On each post-tool pulse (`pressure_pulse`, gated behind `session_owns_forge` so sibling windows never pulse): the gap between now and the heartbeat mtime is measured, and if it exceeds `IDLE_GAP_MIN` (default 10 min) the gap is **banked** into `idle_accum`. Then the heartbeat is pulsed to now. Gaps are clamped `≥ 0`, so a future/skewed mtime never banks negative idle. A missing heartbeat (fresh session) skips the gap logic entirely — behaviour is identical to the pre-feature runtime.

### Active age + lazy per-file baseline rebase

The nags fire on **active age**, not raw age:

```
active_age(file) = raw_age − (idle_accum − <file>_idle_base)     # clamped ≥ 0
```

Because the checkpoint and braindump are written by the Keeper through the Write tool (not through `forge-context.sh`), the accumulator can't be reset by the writer. Instead `pressure_pulse` detects when a tracked file's mtime has advanced past its last-seen value and snapshots the current accumulator as that file's new baseline (`<file>_idle_base`). This is a lazy "reset on write" — after a capture, the active-age window for that surface counts only idle banked *since* the file was last written.

- **Braindump nag** (`do_post_tool`) fires on `get_active_age_minutes(raw, bd) ≥ BRAINDUMP_INTERVAL_MIN`.
- **Checkpoint nag** (`do_stop`) fires on `get_active_age_minutes(raw, ckpt) ≥` the existing checkpoint threshold, with entry-grace and stop-count suppression untouched.

### Count-based commit gate

`do_gate` stops using time. It counts commits made since the checkpoint's recorded point and denies only past a threshold:

```
unlogged = git -C <repo> log --oneline --since=@<checkpoint_mtime> | wc -l
if unlogged >= COMMIT_GATE_MAX_UNLOGGED:  deny
```

A commit is a discrete unit of done-work, so "N commits stacked without refreshing the checkpoint" is a truer signal than any clock — one/two-commit excursions pass, a real burst still gets gated (`COMMIT_GATE_MAX_UNLOGGED` default 5). Vault-targeted commits stay exempt via the existing `skip_stale` logic. The mechanism fails lenient: `--since=@<checkpoint_mtime>` reads a single-machine clock, and an Obsidian-sync mtime bump only moves the window start forward → under-counts → never falsely denies.

### Escape hatch — `touch-checkpoint`

The `forge-context.sh touch-checkpoint` subcommand is the "I came back, glanced around, genuinely nothing to log" affirm. It appends a single `_reviewed HH:MM — no new state_` line to the checkpoint (stripping any prior review line so they never stack), which bumps the checkpoint mtime, then rebases the checkpoint baseline (`ckpt_idle_base ← idle_accum`, `ckpt_seen_mtime ← new mtime`) so the checkpoint nag clock resets to zero without a full checkpoint rewrite or a Keeper dispatch. The review line is always-on. It resets the checkpoint clock only (not the braindump); it is covered by the existing `forge-context.sh *` allowlist glob.

### Config

Both keys are user-tunable in `~/.claude/forge.conf` (defaults apply when absent):

| Key | Default | Meaning |
|-----|---------|---------|
| `IDLE_GAP_MIN` | 10 | Gap in minutes above which a pause counts as step-away and is banked as idle. |
| `COMMIT_GATE_MAX_UNLOGGED` | 5 | Commits since the checkpoint refresh before the commit gate denies. |

## Petra — The Forge Master

Defined in `~/.claude/skills/forge/SKILL.md`. Persona inspired by Petra Forgewoman (Horizon series, Oseram tribe) — inside joke, not cosplay. Fixed vocabulary of forge metaphors. Surfaces at session entry/exit, checkpoints, friction, milestones. Stays silent during implementation, code output, test results.

## Wellness Coach

Optional Forge module — bundled with Forge but disabled unless the user opts in during onboarding. Separate authority from Petra: one-way dependency (Petra reads wellness state, wellness knows nothing about Forge).

- **Skill:** `wellness-coach` — onboarding, break handling, persona, conversational queries
- **Hooks:**
  - `wellness-timer.py` (PreToolUse **+ Stop**) — break timer, escalation, strike. Copilot Stop emits a persistent progress line in the conversation timeline when a reminder is due; it does not force a follow-up assistant turn or add a user-like hook prompt. Claude Code retains its own hook output. Stop tick covers Pattern A workflows where PreToolUse fires too rarely (user reading long agent output). Strike under Stop sets state; next PreToolUse enforces the actual block. Schedule-aware defer: real-break nags + strikes skip when the user is in or imminently entering a meeting (gated on `forge-calendar.sh in-meeting` + `next-meeting 5`). Verify the timeline presentation in the user's interactive Copilot session before treating it as accepted.
  - `wellness-precompact.py` (PreCompact) — break suggestion during compaction
- **Daemon:** `idle-sampler.py` (launchd, 60s interval) — samples screen state when activity monitor is enabled. Marker-gated: reads `${VAULT_PATH}/_shared/forge-active` each tick and exits early when no Forge session is active. Aligns with the principle "Forge should not behave as if it monitors when not running."
- **Scripts:** `weather.sh`, `wellness-reset.sh`, `wellness-status.sh`, `wellness-stale-clear-guard.sh`, `install-monitor.sh` + `uninstall-monitor.sh`, `notify.sh`
- **Runtime state:** preferences (tracked) and runtime/log/cache files (gitignored) under the consented `_shared` subpath (default `wellness-coach/`); flat `_shared` remains read-only for legacy installations until migration.

Petra uses wellness state for break-aware work planning (steer away from deep work near interruptions) and end-of-day wrap-up (quiet time via timestamp reset).

## Knowledge Base Integration (optional)

Projects can optionally reference an external knowledge base repo in their vault INDEX.md (`## Knowledge Base` section). When present, Forge:

- Pulls latest and scans filenames at session start for topic awareness
- Pulls before reading content during work (teammates may have pushed)
- Consults relevant decisions/specs before proposing architecture approaches
- Offers to contribute decisions and specs back, following the KB's git flow

This is project-specific — only affects projects that declare a KB. No impact on projects without one.

## Model capability catalog

Core owns catalog persistence/path resolution, normalized model identity, evidence, neutral tiers, and deterministic resolution. Runtime adapters only acquire runtime data and dispatch bindings; no adapter ranking logic is shared with core. See `core/references/model-catalog.md`.

Wellness storage is resolved by the shared `wellness_location.py` helper in both adapters. Before explicit consent, no new wellness storage is created. Missing locator preserves read-only flat `_shared` legacy files; malformed locators or escaping subpaths fail closed. Migration copies flat data while old CLI/sampler writers are stopped, disables setup in the copied preferences, and publishes the locator last; runtime, cache and logs stay gitignored in the vault. Screen-state binary and LaunchAgent plist remain OS artifacts outside the vault.
