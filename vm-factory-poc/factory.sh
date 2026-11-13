#!/usr/bin/env bash
# Software factory, Phase 0 POC.
#
#   GitHub issue ──read──▶ spec ──▶ implement (subagent) ──▶ verify (checks + verifier subagent)
#                                        ▲                          │ fail (feedback, retry)
#                                        └──────────────────────────┘
#                                                                   │ pass
#                                                                   ▼
#                                                     commit on factory/issue-N
#                                                     [--publish: push, draft PR, issue comment]
#
# Usage:
#   factory.sh run   <issue-number> [--publish]   # one issue, end to end
#   factory.sh watch [--publish] [--interval S]   # poll for issues labelled factory:ready
#   factory.sh read  <issue-number>               # just show how the issue is parsed (no agents)
#
# Env (all optional):
#   FACTORY_REPO          owner/name           (default: from git remote origin)
#   FACTORY_BASE          base branch          (default: main)
#   FACTORY_MODEL         model for agents     (default: CLI default)
#   FACTORY_MAX_ATTEMPTS  implement→verify loops (default: 2)
#   FACTORY_BUDGET_USD    per-agent-call spend cap (default: 3)
#   FACTORY_CHECK_CMD     force the check command instead of the one the implementer reports
#   FACTORY_REQUIRE_SPEC  1 = refuse issues without a spec (default: 0, infer criteria instead)
set -euo pipefail

FACTORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$FACTORY_DIR" rev-parse --show-toplevel)"
# If we're inside a linked worktree, put state in the main checkout so runs are shared.
COMMON_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir)"
MAIN_ROOT="$(dirname "$COMMON_DIR")"
STATE_DIR="${FACTORY_STATE_DIR:-$MAIN_ROOT/.factory}"

REPO="${FACTORY_REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)}"
BASE="${FACTORY_BASE:-main}"
MAX_ATTEMPTS="${FACTORY_MAX_ATTEMPTS:-2}"
BUDGET="${FACTORY_BUDGET_USD:-3}"
REQUIRE_SPEC="${FACTORY_REQUIRE_SPEC:-0}"
CONSTITUTION="${FACTORY_CONSTITUTION:-$FACTORY_DIR/constitution.md}"

LABEL_READY="factory:ready"
LABEL_RUNNING="factory:in-progress"
LABEL_DONE="factory:done"
LABEL_FAILED="factory:failed"
LABEL_NEEDS_SPEC="factory:needs-spec"

PUBLISH=0

