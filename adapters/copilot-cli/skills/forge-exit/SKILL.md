---
name: forge-exit
description: Use when ending a Forge session. Invoke with /forge-exit or when the user says "exit Forge", "done for today", or similar.
---

# Forge Exit

Cleanly wraps up a Forge session with a final checkpoint and session summary.

**Announce:** "**[Keeper]** Exiting Forge — writing final checkpoint."

## Scope and time box

Exit is a short, bounded wrap. Its scope is exactly Steps 0–3 below: wellness reset, final checkpoint, safe-subset vault sync, summary, optional Friday weekly-wrap ask, deactivate. Nothing else belongs in an exit.

- **Time box: 10 minutes** from the announce line. Note the start time (from the injected `[Current local time: ...]`, never a guess).
- **Hard stop:** at the time box, or after Step 3, stop. Do not start historical housekeeping (old tasks, friction-log, decisions curation, BACKLOG grooming, vault hygiene, audits), even when it looks adjacent or useful.
- **Anything not done** is recorded as deferred in the handoff (Step 1) and shown in the summary. Never imply completion for work that was skipped or cut off.
- If the user explicitly asks for extra cleanup during exit, do it only after Step 3 as a separate task, not as part of the exit.

## Steps

### 0. Credit the break (wellness)

`/forge-exit` IS the user stepping away from work — treat it as an explicit "break taken" signal. If wellness-coach is installed, run:

```bash
WELLNESS_RESET="${COPILOT_HOME:-$HOME/.copilot}/skills/wellness-coach/scripts/wellness-reset.sh"
[ -x "$WELLNESS_RESET" ] && "$WELLNESS_RESET" --full-reset
```

This resets all timer state (`last_break_timestamp`, `last_micro_break_timestamp`, `last_reminder_timestamp`, `strike_cleared_at`) to now, clears any active strike, and appends a `real` break to history.

**Why this MUST run first:** if the wellness coach is already on strike when `/forge-exit` fires, the subsequent Edit/Write tool calls (final checkpoint, marker deactivation) would be blocked. The wellness-coach scripts directory is exempt from strike (see wellness-coach SKILL.md "Strike Conversation" — Bash invocations under `$COPILOT_DIR/skills/wellness-coach/scripts/` are always reachable), so this call always succeeds — clearing the strike before any other step needs to fire.

If wellness-coach isn't installed, the conditional skips silently — proceed to Step 1.

### 1. Final Checkpoint

Execute the full forge-checkpoint process (gather state, have Keeper write and verify checkpoint and decisions). If Keeper cannot complete it, report the failure and do not present a saved-checkpoint confirmation.

The checkpoint MUST include an `## Exit handoff: incomplete` section (omit it only when nothing is deferred). List, one line each:
- **Deferred sync:** vault changes not committed because they were not touched this session (summarize by path group or count, e.g. "12 older files under tasks/").
- **Deferred cleanup:** anything skipped or cut off by the time box or hard stop.
- **Unverified:** anything Keeper could not verify.

Write what is known and stop; do not investigate old drift to fill the section. This keeps enough state for a later follow-up without reopening a full historical review.

### 1b. Safe-subset vault sync

