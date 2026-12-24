# Research: Continuous Skill Distillation & Skill Health Auditing in ComandOS

- **Date:** 2026-12-24
- **Decision unlocked:** How to detect reusable workflows during live work, propose and forge high-craft agnostic skills with the strongest AI model, and continuously audit skill health + upstream best practices inside ComandOS **Salud** without causing skill bloat or per-turn token waste.
- **Level:** Architectural Decision (primary sources + cross-family adversarial critique by Claude Fable 5.2)
- **Constraints:** Multi-agent local ecosystem (`agy`, Claude Code, Codex), 93 skills currently installed, 16k-char description header budget, zero per-turn overhead, zero untrusted auto-writes.
- **Expiry / Revisit trigger:** 2027-06-24 or major revision to `agentskills.io/specification` / Anthropic `skill-creator`.

## Verdict & Confidence

- **Recommendation:** Do **NOT** create an always-on skill running on every turn. Build a **3-part harness + Salud architecture** in 3 phases, starting with the **Skill Health Auditor** first (before forging new skills):
  1. **Phase 1 — Deterministic Skill Auditor (`Salud` Card 6) + Triage of the 93 skills + lightweight candidate capture (`skill-candidate add`):** Unify `crates/comandos-extensions/src/doctor.rs` + `cc-token-doctor` checks into versioned Rust, write `~/.local/state/comandos/skills-audit.json` via idle `systemd --user` timer (`Nice=15`), surface Card 6 in Desktop + Web `Salud`, and add a 1-line global pointer (~30 tokens) for explicit workflow capture.
  2. **Phase 2 — Passive Detection Hook + Human Approval Gate + Forger (upgraded `write-a-skill`):** `SessionEnd`/`PreCompact` hook appends `{transcript, cwd, date}` to `queue.jsonl` (0 tokens); nightly idle miner mines repeated cross-repo patterns; `Salud` shows <=5-line proposal cards; upon explicit user approval, ComandOS launches `open_session` with the top model in config running upgraded `write-a-skill` (distilling from the real transcript + 10/10 trigger precision eval + cross-model with/without-skill eval + `skills-ref` validation).
  3. **Phase 3 — Read-only Upstream Best-Practices Radar + Trigger Regression:** Biweekly timer hashes primary spec URLs (0 tokens if unchanged); on diff, runs `deepsearch` to propose a patch to `write-a-skill/references/best-practices.md` requiring user approval.
- **Confidence:** High
- **Reversal condition:** If <30% of proposed skill candidates are approved over 30 days, tighten miner thresholds (require >=3 occurrences across >=2 repos) or disable passive mining and keep explicit `skill-candidate add` + Auditor only.

## Claim Verification Table

| # | Claim | Primary source (URL) | Date / Version | Independent confirmation | Refutation attempt | Status |
|---|---|---|---|---|---|---|
| 1 | Agent Skills (`SKILL.md`) is an open cross-platform standard (AAIF / Linux Foundation) with `name` (<=64), `description` (<=1024), `compatibility`, `metadata`, `allowed-tools`, 3-tier progressive disclosure, and `skills-ref` validator. | https://agentskills.io/specification | Verified 2026-12-24 (fetched live) | https://www.anthropic.com/research/equipping-agents-for-the-real-world-with-agent-skills | Checked Anthropic research post & spec directly; `disable-model-invocation` is Claude Code-specific, not portable to Codex/agy (use symlink placement for portability). | **Verified** |
| 2 | Curated, focused Skills (<=3 modules) substantially improve agent task pass rate (+16.6 pp: 33.9% -> 50.5% across 87 tasks & 18 model-harness configs) and let smaller models match larger ones without skills. | https://arxiv.org/abs/2602.12670 (`SkillsBench`) | Feb 2026 (abstract fetched live 2026-12-24) | Multiple benchmark summaries match 87 tasks & 33.9% -> 50.5% | Checked literal abstract: abstract tests no-Skills vs curated-Skills; Fable's note that pure model-authored self-generated skills show ~0 average lift was not in the abstract itself — marked unconfirmed, though distilling from real transcripts remains strictly safer. | **Verified** (curated gain) / **Unconfirmed** (self-gen exact delta) |
| 3 | Anthropic's `skill-creator` evaluates skills with paired `with-skill` vs `without-skill` runs, blind A/B grading (`grading.json`, `benchmark.json`), Capability Uplift vs Encoded Preference classification, and trigger precision/recall suites. | https://github.com/anthropics/skills | 2025–2026 | Search triangulation across Claude docs & `skill-creator` reports | Checked whether evals are single-shot: no, iterative variance benchmarks + should-trigger/should-not-trigger routing tests are used. | **Verified** |
| 4 | Self-evolving coding agents (`arXiv:2608.03392`, `Skills-Coach` `arXiv:2604.27488`, `claude-code-self-distill`) use offline/async proposers over execution traces/JSONL, and face 3 documented failure modes: feedback noise ("anti-skills"), repo overfitting, and regressions. | https://arxiv.org/abs/2608.03392 & https://arxiv.org/abs/2604.27488 | Apr–Aug 2026 | Fable 5.2 independent critique confirms failure modes structurally | Fable 5.2 noted its cutoff is June 2026 so it could not independently confirm Aug 2026 paper `2608.03392` from memory; paper exists in live search results. | **Verified** (existence & failure modes) |
| 5 | "25–30 ambient skills" is a hard universal ceiling. | Heuristic from community pruning reports | 2025–2026 | None (no primary study establishes 25–30) | Refuted as a hard law by Fable 5.2: measurable limits are the 16k-char description header budget and pairwise lexical/TF-IDF collision rate (`skill-reach` style). | **Refuted as hard number** (use measurable budget + TF-IDF collisions) |

## Architectural Guardrails (Day-1 Non-Negotiables)

1. **Harness detects, model forges:** Never run an always-on skill on every prompt (burns tokens and adds trigger competitor #94). Use 0-token `SessionEnd`/`PreCompact` hooks + idle nightly miner + explicit 1-line `skill-candidate add` rule.
2. **Zero-sum ambient budget:** With 93 skills installed, a new global ambient skill only enters if another is demoted to project-local / manual, or stays under the 16k header cap with zero high-similarity sibling collisions.
3. **3-uses / 2-repos admission rule:** Prevents overfitting to a single project and stops one-off "anti-skills".
4. **Distill from real transcripts + cross-model eval:** Never ask an LLM to author a skill from abstract prior knowledge; distill from the real working transcript and test execution with a **different** model family than the author.
5. **Read-only Radar:** Web-fetched spec updates are untrusted input; the Radar only opens a reviewable proposal and patch diff for human approval, never writes skills automatically.

## Unverified Gaps & Next Steps

- Live inspection of current invocation counts per skill in Claude/Codex/agy logs has not yet been run (different log schemas across harnesses; start with Claude JSONL in Phase 1).
- Exact local path/version of `skills-ref` CLI not yet installed on this host (Phase 1 can implement structural/frontmatter/budget/TF-IDF/syntax checks in Rust natively without external dependency).
