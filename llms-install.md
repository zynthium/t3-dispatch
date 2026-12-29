# t3-dispatch — Guide for AI Agents

You are a T3 Code agent managing t3-dispatch for the user. Pick the section matching the request:
[Install](#install) · [Update](#update) · [Uninstall](#uninstall).
Talk to the user in their language. Stop and report if a step fails twice.

T3 tools below (`t3_mcp_server_update`, `list_scheduled_tasks`, `delete_scheduled_task`) may be deferred:
find them with `tool_search`, run them with `tool_call`. Never hand-edit `~/.t3/userdata/settings.json`.

---

## Install

If `~/.local/bin/t3-dispatch` already exists, do [Update](#update) instead.

1. **Prerequisites** — check `bash`, `git`, `python3 --version` (3.8+). No `pip`/`npm` needed.
   If anything is missing, tell the user exactly what to install and stop.
2. **Get the code**
   ```bash
   git clone https://github.com/zynthium/t3-dispatch ~/.local/src/t3-dispatch
   ```
3. **Choose orchestrators, then install** — ask which T3 providers act as **top-level orchestrators**
   (`codex`, `opencode`, `agents` = Codex+OpenCode, `gemini` = Gemini/Antigravity, `claude`; default `all`).
   Providers left out stay worker-only with zero skill or global rule block injected (pass `--no-inject-rules` to skip global `GEMINI.md`/`AGENTS.md`/`CLAUDE.md` rule blocks).
   ```bash
   ~/.local/src/t3-dispatch/scripts/install.sh                                      # all
   ~/.local/src/t3-dispatch/scripts/install.sh --orchestrator-providers gemini,codex  # subset
   ```
4. **Register the MCP server** — `t3_mcp_server_update` with `name: "t3-dispatch"`,
   `server: { "command": "<absolute path of ~/.local/bin/t3-dispatch-mcp>" }` (expand `$HOME`).
   If the tool is unavailable, tell the user: T3 Code → Settings → Tools → + Add server → Command,
   Name `t3-dispatch`, Command `<that absolute path>`.
5. **Verify** — run `~/.local/bin/t3-dispatch doctor`; fix what it reports and re-run until it passes.
6. **Bootstrap routing** — read `~/.local/share/t3-dispatch-audit/SKILL.md` and run its **local bootstrap**:
   survey the user's T3 models, ask their cost/preference questions, and generate + validate the
   routing config **only after the user confirms**. (Read the file directly: newly installed skills
   are not loaded into the current chat.)
7. **Hand off** with a short cheat sheet:
   - New MCP tools and skills load in **new chats** — start a fresh thread for everyday work.
   - Daily use: just chat; routing, delegation, diff checks and quota rerouting are automatic.
   - `t3-dispatch ui` → local console at `127.0.0.1:7331` (roles, tiers, prompts).
   - `t3-dispatch snooze <instance_or_model> 5h "reason"` → park a rate-limited model.
   - `t3-dispatch update` / `t3-dispatch uninstall` → upgrade / remove later.

---

## Update

1. Run `~/.local/bin/t3-dispatch update --check` and show the user what is new.
2. Run `~/.local/bin/t3-dispatch update`. It pulls the source (fast-forward only), reinstalls with the
   **previous orchestrator selection**, keeps `~/.config/t3-dispatch/`, and runs `doctor`.
   Add `--orchestrator-providers <csv>` only if the user wants to change orchestrators.
3. If `update` reports the source checkout is missing (installs older than this command), re-clone
   as in [Install](#install) step 2 and run `install.sh` (the previous selection is still reused).
4. Make sure the MCP server is still registered (Install step 4) and tell the user to start a new chat.

---

## Uninstall

1. Ask whether to **keep** personal config/telemetry (`~/.config/t3-dispatch/`, default) or **purge** it
   (a `~/t3-dispatch-state-*.tar.gz` backup is made first).
2. Preview, then run:
   ```bash
   ~/.local/bin/t3-dispatch uninstall --dry-run
   ~/.local/bin/t3-dispatch uninstall --yes            # or: --yes --purge
   ```
3. Remove the MCP server: `t3_mcp_server_update` with `name: "t3-dispatch"`, `server: null`
   (or tell the user: Settings → Tools → delete `t3-dispatch`).
4. `list_scheduled_tasks`; if one references `weekly-hitl-audit.md`, ask, then `delete_scheduled_task`.
5. Offer to delete the source checkout (path printed by the uninstaller, usually `~/.local/src/t3-dispatch`).
