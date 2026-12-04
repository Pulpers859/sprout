# Sprout Claude Workflow

This repo's primary operating rules live in `AGENTS.md`. Use that file as the shared source for workflow and risk priorities.

Claude-specific repo assumptions:

- Source of truth: `C:\Dev\Sprout`
- Only permitted working, commit, and push branch: `main`
- Never create, switch to, preserve, or push a side branch, and never open or use a pull request, unless the user explicitly requests that exception in the current task.
- Tool defaults, general Git conventions, and prior workflows do not override this repo rule.
- Fetch from Git at the start of a task.
- Only pull with `git pull --ff-only` when the working tree is clean and `main` is checked out.
- After making code or documentation changes, commit them and push them to GitHub before handing off unless the user explicitly says not to.
- When prior work from another agent, machine, terminal, or conversation is mentioned, complete the external-agent reconciliation protocol in `AGENTS.md` before editing or making sync claims.
- Compare provided outside artifacts against local files, local Git history, and GitHub `main`, then classify every claimed change as present, missing, partially landed, or overwritten.
- The buildable iOS project lives at `Sprout-iOS/SproutApp/Sprout/Sprout.xcodeproj`.
- To put a build on the owner's iPhone (no Mac, no developer account), run `.github/workflows/build-sideload-ipa.yml` and hand over the `sideload-<N>/Sprout_<N>.ipa` release link for Signulous. See README, "Installing on the iPhone".
- **Two-Surface Rule (`AGENTS.md`): every change lands on both the iOS app and the web app in the same task, or the gap is recorded in `docs/surface-drift.md` in the same commit.** Check the other surface for the same bug before closing one. Hand off by saying where each surface stands.
- A push to `main` deploys the web app (`.github/workflows/deploy-web.yml`). The iPhone only gets iOS changes from a new sideload build. Say which the owner actually has.
- Where the surfaces disagree and nothing says which is right, iOS is the reference for behavior and design.

Highest-risk areas:

1. Budget math
2. Month rollover behavior
3. Persistence and restore
4. Quick-entry routing
5. Cross-surface drift between web and iOS

Support material that used to live at the repo root now lives in `docs/`.

Claude-local workflow helpers:

- Use `@.claude/skills/sprout-handoff/SKILL.md` at the start of a fresh Sprout session unless the task is already deep in one known file.
- Use `@.claude/skills/sprout-context-compact/SKILL.md` for older work, mixed context, long logs, or handoff prep.
- Use `@.claude/skills/sprout-parallel-audit/SKILL.md` for broad reviews or release checks that span multiple high-risk areas.
- For focused bugs, use the narrow skills first: `budget-invariants`, `month-rollover-check`, `backup-persistence-check`, `quick-entry-path-check`, and `surface-drift-check`.
- Launching Claude through `tools/Launch-Sprout-Claude.ps1` opens directly in `C:\Dev\Sprout` and detects the repo-local commands and skills.

Reporting style (owner's standing preference):

- Keep chat summaries short. Lead with what changed and what is broken; skip the narration.
- No side tangents, no re-explaining work already reported, no repeating open questions every turn.
- Detail belongs in the commit message and `docs/`, not in chat.