log()  { printf '\033[1;36m[factory %s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '\033[1;31m[factory] %s\033[0m\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "missing dependency: $1"; }

# ───────────────────────────── agent dispatch ─────────────────────────────
# run_agent <role> <workdir> <prompt-file> <schema-file> <out-json> <allowed-tools> [disallowed-tools]
# Launches a headless Claude Code subagent; its structured answer lands in <out-json>.
run_agent() {
  local role="$1" wd="$2" prompt="$3" schema="$4" out="$5" allowed="$6" disallowed="${7:-}"
  local raw="${out%.json}.raw.json"
  local args=(-p "$(cat "$prompt")"
              --output-format json
              --json-schema "$(cat "$schema")"
              --allowedTools "$allowed"
              --permission-mode acceptEdits
              --max-budget-usd "$BUDGET")
  [[ -n "$disallowed" ]] && args+=(--disallowedTools "$disallowed")
  [[ -n "${FACTORY_MODEL:-}" ]] && args+=(--model "$FACTORY_MODEL")
  log "  ↳ dispatching $role agent (cwd: ${wd#$MAIN_ROOT/})"
  ( cd "$wd" && claude "${args[@]}" ) >"$raw" 2>"${out%.json}.stderr" || true
  if ! jq -e '.structured_output' "$raw" >/dev/null 2>&1; then
    log "  ✗ $role agent returned no structured output (see $raw)"
    echo '{}' >"$out"; return 1
  fi
  jq '.structured_output' "$raw" >"$out"
  local denied; denied="$(jq '.permission_denials | length' "$raw")"
  (( denied > 0 )) && log "  ⚠ $role agent had $denied tool call(s) denied: $(jq -r '[.permission_denials[].tool_name] | unique | join(", ")' "$raw")"
  log "  ✓ $role agent done (\$$(jq -r '.total_cost_usd // 0 | . * 100 | round / 100' "$raw"))"
}

# ───────────────────────────── stage 1: read issue ─────────────────────────────
read_issue() {
  local n="$1" dir="$2"
  if [[ -n "${FACTORY_ISSUE_JSON:-}" ]]; then   # offline/demo: use a local issue file instead of GitHub
    jq '{comments: []} + .' "$FACTORY_ISSUE_JSON" >"$dir/issue.json"
  else
  gh issue view "$n" -R "$REPO" --json number,title,body,labels,state,url,comments >"$dir/issue.json" \
    || die "cannot read issue #$n in $REPO"
  fi
  jq -r '"# #\(.number): \(.title)\n\n\(.body)\n" +
         (if (.comments|length)>0 then "\n## Comments\n" + ([.comments[] | "- @\(.author.login): \(.body)"] | join("\n")) else "" end)' \
     "$dir/issue.json" >"$dir/issue.md"
}

# ─────────────────────── stage 2: classify (spec or freeform) ───────────────────────
# Sets SPEC_MODE = linked | inline | freeform, and writes $dir/spec.md
classify_issue() {
  local dir="$1" wt="$2" body linked
  body="$(jq -r '.body // ""' "$dir/issue.json")"
  linked="$(grep -oE 'specs/[A-Za-z0-9._/-]+\.md' <<<"$body" | head -1 || true)"
  if [[ -n "$linked" && -f "$wt/$linked" ]]; then
    SPEC_MODE=linked
    { cat "$dir/issue.md"; echo; echo "## Linked spec: $linked"; echo; cat "$wt/$linked"; } >"$dir/spec.md"
  elif grep -qiE '^#{1,4}[[:space:]]*acceptance criteria' <<<"$body"; then
    SPEC_MODE=inline
    cp "$dir/issue.md" "$dir/spec.md"
  else
    SPEC_MODE=freeform
    cp "$dir/issue.md" "$dir/spec.md"
  fi
  echo "$SPEC_MODE" >"$dir/spec_mode"
}

# Pulls "- [ ] ..." items out of the spec (used for the report; agents read the full spec).
extract_criteria() {
  grep -E '^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+' "$1" | sed -E 's/^[[:space:]]*[-*][[:space:]]+\[[ xX]\][[:space:]]+//' || true
}

# ───────────────────────────── helpers ─────────────────────────────
render() { # render <template> <out> : substitutes {{VARS}} from the environment
  python3 - "$1" "$2" <<'PY'
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src).read()
text = re.sub(r"\{\{(\w+)\}\}", lambda m: os.environ.get(m.group(1), ""), text)
open(dst, "w").write(text)
PY
}

gh_label() { # gh_label <issue> <add> [remove]
  (( PUBLISH )) || return 0
  local args=(--add-label "$2"); [[ -n "${3:-}" ]] && args+=(--remove-label "$3")
  gh issue edit "$1" -R "$REPO" "${args[@]}" >/dev/null 2>&1 || true
}

ensure_labels() {
  (( PUBLISH )) || return 0
  for l in "$LABEL_READY:0e8a16" "$LABEL_RUNNING:fbca04" "$LABEL_DONE:5319e7" "$LABEL_FAILED:d93f0b" "$LABEL_NEEDS_SPEC:c5def5"; do
    gh label create "${l%%:*}" -R "$REPO" --color "${l##*:}" >/dev/null 2>&1 || true
  done
}

# ───────────────────────────── the pipeline ─────────────────────────────
run_issue() {
  local n="$1"
  local run_dir="$STATE_DIR/runs/issue-$n" wt="$STATE_DIR/worktrees/issue-$n" branch="factory/issue-$n"
  local SPEC_MODE check_cmd="" check_rc=0
  mkdir -p "$run_dir"; rm -f "$run_dir"/status
  log "━━ issue #$n ($REPO) → $run_dir"

  # 1. READ
  log "[1/6] read issue"
  read_issue "$n" "$run_dir"
  log "  title: $(jq -r .title "$run_dir/issue.json")"
  ensure_labels
  gh_label "$n" "$LABEL_RUNNING" "$LABEL_READY"

  # 2. WORKSPACE — isolated worktree on a fresh branch from origin/$BASE
  log "[2/6] workspace: $branch"
  git -C "$MAIN_ROOT" fetch -q origin "$BASE"
  if [[ -d "$wt" ]]; then git -C "$MAIN_ROOT" worktree remove --force "$wt"; fi
  git -C "$MAIN_ROOT" worktree add -q -B "$branch" "$wt" "origin/$BASE"

  # 3. SPEC — use the issue's spec, or infer acceptance criteria if there is none
  classify_issue "$run_dir" "$wt"
  log "[3/6] spec mode: $SPEC_MODE"
  export ISSUE_NUMBER="$n" ISSUE_TITLE="$(jq -r .title "$run_dir/issue.json")"
  export CONSTITUTION_TEXT="$(cat "$CONSTITUTION" 2>/dev/null || echo '(none)')"
  if [[ "$SPEC_MODE" == freeform ]]; then
    if [[ "$REQUIRE_SPEC" == 1 ]]; then
      log "  ✗ no spec and FACTORY_REQUIRE_SPEC=1 — stopping"
      gh_label "$n" "$LABEL_NEEDS_SPEC" "$LABEL_RUNNING"
      (( PUBLISH )) && gh issue comment "$n" -R "$REPO" --body "🏭 Factory: this issue has no spec (no \`## Acceptance criteria\` section and no \`specs/…/spec.md\` link). Add one and re-apply \`$LABEL_READY\`." >/dev/null
      echo needs-spec >"$run_dir/status"; return 2
    fi
    export SPEC_TEXT="$(cat "$run_dir/spec.md")"
    render "$FACTORY_DIR/prompts/spec.md" "$run_dir/prompt.spec.md"
    run_agent spec "$wt" "$run_dir/prompt.spec.md" "$FACTORY_DIR/schemas/spec.json" "$run_dir/spec.out.json" \
      "Read Glob Grep" || die "spec agent failed"
    { cat "$run_dir/spec.md"; echo; echo "## Acceptance criteria (inferred by the factory — no spec was provided)";
      jq -r '.acceptance_criteria[] | "- [ ] " + .' "$run_dir/spec.out.json"; } >"$run_dir/spec.full.md"
    mv "$run_dir/spec.full.md" "$run_dir/spec.md"
  fi
  extract_criteria "$run_dir/spec.md" >"$run_dir/criteria.txt"
  log "  criteria ($(wc -l <"$run_dir/criteria.txt")):"; sed 's/^/     • /' "$run_dir/criteria.txt" >&2
  export SPEC_TEXT="$(cat "$run_dir/spec.md")"

  # 4+5. IMPLEMENT → VERIFY loop
  local attempt=1 verdict=fail
  export FEEDBACK=""
  while (( attempt <= MAX_ATTEMPTS )); do
    log "[4/6] implement (attempt $attempt/$MAX_ATTEMPTS)"
    export ATTEMPT="$attempt"
    render "$FACTORY_DIR/prompts/implement.md" "$run_dir/prompt.implement.$attempt.md"
    run_agent implementer "$wt" "$run_dir/prompt.implement.$attempt.md" "$FACTORY_DIR/schemas/implement.json" \
      "$run_dir/implement.$attempt.json" \
      "Read Edit Write Glob Grep Bash" \
      "Bash(git commit:*) Bash(git push:*) Bash(git reset:*) Bash(git checkout:*) Bash(gh:*) Bash(rm -rf:*)" || true

    log "[5/6] verify (attempt $attempt)"
    # 5a. deterministic gates
    git -C "$wt" add -A
    if git -C "$wt" diff --cached --quiet; then
      log "  ✗ no changes produced"
      export FEEDBACK="Previous attempt produced no file changes at all."
      attempt=$((attempt+1)); continue
    fi
    git -C "$wt" diff --cached --stat >"$run_dir/diffstat.$attempt.txt"
    git -C "$wt" diff --cached >"$run_dir/diff.$attempt.patch"
    local check_cmd="${FACTORY_CHECK_CMD:-$(jq -r '.check_command // ""' "$run_dir/implement.$attempt.json")}"
    local check_rc=0
    if [[ -z "$check_cmd" ]]; then
      echo "(no check command reported)" >"$run_dir/check.$attempt.log"; check_rc=1
    else
      log "  running checks: $check_cmd"
      ( cd "$wt" && timeout 600 bash -c "$check_cmd" ) >"$run_dir/check.$attempt.log" 2>&1 || check_rc=$?
    fi
    log "  checks exit code: $check_rc"

    # 5b. independent verifier agent — read-only, judges the diff against each criterion
    export CHECK_CMD="$check_cmd" CHECK_RC="$check_rc"
    export CHECK_LOG="$(tail -c 6000 "$run_dir/check.$attempt.log")"
    export DIFF_TEXT="$(head -c 60000 "$run_dir/diff.$attempt.patch")"
    export IMPL_SUMMARY="$(jq -r '.summary // "(none)"' "$run_dir/implement.$attempt.json")"
    render "$FACTORY_DIR/prompts/verify.md" "$run_dir/prompt.verify.$attempt.md"
    run_agent verifier "$wt" "$run_dir/prompt.verify.$attempt.md" "$FACTORY_DIR/schemas/verdict.json" \
      "$run_dir/verdict.$attempt.json" \
      "Read Glob Grep Bash(git diff:*) Bash(git status:*) Bash(ls:*) Bash(cat:*) Bash(npm test:*) Bash(node --test:*) Bash(cd app && npm test)" \
      "Edit Write" || true
    jq -r '.criteria[]? | (if .met then "     ✓ " else "     ✗ " end) + .criterion' "$run_dir/verdict.$attempt.json" >&2 || true

    if [[ "$check_rc" == 0 ]] && jq -e '.pass == true' "$run_dir/verdict.$attempt.json" >/dev/null; then
      verdict=pass; cp "$run_dir/verdict.$attempt.json" "$run_dir/verdict.json"; break
    fi
    log "  ✗ verification failed"
    export FEEDBACK="Checks exit code: $check_rc (command: ${check_cmd:-none}).
Verifier feedback: $(jq -r '.feedback // "none"' "$run_dir/verdict.$attempt.json")
Unmet criteria:
$(jq -r '.criteria[]? | select(.met|not) | "- " + .criterion + " — " + .evidence' "$run_dir/verdict.$attempt.json")"
    cp "$run_dir/verdict.$attempt.json" "$run_dir/verdict.json"
    attempt=$((attempt+1))
  done

  if [[ "$verdict" != pass ]]; then
    log "✗ issue #$n failed after $MAX_ATTEMPTS attempt(s); worktree kept at $wt"
    gh_label "$n" "$LABEL_FAILED" "$LABEL_RUNNING"
    (( PUBLISH )) && gh issue comment "$n" -R "$REPO" --body "🏭 Factory run **failed** after $MAX_ATTEMPTS attempt(s).

$(printf '%s\n' "$FEEDBACK")" >/dev/null
    echo failed >"$run_dir/status"; return 1
  fi

  # 6. COMMIT (+ optional publish)
  log "[6/6] commit"
  local msg="$run_dir/commit-msg.txt"
  {
    echo "factory: $ISSUE_TITLE (#$n)"; echo
    jq -r '.summary // ""' "$run_dir/implement.$((attempt)).json"; echo
    echo "Spec mode: $SPEC_MODE · attempts: $attempt · checks: \`$check_cmd\` (exit 0)"; echo
    echo "Verified acceptance criteria:"
    jq -r '.criteria[] | "- [x] " + .criterion' "$run_dir/verdict.json"; echo
    echo "Closes #$n"; echo
    echo "Co-Authored-By: Claude <noreply@anthropic.com>"
  } >"$msg"
  git -C "$wt" commit -q -F "$msg"
  local sha; sha="$(git -C "$wt" rev-parse --short HEAD)"
  log "  ✓ committed $sha on $branch"

  if (( PUBLISH )); then
    git -C "$wt" push -q -u origin "$branch" --force-with-lease
    local pr_url
    pr_url="$(gh pr create -R "$REPO" --draft --base "$BASE" --head "$branch" \
      --title "factory: $ISSUE_TITLE (#$n)" --body-file "$msg" 2>/dev/null \
      || gh pr view "$branch" -R "$REPO" --json url -q .url)"
    gh issue comment "$n" -R "$REPO" --body "🏭 Factory run **passed** verification → draft PR: $pr_url

$(jq -r '.criteria[] | "- ✅ " + .criterion' "$run_dir/verdict.json")" >/dev/null
    gh_label "$n" "$LABEL_DONE" "$LABEL_RUNNING"
    log "  ✓ pushed, draft PR: $pr_url"
  else
    log "  (local only — re-run with --publish to push, open a draft PR and comment on the issue)"
  fi
  echo "passed $sha" >"$run_dir/status"
  log "━━ done. inspect: git -C $wt show --stat HEAD"
}

# ───────────────────────────── commands ─────────────────────────────
cmd_read() {
  local n="$1"; local dir="$STATE_DIR/runs/issue-$n"; mkdir -p "$dir"
  read_issue "$n" "$dir"; classify_issue "$dir" "$MAIN_ROOT"
  cat "$dir/spec.md"; echo "──"; echo "spec mode: $SPEC_MODE"
  echo "criteria found: $(extract_criteria "$dir/spec.md" | wc -l)"
  [[ "$SPEC_MODE" == freeform ]] && echo "→ no spec: the factory would infer acceptance criteria (or stop if FACTORY_REQUIRE_SPEC=1)"
  return 0
}

cmd_watch() {
  local interval=60
  while (( $# )); do case "$1" in --interval) interval="$2"; shift;; esac; shift; done
  log "watching $REPO for issues labelled '$LABEL_READY' every ${interval}s (publish=$PUBLISH)"
  while true; do
    for n in $(gh issue list -R "$REPO" --label "$LABEL_READY" --state open --json number -q '.[].number'); do
      # without --publish the label isn't removed, so remember what we've already run
      [[ -f "$STATE_DIR/runs/issue-$n/status" ]] && (( ! PUBLISH )) && continue
      run_issue "$n" || log "issue #$n did not pass"
    done
    sleep "$interval"
  done
}

main() {
  need gh; need jq; need git; need python3
  local cmd="${1:-}"; shift || true
  local rest=()
  for a in "$@"; do [[ "$a" == --publish ]] && PUBLISH=1 || rest+=("$a"); done
  set -- "${rest[@]+"${rest[@]}"}"
  [[ -n "$REPO" ]] || die "cannot determine repo; set FACTORY_REPO=owner/name"
  case "$cmd" in
    run)   need claude; [[ -n "${1:-}" ]] || die "usage: factory.sh run <issue> [--publish]"; run_issue "$1";;
    watch) need claude; cmd_watch "$@";;
    read)  [[ -n "${1:-}" ]] || die "usage: factory.sh read <issue>"; cmd_read "$1";;
    *)     sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//';;
  esac
}
main "$@"
