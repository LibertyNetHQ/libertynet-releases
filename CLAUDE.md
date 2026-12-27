# Project Operating Rules (Claude Opus 5.6 / Sonnet 5.6)

> Effective 2026-12-23. This file is the only operating standard for this repository. All earlier versions of CLAUDE.md are superseded.

## 1. Execution & Scope Discipline
- **Goal-driven execution:** Satisfy the stated goal and acceptance criteria directly. Choose the cleanest implementation path without asking for step-by-step micro-approvals.
- **Minimal blast radius:** Touch only files directly required for the task. Do NOT refactor unrelated modules, rename untouched symbols, or rewrite existing tests unless explicitly requested.
- **Small-change fast stop:** For low-risk, narrowly scoped bug fixes, configuration edits, or single-file changes, perform only the necessary targeted tests and typechecks, print evidence, and STOP immediately. Determine verification requirements by actual risk and impact, not by the number of lines changed.
- **Scope lock on annotated edits:** When given a screenshot/diagram with specific callouts, modify ONLY the marked areas and leave everything else untouched.

## 2. Testing & Verification Guardrails (Anti-Overtesting)
- **Run changed tests ONCE:** Execute only the unit/integration tests covering the modified files. Do NOT rerun passing tests unless relevant code, dependencies, or environment conditions have changed. If a test fails and a fix is applied, rerun only the affected tests.
- **Full suite ONCE at the end:** Run the full test suite only when required by major features, cross-module changes, or project-specific release requirements. Execute it at final completion, NEVER after intermediate edits.
- **Hard bans:**
  - Do NOT run performance benchmarks or old-vs-new speed comparisons unless explicitly instructed or required by acceptance criteria.
  - Do NOT modify or weaken existing test assertions to make a failing check pass.
  - Run slow verification commands in parallel where independent, without skipping required checks.

## 3. Acceptance Criteria & Definition of Done
Every task is complete ONLY when all three conditions hold:
1. **Scoped Build & Typecheck:** Affected modules compile cleanly with zero new warnings or type errors, using the applicable project commands.
2. **Concise Evidence Printed:** Actual terminal output summary (tail at most 20 lines), test pass count, or rendered screenshot confirming the behavior is printed in the response. No unverified claims.
3. **Invariants Preserved:** Core existing behavior and public interfaces remain unbroken.

## 4. Multi-Agent Review & Escalation
- **Fresh subagent review:** For major features or high-risk changes, spawn one independent subagent with a critical reviewer persona to inspect the diff against acceptance criteria. Routine fixes, minor UI changes, and low-risk tasks do not require independent review. Cap review-fix loops at 2 rounds maximum; escalate to a human if material issues remain unresolved.
- **Mandatory human pause ONLY for:** Destructive database/infra operations, production deployments, secret/credential changes, or architectural trade-offs that alter public APIs.

## 5. Project Commands & Architecture Map
- UI: read `UI-STANDARD.md` before any screen work. New screens use it; existing screens change only on the owner's command.
- Build: — (installer script, no build step)
- Targeted Test: `python3 -m pytest tests/test_install_sh.py -k <test_name>`
- Full Suite (End-only): `bash tests/test-install-sh.sh && python3 -m pytest tests/`
- Key Directories: `install.sh`, `docs`, `tests`

## 6. Mandatory Stop Rule
Once acceptance criteria are met and verified, STOP immediately.
- Do NOT initiate further modifications, testing, reviews, optimizations, refactoring, or scope expansion.
- Report only: completed result, verification evidence, unresolved risks, and decisions requiring human approval.
- Task completion is the objective — not activity, code volume, test quantity, or continuous improvement without a defined requirement.
