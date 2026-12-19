# Empirical Model Capability & Guardrail Reference Baseline

- **Last Reviewed**: `2026-12-19`
- **Scope & Disclaimer**: Optional, dated field-tested reference notes for users who run these model families in T3 Code (all model IDs follow official GA API IDs). **NOT mandatory rules**—always verify against live `orchestrator_capabilities`, current benchmarks, and the user's private subscription/channel pricing. Users running other model families (e.g. DeepSeek, Qwen, GLM, Kimi, Grok, Llama) can ignore rows that do not match their inventory.

## 1. Objective Model Profiles & Guardrail Baselines

| Model / Family | Typical Role Slot(s) | Default Tier | Recommended / Banned Efforts | Context Window Sweet Spot & Known Guardrails | Review Eligibility |
| :--- | :--- | :---: | :--- | :--- | :--- |
| `gemini-helium` | `SCANNER` (high-frequency parallel subagent, boilerplate, read-only fan-out, scoped edits; officially replaced `gemini-4-hydrogen` on 2026-12-18 at same `$1.50/$7.50` rates) | `T1` | `low`/`medium`/`high` (default `low` for fan-out); **ban routine `xhigh`** (AA v5.1 shows ~166K output tokens/task blowup) | Unified 1M window, keep parallel worker inputs `<=256K`; **no explicit context caching** (avoid long uncached multi-turn loops); 40%+ fewer output tokens & 54% fewer repeat reads vs. Hydrogen, but `AA-Omniscience` hallucination rose to 18% at `xhigh`—require `path:line` evidence | **Disqualified** |
| `gemini-4-hydrogen` *(legacy)* | `SCANNER` legacy compatibility (superseded by `gemini-helium`) | `T1` | Fixed `low`; ban `medium/high/xhigh` | Efficient `50K–180K`, hard cap `<=220K`; atomic, zero-ambiguity edits only; never open worktree | **Disqualified** |
| `gemini-4-neon` | `MAPPER` (`>250K` repo map, multimodal/PDF), cross-family reviewer for OpenAI/Codex | `T2` | `low`/`medium`/`high`; ban routine `xhigh` | Routine `120K–320K` (wrap before `320K–380K`; low-hallucination `<=300K`); one-shot mapping `<=512K–720K`, **never approach `786K` hard-truncation bug line**; batch parallel reads on turn 1 to amortize 6–8s TTFT floor | Eligible (`medium`/`high`) |
| `gemini-4-carbon` | `DEEP_RCA` (pre-sliced concurrency/security/architecture audit), deep arch reviewer | `T3` | `medium`/`high`; **ban `low`** | Hard cap `<=300K` (efficient `80K–240K`, abort at `280K` to avoid `400K+` expensive cold warmup); pre-slice context first; forbid re-reading viewed line ranges; enforce strict `[READ-ONLY RCA]` vs `[BOUNDED EDIT]` mode | Eligible (`medium`) |
| `gpt-6.3-astra` | `BUILDER` (production TDD, heavy TS frontend, concurrency fixes, circuit-breaker escalation) | `T3` | `low` (tiny edit), `medium`/`high` (routine), `xhigh` (high-risk/escalation) | Keep single-turn input `<=272K`; stay anchored to listed paths without broad repo scans; add `>=1` regression assertion per bug fix | Eligible (`medium`/`high`) |
| `gpt-6.1-sol` | `BUILDER` (backend TDD, SQL migration, cost-saving primary alternative) & high-SNR cross-family reviewer | `T2` | `medium`/`high`, complex `xhigh` | Keep single-turn input `<=272K`; anchor all edits and review verdicts to exact `path:line` evidence | Eligible (`high`) |
| `gpt-6.1-terra` | `VISUAL_DATA` (UI screenshot check, desktop ops, isolated data/scientific scripts) | `T1` | `medium`/`high`; ban `low` | `<=272K`; restrict changes strictly to designated UI/data script paths | **Disqualified** |
| `claude-sonnet-4-5` | `BUILDER` / `MAPPER` fallback (refactor ergonomics, CLI tooling, Rust borrow-check) | `T2` | `medium`/`high` | `<=200K`; modify minimal required hunks only, avoid unsolicited reformatting or opportunistic abstractions | Eligible (`high`) |

## 2. Optional Strategy Presets (Ask User During Bootstrap / Audit)

When bootstrapping or auditing a user's `~/.config/t3-dispatch/routing.toml`, **never assume cost vs. performance priority**—present these as explicit choices if matching models are available:
- **Performance-First Preset (Default Template)**: `BUILDER` `primary = "gpt-6.3-astra"` (or user's strongest coding flagship), `fallback = "gpt-6.1-sol"`.
- **Cost-Conserving Preset**: `BUILDER` `primary = "gpt-6.1-sol"` (or lower-cost workhorse), escalating to `gpt-6.3-astra` (`fallback`) only on 2x same-root-cause stall or explicit request; set scarce/metered provider instances to `minimal` or `metered` via `t3-dispatch sub` so routine batch tasks conserve headroom for `DEEP_RCA` and cross-family verification.
- **Single-Family Fallback**: If a user only has one model family enabled in T3 Code, pair a distinct model/fresh read-only thread as reviewer and validate with `compile.sh --allow-same-family`.
