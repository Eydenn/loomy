<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/loomy-dark.svg">
  <img alt="Loomy" src="docs/assets/loomy-light.svg" width="340">
</picture>

**Your AI development team, orchestrated: Claude Code and Codex working together on your projects.**
Loomy frames each project, then a lead agent on the best model routes every request to the role and the model that do it reliably for the least cost, with cross reviews between the two model families, official skills, durable state and optional private results shared across sessions and tools, and the whole dispatch live in your terminal.

![version](https://img.shields.io/badge/version-0.17.11-7F77DD?style=for-the-badge)
![status](https://img.shields.io/badge/status-pre--release-BA7517?style=for-the-badge)
![bash](https://img.shields.io/badge/bash-3.2%2B-1D9E75?style=for-the-badge&logo=gnubash&logoColor=white)
![Claude Code](https://img.shields.io/badge/Claude_Code-%E2%89%A5_2.1.280-D85A30?style=for-the-badge)
![Codex](https://img.shields.io/badge/Codex_CLI-%E2%89%A5_0.155-185FA5?style=for-the-badge)

🇬🇧 English · [🇫🇷 Français](README.fr.md)

</div>

> [!NOTE]
> **Pre-release.** Loomy stays at 0.x until the whole flow has been validated in real conditions. The stable release comes after a release-candidate phase validated by testers.

---

<p align="center"><img src="docs/assets/loomy-watch-tree.svg" alt="loomy agent tree: roles, tools, models and efforts" width="100%"></p>
<p align="center"><sub>Agent tree (key t): each role with the tool, model and effort that really ran</sub></p>

<details>
<summary><b>Live view (list): running agents first, then the session recap</b></summary>

<p align="center"><img src="docs/assets/loomy-watch-live.svg" alt="loomy watch live view: running agents first and the session recap" width="100%"></p>
<p align="center"><sub>Live view: running agents first, grouped by request or by model ([v]), the session recap below</sub></p>

</details>

## ✨ Why Loomy

| | |
|---|---|
| 🎯&nbsp;**Quality** | The best reasoning plans, decides and reviews; every change can be cross-reviewed by the other model family; the project's characteristics (accounts, payments, sensitive data…) set the checks the agents must do. |
| 💰&nbsp;**Cost** | Each piece of work goes to the cheapest role that does it reliably (GPT-6-Luna for bounded tasks, Sonnet 5.5 or GPT-6.2 Sol for everyday work, Opus 5.5 for architecture and security). Tokens, cost and subscription quotas are measured; work moves to the other tool before a quota runs out. |
| 🧠&nbsp;**Continuity** | Work state, durable documentation and one commit per finished request keep the thread across sessions, compactions and tools. Optional private results add local task/result continuity; authored continuity documents can travel through the private backup. |
| 🧩&nbsp;**Method** | A project type and its key characteristics set up the structure, the roles and the official skills (Anthropic and OpenAI) the agents need, added as the project evolves. |
| 👀&nbsp;**Visibility** | The lead agent on the left, the dispatch on the right: phases, delegations, agent tree and costs live, in the terminal or beside the desktop app. |

---

## ⚡ Quick start

**1. Install Loomy** (once; npm, bun or script: see "Installation")

```bash
brew install eydenn/tap/loomy
```

**2. Check your machine** (once)

```bash
loomy doctor --fix --live
```

**3. Create the project and answer the questionnaire**, from any folder

```bash
loomy init
```

`loomy init` offers to create a folder named after the project (name editable), to use the current folder, or another location. `loomy init my-project` creates the folder directly. First interactive use also asks separately about **task labels** and **private task/results**, both with **Yes** as the proposed answer; nothing is enabled without your answers. See the privacy choices below. At the end, it offers to open the lead agent session.

**4. Reopen the lead agent session** later, from the project folder

```bash
loomy start
```

**5. Follow live**: `loomy start` already opens live tracking beside the session; `loomy watch` reopens it anywhere.

Watch keeps running after a collector/reducer error and shows a footer warning. `loomy doctor` reports recent content-free errors from the private bounded `.loomy/logs/watch-errors.log`, source-directory symlinks that disable tracking, and oversized journals/checkpoints. `LOOMY_JOURNAL=0` also disables error-log writes. Codex quota source discovery is cached for 15 seconds; initial source inventory is explicitly shown while it catches up.

> [!TIP]
> From then on, just type **`loomy`** in the project folder: it shows where the project stands, what is expected from you, and offers to open or resume the session, follow live, or see the status.

---

## ✅ Prerequisites

| | 🟢 Minimum | ⭐ Ideal |
|---|---|---|
| **System** | macOS, bash ≥ 3.2 (the macOS one works), `git` ≥ 2.15 (2.44 or newer recommended); Linux: tested automatically (CI), not yet validated in real use | + `gh` logged in |
| **AI** | **one** CLI: Claude Code ≥ 2.1.280 **or** Codex ≥ 0.155, logged in | **both**, installed in the terminal and detected by `loomy doctor`: hybrid mode |
| **Models** | those of your tool | all answer `loomy doctor --live` |
| **Comfort** | none (built-in questionnaire, no dependency) | clipboard, to copy the start prompt |

**Install Claude Code and Codex in the terminal.** `loomy doctor` shows what it detects and prints these commands for a missing CLI; `loomy doctor --fix` offers to run them for you.

**Claude Code** (official installer)

```bash
curl -fsSL https://claude.ai/install.sh | bash
```

or with Homebrew

```bash
brew install --cask claude-code
```

**Codex** (official installer)

```bash
curl -fsSL https://chatgpt.com/codex/install.sh | sh
```

or with Homebrew

```bash
brew install --cask codex
```

Then run `claude`, then `codex`, once each to log in (Claude Pro, Max, Team plan or Console account; ChatGPT account for Codex), and check with `loomy doctor --live`.

> [!IMPORTANT]
> - **Codex shipped with the ChatGPT and Codex apps.** `loomy doctor --fix` makes it available as `codex` through a small script in `~/.local/bin`. A symbolic link would not work: the CLI looks for its helper programs next to the path it was called through.
> - **Claude Code too old.** Earlier versions refuse `claude-opus-5-5`. The diagnosis offers `claude update`.
> - **Sandboxed session.** If the Claude Code lead agent runs in a sandbox, allow `loomy-delegate-codex.sh` to run outside that sandbox when it asks.

---

## 📦 Installation

Every method installs the same `loomy` command; none needs a GitHub account.

🍺 **Homebrew** (recommended on macOS)

```bash
brew install eydenn/tap/loomy
```

📦 **npm**

```bash
npm install -g github:Eydenn/loomy
```

🥟 **bun**

```bash
bun add -g github:Eydenn/loomy
```

🐚 **Shell script**

```bash
git clone https://github.com/Eydenn/loomy.git ~/Tools/loomy && ~/Tools/loomy/install.sh
```

**Update**, whatever the method:

```bash
loomy update
```

Several installs on the same machine (for example Homebrew and npm)? To see which one is used and how to remove the others:

```bash
loomy version --all
```

> [!TIP]
> `loomy update` detects how Loomy was installed and runs the right command: `brew upgrade`, or the latest release for npm and bun. For npm, the update goes into the same folder as the original install, even if you switched Node versions (nvm) since. With Homebrew, `brew tap eydenn/tap` once lets you type `brew install loomy` and `brew upgrade loomy`.

---

## 🧭 How it works

```mermaid
flowchart LR
  A["🩺 Check<br/>loomy doctor"]:::check --> B["📝 Questionnaire<br/>loomy init"]:::step
  B --> C["🧭 Routing<br/>loomy route"]:::route
  C --> D["🎯 Lead agent<br/>routes every request"]:::lead
  D --> E["🧠 Memory · 🧩 Skills<br/>receipts, optional results, methods"]:::step
  E --> F["📈 Tracking<br/>loomy watch"]:::check
  classDef step fill:#F1EFE8,stroke:#888780,color:#2C2C2A
  classDef check fill:#E1F5EE,stroke:#1D9E75,color:#085041
  classDef route fill:#FAEEDA,stroke:#BA7517,color:#633806
  classDef lead fill:#EEEDFE,stroke:#534AB7,color:#26215C
```

1. **Check.** Verifies CLI versions, finds Codex even when it is bundled inside the ChatGPT app, checks model availability, and offers fixes.
2. **Questionnaire.** Ten questions grouped by theme, each showing the consequence of every option. One **project type** (web app / SaaS, showcase site, API, **data & analysis**, AI app, mobile, desktop, CLI, email templates, or **custom**) pre-fills the rest. Then the **key characteristics**, several at once and pre-checked by type: user accounts, payments, personal data, large data volumes, external feeds, public API, AI in the product, real time, production infra, multi-tenant; they set the risk and the checks given to the agents. The details follow from the type (for data: sources, volume, deliverables), then the stage and the **AI team**: one recommended line from the tools detected, or Customise (mode, lead tool, profile, delegation format). A recap shows **what Loomy will configure** and **recommendations** (effort, profile, models) that are indicative only. The first time, an eleventh question asks for your Claude and ChatGPT subscriptions. ← goes back to the previous question; in a text field, Tab turns the suggestion into editable text (project name, repository name…).
3. **Routing and skills.** Turns the brief and the installed tools into a role → model → effort matrix, with automatic fallback when a CLI is missing, and installs the official skills the project needs.
4. **Lead agent.** The main session follows `START.md`:

   <kbd>Discover</kbd> → <kbd>Interview</kbd> → <kbd>Propose</kbd> → <kbd>✋ Approve</kbd> → <kbd>Build</kbd> → <kbd>Verify</kbd> → <kbd>Document</kbd> → <kbd>Commit</kbd> → <kbd>Retire</kbd>

   It delegates the work to dedicated roles and never moves on without your approval.
5. **Day to day.** Every request, your feedback included, goes through the lead agent: the cheapest capable role does it, the other model family reviews it, the durable documentation is updated and the work committed.
6. **Memory and tracking.** Delegation facts are recorded in the journal and memory receipts. If you enable private results, full tasks/results stay in a separate bounded local store and their summaries can be given back in a new Claude Code or Codex session. Work state and authored documentation preserve the project’s decisions. You follow it all live.

---

## 🚀 Moving your project forward

Once `loomy init` is done, everything goes through the **lead agent**: a Claude Code or Codex session on the best model, which follows `START.md` and then the project rules. It delegates to the dedicated roles.

### 1. Open or resume its session

The simplest: **`loomy`** in the project folder, then "Open or resume the lead agent session".

| Where | How |
|---|---|
| 🖥️&nbsp;**Terminal,&nbsp;with&nbsp;Loomy** | `loomy start`: a menu to **resume** this folder's last session (with its history) or open a **new** one with the prompt that fits the project phase. `--resume` and `--new` go straight there. |
| ⌨️&nbsp;**Terminal,&nbsp;by&nbsp;hand** | Claude Code: `claude --continue` to resume; Codex: `codex resume --last`. For a new session, `loomy start --print` shows the exact command (model and effort) and copies the prompt. |
| 🪟&nbsp;**Desktop&nbsp;apps** | `loomy start --app` and `o` in watch reopen the latest project session: an existing Codex thread, or `claude --desktop --resume` with Claude Code ≥ 2.1.285. A Claude session busy in a terminal is refused: use `/desktop` there or end it. Without a compatible session, a new conversation opens with the prompt prefilled, never sent. Tracking can open a Terminal window alongside. |

> [!NOTE]
> Sessions stay on the machine where they were opened. On another machine, `loomy start` opens a new session: the lead agent rereads `START.md`, the brief and the recorded phase, and picks up where the project is.
>
> In an app, allow the lead agent to run the `.loomy/scripts/` scripts: that is how it delegates to the other tool and records phases.

**Resuming is automatic.**
- **Claude Code:** every time a session opens in the project (terminal, app, `claude` typed by hand), a hook installed by `loomy init` hands it the context: phase, what you need to do, latest delegations. It starts by telling you where the project stands. When the session closes, it is noted; in private repository mode, the AI files are backed up.
- **Codex:** the same mechanism, through `.codex/hooks.json`. The first time it runs in the project, Codex asks you to trust the folder, then to approve the Loomy hooks: accept both, that is what turns on automatic resuming. Until then, `AGENTS.md` and the `loomy start` prompt ask it to read the context itself (`.loomy/scripts/loomy-context.sh`).
- **Tracking:** `loomy watch` and `loomy` show whether the lead agent session is open, and since when.

### 2. Follow the phases, and know when it is your turn

`loomy watch`, in a second terminal, shows the current phase, **what the agent is doing** and **what you need to do**.

| Phase | The lead agent… | Your turn |
|---|---|---|
| 1&nbsp;·&nbsp;Brief | waits to be started | `loomy start` |
| 2&nbsp;·&nbsp;Discovery | reads the brief and explores the folder | nothing, keep its session open |
| 3&nbsp;·&nbsp;Interview | asks the missing questions | answer in its session |
| 4&nbsp;·&nbsp;Proposal | presents stack, structure and plan | read, question |
| 5&nbsp;·&nbsp;Approval | waits for your go-ahead | **approve** or ask for changes |
| 6&nbsp;·&nbsp;Build | sets up the project and delegates | follow the delegations |
| 7&nbsp;·&nbsp;Verification | tests, cross review, security | look at the findings |
| 8&nbsp;·&nbsp;Documentation | writes PROJECT.md, ARCHITECTURE.md, `.loomy/docs/` | reread |
| 9&nbsp;·&nbsp;Commit | initial commit, if allowed | check the commit |
| 10&nbsp;·&nbsp;Wrap-up | archives or deletes START.md | nothing |

### 3. Then: day-to-day development

After the bootstrap, `START.md` is gone and the lead agent follows `AGENTS.md` and `CLAUDE.md`.

- **`loomy task "…"`**: a named task (a feature, a bug, a refactor).
  - Its phases are plan → approval → build → verification → commit, followed in `loomy watch` with duration, delegations and cost.
  - The lead agent keeps the plan and a progress checklist in `.loomy/tasks/<n>-<name>.md`, so a long task can be resumed with `loomy task --resume`.
  - `.loomy/TASKS.md` lists every task, and `loomy task` alone shows the list.
- **`loomy review`**: an on-demand cross review of the current branch, or of the uncommitted changes. In hybrid mode it is done by the other model family, read-only, and saved in `.loomy/reviews/`.
- **`loomy report`**: the project's figures (bootstrap, tasks, delegations by role and model, tokens, cost).
  - `--md` writes it as Markdown in `docs/reports/`, to keep in the repository.
  - `--all` compares every Loomy project on the machine.
- **`loomy models`**: validated current model chains and new candidates to evaluate. Suggest candidates on GitHub (`--issue`, one issue per model). `--thrifty` is retired; the Thrifty budget profile still lowers effort. A candidate needs catalog validation before routing.

`loomy start` still opens a free session.

> [!TIP]
> **Recommendations.** One clear request per session, with the expected result. Ask for a proposal before any large change. Review each diff before committing. On sensitive topics (authentication, payments, personal data), explicitly ask for a review by the security role.

### Kept up to date by itself

- **At launch.** `loomy`, `loomy start`, `loomy init`, `loomy task`, `loomy audit` and `loomy review` check the following, without slowing anything down (remote versions are cached once a day):
  - is there a newer Loomy?
  - is Claude Code or Codex too old for the routed models, or does it not start?
- **One question.** If something is needed, one question, then everything is done in one go and the command goes on. Loomy restarts itself after updating.
- **The model catalog** is updated silently.
- **Older projects** get the relays of new commands automatically.
- **Turning it off:** `loomy config set auto_update no`.

**Repair that insists.** `loomy doctor --fix` (and the question at launch) bring Claude Code and Codex to a working version, whatever the install method (official installer, npm, Homebrew, desktop app). Steps are tried in order, each one checked before going on:
1. update in place, with the install's own method;
2. reinstall with that method;
3. removal of an older copy that hides a recent one in the PATH (the classic "the update changed nothing");
4. clean reinstall: every removable copy, then the official installer.

Settings, logins and conversations (`~/.claude`, `~/.codex`) are never touched. Each step is logged in `~/.config/loomy/logs/repair-<tool>.log`. `loomy doctor` lists every copy found in the PATH, with its method and version.

**Hook registration and going back.** Loomy registers its hooks in `.claude/settings.json` and `.codex/hooks.json`, and automatic repair and `loomy hooks repair` act only for the providers the project uses (`loomy init` and `loomy init --update` write both). Your own hooks, status line and permissions are kept.
- `loomy hooks status` shows, for each provider and event, whether anything needs doing (read-only);
- `loomy hooks repair` fills in missing registrations; `loomy hooks repair --shell` restores the recognized shell registrations.

Before going back to an older Loomy, while this version is still installed:
1. `loomy hooks status`;
2. `loomy hooks repair --shell`;
3. `loomy hooks status` again: no registration other than shell and custom ones should remain (a provider the project does not use may still show `missing`). Fix by hand any conflicting event it lists, then repeat.

Only then install the older version. Repeating the upgrade and the repair never duplicates a registration. Native hook registration is not available in this release.

### 4. Update, resume or reset

| Need | Command |
|---|---|
| Update&nbsp;Loomy | `loomy update`: every project benefits right away (its scripts are relays to the installed Loomy); `loomy init --update` is only for new document templates, and once for pre-0.3 projects (keeps brief, phase and journal) |
| Project&nbsp;already&nbsp;initialized | `loomy init` offers: resume, update, redo the questionnaire, reset |
| Redo&nbsp;the&nbsp;questionnaire | `loomy brief` |
| Restart&nbsp;the&nbsp;bootstrap | `loomy init --reset`: START.md copied again, phase reset, questionnaire rerun with your previous answers |

---

## 🔒 Privacy: AI files and activity storage

### Where AI files live

The files that guide the agents (`AGENTS.md`, `CLAUDE.md`, `.claude/`, `.codex/`, `.loomy/`, `START.md`) are your working rules. GitHub sets visibility **per repository**, not per file: a public repository shows everything in it. The questionnaire asks where to keep them, with a default based on your repository. Whatever the mode, Loomy's history and work files (logs, memory, tasks, audits, reviews…) never go into the project repository.

The questionnaire also offers to **create the project's GitHub repository**, private or public, with a name taken from the project name that you confirm or edit. In separate private repository mode, the AI files repository name (`<repo>-ai`) is confirmed too, both together. An existing repository with a different name is flagged, with the rename command; Loomy never renames anything itself.

| Mode | For | What happens |
|---|---|---|
| **Versioned** | private repository *(default)* | the agents' rules and docs live in the repository: available everywhere, read by online agents (history and work files stay local) |
| **Local** | public repository, no backup | excluded through `.git/info/exclude` (invisible in the repository); lost if you change machines |
| **Separate private repository** | public repository *(recommended)* | excluded from the project and backed up in a private GitHub repository `<project>-ai` that tracks only these files |

See the mode and the backup state:

```bash
loomy privacy
```

Switch mode (one of the three):

```bash
loomy privacy versioned
```

```bash
loomy privacy local
```

```bash
loomy privacy private
```

Back up the AI files to the private repository (the lead agent also does it at the end of each step):

```bash
loomy privacy sync
```

On another machine, after cloning the project, get its AI files back:

```bash
loomy privacy restore <your-account>/<project>-ai
```

> [!NOTE]
> Loomy only drives a `.loomy/ai.git` it created itself (recorded in `~/.config/loomy/companions`, outside the project): a clone can ship a look-alike with its own hooks. A companion made by an older Loomy, or copied from elsewhere, shows `Private history not verified · run loomy privacy adopt` in `loomy status` and `loomy doctor` and is not synced automatically; `loomy privacy adopt` checks its settings (no hooks, filters or commands), shows its remote URLs, asks you to confirm on a terminal and trusts it. A companion that changes afterwards (config, remote URL, an operation in progress, tracked by the project) is refused again until you re-run `adopt`; a local remote is accepted by `adopt` only as an absolute path to an existing folder you own, outside the project (relative, `./` and in-project paths are refused), and only after you confirm the URL.

> [!WARNING]
> A file already pushed to a public repository stays in its history. When you switch to local or private, `loomy privacy` lists the files still tracked and gives the command to stop tracking them without deleting them from your disk. `--remote <URL>` lets you use another host than GitHub for the private repository.

### Journal and task labels

**Since 0.17.8, new journal entries and rotation snapshots are structural by default:** IDs, roles, models, effort, lifecycle, timings, counters and costs. They omit prompts, task bodies, results and changed-file paths. Existing journals and archives are left untouched.

Task labels use a **separate local store**, `.loomy/logs/display-context-v1.jsonl`, with permission for each source: `explicit-user`, `explicit-lead`, `claude-description`, `codex-path-slug`, `codex-nickname`, `codex-role`. Claude uses the Agent/Task **description**, never its prompt; Codex uses the last agent-path component, nickname and role. Explicit labels come from your `privacy label` command or a bridge’s `--task-label` option.

Labels are sanitised and truncated at a whole grapheme: at most **96 graphemes / 384 UTF-8 bytes**, **40 ASCII characters per Codex component**, and **1 MiB** for the label store. If it fills, Loomy reports that the label was not saved. Local tree/list, diagram, status, session log, readable log and recap resolve an authorised label, then a known role’s mission (`Role: …`), otherwise unavailable context. Older journal text remains readable.

| Command | What it changes |
|---|---|
| `loomy privacy content [structural\|legacy-excerpts]` | Show the policy, or select structural journal writes / bounded compatibility excerpts |
| `loomy privacy labels [recommended\|off]` | Show label choices; enable all six recommended sources, or disable them |
| `loomy privacy labels set explicit-lead,claude-description` | Replace the source set with the selected sources |
| `loomy privacy label --id <id> "Short title"` | Label an identified agent explicitly; `--kind` and `--attempt` select another target kind or attempt |
| `loomy privacy results [on\|off]` | Show or change future full-task/result capture; existing results stay in place |

`legacy-excerpts` permits only the bounded compatibility fields `task`, `excerpt`, `why`, `nickname` and `cwd_relative`; it does not enable label sources or private results. Adding sources, enabling private results or widening content retention requires **your direct confirmation in a plain terminal** for this project and the displayed limits. Agents, hooks, bridges, managed terminals and piped answers cannot grant it through supported Loomy commands. An agent running as your OS user can still edit local files or change its launch environment; this guard is not OS isolation. Restricting or turning off remains possible non-interactively. With `LOOMY_JOURNAL_TASKS=0`, a launch stops (exit 76) while a running watch still records task text or cannot confirm its setting: close the watch and retry. This check covers the moment of the launch: a collector started afterwards (`loomy tree`, a status-line refresh, a watch opened later) can still read a restricted session’s transcripts. Worktrees sharing the project’s registered activity store share these choices; another clone does not inherit them through sync.

`LOOMY_JOURNAL=0` disables journal writes and native collection, not every Loomy artifact. `LOOMY_JOURNAL_TASKS=0` vetoes new automatic task/excerpt/label and full-task/result capture even with an existing grant. `loomy config set memory off` stops context injection; use `loomy privacy results off` to stop future result capture.

### First-use choices

The first interactive `loomy init` or `loomy watch` asks once per project:

- **Keep task labels? [Y/n]** — default **Yes**, with the six sources and label limits shown.
- **Also save private tasks/results? [Y/n]** — a separate default **Yes**, with the private-result limits shown.

Pressing Enter on each displayed question accepts its default. Choices are saved only after both answers complete. Declining is remembered; turning a choice off later never silently enables it again. An aborted screen or non-interactive use grants nothing and leaves the prompt pending; existing valid grants remain usable. Until you answer, the default is a structural journal with labels and private results off, and status shows `Task labels off · run loomy privacy labels recommended`.

After upgrading from **0.17.6**, open `loomy init` or `loomy watch` in your terminal to make these choices: `loomy update` alone does not grant them.

### Inspect stored copies

```bash
loomy privacy inventory
```

This read-only inventory reports known storage categories, file counts and sizes from metadata, without reading file bodies, copying, changing or deleting files. `--root DIR` selects a project, `--json` returns metadata as JSON, `--paths` includes escaped local paths, `--git-history` checks local Git index/history metadata, and `--host` adds known host and temporary locations. It does not contact remotes or scan provider conversations; incomplete coverage is reported, not an all-clear.

New labels, memory receipts and private results are excluded from the project repository, the private AI repository, sync, restore and automatic feedback context. Authored `STATE.md`, `DEAD-ENDS.md` and `HANDOFF.md` still serve their explicit continuity purpose in the private backup. Feedback builds its automatic context from approved environment/configuration facts and the last 15 structurally projected events, without copying the brief or raw journal; your written message remains part of the previewed issue.

**Remaining exposure in 0.17.8:** native checkpoints/backups/shards and usage cursors, execution/diagnostic/display temporary files, `loomy log --raw`, explicit `loomy report --md` exports and provider task arguments can still contain text or identifying paths. Provider conversations and explicitly requested task/review/audit documents keep their own retention. Changing policy or running inventory does not purge old files, Git history, remote clones or OS backups.

---

## 📈 Live tracking

Everything happens in the terminal, with no dependency. `loomy start` opens live tracking beside the session; `loomy watch` opens it anywhere, at any time.

| Command | What it does | Main options |
|---|---|---|
| `loomy status` | Snapshot: phases, delegations, costs, quotas, Git | — |
| `loomy watch` | Live agents (v request/model, o orchestrator, l log, t agents/diagram, q quit) | `N` |
| `loomy tree` | Agent tree: lead agent, advisor and roles live | — |
| `loomy start` | Session and live tracking side by side | `--no-watch` |
| `loomy log` | Readable log of phases, delegations and sessions | `--raw` `--since YYYY-MM-DD` `--csv` |

Each command in detail: [docs/COMMANDS.md](docs/COMMANDS.md).

**What is live.** Starts are polled every 250 ms; running timers tick every second:
- **delegations**, through bridges and native Claude or Codex agents, appear while running under **IN PROGRESS**, with the recorded model (updated from actual usage when available), effort, elapsed time and authorised label or role context; **SESSION** recaps only finished roles from the current lead session, with ✓ done, △ partial, ■ blocked and ✗ failed and ⊘ interrupted. Native Claude subagent usage is counted only once; native Codex usage and costs remain unknown unless separately measured. Each lead session is one group, headed by its surface, id and `live` or `stale`; a stale session with nothing running appears only in the recap (below the scroll line, the group heading repeats marked `recap`), and a delegation whose launcher is gone ends as ⊘ interrupted, never running;
- **grouping** by request or model switches with `v` and is saved in `watch_group` (`request` by default; `loomy config set watch_group model` changes it). New structural request events use IDs instead of prompt excerpts; older journals and explicitly enabled compatibility mode can still contain excerpts. ⚑ marks an explicit request and ⇢ a routing difference;
- **the orchestrator** opens with `o` in an available desktop app, falling back to a separate terminal window with session and tracking side by side;
- the **phase** changes when the lead agent records it (`START.md` asks it to at each step); it is last-recorded metadata, not automatically inferred progress;
- work the lead agent does itself is followed in its session; prompt and usage events inform the live view without exposing its full conversation.

The journal (`.loomy/logs/events.jsonl`) stays on your machine and is excluded from Git automatically. New entries are structural by default; authorised labels and private results are stored separately under the privacy choices above. Old entries are not rewritten.

A finished native agent turn is a lifecycle observation, not approval of its work. The lead still checks partial or blocked results and independent reviews before accepting an assignment or publishing a release. Subsequent turns must remain visible; elapsed time is not a completion percentage.

Native Codex tracking reads local rollout metadata and lifecycle events. It never calls a model and does not copy conversation text or tool arguments into the journal. Missing or unrecognized lifecycle evidence is not success. The collector discovers recent files on a bounded schedule, then tails them incrementally; its evidence and compatibility limits are documented in [ADR-0007](docs/adr/0007-native-codex-observability.md).

**One live collector per project (0.17.10).** Only one process per project, shared by all its worktrees, collects native Codex and Claude activity at a time: the first `loomy watch` (or a one-shot `loomy status`/`loomy tree`, for the length of that command). Every other view follows it: it reads the stored data, writes nothing and shows `Following another watch · q closes this view`; `q` closes only that view, and a follower takes over when the owner quits. A quitting owner finishes its current batch within a few seconds and then releases; the footer says so while it does. `loomy doctor` shows the owner (build, pid, boot, epoch) or that there is none. Older Loomy versions do not know this rule: **before upgrading or rolling back, close every open `loomy watch` with `q`**, switch, then reopen it; do not run an older and a newer watch on the same project, because nothing can stop an older build from collecting too. If a watch cannot finish saving, keep the new version and run `loomy doctor`.

### 💳 Claude and ChatGPT subscriptions

Loomy knows whether you pay per use (API) or by subscription, tool by tool:

| Plan | What Loomy shows |
|---|---|
| API | the real **cost** (Claude) or an estimate from tokens (Codex), per task and per month |
| Claude&nbsp;Pro&nbsp;·&nbsp;Max&nbsp;5x&nbsp;·&nbsp;Max&nbsp;20x&nbsp;·&nbsp;Team | the **share of your quota in use**: 5-hour and weekly windows, with their reset time; **tokens** per task instead of dollars |
| ChatGPT&nbsp;Plus&nbsp;·&nbsp;Pro&nbsp;·&nbsp;Business | the same, from the windows Codex reports |

```text
◇  PLANS  quota for subscriptions, cost for the API
│  Claude          Claude Pro · 5 h 42 % (resets 12:57) · week 86 % (resets Thu 23:17)
│  Codex           ChatGPT Business · week 12 % (resets Wed 19:30)
```

`loomy watch` notifies you when a quota crosses 80 %, then 95 %.

**Provider availability for delegations.** A real refusal (quota, credits or rate limit), or a quota reading at 100 % / reached, hands the role to the other installed provider with room. At 95–99 %, a delegation still attempts work:
- the role runs on the other provider’s validated current model and routed effort;
- a writing role moved to Claude gets accepted edits and shell commands inside Claude Code’s sandbox (the project folder, no network); read-only roles stay read-only;
- the handover is announced and logged as `handed_over`, separate from failures;
- there is one handover per call, with no retry on a sibling model of the saturated provider;
- if neither provider can serve, the bridge exits 75 with `paused` / `waiting_for_reset` and `resume_at`; after that epoch, the lead reviews partial file changes and resumes only with the exact task and structured options from live context or an authorised task/private-result reference. If unavailable, it reports **original task required to resume** and stops dependent work. See Shared memory below.
- if a provider is out of credits (not a timed limit), the bridge hands the role over once, or exits 69 with `outcome: "credits"` and no `resume_at`: the lead does not wait or relaunch, and tells the user to add credits or switch provider/model.

The lead’s preventive relay threshold remains separate: `loomy config set quota_switch 90` (a percentage), or `off` to disable preventive relays. A real provider refusal still protects delegations.

**Lead relay when a subscription runs out.** The lead set in the brief never changes; the other tool only stands in for it for a while:
- at 90 % (switch threshold minus 5), a Claude Code lead is told at each message (at most every 10 minutes) to finish the step, write `.loomy/docs/HANDOFF.md` and `STATE.md`, commit and end the session; Codex has no per-message hook, so a Codex lead is warned by `loomy watch` and at session start only;
- at 95 %, if the other tool is installed on a subscription plan and below 80 %, the terminal `loomy start` chain opens it as lead with a relay prompt (5 seconds to cancel with Ctrl+C, at most 6 sessions per chain); `loomy start --app` records and opens one session without chaining, and a later `loomy start` returns the lead once its quota allows; routing follows the acting lead meanwhile;
- once the lead is below 80 % again, or its window has reset, the acting lead is told the same way and the lead takes back over with a return prompt;
- an API master never relays, and an API tool cannot receive the lead; `loomy config set lead_failover off` or `LOOMY_NO_SWITCH=1` disables relays; `quota_room` (80 by default) sets the share below which a tool has room.

`loomy start --lead codex|claude` selects a temporary manual lead (shown as `(manual)`, kept even when the master has room, with automatic quota relay still protecting the acting lead), replacing `AI_ROUTE_ENV` for this use; `loomy start --lead auto` or `--lead <master>` returns to the brief's lead.

`loomy start --lead codex --only` (or `--lead claude --only`) routes every role to that tool for the terminal session. No brief or project folder is copied or changed. Watch and `loomy route` show “lead codex · only”. Only descendants inherit the choice through a PID/birth-time marker. Session exit removes its own marker; another terminal or `--lead auto` preserves other live sessions. `--print` remains read-only. `--only` requires an explicit lead and a terminal session (`--new` or `--resume`); desktop apps expose no session-owned process to bound the choice.

The relay is kept in `.loomy/failover`, shown by `loomy status` and `loomy watch` (⇄), and journaled (`lead_failover`, `lead_return`).

Where the figures come from, without network or credentials:
- **Codex** writes its quota into its own session logs (`~/.codex/sessions`); Loomy reads the latest reading.
- **Claude Code** gives its status line command a documented `rate_limits` field. `loomy init` adds a small Loomy status line to the project (`.claude/settings.json`) that saves it, then shows **your own status line** if you have one (an existing project status line is never replaced). The Claude quota appears once a session has answered in a Loomy project.

Claude plan: `api`, `pro`, `max5`, `max20`, `team` or `enterprise`

```bash
loomy config set plan_claude max20
```

ChatGPT / Codex plan: `api`, `plus`, `pro100`, `pro200`, `business` or `enterprise`

```bash
loomy config set plan_codex pro200
```

Custom plan price ($ per month), used by `loomy stats` to compare with the API value of your work

```bash
loomy config set plan_claude_price 180
```

### 📊 Detailed statistics

```bash
loomy stats
```

Delegations and success rate, total and average durations, tokens (in, from cache, out), and Claude Code's own work (lead agent, sub-agents), then by role, by model (with the cache share) and by day, and your plans. With a subscription, amounts show as `≈$…`: what the work would cost through the API, covered by the plan, next to its monthly price. `--days 7` or `--since YYYY-MM-DD` for a period; `loomy log --csv` for the raw figures.

---

## 🎯 The lead agent and its roles

The main session, the **lead agent**, keeps the best reasoning to plan, delegate, decide and verify. The rest of the work goes to dedicated roles.

```mermaid
flowchart TB
  L["🎯 Lead agent<br/>Opus 5.5 · high"]:::lead
  L --> AR["🏛️ Architect<br/>Opus 5.5 · high"]:::deep
  L --> DB["🐞 Debugger<br/>Opus 5.5 · high"]:::deep
  L --> SE["🔒 Security<br/>Opus 5.5 · high"]:::deep
  L --> RV["🔍 Reviewer<br/>GPT-6.2-Sol · high ⇄"]:::std
  L --> DV["🛠️ Developer<br/>Sonnet 5.5 · medium"]:::std
  L --> EX["⚙️ Executor<br/>GPT-6-Luna · max ⇄"]:::fast
  L --> XP["🔎 Explorer<br/>Haiku 5.5 · medium"]:::fast
  L --> DO["📚 Documenter<br/>Sonnet 5.5 · low"]:::std
  classDef lead fill:#534AB7,stroke:#26215C,color:#FFFFFF
  classDef deep fill:#EEEDFE,stroke:#534AB7,color:#26215C
  classDef std fill:#E1F5EE,stroke:#1D9E75,color:#085041
  classDef fast fill:#FAEEDA,stroke:#BA7517,color:#633806
```

<sub>Hybrid mode with Claude Code as the lead, Balanced profile. ⇄ = role run by the other tool, through a bridge. 🟪 top · 🟩 standard · 🟧 fast.</sub>

### 🗺️ Full matrix (Balanced profile)

| Role | 🟠 Full Claude | 🔵 Full Codex | 🟣 Hybrid, Claude lead | 🟣 Hybrid, Codex lead |
|---|---|---|---|---|
| 🎯&nbsp;**Lead&nbsp;agent** | Opus 5.5 · high | Sol 6.2 · high | **Opus 5.5 · high** | Sol 6.2 · high |
| 🏛️&nbsp;Architect | Opus 5.5 · high | Sol 6.2 · high | Opus 5.5 · high | Opus 5.5 · high ⇄ |
| 🐞&nbsp;Debugger | Opus 5.5 · high | Sol 6.2 · xhigh | Opus 5.5 · high | Opus 5.5 · high ⇄ |
| 🔒&nbsp;Security | Opus 5.5 · high | Sol 6.2 · high | Opus 5.5 · high | Opus 5.5 · high ⇄ |
| 🔍&nbsp;Reviewer | Sonnet 5.5 · high | Sol 6.2 · high | Sol 6.2 · high ⇄ | Sonnet 5.5 · high ⇄ |
| 🛠️&nbsp;Developer | Sonnet 5.5 · medium | Sol 6.2 · high | Sonnet 5.5 · medium | Sol 6.2 · high |
| ⚙️&nbsp;Executor | **Haiku 5.5 · high** | **Luna · max** | **Luna · max** ⇄ | **Luna · max** |
| 🔎&nbsp;Explorer | Haiku 5.5 · medium | Luna · low | Haiku 5.5 · medium | Luna · low |
| 📚&nbsp;Documenter | Sonnet 5.5 · low | Sol 6.2 · low | Sonnet 5.5 · low | Sol 6.2 · low |

**Budget profiles.** The lead agent always stays on the top model; only role efforts and models change.

| Profile | Effect |
|---|---|
| 💚&nbsp;Thrifty | Claude lead on Sonnet 5.5 `medium` (Codex lead on Sol 6.2 `medium`), specialists at `medium`, execution on fast models |
| 💛&nbsp;Balanced&nbsp;*(default)* | the matrix above |
| ❤️&nbsp;Max&nbsp;quality | lead agent and specialists at `xhigh`, reviews on the top model, execution on Sol or Sonnet `high` |

> [!NOTE]
> **Automatic fallbacks.** If the mode asks for both tools and one CLI is missing, routing falls back to the full matrix of the available tool. If the lead tool is missing, the other one leads.
>
> **In hybrid mode:**
> - the review always comes from the other model family;
> - architecture, security and debugging always go through Opus 5.5;
> - execution always goes through GPT-6-Luna.
>
> Choose **Claude Code as the lead tool** to have Opus 5.5 as the lead agent. It is the questionnaire's default.

---

### 🧭 The advisor

Claude Code can give the session a stronger **advisor** ([Claude Code docs](https://code.claude.com/docs/en/advisor)). The advisor reads the whole session and is consulted at key moments: before a plan, when an error repeats, before declaring a task done. Loomy starts the Claude lead agent with it according to the profile:

| Profile | Lead agent | Advisor |
|---|---|---|
| Thrifty | Sonnet 5.5 medium | **Opus 5.5**: judgment at the key moments without paying Opus at every turn |
| Balanced | Opus 5.5 high | none (optional) |
| Max quality | Opus 5.5 | **a second Opus**, for an independent check |

- **Setting:** `loomy config set advisor auto|off|opus|sonnet|fable`. Fable needs Fable access and bills to usage credits on some plans.
- **Pairings:** only the ones Claude Code accepts are used; a Codex lead never gets an advisor.
- **Measured:** each consultation is logged with its model, tokens and cost, and shows in `status`, `report` and the agent tree. A consultation reads the whole session, about 35k tokens in our test.
- **Checks:** `loomy doctor` warns when a variable (`DISABLE_TELEMETRY`…) keeps the advisor off.
- **Requires Claude Code 2.1.286 or later**; Loomy brings it up to date at launch.

### 🧾 Structured delegations

Agents normally exchange tasks and results in prose. With **structured delegations** (a questionnaire choice, recommended), they use fixed fields instead: fewer tokens, nothing lost in the wording, and results the lead agent and the bridges can check.

```text
GOAL / SCOPE / FILES / ACCEPTANCE                          ← the lead agent's task
STATUS: done | partial | blocked                           ← every role's answer
SUMMARY · FINDINGS (path:line, evidence) · FILES · CHECKS · RISKS · NEXT
```

Give either bridge a deliberate short display title separately from its full task:

```bash
loomy delegate codex reviewer --task-label "Review login fix" "Review the current login changes"
```

`loomy delegate claude` accepts the same `--task-label` option. Saving it requires the existing `explicit-lead` source grant; the bridge cannot grant permission or derive a title from the task body. Native Claude descriptions and Codex agent names use their own source grants.

The bridges add this contract to their prompt, generated Claude subagents carry it, and the lead agent is told to act on `STATUS`. The log records the outcome: `loomy status` and `loomy log` mark ◐ partial and ■ blocked results, `loomy stats` shows how many answers followed the format. Projects set up before this option keep free text; switch any project with `loomy brief` (questionnaire again) or for all of them with `loomy config set delegation_format structured` (`auto`: each project's choice).

When a reviewer or security role finds no defect, it adds a short `TRIED` section (what it attacked); an empty `FINDINGS` without `TRIED` counts as an incomplete review, and `loomy stats`, `loomy log` and `loomy status` flag it. For Data & analysis projects, a managed rule in `AGENTS.md` / `CLAUDE.md` requires figures from executed, versioned code, time-split held-out validation for temporal data, and a validator that is not the proposer.

This is a text protocol that works with Claude and Codex as they are. Exchanging internal model states ("latent communication") is still research: it needs access to the models' internals, which the Claude and Codex products don't offer.


### 🧠 Shared memory

Authored work state keeps the thread across sessions, compactions and Claude Code/Codex. Private tasks/results add local continuity when you authorise them; they stay on this machine. On another machine, the lead uses the authored continuity documents you chose to back up.

| What | Where | Written by |
|---|---|---|
| Delegation facts: identity, role, model/effort, state, times, file count and scoped references; no task/result body | `.loomy/memory/receipts-v1/` | bridges and native Claude hooks, automatically |
| Full tasks/results and structured resume options, only with your permission | `.loomy/memory/private-results-v1/` (local only, files created 0600) | authorised automatic capture |
| Work state: done, in progress, decisions, next | `.loomy/memory/STATE.md` (excluded from project Git; backed up in private mode) | the lead agent, after each important step |
| Older sensitive delegation results | `.loomy/memory/delegations/` (kept untouched) | previous Loomy versions; read separately with `loomy memory show legacy [N]` |

- **Store on:** `loomy privacy results on` requires human confirmation. Default limits are **200 records, 1 MiB per record, 16 MiB total and 30 days**; retention is evaluated on saves. Running records are protected while their owner is alive, for up to 24 hours; paused records are protected until 30 days after `resume_at` (or their save time when no reset is known). Oversized results or a store filled by protected records fail visibly: `result not saved / original task required`. Loomy never silently truncates a result to retain it or prunes the old delegation directory.
- **Store off:** `loomy privacy results off` stops future full-task/result capture. Receipts remain available; new summaries are not retained. Previously authorised records remain readable. Receipts alone cannot reconstruct the original task or result.
- **Read it:** `loomy memory` shows work state, receipts and available private-result summaries. `loomy memory show [N]` uses the same ranking and shows the receipt plus the full authorised task/result when available; otherwise it says the result was not retained. `loomy memory show legacy [N]` reads older sensitive results separately.
- **Given back at the start of a new session**, Claude Code or Codex, and after a compaction: the work state, then new receipt facts and available private-result summaries not yet taken into it. When the previous session ran in the other tool, the lead agent is told to pick up from there. A resumed conversation does not get the digest again.
- **Built for cost.** Nothing is added at each message. The block is capped (40 lines of state, 4 results in one line each) and cached by the tool afterwards: a few hundred tokens per new session, instead of tens of thousands to explore again. `STATE.md` is written in English and in telegraphic style, whatever the documentation language. To hand findings to a role, the lead points it to the authorised file instead of copying it.
- **Dead ends ledger.** `STATE.md` has a shared "Dead ends" section: one line per rejected approach, never retried without a new reason. It is given back at session start in Claude Code and Codex and carried across handovers. Older entries are archived to `.loomy/memory/DEAD-ENDS.md`; the latest three always stay. Reading never creates `STATE.md`.
- **Results are data:** the lead agent checks them before acting. `loomy config set memory off` disables context injection; it does not disable storage.

**Paused work uses structured relaunch data**, not an executable `Resume:` shell string. After `resume_at`, the lead retains the exact role, provider, model, effort, sandbox and options, reviews existing edits and uses the original live task or an authorised task/private-result reference. Without it, the state is **original task required to resume**: dependent work stops. A later pause uses its new `resume_at`; never launch twice for one pause, guess the task or substitute a weaker model.


### 🧩 Official skills

Skills give the agents a proven method for a kind of work (browser tests, deployment, threat modelling, spreadsheets…). Loomy only takes them from the two official sources, [anthropics/skills](https://github.com/anthropics/skills) and [openai/skills](https://github.com/openai/skills), through its catalog (`catalog/skills.conf`, 24 selected skills, each at a pinned commit).

- **At init**: the project type and its key characteristics choose them (for example a web app with payments on Vercel: browser tests, front-end design, security best practices, threat model, Vercel deployment). The recap lists them, the setup installs them.
- **At each task**: `loomy task` compares the task with the catalog (whole words) and adds the skills that help, each one announced, in `loomy watch` too, and given to the lead agent.
- **Transparent**: every skill is analysed before installation (scripts, network, deletions, commands run, credentials asked), recorded with why it was added in `.loomy/skills.lock`, logged. `loomy skills` lists them.
- **Safe**: a skill that asks for credentials, or under a proprietary licence (Anthropic's docx, pdf, pptx, xlsx), is only installed when you ask (`loomy skills add`), the proprietary ones for Claude only. Skill folders stay out of Git; the lock brings them back on another machine, at the same commit. Once a week, the launch says when updates exist (`loomy skills update`).
- `loomy config set skills auto|ask|off`: installed on their own (default), only suggested, or never.

---

## 📊 Why this split

<sub>Analysis of 2026-09-23. "AA" = independent measurements by Artificial Analysis. Details, caveats and sources: <a href="docs/MODEL_CATALOG.md">docs/MODEL_CATALOG.md</a>.</sub>

| Model | 💵 Price ($ per million tokens, in / out) | Cost per AA task | AA Coding Agent Index | Terminal-Bench 4.0 | 🏷️ Role |
|---|---|---|---|---|---|
| GPT&#8209;6&#8209;Luna | **0.10 / 0.50** | **$0.07** | 41 | 🔻 13 % | executor, explorer |
| GPT&#8209;6.2&#8209;Sol | 2 / 10 (published; as 6.1) | about $1.01 | 57 (Max) | — | every Codex role except execution, from 0.17.10 |
| GPT&#8209;6.2&#8209;Astra | 8 / 40 (published) | about $4.00 | 62 | — | premium, on demand only (`--model`, `model.codex.top`); never in an automatic chain |
| GPT&#8209;6.1&#8209;Sol | 2 / 10 | about $1.50 per DeepSWE task | — | DeepSWE 75.2 % (vendor) | historical; excluded from automatic routing |
| GPT&#8209;6&#8209;Sol | 2 / 10 | $0.13 → $1.06 | 57 | 43 % | historical; excluded from automatic routing |
| GPT&#8209;6&#8209;Astra | 10 / 50 | $0.82 → $3.26 | **62** | 59 % | historical; excluded from automatic routing |
| Claude&nbsp;Sonnet&nbsp;5.5 | 2 / 10 | $0.41 → $7.60 | — | 70.6 % (vendor) | developer, reviewer (Claude), Thrifty lead agent |
| Claude&nbsp;Opus&nbsp;5.5 | 4 / 20 | $0.55 → $5.98 | not published | **59.6 %** | 🏆 lead agent and specialists |
| Claude&nbsp;Fable&nbsp;5.1 | 10 / 50 | $7.63 | 62 | 55.8 % | ❌ superseded by Opus 5.5 |

- 🥇 **Opus 5.5 is the best lead agent.** It ranks first on the AA Intelligence Index and leads agentic work. At high effort it costs less per task than Astra at max, for a better score.
- ⚙️ **GPT-6-Luna max is the best-value executor, not an autonomous agent.**
  - It scores 66.6 % on bounded fixes for $0.22, against $2.74 for Sol.
  - On long autonomous terminal work it drops to 13 %.
  - So it executes precise tickets under the lead agent, nothing more.
- 🐎 **GPT-6.2 Sol runs the Codex side.** Its predecessor 6.1 Sol matched Astra on DeepSWE (75.2 % against 74.8 %) for about a fifth of the cost (no 6.2 benchmark is published yet), and Astra was found less reliable lately in real use: only validated current models are routed. A saturated provider hands the role to the other once; when neither can serve it, the delegation pauses until the expected reset.

---

## 🛠️ Commands

Every command in detail (behaviour, all options, examples): [docs/COMMANDS.md](docs/COMMANDS.md).

### Project

| Command | What it does | Main options |
|---|---|---|
| `loomy` | Where the project stands and the next step, in one choice | — |
| `loomy init [dir]` | Create or adopt a project: questionnaire, routing, roles, skills | `--update` `--reset` `--no-wizard` `--yes` `--answers <file>` `--no-branch` |
| `loomy brief` | Redo the questionnaire | — |
| `loomy assess` | Assess an existing project, without AI | `--print` |
| `loomy privacy` | AI file visibility, activity policy and metadata inventory | `versioned` `local` `private` `sync` `restore` `content` `labels` `results` `label` `inventory` |

### Sessions and work

| Command | What it does | Main options |
|---|---|---|
| `loomy start` | Open or resume the lead agent session, tracking beside it | `--resume` `--new` `--app` `--no-watch` `--print` |
| `loomy task "…"` | A named task, from plan to commit | `--resume` `--print` |
| `loomy review` | Independent cross review of the changes | `--working` `--staged` |
| `loomy effort` | Reasoning effort of the lead agent or a role | `<level>` `<role> <level>` `--list` `--reset` |
| `loomy shell-hook [install\|remove]` | Typing claude or codex alone goes through loomy start | `install` `remove` |
| `loomy worktrees <task> [base] --count N` | Numbered worktrees sharing the live journal (default: family pair) | — |

### Tracking and figures

| Command | What it does | Main options |
|---|---|---|
| `loomy status` | Snapshot: phases, delegations, costs, quotas, Git | — |
| `loomy watch` | Live agents (v request/model, o orchestrator, l log, t agents/diagram, q quit) | `N` |
| `loomy tree` | Agent tree: lead agent, advisor and roles live | — |
| `loomy log` | Readable log of phases, delegations and sessions | `--raw` `--since YYYY-MM-DD` `--csv` |
| `loomy stats` | Tokens, cost and quotas by role, model and day | `--days N` `--since YYYY-MM-DD` |
| `loomy report` | Project figures, Markdown export | `--md [dir]` `--all` |
| `loomy memory [show [N]]` | Work state, receipts and authorised private results | `show [N]` `show legacy [N]` |

### Agents, models and skills

| Command | What it does | Main options |
|---|---|---|
| `loomy route` | Role → model → effort matrix | `lead` `get <role>` `markdown` `claude-agents` |
| `loomy delegate codex <role> "…"` | Hand a role to Codex | `--task-label "…"` |
| `loomy delegate claude <role> "…"` | Hand a role to Claude, read-only | `--task-label "…"` |
| `loomy models` | Model chains and new models to evaluate | `--issue` |
| `loomy skills [suggest\|add\|remove\|update\|catalog]` | Official skills of the project, and why | `suggest "…"` `add <name>` `remove <name>` `update` `catalog` |
| `loomy audit` | Security audit of a repository | `--resume` `--print` `--yes` `--scope <folders>` `--depth quick\|standard\|deep` `--fixes report\|plan\|branch` |

### Maintenance and help

| Command | What it does | Main options |
|---|---|---|
| `loomy hooks` | Hook registration: status, repair, restore shell form | `status` `repair` `repair --shell` |
| `loomy doctor` | Check and repair the machine and the project | `--fix` `--live` |
| `loomy config` | Preferences | `list` `get <key>` `set <key> <value>` |
| `loomy update` · `loomy version` | Update Loomy; installed versions | `loomy update --catalog` `loomy version` `loomy version --all` |
| `loomy uninstall` | How to uninstall Loomy | — |
| `loomy feedback` | Preview a bug or idea with structural automatic context | `--print` |
| `loomy feedback list` | Follow your feedback; maintainer triage | `loomy feedback triage` `loomy feedback mark <n> <version>` `loomy feedback close <version>` |
| `loomy help [command]` | Help, general or for one command | — |

<sub>Commands find the project from any of its subfolders, including when the Loomy project lives in a subfolder of a larger Git repository. In a project, the lead agent calls the scripts in <code>.loomy/scripts/</code>: small relays to the Loomy installed on the machine (found through <code>$LOOMY_HOME</code>, the <code>loomy</code> command or its usual locations). <code>LOOMY_NO_CLEAR=1</code> keeps the terminal history instead of clearing the screen.</sub>

---
## 🤝 Collaboration modes

| Mode | Principle | When |
|---|---|---|
| 🧍&nbsp;**SOLO** | a single tool does everything | small projects, tight budget |
| 👀&nbsp;**REVIEW** | one implements, the other reviews the diff | substantial changes |
| 🔁&nbsp;**HANDOFF** | clean checkpoint + `.loomy/docs/HANDOFF.md`, the other takes over | switching tools midway |
| 🌳&nbsp;**PARALLEL** | disjoint subtasks/worktrees, launched together | wait for all before integration |
| 🎯&nbsp;**ORCHESTRATED** | the lead agent delegates each role to the best model of both families | **recommended** when both tools are installed |

Set `loomy config set max_parallel N` (default 4; 1–999; `auto` restores 4). Split independent file scopes and launch them together, using native agents of the lead family and bridges across families. After integration, review, security and documentation run in parallel; wait for every result. Efforts keep their routed values.

---

## 📚 Going further

<details>
<summary><b>📁 What the bootstrap generates in your project</b></summary>

```text
my-project/
├── AGENTS.md                  # Codex entry point (short)
├── CLAUDE.md                  # Claude Code entry point (short)
├── PROJECT.md                 # product intent, scope, constraints
├── ARCHITECTURE.md            # when useful
├── .loomy/docs/
│   ├── AI_WORKFLOW.md         # shared collaboration contract
│   ├── AI_ORCHESTRATION.md    # cross-model delegation rules
│   ├── AI_MODEL_ROUTING.md    # role → model → effort matrix
│   └── HANDOFF.md             # temporary, during a handoff
├── .claude/agents/            # generated subagents (model + effort)
├── .loomy/                    # relays, templates, brief, state and log (logs/ ignored by Git)
└── docs/decisions/            # ADRs, only for important decisions
```

</details>

<details>
<summary><b>🌐 Languages</b></summary>

<br>

Loomy speaks English, and French when your system language is French (`LC_ALL`, `LC_MESSAGES`, `LANG`, then the macOS system language). Force it with `loomy config set lang fr|en|auto` or `LOOMY_LANG`.

The language also picks the documents the agents read (`START.md`, templates, roles, skills: French copies live in `fr/`), the startup brief and the delegation prompts. The project documentation language is a separate questionnaire answer.

For contributors: interface strings are written in English in the code (`t "English sentence"`); the French translations live in `scripts/lib/i18n/fr.tsv`, compiled by `tools/i18n-build.sh`. `tools/i18n-missing.sh` lists the sentences not translated yet, and the tests fail while any is missing.

</details>

<details>
<summary><b>🏗️ Existing project, security audit, end of the bootstrap</b></summary>

<br>

- **Existing project.** Run `loomy init` in the repository. Loomy switches to a dedicated `loomy/adopt` branch (the current one stays untouched, uncommitted work stays as it is), writes an assessment without AI (`.loomy/assessment.md`: stack, real commands, tests, CI, conventions, Git history, sensitive areas, debt), and the lead agent proposes an adoption plan: `PROJECT.md` and `ARCHITECTURE.md` rebuilt from the code, `AGENTS.md` and `CLAUDE.md` aligned with the repository's commands, roles sized to its risk. Nothing existing is overwritten, no application code changes without your approval, and merging back goes through a pull request you accept.
- **Security audit.** It runs on demand, with the official Cloudflare skill. Install it with `.loomy/scripts/loomy-install-security-audit.sh --global`, then ask for a full audit without code changes.
- **End of the bootstrap.** `START.md` is archived in `.loomy/docs/bootstrap/` or deleted, as you chose. It has no authority afterwards.
- **A setup never stays half done.** What Loomy can set up without the agent (the routing, workflow and orchestration documents, the role subagents, the orchestration rule in `AGENTS.md` and `CLAUDE.md`) is created at `loomy init`, then checked again by commands that open a project or session (`home`, `start`, `resume`, `init`, `install`, `task`, `tasks`, `audit`, `review`) and at the start of every Claude Code session: whatever is missing is completed, existing files are never overwritten. While `START.md` is still there, every message reminds the lead agent to finish the setup first. `loomy doctor` reports the gaps, `--fix` completes them.
- **Every request goes through the lead agent.** The orchestration rule (a block kept up to date by Loomy between its markers) tells the lead agent that every request, the user's feedback and fixes included, is routed: the cheapest role that does it reliably, its own model kept for planning, decisions and review.
- **Older projects.** Projects set up before 0.9 kept their documents in `.ai/`: Loomy moves them to `.loomy/docs/` (with `git mv` when they are versioned) and updates the references.

</details>

<details>
<summary><b>🔄 Updating the model catalog</b></summary>

<br>

The catalog lives in `catalog/models.conf` (published, fetched by `loomy update --catalog`) and `scripts/lib/models.sh` (built-in values): model chains per tier, prices, minimum CLI versions. The update protocol is in `docs/MODEL_CATALOG.md`.

For an explicit expert override using a validated current model on one machine: `AI_MODEL_CODEX_FAST=gpt-6.2-sol loomy route`, or pin it with `loomy config set model.codex.fast gpt-6.2-sol`. If the Codex CLI is installed somewhere unusual, give its path with `LOOMY_CODEX_BIN`.

</details>

<details>
<summary><b>🧪 Tests</b></summary>

<br>

```bash
tests/run.sh
```

With `-v`, the output of failing tests is shown; with `LOOMY_TEST_TIMES=1`, the slowest sections are listed at the end.

The suite exercises every command in real conditions (bash, git, a pseudo-terminal for the questionnaire), with no network and no tokens: `claude` and `codex` are replaced by stand-ins (`tests/stubs/`). It covers installation, the interactive and non-interactive questionnaire, routing for the 4 environments × 3 profiles, both bridges, the journal in every state, live tracking, the diagnosis with or without CLIs, worktrees and `install.sh`. `shellcheck` and `expect` are used when installed.

</details>

<details>
<summary><b>📦 Repository content</b></summary>

```text
loomy/
├── bin/loomy                  # single command
├── install.sh · package.json  # shell, npm and bun install
├── VERSION · CHANGELOG.md · SECURITY.md · README.md · README.fr.md
├── scripts/
│   ├── loomy-install-project.sh · loomy-init-wizard.sh · loomy-doctor.sh · loomy-route.sh · loomy-status.sh
│   ├── loomy-delegate-claude.sh · loomy-delegate-codex.sh · loomy-detect-tools.sh
│   ├── loomy-worktrees.sh · loomy-install-security-audit.sh
│   └── lib/                   # ui.sh · i18n.sh · models.sh · journal.sh · config.sh · i18n/fr.tsv
├── bootstrap/START.md         # setup contract copied into each project (START.md), removed once the setup is done
├── templates/                 # AGENTS, CLAUDE, WORKFLOW, ORCHESTRATION, MODEL_ROUTING, HANDOFF, PROJECT, ARCHITECTURE, ADR
│   └── claude-agents/         # architect, debugger, developer, documenter, executor, explorer, reviewer, security
├── skills/project-bootstrap/  # SKILL.md + references
├── agents/ROLE-CATALOG.md · external-skills/security-audit.md
├── fr/                        # French copies of START.md, templates, agents and skills
├── catalog/models.conf · docs/DESIGN.md · docs/MODEL_CATALOG.md · docs/adr/
├── tools/                     # i18n-build.sh · i18n-missing.sh · release.sh · ansi2svg.py
└── tests/run.sh · tests/stubs/  # test suite without network
```

</details>

---

## 🛡️ Security audit

`loomy audit` audits an existing Git repository, Loomy project or not. It is a mission with a report as its deliverable, not a project to build.
- **Questions**: scope, depth (quick, standard, deep), and deliverables: report only, report and fix plan, or fixes as well on a `loomy/audit-fixes` branch.
- **Method**: [Cloudflare's official security-audit skill](https://github.com/cloudflare/security-audit-skill) (MIT), installed for this repository only when you agree.
- **Team**, through Loomy's bridges, every delegation logged:
  - the auditor (security role: Opus 5.5, or GPT-6.2 Sol with a Codex lead) leads;
  - an explorer maps the attack surface, on a rigorous model (Sonnet 5.5 medium, or GPT-6.2 Sol): a missed entry point is never analysed;
  - Claude Sonnet 5.5 at high effort, rigorous, re-checks every finding independently;
  - the other model family (GPT-6.2 Sol) gives a second opinion on Critical and High findings;
  - a fast writer (GPT-6-Luna) drafts the report and the fix plan as findings get validated, from validated facts only; the auditor reviews every draft. Without Codex, a local model served by [LM Studio](https://lmstudio.ai) takes this role when one answers (text only, nothing leaves the machine, logged at no cost).
- **Phases**, followed in `loomy watch` like a bootstrap: scope → analysis → validation of findings → report → fix plan → fixes.
- **Report**: `REPORT.md` and `FIX_PLAN.md` go to `.loomy/audits/<date>-security/`, kept out of Git, because they can describe exploitable weaknesses. Your branches are never touched and nothing is pushed.

---

## 🔐 Security

What Loomy guarantees (your project never pushed or deleted without you, existing projects untouched, catalog read as data, untrusted project files sanitised, private temporary files) and how to report a vulnerability: [SECURITY.md](SECURITY.md).

---

## 🔮 Roadmap

| Status | Planned |
|---|---|
| 🔜 | **0.18.0 Loomy notifications (macOS)**, starting with an in-depth feasibility study (pros and cons, measured on real macOS: permission and click reliability, updates, terminals, the four surfaces); built only if the study shows a complete solution, otherwise dropped: a notification when a Loomy session starts or stops (project, tool, Claude or Codex, CLI or app; delegations optional, `loomy config set notify sessions|all|off`); clicking "started" brings the project's `loomy watch` to the front if it is already open (tmux pane, or the Terminal tab found by its tty), otherwise opens it. Sent by a small native helper, "Loomy" with its own name and icon, built and signed locally at install (`swiftc`, feasibility checked on macOS 27), instead of the current Script Editor notifications whose click leads nowhere. Fallback without click outside macOS or without the helper |
| 🔜 | **Windows 11 through WSL2**: Loomy already runs on Linux (tested in CI), and Claude Code and Codex both run in WSL2. Remaining: WSL detection in `loomy doctor`, clipboard (`clip.exe`), notifications, `start --app` opening the Windows desktop apps, line endings forced to LF, a Windows section in the docs, then a check on a real Windows 11 machine. A few days |
| 🎯&nbsp;RC | **Release candidate: validation in real conditions** |
| | Questionnaire and UI split into smaller modules, tests grouped by topic |
| | Configurable colour theme, for terminals that don't render bold |
| 💡 | **`brew install loomy` from homebrew-core**, once the project is public and adopted (Homebrew asks for about 75 stars or 30 forks and watchers): Loomy's own self-update then left to `brew upgrade` for brew installs |
| 💡 | **3D game project type (Three.js)**, validated by a test ([notes](docs/THREEJS_GAME_TEST.md)) |
| 💡 | **Native Windows (Git Bash, without WSL)**, after the WSL feedback: hooks run by Git Bash (`CLAUDE_CODE_GIT_BASH_PATH`), process checks and paths of native Windows, a Windows Terminal split instead of tmux, a Windows CI runner. One to two weeks |
| 💡 | [Jev](https://github.com/WXK-AI/jev-opus): Opus effort readjusted at each step of Claude delegations |
| 💡 | A role on a local model (LM Studio) for confidential code or mechanical tasks ([notes](docs/LOCAL_MODEL_TEST.md)); first use shipped: the audit writer |

Everything already shipped, version by version: [CHANGELOG.md](CHANGELOG.md).
