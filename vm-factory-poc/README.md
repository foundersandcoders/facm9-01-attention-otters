# Software factory: Phase 0 pipeline (POC)

Turns a GitHub issue into a verified commit with no manual coding:

```
issue ──read──▶ spec ──▶ implement ──▶ verify ──pass──▶ commit on factory/issue-N ──(--publish)──▶ push + draft PR + issue comment
                 │        (subagent)    │  checks + verifier subagent
                 │            ▲         │
     no spec? ─▶ spec agent   └─fail────┘  (feedback loop, FACTORY_MAX_ATTEMPTS, default 2)
     infers criteria
```

Each agent is a separate headless Claude Code run (`claude -p`) with its own prompt, tool allowlist and JSON output schema:

| Agent | Tools | Output (`schemas/`) |
|---|---|---|
| **spec**: only for issues without a spec | read-only | acceptance criteria + assumptions |
| **implementer**: writes code and tests in an isolated worktree | Read/Edit/Write/Bash, no git commit/push, no `gh` | summary, files, check command |
| **verifier**: independent; never sees the implementer's reasoning | read-only, plus running tests | pass/fail for each criterion, with evidence and feedback |

The pipeline, not an agent, does the git operations. It commits only when **both** gates pass: the check command exits 0 **and** the verifier marks every criterion as met. Every agent follows [`constitution.md`](constitution.md), the project's shared rules (code in `app/`, tests required, no persistence, and so on).

## Run it

```bash
./vm-factory-poc/factory.sh read 3               # show how issue #3 is parsed (no agents, free)
./vm-factory-poc/factory.sh run 3                # full pipeline, local commit only
./vm-factory-poc/factory.sh run 3 --publish      # + push branch, draft PR, comment + labels on the issue
./vm-factory-poc/factory.sh watch --publish      # poll for issues labelled factory:ready
```

Everything a run produces goes in `.factory/runs/issue-N/`: issue, spec, rendered prompts, raw agent output, diffs, check logs and verdicts. The code goes in the worktree `.factory/worktrees/issue-N` on branch `factory/issue-N`.

## Triggering from a "ready" issue

The **`factory:ready` label** is the human gate that says "this issue is ready for the factory". There are two ways to react to it:

1. **GitHub Actions** ([`.github/workflows/factory.yml`](../.github/workflows/factory.yml)): adding the label fires the job, which installs Claude Code and runs `factory.sh run <n> --publish`. It needs the repo secret `ANTHROPIC_API_KEY`. You can also start it by hand with *Run workflow* (`workflow_dispatch`).
2. **Team box** (`factory.sh watch --publish`): polls every 60s using your local `gh` and `claude` logins. Nothing needs to be added to GitHub.

Labels show where an issue is in the pipeline: `factory:ready` → `factory:in-progress` → `factory:done` | `factory:failed` | `factory:needs-spec`.
The second human gate is **merging the draft PR**.

## What happens with and without a spec

The factory decides which spec mode an issue is in (`factory.sh read N` shows this):

| Issue body | Mode | What happens |
|---|---|---|
| Links a spec file, e.g. `Spec: specs/001-hello-pet/spec.md` | `linked` | The spec file from the repo is appended to the issue and used as the spec |
| Has a `## Acceptance criteria` section with `- [ ]` items | `inline` | Those checkboxes become the criteria the verifier checks |
| Neither (like #3, "Hello world 🍉", empty body) | `freeform` | The **spec agent** infers 2–5 testable criteria, labels them "inferred" and continues. With `FACTORY_REQUIRE_SPEC=1` it stops instead, comments, and labels the issue `factory:needs-spec` |

### Walkthrough: an issue *with* a spec

Using [`examples/hello-pet-issue.json`](examples/hello-pet-issue.json) (the Phase 0 "hello pet" feature), real run:

```bash
FACTORY_ISSUE_JSON=vm-factory-poc/examples/hello-pet-issue.json ./vm-factory-poc/factory.sh run 9001
```

1. **Read**: issue loaded (here from the JSON file; normally `gh issue view`).
2. **Workspace**: a fresh worktree on `factory/issue-9001` from `origin/main`.
3. **Spec**: `inline` mode, with 4 criteria taken word for word from the checkboxes. No spec agent is needed.
4. **Implement**: the implementer built `app/index.html`, `src/pet.js`, `src/store.js`, `src/main.js` and `test/hello-pet.test.js` (one test per criterion), and reported `cd app && npm test` as its check command.
5. **Verify**: the pipeline ran `cd app && npm test` itself (exit 0). The verifier then checked the diff against each criterion and the constitution: ✓ ✓ ✓ ✓ ✓.
6. **Commit**: `factory: Hello pet … (#9001)`. The message lists the verified criteria and `Closes #N`. With `--publish`, the branch is pushed, a draft PR opens and the issue gets a ✅ checklist comment.

Took about 1 minute and about $0.45. If verification had failed, the verifier's feedback and the unmet criteria would have gone back to a second implementer attempt. If that attempt failed too, the issue is labelled `factory:failed`, gets a comment explaining why, and its worktree is kept for a human to look at.

### Walkthrough: issue #3 (no spec)

The spec agent inferred 5 criteria (an `app/index.html` that renders `greeting()` → "Hello world 🍉", tests, `npm test`, nothing changed outside `app/`). The run then went through implement → verify → commit in the same way.

## Config (env vars)

`FACTORY_REPO`, `FACTORY_BASE` (main), `FACTORY_MODEL`, `FACTORY_MAX_ATTEMPTS` (2), `FACTORY_BUDGET_USD` (3, for each agent call), `FACTORY_CHECK_CMD` (overrides the implementer's check command; recommended once `app/` has a fixed test command), `FACTORY_REQUIRE_SPEC` (0), `FACTORY_STATE_DIR` (`<repo>/.factory`), `FACTORY_ISSUE_JSON` (offline demo).

Don't put `FACTORY_STATE_DIR` under `~/.claude`: Claude Code treats that path as sensitive and blocks the implementer's writes there.

## Not done yet (next steps against phase-0-pipeline.md)

- Plan/tasks stages (Spec Kit `plan.md` / `tasks.md`) between spec and implement. Today one implementer handles the whole spec.
- CI on factory PRs (the PR is opened with `GITHUB_TOKEN`, so it won't trigger other workflows; use a GitHub App token).
- Preview deploy for each PR; cost reporting for each run in the PR body.
