# Forge

Session orchestration layer for AI-assisted development. One conversation, one
orchestrator, all your projects in one vault — available through Claude Code or
GitHub Copilot CLI.

---

## Why Forge

Most multi-agent setups quietly turn the human into a router. You open parallel windows because it feels like leverage, but each is another tab to read, another thread to merge, another context to hold. The agents work in parallel; you don't. You sequence yourself across them, paying a context-switch tax on every glance.

Forge inverts that. **One conversation, one orchestrator (Petra), who dispatches subagents internally and reports back.** You state intent, review results, make decisions. Routing, dispatch, context-sharing, and reconciliation happen behind the scenes.

It's not faster than N parallel windows. It's quieter.

Focus doesn't mean tunnel vision either — Forge holds all your projects in one vault. When a side-thought strikes mid-task, you log it in seconds and keep going. You don't lose the spark to the discipline of staying focused, and you don't break focus to chase the spark.

[I've written an article about my journey from starting to use AI agents to building and using the forge, and what I've learnt from this.](https://www.linkedin.com/pulse/what-i-learned-integrating-ai-agents-my-daily-work-shiva-bernhard-yynmf/)

---

## What a day looks like

**Morning** — `/forge` in any supported runtime window. Petra wakes the anvil:
loads the active project's vault, reconciles your open + reviewed PRs against
GitHub, surfaces calendar interruptions for the day, flags merged review docs
ripe for cleanup. Cold-start after a long gap gets a special banner
(*"Forge was idle for 14h — re-read the checkpoint, don't trust it implicitly"*).

**During work** — you talk to one Petra. She delegates internally: **Keeper** logs decisions and checkpoints, **Refiner** catches corrections as friction events that compound into permanent fixes, **Reviewer** (or a parallel team of 3-5 reviewers) reviews PRs, **Architect** designs, **Builder** implements. Roles show up as `[Role]` tags so you see who's speaking.

**Stray ideas** — when a side-thought lands mid-task (*"oh, project X needs Y"*, *"we should look at Z later"*), you just dump it to Petra: *"log this for later: ..."*. She drops it in the brain-dump or files a quick task stub in the right project — without breaking your current thread. If you're not in a Forge session at all, there's an Obsidian hotkey for the same thing — drafts accumulate until the weekly wrap triages them.

**Project switching** — your vault holds all your projects. `/forge` in a new project's directory switches the active marker; the previous project's state stays intact, ready when you come back. Cross-project synthesis happens at the weekly wrap, not by accident.

**Wellness (optional)** — the wellness coach (you name them during onboarding) tracks your work time independently. Three personas, **calendar-aware** (won't strike during a meeting), **Pattern A-aware** (fires on assistant turn-end too, not just tool calls), **gated on Forge-active state** (zero monitoring when Forge isn't running). When a strike does fire, addressing the coach by name lifts it: e.g. *"&lt;your-coach&gt;, lift the strike, I'm on lunch."*

**Exit (daily)** — `/forge-exit` writes the final checkpoint, deactivates the marker, resets wellness. Hooks stop firing into a dead session. Saying *"calling it"* / *"done for today"* triggers the same offer in prose.

**Exit (weekly)** — `/forge-weekly` on Fridays. The Quartermaster persona harvests the week's friction into structured patterns, triages the captured drafts from the week into proper tasks, runs the cross-project retro, logs the week. Then `/forge-exit` as normal.

---

## Install

```bash
git clone git@github.com:shining-cat/forge.git
cd forge
```

Choose the runtime adapter explicitly:

```bash
./install.sh --runtime claude    # Claude Code
./install.sh --runtime copilot   # GitHub Copilot CLI
```

The default `./install.sh` remains Claude Code for compatibility. Both
adapters require `jq`, `git`, and `python3`; Claude additionally uses the
[superpowers](https://github.com/obra/superpowers-marketplace) plugin.
Full install, customization, rollback, and runtime differences are documented
in [docs/SETUP.md](docs/SETUP.md).

### Experimental M365 calendar bridge (Copilot CLI)

The default install does not add the bridge. After the Forge lifecycle
integration ships, explicitly opt in from an updated tooling checkout with
`./install.sh --runtime copilot --with-m365-calendar-extension` (preview with
`--dry-run` first). The flag installs the extension and allows selected Work IQ
fields in native local history. It does not configure M365, grant calendar
consent, enable experimental extensions, or change permissions.

OpenTelemetry content capture is off by default. Check for overrides during
setup, not at every Forge launch.
[Managed-account rollout rules](docs/SETUP.md#experimental-m365-calendar-awareness-copilot-cli)
allow ordinary session sync and Copilot client telemetry to stay at their
existing settings only on an opted-in organization-managed account where
policy permits. Native local history may retain selected fields unencrypted,
with no automatic deletion guarantee. Merely loading the extension does not
fetch calendar data.

---

## Learn more

- **[docs/SETUP.md](docs/SETUP.md)** — install, customization, upgrades, rollback, first session, maintainer mode, extending, contributing
- **[adapters/claude-code/README.md](adapters/claude-code/README.md)** — Claude Code adapter surfaces, installation, and runtime behavior
- **[adapters/copilot-cli/README.md](adapters/copilot-cli/README.md)** — GitHub Copilot CLI adapter surfaces, installation, and runtime behavior
- **[docs/COMMANDS.md](docs/COMMANDS.md)** — slash-command reference + conversational triggers (most you'll never type by hand; Petra surfaces them)
- **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** — components, where things live, vault structure, friction framework, wellness coach internals
- **[docs/ROLES.md](docs/ROLES.md)** — per-role specifications (Petra, Keeper, Refiner, Reviewer, Architect, Builder, Debugger, Release Manager, Toolsmith)
- **[docs/PROJECT-STRUCTURE.md](docs/PROJECT-STRUCTURE.md)** — vault project layout (INDEX vs checkpoint, on-demand folders, template inventory, single-doc task workflow)
- **[docs/DRAFT-TASKS.md](docs/DRAFT-TASKS.md)** — quick-capture lifecycle: 5-second Obsidian capture → weekly triage → on-demand refinement with Petra
- **[core/references/script-replacement-patterns.md](core/references/script-replacement-patterns.md)** — 5 patterns for converting recurrent friction into script-enforced mitigations
- **[core/references/friction-classifier.md](core/references/friction-classifier.md)** — decision tree for routing friction shape → pattern slug

## License

[GPL-3.0](LICENSE)

### Capability-based model selection

Forge uses a vendor-neutral runtime capability catalog. The catalog is runtime-first, fail-closed when stale or invalid, and resolves exact neutral tiers without cost or mandatory probes. Claude installs it at `~/.claude/scripts/forge_capability/`; core owns the catalog at `${VAULT_PATH}/_shared/model-catalog/catalog.json` (with read-only fallback to the legacy snapshot path).