Commit only files this session touched: the checkpoint, tasks, and decisions Keeper wrote or edited this session (known from the session's own writes, not from scanning drift).

- Have Keeper stage those exact paths (`git -C <vault repo> add -- <paths>`), commit, and push. Resolve the correct repo (outer vault vs nested private repo) per path; never mix PRO and PERSO material.
- Do NOT run `forge-context.sh vault-sync --commit` or `git add -A`/`git add .` at exit: they sweep in unrelated historical drift.
- If a path's scope is unclear, leave it out and list it under **Deferred sync** instead.
- If the commit or push fails, report it, list the paths as deferred, and continue to Step 2. Do not retry in a loop.
- Because the handoff section lives in the checkpoint, write it before this step so it is included in the commit.

### 2. Session Summary

Display a compact summary of what happened this session:

```
--- Forge | {PROJECT} — Session Summary ---
Duration: {approximate}
Branch(es): {branches touched}

Completed:
- {item 1}
- {item 2}

Decisions logged:
- {decision 1} (or "none")

Friction events:
- {event 1} (or "none")

Open items:
- {item 1}
- {item 2}

Incomplete / deferred (from the checkpoint handoff; "none" only if verified):
- {deferred sync, deferred cleanup, unverified items}

Next session starts with:
- {first next step}
---
```

### 2b. Tomorrow Preview

After the session summary, surface a forward-looking view of tomorrow so the user knows what they're walking into when they next open Forge. Pulls two things:

- **Calendar (if `calendar_enabled: true` in `wellness-preferences.json` and `CALENDAR_PROVIDER=gws` in `forge.conf`):** invoke skill `google-workspace:gws-calendar` for tomorrow's events. List by time. Skip events where `responseStatus: "declined"`. Identify the **first focus block** (a contiguous gap of ≥ 90 min with no meetings, between `working_hours_start` if known and the first meeting). If the provider is unset or unsupported, do not invoke Google; report "Calendar not configured" or "Calendar provider unsupported" instead.
- **M365:** Petra loads `${COPILOT_HOME:-$HOME/.copilot}/skills/forge/references/calendar-m365.md` and checks its local confirmation setting in the active runtime's `forge.conf`, not the project checkpoint. If the protocol's setup, consent, and opt-in gates pass, invoke `forge_calendar_preview` once with `{"preview":"tomorrow"}` while the marker is active, before deactivation. Only the extension presents tomorrow's advisory calendar block. Petra reports generic status and carry-forward; no event list, estimated free block, cache read, fallback, or automatic retry. A stop or abrupt CLI exit is not permission to start or restart preview.
- **Carry-forward** from this session's "Next session starts with" line and any open tasks marked `next:` in current-checkpoint.

Same honesty rule as the `/forge` entry: never fill with false comfort. If the calendar check is skipped or fails, REPORT THE GAP — don't claim "no meetings tomorrow" without verification.

```
--- Tomorrow ({tomorrow's date}) ---
Calendar:
- 09:00–09:30 Standup
- 11:00–12:00 Sprint planning
- 14:30–15:30 1:1 with {Name}
First focus block: 09:30–11:00 (1h30)

Carry forward:
- {first next step from this session}
- {any open task marked next}
---
```

This event list and focus-block example applies only to GWS. For M365, keep
the calendar section to a generic status (such as *"Preview generated"* or
*"Calendar unavailable"*), followed by carry-forward. Only the native block
can say *"No events known; coverage unverified."*

**Agency guardrail — keep it a neutral readout.** The Tomorrow Preview surfaces facts and stops there: the calendar, the first focus block, the carry-forward. Do NOT annotate it with commentary about *how or when the user should spend their time* — no "tomorrow is a PRO day, pick this up outside work hours", no telling them which project/env deserves their attention, no work/life boundary narration. What the user does with their hours is their own responsibility; Forge maximizes agency, it doesn't police it. See Petra's "Agency over the user's time" voice rule.

**This does NOT mute wellness.** Advocating for breaks and sustainable pacing — and flagging long uninterrupted stretches of work (e.g. "that's a 3h focus block with no break in it") — is a core Forge value and stays. The line is: wellness/workload-health guidance is welcome; prescribing *which work* the user should do *when* is not. Flagging a long stretch = good; assigning that stretch to a project = not Forge's call.

### 2c. EOW weekly-wrap check (Friday only) — HARD STOP

Before proceeding to Step 3 (Deactivate), check both gates:

```bash
"${COPILOT_HOME:-$HOME/.copilot}/scripts/forge-context.sh" weekly-wrap-due    # must return "due"
date +%u                                              # must match EOW_DAY in $COPILOT_DIR/forge.conf (default 5 = Friday)
```

If both gates pass, you **MUST** ask the user before continuing:

> *"It's {weekday} and the weekly wrap is due — want to run `/forge-weekly` before exiting? (yes / skip and exit)"*

**This is a hard stop. Do NOT proceed to Step 3 until the user has answered the wrap question.** Common failure mode to actively avoid: the user signaled "let's wrap up" / "done for today" — it's tempting to interpret that as authorization to skip the question and exit cleanly, then mention the wrap as a post-deactivation footnote. **Don't.** The user said "wrap" — they may not know the weekly-wrap ceremony is due. Asking is the ceremony's only chance to fire; once Step 3 tears down the marker, re-opening for ceremony is friction the user is unlikely to accept.

Answer handling:
- **yes / run / let's do it** → invoke `/forge-weekly` first, let it complete, then return to Step 3.
- **skip / no / just exit / nah** → proceed to Step 3 cleanly. No post-deactivation footnote needed.
- **anything else** (user changes subject, reaffirms "let's wrap" without explicitly answering) → treat as skip, proceed to Step 3.

Other weekdays, or when `weekly-wrap-due` returns `not-due`: skip this step silently, no need to announce.

Distinct from Step 0's wellness reset (always runs regardless of day). The rule here is "ASK is mandatory; RUN is optional" — invite-don't-auto-run still holds, but the ASK is not the auto-run.

### 2d. Resolve a parked excursion (if any)

Before deactivating, check whether an excursion is still parked:

```bash
jq -r '.parked.project // empty' "${VAULT_PATH}/_shared/forge-active" 2>/dev/null
```

If it returns a project name, the session hopped away from it and never returned. **Do NOT silently tear down.** The final checkpoint (Step 1) already covered the *current* (excursion) project. Surface the parked one and ask:

> *"{parked-project} is still parked ({reason}) — resume and close it out, or drop it?"*

- **resume / close it out** → run `"${COPILOT_HOME:-$HOME/.copilot}/scripts/forge-context.sh" resume`, scoped-load the restored project (read its `current-checkpoint.md` + `git -C <path> status`), have Keeper write and verify its final checkpoint, then proceed to Step 3.
- **drop / leave it** → proceed to Step 3. The parked project's return-ticket checkpoint (written at park time) already records where it stood; nothing is lost.

This is the concrete form of the channel-me-back guarantee: an excursion can never quietly become the abandoned main thread.

### 3. Deactivate

- Clear the forge-active marker: use the **Edit** tool to replace the project name in `${VAULT_PATH}/_shared/forge-active` with a single newline (the file already exists from the `/forge` entry, so Edit is the right tool — Write would require a prior Read in this session). Do NOT use `rm` — it's denied by the global `Bash(rm:*)` rule. The empty-marker convention is recognized by `forge-context.sh` and `forge-compaction.sh` as "Forge deactivated" (same effect as deletion, no permission friction). Resolve `VAULT_PATH` from `${COPILOT_HOME:-$HOME/.copilot}/forge.conf`.
- Stop using `[Forge | {PROJECT}]` prefix
- Stop proactive Keeper/Refiner behavior
- Session returns to normal mode

## Notes

- If the user just closes the terminal without `/forge-exit`, the proactive Keeper should have already written mid-session checkpoints. The exit is a clean wrap-up, not the only checkpoint.
- If no work was done (e.g., user entered Forge then immediately exits), skip the summary and just confirm exit.
- The EOW weekly-wrap check lives in Step 2c (numbered step, hard stop). Don't re-do it here as an advisory note.
