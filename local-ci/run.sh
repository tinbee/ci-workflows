#!/usr/bin/env bash
# local-ci: CI's checks, then a cold-context review, on one commit, each in a throwaway
# container, before it is pushed. GitHub CI still runs on the push and stays the merge gate;
# this exists so review rounds happen before CI instead of each waiting on a CI run.
#
# A repo runs it through its scripts/local-ci.sh, which extracts local-ci/, review/,
# review-rules/ and go-ci.yml from tinbee/ci-workflows at v1 and sets LOCAL_CI_SHARED to
# that directory. The repo's own part is .local-ci.yml (local-ci/README.md).
#
#   run.sh [--base <ref>] [<commit>]   checks + review (default: HEAD against origin/main)
#   run.sh accept <commit> <reason>    pass a fail-review commit whose findings you judged wrong
#   run.sh pre-push <remote> <url>     the pre-push hook (git's ref lines on stdin)
#   run.sh install-hook                install that hook in this repository
#
# Exit: 0 pass, 1 checks failed, 2 blocking findings, 3 could not run.
# Result: <git common dir>/local-ci/<sha>/result.json; each review's cost, also in
# <git common dir>/local-ci/costs.jsonl.
#
# What each container can reach:
#   checks  the commit; go-ci's or node-pnpm-ci's steps as the commit's own ci.yml configures
#           them, one container per ci.yml job; that job's .local-ci.yml services, on its own
#           --internal network; the Go modules (every module in the commit, and each
#           `go run tool@version` in ci.yml), pre-fetched on the host into a read-only file
#           proxy; and, through a proxy, only the hosts in checks-allow.txt (read-only
#           hosts: vuln.go.dev and the like). For a node-pnpm-ci job, a copy of the repository's pnpm store, which
#           a fetch container filled from the lockfile alone (it alone reaches the npm
#           registry, and runs nothing of the commit's). No credential.
#   review  the commit, its diff, the shared rules and the selected review credential.
#           Only the review container receives the credential. The review tools have
#           read-only access to the snapshot, and the proxy allows only provider hosts.
#
# Env: LOCAL_CI_REVIEWER: claude (default) or codex (signed-in reviewer container).
#      LOCAL_CI_CLAUDE_TOKEN (Claude only): a `claude setup-token` token. It reaches the review
#        container as CLAUDE_CODE_OAUTH_TOKEN; never export it on the host under that name,
#        where it would replace the login of every interactive `claude`.
#      LOCAL_CI_MODEL (opus), LOCAL_CI_EFFORT (high): the review's model, as the label's.
#      LOCAL_CI_GOMODCACHE: optional parent for the run's temporary Go module cache.
#      LOCAL_CI_WORKSPACE_ID: worker workspace identifier, included in the cache key.
#      LOCAL_CI_AUTHORIZED_GOPROXY: trusted directory with one file proxy per worker job.
#      LOCAL_CI_NO_REUSE=1: run every job, even one whose .local-ci.yml `inputs` match a pass.
#      LOCAL_CI_MAX_RUNS (2): how many runs this host does at once; the rest wait for a slot.
#      LOCAL_CI_CPUS (Docker's CPUs / LOCAL_CI_MAX_RUNS): the CPUs one run's containers and
#        image builds share.
#      LOCAL_CI_LOCKS_DIR (~/.cache/local-ci/locks): the runs' and the slots' lock files.
#      LOCAL_CI_TIMEOUT_SECONDS (3600), LOCAL_CI_MEMORY (4g), LOCAL_CI_PIDS (512).
set -Eeuo pipefail
umask 077
# Any unplanned failure is "could not run". Without this, `set -e` exits with the failing
# command's own status, and a 1 or 2 would read as "checks failed" or "blocking findings".
trap 'echo "local-ci: failed at run.sh line $LINENO" >&2; exit 3' ERR

die() {
  echo "local-ci: $*" >&2
  exit 3
}

# macOS tar writes an AppleDouble `._name` beside every file with extended attributes, and a
# checkout has them (com.apple.provenance). In the container they are real files: buf tried to
# compile `._agent.proto`. This stops tar writing them; elsewhere it is ignored.
export COPYFILE_DISABLE=1

results="$(cd "$(git rev-parse --git-common-dir)" && pwd)/local-ci"

lock_result() {
  mkdir -p "$results/$1"
  exec 6>>"$results/$1/run.lock"
  perl -MFcntl=:flock -e 'open(my $h, ">&=", 6) or exit 2; flock($h, LOCK_EX | LOCK_NB) or exit 1' \
    || die "another operation owns the result for $1 (or its lock is unavailable)"
}

cmd=run
case "${1:-}" in
  run | accept | pre-push | install-hook) cmd="$1"; shift ;;
esac

# --- accept: the local equivalent of replying to a review thread and resolving it -------------
if [ "$cmd" = accept ]; then
  [ $# -eq 2 ] || die "usage: accept <commit> <reason>"
  sha="$(git rev-parse --verify "$1^{commit}")"
  lock_result "$sha"
  f="$results/$sha/result.json"
  [ -f "$f" ] || die "no result for $sha; run the checks first"
  # Only a review that ran and found something can be overridden. A failed check is not a
  # judgement call, and an `error` means no review ran: there is no finding to disagree with.
  status="$(jq -r .status "$f")"
  [ "$status" = fail-review ] || die "$sha is '$status'; only a fail-review result can be accepted"
  jq --arg r "$2" --arg at "$(date -u +%FT%TZ)" \
    '.status = "accepted" | .accepted = {reason: $r, at: $at}' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
  echo "local-ci: $sha accepted"
  exit 0
fi

# --- pre-push: refuse a branch whose tip has not passed (or been accepted) --------------------
if [ "$cmd" = pre-push ]; then
  main="refs/remotes/${1:-origin}/main"
  blocked=0
  while read -r _local_ref local_sha remote_ref _remote_sha; do
    # Keyed on what lands on the remote, not the local name: `git push origin HEAD` reports
    # the local ref as `HEAD`, and a push by SHA reports the SHA itself.
    case "$remote_ref" in refs/heads/*) ;; *) continue ;; esac
    # A deletion pushes the all-zero id.
    if [ -z "${local_sha//0/}" ]; then continue; fi
    # Already on main: nothing new to review.
    if git merge-base --is-ancestor "$local_sha" "$main" 2>/dev/null; then continue; fi
    branch="${remote_ref#refs/heads/}"
    status="$(jq -r --arg sha "$local_sha" --arg workflow_sha "${LOCAL_CI_WORKFLOWS_SHA:-}" '
      select(.sha == $sha)
      | if $workflow_sha != "" and .workflow_sha != $workflow_sha then "stale workflow"
        else .status // empty end
      ' "$results/$local_sha/result.json" 2>/dev/null)" || status=""
    case "$status" in
      pass | accepted) ;;
      "")
        echo "local-ci: $branch (${local_sha:0:12}) has no local-ci result. Run: make local-ci" >&2
        blocked=1
        ;;
      *)
        echo "local-ci: $branch (${local_sha:0:12}) is '$status'. See $results/$local_sha/result.json" >&2
        blocked=1
        ;;
    esac
  done
  exit "$blocked"
fi

# --- install-hook: a shim that runs the PUSHING worktree's own scripts/local-ci.sh ------------
if [ "$cmd" = install-hook ]; then
  hooks="$(git rev-parse --git-path hooks)"
  mkdir -p "$hooks"
  hook="$(cd "$hooks" && pwd)/pre-push"
  # A repo that sets core.hooksPath to a directory in its own tree
  # versions its hooks: the shim belongs there as a committed file, not written by this.
  # Inside the git dir (the usual .git/hooks) is not that case, though .git is in the tree.
  gitdir="$(cd "$(git rev-parse --git-common-dir)" && pwd)"
  case "$hook" in
    "$gitdir"/*) ;;
    "$(git rev-parse --show-toplevel)"/*)
      die "this repo keeps its hooks in $(dirname "$hook") (core.hooksPath); commit a pre-push there that runs: exec \"\$(git rev-parse --show-toplevel)/scripts/local-ci.sh\" pre-push \"\$@\""
      ;;
  esac
  mkdir -p "$(dirname "$hook")"
  # rm first: writing through an existing symlink would overwrite the file it points at.
  rm -f "$hook"
  cat > "$hook" <<'EOF'
#!/bin/sh
# Installed by local-ci install-hook (tinbee/ci-workflows local-ci/run.sh). Runs the pushing
# worktree's own scripts/local-ci.sh, so removing a worktree cannot leave it dangling.
h="$(git rev-parse --show-toplevel)/scripts/local-ci.sh"
if [ ! -f "$h" ]; then
  echo "local-ci: this branch has no scripts/local-ci.sh, so the push is not checked" >&2
  exit 0
fi
# By bash, not by the file's mode: a copy that lost its executable bit must not switch the
# check off.
exec bash "$h" pre-push "$@"
EOF
  chmod +x "$hook"
  echo "local-ci: pre-push installed at $hook"
  exit 0
fi

# --- run ---------------------------------------------------------------------------------------
[ -n "${LOCAL_CI_SHARED:-}" ] || die "run this through the repo's scripts/local-ci.sh, which sets LOCAL_CI_SHARED"
shared="$LOCAL_CI_SHARED"
if [ "${LOCAL_CI_DEADLINE_ACTIVE:-}" != 1 ]; then
  command -v perl >/dev/null || die "perl is required to supervise local-ci"
  export LOCAL_CI_DEADLINE_ACTIVE=1
  exec perl "$shared/local-ci/deadline.pl" "${LOCAL_CI_TIMEOUT_SECONDS:-3600}" bash "$0" run "$@"
fi
reviewer="${LOCAL_CI_REVIEWER:-claude}"
EFFORT="${LOCAL_CI_EFFORT:-high}"
repo_name="$(basename -s .git "$(git remote get-url origin 2>/dev/null || git rev-parse --show-toplevel)")"
repo_key="$(printf '%s\n%s\n' "$results" "${LOCAL_CI_WORKSPACE_ID:-}" | git hash-object --stdin)"

base_ref=""
while [ $# -gt 0 ]; do
  case "$1" in
    --base) base_ref="${2:?--base needs a ref}"; shift 2 ;;
    -*) die "unknown option $1" ;;
    *) break ;;
  esac
done
sha="$(git rev-parse --verify "${1:-HEAD}^{commit}")" || die "not a commit: ${1:-HEAD}"
for tool in jq perl; do
  command -v "$tool" >/dev/null || die "$tool is not installed"
done
lock_result "$sha"
out="$results/$sha"
run_id="$(date -u +%FT%TZ)-$$"
resolved_ref="${LOCAL_CI_WORKFLOWS_REF:-v1}"
workflow_sha="${LOCAL_CI_WORKFLOWS_SHA:-}"
set_incomplete_result() {
  jq -n --arg sha "$sha" --arg id "$run_id" --arg status "$1" \
    '{sha: $sha, run_id: $id, status: $status}' > "$out/result.json.tmp"
  mv "$out/result.json.tmp" "$out/result.json"
}
set_incomplete_result running
finish_result() {
  if [ "$(jq -r '.status // empty' "$out/result.json" 2>/dev/null)" = running ]; then
    set_incomplete_result error
  fi
}
trap finish_result EXIT

review_network_allow="$shared/review/local/proxy-allow.txt"
case "$reviewer" in
  claude)
    MODEL="${LOCAL_CI_MODEL:-opus}"
    review_dockerfile=review.Dockerfile
    review_tag=local-ci-review
    review_options=(-e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 -e CLAUDE_CODE_OAUTH_TOKEN)
    [ -n "${LOCAL_CI_CLAUDE_TOKEN:-}" ] || die "LOCAL_CI_CLAUDE_TOKEN is not set (a 'claude setup-token' token)"
    ;;
  codex)
    [ -z "${LOCAL_CI_WORKSPACE_ID:-}${LOCAL_CI_AUTHORIZED_GOPROXY:-}" ] \
      || die "Codex account reviews require a trusted Local CI runner"
    [[ "$EFFORT" =~ ^[a-z]+$ ]] || die "LOCAL_CI_EFFORT must be a Codex reasoning effort"
    cd "$(git rev-parse --show-toplevel)"
    MODEL="${LOCAL_CI_MODEL:-}"
    review_dockerfile=codex.Dockerfile
    review_tag=local-ci-codex-review
    review_network_allow="$shared/review/local/proxy-allow-codex.txt"
    # The outer container holds no host paths. Bubblewrap creates an inner
    # user namespace without gaining capabilities in the outer container.
    review_options=(--cap-drop ALL --security-opt no-new-privileges --security-opt seccomp=unconfined
      --mount 'type=volume,source=local-ci-codex-auth,target=/home/node/.codex')
    ;;
  *) die "LOCAL_CI_REVIEWER must be claude or codex" ;;
esac

for tool in docker jq yq; do
  command -v "$tool" >/dev/null || die "$tool is not installed"
done
docker info >/dev/null 2>&1 || die "docker is not running"

if [ -z "$base_ref" ]; then
  git fetch -q origin main 2>/dev/null \
    || echo "local-ci: could not fetch origin/main; diffing against the local copy" >&2
  base_ref=origin/main
fi
base="$(git merge-base "$base_ref" "$sha")" || die "no merge base between $base_ref and $sha"
[ "$base" != "$sha" ] || die "$sha is already on $base_ref, so there is nothing to review (--base <ref> reviews a range)"

# The branch the commit is on, recorded in state.json while it can still be named: once its PR
# is squash-merged and the branch deleted, no ref contains the commit. The ref given, when it
# is a local branch; else the checked-out branch, when HEAD is this commit; else the nearest
# local branch (`name-rev`, so a commit behind the tip reads `<branch>~<n>`). Empty if none.
branch=""
if [ -n "${1:-}" ] && git show-ref --verify -q "refs/heads/$1"; then
  branch="$1"
elif [ "$sha" = "$(git rev-parse HEAD)" ]; then
  branch="$(git branch --show-current)"
fi
if [ -z "$branch" ]; then
  branch="$(git name-rev --name-only --no-undefined --refs='refs/heads/*' "$sha" 2>/dev/null)" || branch=""
fi

if [ "$sha" = "$(git rev-parse HEAD)" ] && [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "local-ci: uncommitted changes are not part of ${sha:0:12} and are not checked" >&2
fi

# --- what to run: the commit's own .local-ci.yml and ci.yml, go-ci.yml's defaults at v1 -------
# Both files come from the commit, which is untrusted. Each is parsed ONCE with a fixed yq
# expression; every lookup after that is jq with the commit's strings passed as --arg data,
# never spliced into an expression (yq has load() and env(): a crafted job name could read
# host files into the inputs the commit's code is given). Every value that then reaches a
# shell, a docker flag or a path must match a pattern first.
cfg="$(git show "$sha:.local-ci.yml" 2>/dev/null | yq -o json '.')" \
  || die "no readable .local-ci.yml at ${sha:0:12} (local-ci/README.md)"
ci="$(git show "$sha:.github/workflows/ci.yml" 2>/dev/null | yq -o json '.')" \
  || die "no readable .github/workflows/ci.yml at ${sha:0:12}"
must_match() { # <what> <value> <extended regex>
  [[ "$2" =~ $3 ]] || die "$1 '$2' is not of the form $3"
}
must_be_relative_path() { # <what> <value>: inside the tree, no `..`
  must_match "$1" "$2" '^[A-Za-z0-9_.][A-Za-z0-9_./-]*$'
  case "/$2/" in */../*) die "$1 '$2' leaves the repository" ;; esac
}
name_re='^[A-Za-z0-9][A-Za-z0-9_.-]*$'
in_dir() { # <dir> <path>: <path> inside <dir>, without a leading ./ (which git reads as cwd)
  if [ "$1" = . ]; then printf '%s' "$2"; else printf '%s/%s' "$1" "$2"; fi
}

# The caller's `with` over go-ci.yml's own defaults, so a default changed at v1 is the
# default here too.
defaults="$(yq -o json '.on.workflow_call.inputs | map_values(.default)' "$shared/.github/workflows/go-ci.yml")"
# Not `.[$k] // ""`: jq's `//` treats false as missing, so go-ci's `buf: false` came back "".
# Reads the job being planned or run.
input() { jq -r --arg k "$1" '.[$k] | if . == null then "" else tostring end' <<<"$inputs"; }

# plan: the jobs that run here, in ci.yml's order, each with its go-ci inputs and its own part
# of .local-ci.yml. skipped: {job: reason} for the ones .local-ci.yml says stay CI-only.
plan="[]"
skipped="{}"

# A job-level `if:` is GitHub's to evaluate. Two cases have a local answer: `true`, and a job
# that runs only on pull requests, which runs here since a pre-push run stands for the pull
# request the commit becomes. Any other condition stops the run
# rather than being ignored, which would run a main-only or tag-only job on every push. Both
# config shapes call this, so neither can plan a job past it. By presence, not with `//`: jq's
# `//` takes `false` for missing, so `if: false` would have run.
refuse_job_if() { # <ci.yml job>
  local jif norm
  jif="$(jq -r --arg j "$1" '.jobs[$j] | if has("if") then (.if | tostring) else "" end' <<<"$ci")"
  [ -n "$jif" ] || return 0
  norm="$(sed -E 's/^\$\{\{[[:space:]]*//; s/[[:space:]]*\}\}$//; s/[[:space:]]+/ /g' <<<"$jif")"
  case "$norm" in
    true | "github.event_name == 'pull_request'" | 'github.event_name == "pull_request"') ;;
    *) die "ci.yml job '$1' runs only if: $jif, which only GitHub can evaluate (skip: <reason>)" ;;
  esac
}

# A `${{ }}` in what ci.yml passes the workflow is GitHub's to evaluate, not this script's: it
# stops the run, naming the input. Except in env_json, where .local-ci.yml `env` (which wins
# over env_json in any case) can give the variable a value: an expression there stops the run
# only when it has none, as `vars.VITE_API_URL` would otherwise reach a build as that literal.
refuse_expressions() { # <ci.yml job> <its with, as JSON> <its .local-ci.yml settings, as JSON>
  local job="$1" with="$2" jcfg="$3" bad env_json unset
  bad="$(jq -c 'del(.env_json) | to_entries | map(select(.value | tostring | contains("${{"))) | from_entries' <<<"$with")"
  [ "$bad" = "{}" ] || die "ci.yml job '$job' passes a \${{ }} expression, which this cannot evaluate: $bad"
  env_json="$(jq -r '.env_json // "{}" | tostring' <<<"$with")"
  # shellcheck disable=SC2016 # the literal text ${{, not an expansion
  [[ "$env_json" == *'${{'* ]] || return 0
  unset="$(jq -r --argjson set "$(jq -c '.env // {}' <<<"$jcfg")" \
    'to_entries | map(select(. as $e | ($e.value | tostring | contains("${{")) and ($set | has($e.key) | not)) | .key) | join(", ")' \
    <<<"$env_json" 2>/dev/null)" || die "ci.yml job '$job' passes env_json that is not JSON once its \${{ }} expressions are text"
  [ -z "$unset" ] || die "ci.yml job '$job' sets $unset in env_json from a \${{ }} expression, which this cannot evaluate; give each a value under jobs.$job.env in .local-ci.yml"
}

# The toolchain versions the setup actions would install, read from the commit. Each reaches a
# Dockerfile's FROM or RUN lines and an image tag, so each must match a pattern first.
go_version_of() { # <go.mod path>: its toolchain line if it has one, else its go line, as setup-go reads it
  local v
  must_be_relative_path "go version file" "$1"
  v="$(git show "$sha:$1" 2>/dev/null | awk '
    $1 == "go" && go == "" { go = $2 }
    $1 == "toolchain" && $2 ~ /^go[0-9]/ { tc = substr($2, 3) }
    END { print (tc != "" ? tc : go) }')" || v=""
  [ -n "$v" ] || die "no go or toolchain line in $1 at ${sha:0:12}"
  must_match "go version" "$v" '^[0-9]+\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?$'
  printf '%s' "$v"
}
node_version_of() { # <node version file, or ""> <literal version>: as setup-node chooses between them
  local v="$2"
  if [ -n "$1" ]; then
    must_be_relative_path "node version file" "$1"
    v="$(git show "$sha:$1" 2>/dev/null | head -1 | tr -d '[:space:]')" || v=""
    [ -n "$v" ] || die "no node version in $1 at ${sha:0:12}"
  fi
  v="${v#v}"
  must_match "node version" "$v" '^[0-9]+(\.[0-9]+){0,2}$'
  printf '%s' "$v"
}
pnpm_version_of() { # package.json's packageManager, which pnpm/action-setup reads when given no version
  local pm
  pm="$(git show "$sha:package.json" 2>/dev/null | jq -r '.packageManager // ""')" || pm=""
  [[ "$pm" =~ ^pnpm@([0-9]+\.[0-9]+\.[0-9]+)(\+.*)?$ ]] \
    || die "package.json at ${sha:0:12} has no packageManager pnpm@<x.y.z> (it has '$pm'), which pnpm/action-setup needs as well"
  printf '%s' "${BASH_REMATCH[1]}"
}

# .local-ci.yml `skip_inputs`: a command input of the job's workflow that cannot run here, each
# with the reason, as `skip:` is for a whole job (for example, `pnpm audit` needs the npm audit
# API, which the checks do not reach). CI still runs it; the result lists it under the job's
# `skipped_inputs`. Only a `*_command` input the workflow has, so a typo stops the run rather
# than skipping nothing. Taken out of ci.yml's `with` before anything reads it, so a skipped
# command may also be one this could not evaluate.
skip_inputs_of() { # <ci.yml job> <its .local-ci.yml settings> <the workflow's inputs, as JSON>
  local job="$1" bad
  jq -e '(.skip_inputs // {}) | type == "object"' <<<"$2" >/dev/null || die "jobs.$job.skip_inputs must be a map of <input>: <reason>"
  bad="$(jq -r --argjson d "$3" '(.skip_inputs // {}) | keys | map(select((test("^[a-z_]+_command$") | not) or (. as $k | $d | has($k) | not))) | join(", ")' <<<"$2")"
  [ -z "$bad" ] || die "jobs.$job.skip_inputs: $bad is not a command input of the workflow ci.yml job '$job' calls"
  bad="$(jq -r '(.skip_inputs // {}) | to_entries | map(select((.value | type) != "string" or (.value | test("^\\s*$|[\n\r]")))) | map(.key) | join(", ")' <<<"$2")"
  [ -z "$bad" ] || die "jobs.$job.skip_inputs: $bad needs a one-line reason"
  jq -c '.skip_inputs // {}' <<<"$2"
}
announce_skipped_inputs() { # <ci.yml job> <skip_inputs, as JSON>
  jq -r --arg j "$1" 'to_entries[] | "local-ci: ci.yml job \($j): \(.key) left to CI (\(.value))"' <<<"$2" >&2
}

# .local-ci.yml `inputs`: the paths a job reads, so that a commit leaving all of them (and what
# defines the run, see fingerprint) as they were at a commit where the job passed reuses that
# pass instead of running it again. Opt-in: a job without it always runs. Each entry is a file
# or directory, relative to the repository root, and must match the same pattern as every other
# path the commit names; no globs (`*` does not match it), no absolute path, no `.` or `..`
# component, no `//`. A trailing `/` is allowed and dropped. A path the commit does not have is
# fingerprinted as missing, so creating it runs the job. Validated here, with the rest of the
# config, so a bad entry stops the run before anything is built.
inputs_of() { # <ci.yml job> <its .local-ci.yml settings, as JSON>: the cleaned list, as JSON
  local job="$1" p out="[]"
  jq -e 'has("inputs")' <<<"$2" >/dev/null || { printf 'null'; return 0; }
  jq -e '.inputs | type == "array" and length > 0 and all(type == "string" and (test("\n") | not))' <<<"$2" >/dev/null \
    || die "jobs.$job.inputs must be a non-empty list of paths, one line each"
  # A job with skip_inputs is never reused (its pass did not cover those steps), so inputs
  # would do nothing there; say so rather than accept a setting with no effect.
  if jq -e 'has("skip_inputs")' <<<"$2" >/dev/null; then
    die "jobs.$job: a job with skip_inputs always runs, so inputs would do nothing; drop one of them"
  fi
  while IFS= read -r p; do
    p="${p%/}"
    must_be_relative_path "jobs.$job.inputs entry" "$p"
    case "/$p/" in */./* | *//*) die "jobs.$job.inputs entry '$p' must name a path inside the repository, without . or empty components" ;; esac
    # A symlink's object is the link, not what it points to, so a change to the target would
    # never change the fingerprint. --full-tree: the path is from the root, whatever the cwd.
    if [ "$(git ls-tree --full-tree "$sha" -- "$p" | cut -d' ' -f1)" = 120000 ]; then
      die "jobs.$job.inputs entry '$p' is a symlink at ${sha:0:12}; list the path it points to"
    fi
    out="$(jq -c --arg p "$p" '. + [$p]' <<<"$out")"
  done < <(jq -r '.inputs[]' <<<"$2")
  jq -c 'unique' <<<"$out"
}

plan_go_job() { # <ci.yml job> <its .local-ci.yml settings, as JSON>
  local job="$1" jcfg="$2" with after wd go_version skips
  skips="$(skip_inputs_of "$job" "$jcfg" "$defaults")"
  with="$(jq -c --arg j "$job" --argjson s "$skips" '.jobs[$j].with // {} | with_entries(select(.key as $k | $s | has($k) | not))' <<<"$ci")"
  refuse_expressions "$job" "$with" "$jcfg"
  after="$(jq -r '.after // ""' <<<"$jcfg")"
  [ -z "$after" ] || must_be_relative_path "after" "$after"
  inputs="$(jq -c -n --argjson d "$defaults" --argjson w "$with" --arg after "$after" --argjson s "$skips" \
    '$d + $w + {after: $after} + ($s | map_values(""))')"
  announce_skipped_inputs "$job" "$skips"

  # These reach a Dockerfile's RUN lines (as build args), an image tag and git paths.
  must_match "buf" "$(input buf)" '^(true|false)$'
  must_match "govulncheck" "$(input govulncheck)" '^(true|false)$'
  must_match "tidy_check" "$(input tidy_check)" '^(true|false)?$'
  must_match "sqlc_version" "$(input sqlc_version)" '^([0-9]+\.[0-9]+\.[0-9]+)?$'
  must_match "golangci_version" "$(input golangci_version)" '^(v[0-9]+(\.[0-9]+){0,2})?$'
  wd="$(input working_directory)"
  wd="${wd:-.}"
  must_be_relative_path "working_directory" "$wd"
  must_be_relative_path "go_version_file" "$(input go_version_file)"
  go_version="$(go_version_of "$(in_dir "$wd" "$(input go_version_file)")")"

  plan="$(jq -c --arg n "$job" --argjson c "$jcfg" --argjson i "$inputs" --arg wd "$wd" --arg g "$go_version" \
    '. + [{name: $n, kind: "go", cfg: $c, inputs: $i, wd: $wd, go_version: $g}]' <<<"$plan")"
}

plan_node_job() { # <ci.yml job> <its .local-ci.yml settings, as JSON>
  local job="$1" jcfg="$2" with after node_defaults node_version pnpm_version skips
  local wf="$shared/.github/workflows/node-pnpm-ci.yml"
  [ -f "$wf" ] || die "ci.yml job '$job' calls node-pnpm-ci.yml, which this scripts/local-ci.sh does not extract; copy the current consumer-local-ci.sh from tinbee/ci-workflows local-ci/"
  node_defaults="$(yq -o json '.on.workflow_call.inputs | map_values(.default)' "$wf")"
  skips="$(skip_inputs_of "$job" "$jcfg" "$node_defaults")"
  # Not the turbo remote cache's inputs: local-ci runs turbo without it, so whatever expression
  # ci.yml passes for them (`vars.TURBO_API`) has nothing here to stop.
  with="$(jq -c --arg j "$job" --argjson s "$skips" '.jobs[$j].with // {} | del(.turbo_api, .turbo_team) | with_entries(select(.key as $k | $s | has($k) | not))' <<<"$ci")"
  refuse_expressions "$job" "$with" "$jcfg"
  after="$(jq -r '.after // ""' <<<"$jcfg")"
  [ -z "$after" ] || must_be_relative_path "after" "$after"
  inputs="$(jq -c -n --argjson d "$node_defaults" --argjson w "$with" --arg after "$after" --argjson s "$skips" \
    '$d + $w + {after: $after} + ($s | map_values(""))')"
  announce_skipped_inputs "$job" "$skips"

  node_version="$(node_version_of "$(input node_version_file)" "$(input node_version)")"
  pnpm_version="$(pnpm_version_of)"

  plan="$(jq -c --arg n "$job" --argjson c "$jcfg" --argjson i "$inputs" --arg nv "$node_version" --arg pv "$pnpm_version" \
    '. + [{name: $n, kind: "node", cfg: $c, inputs: $i, node_version: $nv, pnpm_version: $pv}]' <<<"$plan")"
}

# A job ci.yml writes inline: its own `run:` steps, in order, with its env. Its setup actions
# say what the image needs (checkout; pnpm/action-setup, setup-node, setup-go and their
# versions). Any other action, an `if:`, a `container:` or a matrix is GitHub's to run, and stops
# the run naming it: its effect cannot be known here. So do services ci.yml gives the job that
# .local-ci.yml does not, since local-ci starts its own (on 127.0.0.1, as CI's are).
plan_inline_job() { # <ci.yml job> <its .local-ci.yml settings, as JSON>
  local job="$1" jcfg="$2" jobj step uses action with file shell wd run stepenv unset k i n
  local node_version="" pnpm_version="" go_version="" steps="[]" local_env
  jobj="$(jq -c --arg j "$job" '.jobs[$j]' <<<"$ci")"
  [ -z "$(jq -r '.after // ""' <<<"$jcfg")" ] || die "jobs.$job: after is for a reusable-workflow job; an inline job runs its own steps"
  for k in container strategy; do
    if jq -e --arg k "$k" 'has($k)' <<<"$jobj" >/dev/null; then die "ci.yml job '$job' sets $k:, which local-ci cannot run (skip: <reason>)"; fi
  done
  if jq -e '(.services // {}) | length > 0' <<<"$jobj" >/dev/null && ! jq -e '(.services // {}) | length > 0' <<<"$jcfg" >/dev/null; then
    die "ci.yml job '$job' has services: give them under jobs.$job.services in .local-ci.yml (local-ci starts them on 127.0.0.1, as CI does)"
  fi
  local_env="$(jq -c '.env // {}' <<<"$jcfg")"
  n="$(jq '(.steps // []) | length' <<<"$jobj")"
  for i in $(seq 0 $((n - 1))); do
    step="$(jq -c --argjson i "$i" '.steps[$i]' <<<"$jobj")"
    if jq -e 'has("if")' <<<"$step" >/dev/null; then die "ci.yml job '$job' step $((i + 1)) has an if:, which only GitHub can evaluate (skip: <reason>)"; fi
    uses="$(jq -r '.uses // ""' <<<"$step")"
    if [ -n "$uses" ]; then
      action="${uses%%@*}"
      with="$(jq -c '.with // {}' <<<"$step")"
      # shellcheck disable=SC2016 # the literal text ${{, not an expansion
      if [[ "$with" == *'${{'* ]]; then die "ci.yml job '$job' passes a \${{ }} expression to $action, which this cannot evaluate"; fi
      case "$action" in
        actions/checkout) ;;
        pnpm/action-setup)
          [ "$(jq -r '.version // ""' <<<"$with")" = "" ] || die "ci.yml job '$job' gives pnpm/action-setup a version; local-ci reads it from package.json's packageManager only"
          pnpm_version="$(pnpm_version_of)" ;;
        actions/setup-node)
          node_version="$(node_version_of "$(jq -r '."node-version-file" // ""' <<<"$with")" "$(jq -r '."node-version" // ""' <<<"$with")")" ;;
        actions/setup-go)
          file="$(jq -r '."go-version-file" // ""' <<<"$with")"
          if [ -n "$file" ]; then
            go_version="$(go_version_of "$file")"
          else
            go_version="$(jq -r '."go-version" // ""' <<<"$with")"
            must_match "go version" "$go_version" '^[0-9]+\.[0-9]+\.[0-9]+$'
          fi ;;
        *) die "ci.yml job '$job' uses $action, which local-ci cannot run (skip: <reason>)" ;;
      esac
      continue
    fi
    run="$(jq -r '.run // ""' <<<"$step")"
    [ -n "$run" ] || die "ci.yml job '$job' step $((i + 1)) has neither run: nor uses:"
    # shellcheck disable=SC2016 # the literal text ${{, not an expansion
    if [[ "$run" == *'${{'* ]]; then die "ci.yml job '$job' step $((i + 1)) runs a \${{ }} expression, which this cannot evaluate"; fi
    shell="$(jq -r '.shell // "default"' <<<"$step")"
    case "$shell" in default | bash | sh) ;; *) die "ci.yml job '$job' step $((i + 1)) runs under $shell; local-ci runs bash and sh" ;; esac
    wd="$(jq -r '."working-directory" // "."' <<<"$step")"
    must_be_relative_path "working-directory" "$wd"
    # The job's env, then the step's, then .local-ci.yml's, which wins: it sets what an
    # expression would have, and what CI's published ports would make different here.
    stepenv="$(jq -c --argjson job "$(jq -c '.env // {}' <<<"$jobj")" '$job + (.env // {})' <<<"$step")"
    unset="$(jq -r --argjson set "$local_env" 'to_entries | map(select(. as $e | ($e.value | tostring | contains("${{")) and ($set | has($e.key) | not)) | .key) | join(", ")' <<<"$stepenv")"
    [ -z "$unset" ] || die "ci.yml job '$job' sets $unset from a \${{ }} expression, which this cannot evaluate; give each a value under jobs.$job.env in .local-ci.yml"
    stepenv="$(jq -c --argjson set "$local_env" '. + $set' <<<"$stepenv")"
    jq -e 'to_entries | all((.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) and ((.value | tostring) | test("[\n\r\u0000]") | not))' <<<"$stepenv" >/dev/null \
      || die "ci.yml job '$job' step $((i + 1)): an env entry is not NAME: one-line value"
    steps="$(jq -c --arg run "$run" --argjson env "$stepenv" --arg wd "$wd" --arg shell "$shell" \
      '. + [{run: $run, env: $env, wd: $wd, shell: $shell}]' <<<"$steps")"
  done
  [ "$(jq length <<<"$steps")" -gt 0 ] || die "ci.yml job '$job' has no run: steps"
  # A runner has Node whether or not the job sets it up; so does this image, at the active LTS.
  node_version="${node_version:-22}"
  inputs="$(jq -c -n --argjson steps "$steps" '{steps: $steps, after: "", commands_text: ($steps | map(.run) | join("\n"))}')"
  plan="$(jq -c --arg n "$job" --argjson c "$jcfg" --argjson i "$inputs" --arg nv "$node_version" --arg pv "$pnpm_version" --arg g "$go_version" \
    '. + [{name: $n, kind: "inline", cfg: $c, inputs: $i, wd: ".", node_version: $nv, pnpm_version: $pv, go_version: $g}]' <<<"$plan")"
}

if jq -e 'has("jobs")' <<<"$cfg" >/dev/null; then
  # `jobs:` names EVERY ci.yml job, as a mirror or as `skip: <reason>`, so a pass says which
  # required checks it stands for. A job ci.yml gains is a stop here until it is listed.
  jq -e '.jobs | type == "object" and length > 0' <<<"$cfg" >/dev/null \
    || die ".local-ci.yml jobs: must map ci.yml job names to their settings"
  for k in ci_job services env after inputs; do
    if jq -e --arg k "$k" 'has($k)' <<<"$cfg" >/dev/null; then
      die ".local-ci.yml has jobs: and a top-level $k; with jobs:, $k goes under its job"
    fi
  done
  ci_jobs="$(jq -r '.jobs // {} | keys_unsorted[]' <<<"$ci")"
  [ -n "$ci_jobs" ] || die "ci.yml at ${sha:0:12} has no jobs"
  stale="$(jq -r --argjson ci "$ci" '.jobs | keys - ($ci.jobs | keys) | join(", ")' <<<"$cfg")"
  [ -z "$stale" ] || die ".local-ci.yml jobs: names $stale, which ci.yml at ${sha:0:12} does not have"
  while IFS= read -r job; do
    # It names containers, networks and log sections.
    must_match "ci.yml job" "$job" "$name_re"
    jq -e --arg j "$job" '.jobs | has($j)' <<<"$cfg" >/dev/null \
      || die "ci.yml job '$job' is not in .local-ci.yml jobs: (settings, {} for none, or skip: <reason>)"
    # `go:` with nothing after it is null: no settings.
    jcfg="$(jq -c --arg j "$job" '.jobs[$j] // {}' <<<"$cfg")"
    jq -e 'type == "object"' <<<"$jcfg" >/dev/null || die "jobs.$job must be a map"
    unknown="$(jq -r 'keys - ["after", "env", "services", "skip", "skip_inputs", "base", "inputs"] | join(", ")' <<<"$jcfg")"
    [ -z "$unknown" ] || die "jobs.$job: unknown key(s) $unknown"
    if jq -e 'has("skip")' <<<"$jcfg" >/dev/null; then
      reason="$(jq -r '.skip | strings' <<<"$jcfg")"
      [ -n "$reason" ] || die "jobs.$job: skip needs a reason"
      [ "$(jq length <<<"$jcfg")" -eq 1 ] || die "jobs.$job is skipped, so it takes no other settings"
      skipped="$(jq -c --arg n "$job" --arg r "$reason" '. + {($n): $r}' <<<"$skipped")"
      continue
    fi
    refuse_job_if "$job"
    # base: true gives an inline job the files of the base commit (the merge base the review
    # diffs against) at ~/work/base, for a check that compares the change with what it changes,
    # as api-compat compares openapi.yaml with the base's. Its sha is LOCAL_CI_BASE_SHA.
    if jq -e 'has("base")' <<<"$jcfg" >/dev/null; then
      jq -e '.base == true' <<<"$jcfg" >/dev/null || die "jobs.$job: base takes true (or leave it out)"
    fi
    reuse_inputs="$(inputs_of "$job" "$jcfg")"
    uses="$(jq -r --arg j "$job" '.jobs[$j].uses // ""' <<<"$ci")"
    if [ -n "$uses" ] && jq -e 'has("base")' <<<"$jcfg" >/dev/null; then
      die "jobs.$job: base is for an inline job; '$job' calls a workflow"
    fi
    case "$uses" in
      "tinbee/ci-workflows/.github/workflows/go-ci.yml@$resolved_ref") plan_go_job "$job" "$jcfg" ;;
      "tinbee/ci-workflows/.github/workflows/node-pnpm-ci.yml@$resolved_ref") plan_node_job "$job" "$jcfg" ;;
      "")
        # An inline job's steps are its own, not a workflow's inputs: skip the job, or move the
        # step into a script it can leave out.
        if jq -e 'has("skip_inputs")' <<<"$jcfg" >/dev/null; then die "jobs.$job: skip_inputs is for a job that calls go-ci.yml or node-pnpm-ci.yml; '$job' is inline"; fi
        plan_inline_job "$job" "$jcfg" ;;
      *) die "ci.yml job '$job' calls $uses, which local-ci cannot run yet (skip: <reason>)" ;;
    esac
    plan="$(jq -c --argjson r "$reuse_inputs" '.[-1].reuse_inputs = $r' <<<"$plan")"
  done <<<"$ci_jobs"
  # review_only: every job is CI-only (skip: <reason>) and the run is the review alone, for a
  # repo whose checks cannot run here (the Terraform repos: private modules over SSH, and
  # `terraform init -upgrade` against the registry). Only with every job skipped, so a job
  # ci.yml gains still stops the run until it is listed, and a job that could run is not
  # silently left out.
  review_only=""
  if jq -e 'has("review_only")' <<<"$cfg" >/dev/null; then
    review_only="$(jq -r '.review_only | strings' <<<"$cfg")"
    [[ -n "$review_only" && "$review_only" != *$'\n'* ]] || die ".local-ci.yml review_only needs a one-line reason"
  fi
  if [ "$(jq length <<<"$plan")" -eq 0 ]; then
    [ -n "$review_only" ] || die "every ci.yml job is skipped, so there is nothing to check (review_only: <reason> runs the review alone)"
  elif [ -n "$review_only" ]; then
    die "review_only is set, but ci.yml job(s) $(jq -r 'map(.name) | join(", ")' <<<"$plan") would run; skip them, or drop review_only"
  fi
else
  jq -e 'has("review_only") | not' <<<"$cfg" >/dev/null || die ".local-ci.yml review_only needs jobs: listing every ci.yml job as skip: <reason>"
  jq -e 'has("inputs") | not' <<<"$cfg" >/dev/null || die ".local-ci.yml inputs needs jobs:, and goes under the job it is for"
  # The first shape: one go-ci job, its settings at the top level, other jobs unchecked.
  job="$(jq -r '.ci_job // ""' <<<"$cfg")"
  if [ -z "$job" ]; then
    job="$(jq -r '.jobs | to_entries[] | select((.value.uses // "") | test("/go-ci\\.yml@")) | .key' <<<"$ci" | head -1)"
  fi
  [ -n "$job" ] || die "ci.yml at ${sha:0:12} has no job calling go-ci.yml (set ci_job in .local-ci.yml)"
  must_match "ci_job" "$job" "$name_re"
  case "$(jq -r --arg j "$job" '.jobs[$j].uses // ""' <<<"$ci")" in
    "tinbee/ci-workflows/.github/workflows/go-ci.yml@$resolved_ref") ;;
    *) die "ci.yml job '$job' does not call the supplied go-ci.yml at $resolved_ref" ;;
  esac
  refuse_job_if "$job"
  plan_go_job "$job" "$(jq -c '{after, env, services} | with_entries(select(.value != null))' <<<"$cfg")"
fi

work="$(mktemp -d)"
GOMODCACHE_HOST=""
ns="local-ci-$repo_name-$$"
started="$(date -u +%FT%TZ)"

# state.json, beside the result: where this run is, for anything watching runs live. `pid` and `ns` (the label on every container this run starts) are what a
# cancel needs: TERM to the pid, `docker rm -f -v` by label. `job`, during the checks, is the
# ci.yml job whose modules, image or checks the phase is. Written whole, via a rename.
job=""
state() { # <phase> [<exit code>]
  jq -n --arg sha "$sha" --arg base "$base" --arg id "$run_id" --arg phase "$1" --argjson pid "$$" --arg ns "$ns" \
    --arg started "$started" --arg at "$(date -u +%FT%TZ)" --arg exit "${2:-}" --arg job "$job" \
    --arg branch "$branch" \
    '{sha: $sha, base: $base, run_id: $id, pid: $pid, ns: $ns, phase: $phase, started: $started, updated: $at}
     + (if $branch == "" then {} else {branch: $branch} end)
     + (if $job == "" then {} else {job: $job} end)
     + (if $exit == "" then {} else {exit: ($exit | tonumber), finished: $at} end)' \
    > "$out/state.json.tmp" && mv "$out/state.json.tmp" "$out/state.json"
}

# The tags local-ci-run:<ns>.<n> keep a run's checks images (prepare_job) until it is over.
remove_run_images() { # <ns>
  docker image ls local-ci-run --format '{{.Tag}}' |
    awk -v p="$1." 'index($0, p) == 1 && substr($0, length(p) + 1) ~ /^[0-9]+$/ { print "local-ci-run:" $0 }' |
    xargs docker image rm >/dev/null 2>&1 || true
}

cleanup() {
  local rc=$?
  finish_result
  job=""
  state "done" "$rc" 2>/dev/null || true
  # -v: a service image that declares a VOLUME (postgres) gets an anonymous one per container,
  # which `rm -f` alone leaves behind on every run (one host had ~1,340). Named volumes, the
  # pnpm store and this run's labelled copies, are not removed by -v.
  docker ps -aq --filter "label=local-ci.run=$ns" | xargs docker rm -f -v >/dev/null 2>&1 || true
  docker network ls -q --filter "label=local-ci.run=$ns" | xargs docker network rm >/dev/null 2>&1 || true
  docker volume ls -q --filter "label=local-ci.run=$ns" | xargs docker volume rm >/dev/null 2>&1 || true
  remove_run_images "$ns"
  rm -rf "$work"
  [ -z "$GOMODCACHE_HOST" ] || rm -rf "$GOMODCACHE_HOST"
  # Still holding its lock, so no sweep can be between taking it and removing this.
  [ -z "${locks:-}" ] || rm -f "$locks/run-$ns"
}
trap cleanup EXIT
# A cancel is a TERM. Bash defers it while a foreground command runs, so a cancel also removes
# this run's containers, which ends that command; then this exits and cleanup records it.
trap 'exit 143' TERM
trap 'exit 130' INT

# --- locks: this run's own, then a slot (at most LOCAL_CI_MAX_RUNS runs on this host at once) --
# Two flock(2) locks on files in LOCAL_CI_LOCKS_DIR (~/.cache/local-ci/locks), each held through
# a descriptor of this shell for the whole run. The kernel drops a flock when the last
# descriptor on its open file closes, however the process ends (SIGKILL, a crash, a closed
# terminal), so a lock is never left taken: no pid file to go stale. Children inherit both
# descriptors, so a docker command still going after its run was killed keeps them until it
# ends, which is right, as its container is still working. perl takes the locks because macOS
# has no flock(1); a lock belongs to the open file, which this shell keeps open after perl exits.
#
#   run-<ns>  fd 8, taken first, before this run creates anything labelled local-ci.run=<ns>.
#             Free means that run is over, which is how the sweep below finds what dead runs
#             left behind.
#   slot-<n>  fd 9, one of LOCAL_CI_MAX_RUNS (default 2). Runs share the host's CPUs: five at
#             once (ci-workflows#91) finished no sooner than in turn, starved timing-sensitive tests into false failures and
#             stalled the desktop. A run waits for a slot once its config is read and checked,
#             and holds it through the images, modules, checks and review.
#
# Both live under $HOME, so the limit is per user of the host, which on a workstation is the host.
max_runs="${LOCAL_CI_MAX_RUNS:-2}"
must_match "LOCAL_CI_MAX_RUNS" "$max_runs" '^[1-9][0-9]{0,2}$'
# CPUs: a run's containers and image builds are all pinned to one set of this many, so
# together they use no more. A per-container quota (`--cpus`) would bound each alone, and a
# run has several.
cpu_info="$(docker info --format '{{.NCPU}} {{.CPUSet}}')" || die "could not ask Docker for its CPUs"
read -r ncpu has_cpuset <<<"$cpu_info"
must_match "Docker's CPU count" "$ncpu" '^[1-9][0-9]{0,3}$'
[ "$has_cpuset" = true ] || die "this Docker cannot pin containers to CPUs"
if [ -n "${LOCAL_CI_CPUS:-}" ]; then
  must_match "LOCAL_CI_CPUS" "$LOCAL_CI_CPUS" '^[1-9][0-9]{0,3}$'
  cpus="$LOCAL_CI_CPUS"
  [ "$cpus" -le "$ncpu" ] || die "LOCAL_CI_CPUS=$cpus is more than Docker's $ncpu CPUs"
else
  cpus=$((ncpu / max_runs))
  [ "$cpus" -gt 0 ] || die "LOCAL_CI_MAX_RUNS=$max_runs leaves a run none of Docker's $ncpu CPUs; lower it or set LOCAL_CI_CPUS"
fi
locks="${LOCAL_CI_LOCKS_DIR:-$HOME/.cache/local-ci/locks}"
command -v perl >/dev/null || die "perl is not installed (it takes local-ci's locks)"
mkdir -p "$locks"
try_lock() { # <fd>: 0 when the open file on <fd> is now locked by this shell
  perl -MFcntl=:flock -e 'open(my $h, ">&=", $ARGV[0]) or exit 2; flock($h, LOCK_EX | LOCK_NB) or exit 1' "$1"
}

# Between this run creating its lock file and locking it, the file is free and labels nothing,
# so another run's sweep (below) can lock it for a moment and remove it. So this waits for the
# lock (a sweep holds one only while it removes what it found), then checks that the file it
# locked is still the one at the path, and starts again on a new file if a sweep removed it.
own_lock() {
  perl -MFcntl=:flock -e '
    open(my $h, ">&=", $ARGV[0]) or exit 2;
    $SIG{ALRM} = sub { exit 1 };
    alarm 30;
    flock($h, LOCK_EX) or exit 1;
    my @held = stat($h);
    my @path = stat($ARGV[1]);
    exit((@path && $held[0] == $path[0] && $held[1] == $path[1]) ? 0 : 3);' 8 "$locks/run-$ns"
}
lock_rc=1
for _ in 1 2 3 4 5; do
  exec 8>>"$locks/run-$ns"
  lock_rc=0
  own_lock || lock_rc=$?
  [ "$lock_rc" -eq 3 ] || break
  exec 8>&-
done
[ "$lock_rc" -eq 0 ] || die "could not lock $locks/run-$ns"

# --- sweep: what runs that died uncleanly left behind -----------------------------------------
# cleanup removes a run's containers, networks, volumes and image tags on its EXIT trap, which a SIGKILL, a
# crash, a closed terminal or a Docker restart skips. Seen: a fetch proxy container orphaned for
# 14 hours, pnpm volumes long after their run. Every run first removes resources for
# a run that has ended. A run with a lock has ended when its lock can be taken.
# For legacy runs without a lock, require ESRCH for the PID. Permission errors
# leave the resources alone. A reused
# pid can only make a dead run look alive, which keeps its leftovers a while longer, never the
# reverse.
sweep_run() { # <ns>: remove everything labelled or tagged for it
  docker ps -aq --filter "label=local-ci.run=$1" | xargs docker rm -f -v >/dev/null 2>&1 || true
  docker network ls -q --filter "label=local-ci.run=$1" | xargs docker network rm >/dev/null 2>&1 || true
  docker volume ls -q --filter "label=local-ci.run=$1" | xargs docker volume rm >/dev/null 2>&1 || true
  remove_run_images "$1"
}
while IFS= read -r other; do
  # Labels are anyone's to set; only one of ours, a ns this script writes, is considered.
  [[ "$other" =~ ^local-ci-[A-Za-z0-9_.-]+-([0-9]+)$ ]] || continue
  [ "$other" != "$ns" ] || continue
  f="$locks/run-$other"
  if [ -e "$f" ]; then
    exec 7>>"$f"
    if try_lock 7; then
      sweep_run "$other"
      rm -f "$f"
      echo "local-ci: removed what run $other left behind" >&2
    fi
    exec 7>&-
  elif perl -MErrno=ESRCH -e 'exit((!kill(0, $ARGV[0]) && $! == ESRCH) ? 0 : 1)' "${BASH_REMATCH[1]}"; then
    sweep_run "$other"
    echo "local-ci: removed what run $other left behind" >&2
  fi
done < <({
  docker ps -a --filter label=local-ci.run --format '{{.Label "local-ci.run"}}'
  docker network ls --filter label=local-ci.run --format '{{.Label "local-ci.run"}}'
  docker volume ls --filter label=local-ci.run --format '{{.Label "local-ci.run"}}'
  docker image ls local-ci-run --format '{{.Tag}}' | sed -n 's/\.[0-9][0-9]*$//p'
} 2>/dev/null | sort -u)
# And the lock files of runs that ended before labelling anything (killed while waiting for a
# slot): nothing above names them. Only a free one, so a run between taking its lock and
# labelling its first resource keeps its file.
for f in "$locks"/run-*; do
  [ -e "$f" ] && [ "$f" != "$locks/run-$ns" ] || continue
  exec 7>>"$f"
  if try_lock 7; then rm -f "$f"; fi
  exec 7>&-
done

# --- a slot ----------------------------------------------------------------------------------
take_slot() { # <file>: 0 when this shell now holds its lock on fd 9
  exec 9>>"$1"
  if try_lock 9; then return 0; fi
  exec 9>&-
  return 1
}
holders_said=""
while :; do
  slot=""
  holders=""
  for i in $(seq 1 "$max_runs"); do
    if take_slot "$locks/slot-$i"; then
      slot="$i"
      break
    fi
    h="$(head -1 "$locks/slot-$i" 2>/dev/null)" || h=""
    holders="${holders:+$holders, }${h:-a run starting}"
  done
  [ -z "$slot" ] || break
  # Said again only when who holds them changes, so a long wait is not a screenful.
  if [ "$holders" != "$holders_said" ]; then
    [ -n "$holders_said" ] || state waiting
    echo "local-ci: waiting for a run slot; all $max_runs are taken ($holders). LOCAL_CI_MAX_RUNS sets how many" >&2
    holders_said="$holders"
  fi
  sleep 2
done
# Who holds it, for runs waiting on it. Read only while its lock is held, so the line left by a
# run that has exited is never shown.
printf '%s %s (pid %s)\n' "$repo_name" "${sha:0:12}" "$$" > "$locks/slot-$slot"
[ -z "$holders_said" ] || echo "local-ci: got run slot $slot" >&2
# Each slot starts where the one before it ends, so runs overlap only when their sets add up
# to more than Docker has.
cpuset=""
for ((i = 0; i < cpus; i++)); do cpuset="${cpuset:+$cpuset,}$((((slot - 1) * cpus + i) % ncpu))"; done
memory="${LOCAL_CI_MEMORY:-4g}"
pids="${LOCAL_CI_PIDS:-512}"
must_match "LOCAL_CI_MEMORY" "$memory" '^[1-9][0-9]*[mMgG]$'
must_match "LOCAL_CI_PIDS" "$pids" '^[1-9][0-9]{0,4}$'
run_cpus=(--cpuset-cpus "$cpuset" --memory "$memory" --pids-limit "$pids"
  --log-driver local --log-opt max-size=8m --log-opt max-file=2)
build_cpus=(--resource "cpuset-cpus=$cpuset")
echo "local-ci: run slot $slot uses $cpus of Docker's $ncpu CPUs ($cpuset)" >&2

state preparing

# checks.exit and seconds.checks are the whole of the checks; checks.jobs has each ci.yml job
# as {exit, seconds}, or {skipped: reason}; a job with `inputs` also has its fingerprint, and
# one whose earlier pass was reused is {exit: 0, seconds: 0, reused_from: <sha>, fingerprint}.
checks_jobs="$(jq -c 'map_values({skipped: .})' <<<"$skipped")"
#
# A review the model answered also appends one line to <git common dir>/local-ci/costs.jsonl:
# its cost under the same `created`, kept when a re-run of the commit replaces result.json or
# Clean up deletes it, and written for an `error` too, whose result has no review to carry it.
write_result() { # <status> <checks exit> <review json or null> <envelope json or null>
  local at
  at="$(date -u +%FT%TZ)"
  jq -n --arg sha "$sha" --arg base "$base" --arg status "$1" --argjson checks_exit "$2" \
    --argjson review "$3" --argjson envelope "$4" --arg model "$MODEL" --arg effort "$EFFORT" \
    --arg at "$at" --arg id "$run_id" --arg workflow_sha "$workflow_sha" --arg provider "$reviewer" \
    --arg workspace "${LOCAL_CI_WORKSPACE_ID:-}" --arg repo "$repo_key" \
    --arg workflow_ref "$resolved_ref" --arg runner "$runner_id" \
    --argjson checks_s "${checks_s:-0}" --argjson review_s "${review_s:-0}" \
    --argjson jobs "$checks_jobs" \
    '{sha: $sha, base: $base, status: $status, created: $at, run_id: $id,
      workspace_id: $workspace, repository_key: $repo,
      workflow_ref: $workflow_ref, workflow_sha: $workflow_sha, runner: $runner,
      seconds: {checks: $checks_s, review: $review_s},
      checks: {exit: $checks_exit, jobs: $jobs},
      review: (if $review == null then null else $review + {
        provider: $provider, model: $model, effort: $effort,
        turns: $envelope.num_turns, cost_usd: $envelope.total_cost_usd} end)}' \
    > "$out/result.json.tmp"
  mv "$out/result.json.tmp" "$out/result.json"
  jq -nc --arg sha "$sha" --arg status "$1" --argjson envelope "$4" --arg model "$MODEL" \
    --arg effort "$EFFORT" --arg at "$at" --argjson review_s "${review_s:-0}" \
    'if ($envelope | type) == "object" and ($envelope.total_cost_usd | type) == "number" then
       {created: $at, sha: $sha, status: $status, model: $model, effort: $effort,
        seconds: $review_s, cost_usd: $envelope.total_cost_usd}
     else empty end' >> "$results/costs.jsonl"
}

# --- inputs: the commit's files and diff, plus what each container needs beside them ----------
# By tree, not by history: a shallow clone cannot bundle a commit whose
# parents it lacks. read-tree + checkout-index run no hooks and, unlike `git archive`, drop
# nothing marked export-ignore.
export_tree() { # <commit> <destination>
  local idx="$work/index" rc=0
  { GIT_INDEX_FILE="$idx" git read-tree "$1" &&
    GIT_INDEX_FILE="$idx" git checkout-index -a -f --prefix="$2/"; } || rc=$?
  rm -f "$idx" || return $?
  return "$rc"
}
mkdir -p "$work/review"
export_tree "$sha" "$work/tree" || die "could not export the files of $sha"
cp -R "$work/tree" "$work/review/tree"
git diff "$base" "$sha" > "$work/review/pr.diff"
git diff --name-only "$base" "$sha" > "$work/review/files.txt"
cp -R "$shared/review-rules" "$work/review/"
context_out="$work/review/project_context.txt"
if [ "$reviewer" = codex ]; then
  context_ref="$(git merge-base refs/remotes/origin/main "$sha" 2>/dev/null)" \
    || die "could not find merged Codex review context; fetch origin/main and deepen the checkout if needed"
  context_entries="$work/merged-context.jsonl"
  : > "$context_entries"
  git ls-tree --full-tree -r -z --name-only "$context_ref" -- .github/workflows > "$work/merged-workflows" \
    || die "could not list merged review workflows"
  while IFS= read -r -d '' workflow; do
    case "${workflow#.github/workflows/}" in
      */*) continue ;; # GitHub Actions ignores workflow subdirectories.
      *.yml | *.yaml) ;;
      *) continue ;;
    esac
    git show "$context_ref:$workflow" | yq -o json '.' | jq -c '
      (.jobs // {})[]
      | select((.uses // "") | startswith("tinbee/ci-workflows/.github/workflows/claude-review.yml@"))
      | .with.project_context // empty' >> "$context_entries" \
      || die "could not read merged review workflow $workflow"
  done < "$work/merged-workflows"
  # shellcheck disable=SC2016 # Match the literal GitHub expression opener in jq.
  jq -ers 'if all(.[]; type == "string" and (contains("${{") | not))
    then map(select(length > 0)) | unique | join("\n\n") else empty end' \
    "$context_entries" > "$context_out" || die "Codex Local CI requires literal project_context in merged workflows"

  # Get the original rule bytes without applying archive attributes, checkout
  # filters or symlinks from either tree.
  rules_root="$work/review/.trusted-project"
  mkdir "$rules_root"
  git ls-tree --full-tree -r -z "$context_ref" -- docs/review-rules > "$work/merged-rules" \
    || die "could not list merged project rules"
  while IFS= read -r -d '' entry; do
    metadata="${entry%%$'\t'*}"
    rule_path="${entry#*$'\t'}"
    case "$metadata" in
      '100644 blob '* | '100755 blob '*) ;;
      *) continue ;;
    esac
    mkdir -p -- "$rules_root/${rule_path%/*}"
    git cat-file blob "${metadata##* }" > "$rules_root/$rule_path" \
      || die "could not read merged rule file $rule_path"
  done < "$work/merged-rules"
else
  git show "$sha:.github/workflows/claude-review.yml" 2>/dev/null \
    | yq -r '.jobs."claude-review".with.project_context // ""' > "$context_out" 2>/dev/null \
    || : > "$context_out"
fi

state images
review_image="local-ci-run:$ns.1"
proxy_image="local-ci-run:$ns.2"
docker build "${build_cpus[@]}" -q -t "$review_tag" -t "$review_image" -f "$shared/review/local/$review_dockerfile" "$shared/review" >/dev/null \
  || die "could not build the review image"
if [ "$reviewer" = codex ]; then
  docker run "${run_cpus[@]}" --rm --label "local-ci.run=$ns" --network none \
    "${review_options[@]}" "$review_image" check || die "Codex review preflight failed"
fi
docker build "${build_cpus[@]}" -q -t local-ci-proxy -t "$proxy_image" -f "$shared/review/local/proxy.Dockerfile" "$shared/review" >/dev/null \
  || die "could not build the proxy image"

start_proxy() { # <network> <name> <allow file> [<job>]: the only way out of an --internal network
  docker run "${run_cpus[@]}" -d --label "local-ci.run=$ns" --label "local-ci.job=${4:-}" --name "$2" --network "$1" \
    --network-alias proxy -v "$3:/etc/tinyproxy/allow:ro" "$proxy_image" >/dev/null
  docker network connect bridge "$2"
  local _
  for _ in $(seq 1 20); do
    if docker exec "$2" nc -z 127.0.0.1 8888 >/dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
  die "the egress proxy $2 did not start"
}

# .local-ci.yml env as `docker run -e` flags, into env_flags. Split on lines, a
# value `"x\nLOCAL_CI_CLAUDE_TOKEN"` became a bare `-e LOCAL_CI_CLAUDE_TOKEN`, which docker
# fills from THIS shell's environment: the token, into the container that runs the commit.
# So jq itself refuses a key that is not a name and a value with a newline, CR or NUL, and
# emits NUL-separated pairs; they go through a file so a jq refusal stops the run rather
# than ending a loop early. Every pair must still contain `=`.
env_flags_from() { # <JSON object, or null>
  # A file of its own per call: jobs run side by side, and a shared one mixed their env.
  local kv file
  file="$(mktemp "$work/env.XXXXXX")"
  env_flags=()
  jq -j '. // {} | to_entries[]
    | if (.key | test("^[A-Za-z_][A-Za-z0-9_]*$"))
         and ((.value | tostring) | test("[\n\r\u0000]") | not)
      then "\(.key)=\(.value | tostring)\u0000"
      else error("env \(.key | tojson): must be a NAME with a value on one line")
      end' <<<"$1" > "$file" || die ".local-ci.yml: an env entry is not NAME: one-line value"
  while IFS= read -r -d '' kv; do
    [[ "$kv" == *=* ]] || die ".local-ci.yml: env entry without '=': $kv"
    env_flags+=(-e "$kv")
  done < "$file"
}

# Modules: the HOST downloads them, with its own credentials for private ones, into a job cache the
# checks container sees only as a read-only GOPROXY=file:// tree. The container has no other
# way to a module, so it can neither fetch anything else nor reach a credential, and a module
# the host did not fetch fails the run. Downloading runs no module code, and the commit decides
# none of how it happens:
#   GOPRIVATE  the host's own, never ci.yml's goprivate: `*` there would send every fetch,
#              vanity paths included, straight to VCS with the host's git credentials.
#   GOVCS      private modules by git only, public ones only through the module proxy.
#   GOTOOLCHAIN=local  go.mod's `toolchain` line cannot download and run another Go here.
#
# What is fetched: every module in the commit (a go.mod outside testdata/, vendor/ and the
# directories Go skips, `.x` and `_x`), unless vendored; and every `go run|install
# <path>@<version>` in this job's go-ci commands and `after` script, resolved with `go get` in
# a throwaway module, which downloads what the tool's build needs and runs none of it. Not a
# public proxy from the container instead: proxy.golang.org fetches any path it is asked for,
# from wherever that path points, so a commit's code could send data out through it.
host_go_env() { # <command...>: go on the host, fetching into this job's cache
  GOMODCACHE="$job_module_cache" GOWORK=off GOFLAGS='-mod=mod -modcacherw' GOPRIVATE="$host_goprivate" \
    GONOPROXY='' GONOSUMDB='' GOINSECURE='' GOVCS='private:git,public:off' GOTOOLCHAIN=local "$@"
}
fetch_modules() { # for the job in $wd and $inputs; sets module_flags
  local host_goprivate mods=() tools=() m k tool dir tidy_dir job_module_cache
  module_flags=()
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    dir="$(dirname "$m")"
    case "/$dir/" in */testdata/* | */vendor/* | */.[!/]*/* | */_*/*) continue ;; esac
    if git cat-file -e "$sha:$(in_dir "$dir" vendor/modules.txt)" 2>/dev/null; then continue; fi
    must_be_relative_path "module directory" "$dir"
    mods+=("$dir")
  done < <(git ls-tree -r --name-only "$sha" | grep -E '(^|/)go\.mod$' || true)
  {
    for k in generate_command lint_command build_command test_command post_command commands_text; do input "$k"; done
    [ -z "$(input after)" ] || git show "$sha:$(input after)" 2>/dev/null || true
  } > "$work/commands.txt"
  while IFS= read -r tool; do
    [ -n "$tool" ] || continue
    # An exact version, so the container can resolve it from the cache with no listing.
    must_match "go run/install target" "$tool" '^[A-Za-z0-9][A-Za-z0-9._~/-]*@v[0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.+-]*)?$'
    tools+=("$tool")
  done < <(grep -oE 'go +(run|install) +(-[^[:space:]]+ +)*["'"'"']?[^[:space:]"'"'"'-][^[:space:]"'"'"']*@[^[:space:]);&|"'"'"']+' \
    "$work/commands.txt" | awk '{ print $NF }' | tr -d "\"'" | sort -u || true)
  tidy_dir=""
  [ "$(input tidy_check)" != true ] || tidy_dir="$wd"
  [ ${#mods[@]} -gt 0 ] || [ ${#tools[@]} -gt 0 ] || [ -n "$tidy_dir" ] || return 0

  local proxy_source
  if [ -n "${LOCAL_CI_WORKSPACE_ID:-}" ] || [ -n "${LOCAL_CI_AUTHORIZED_GOPROXY:-}" ]; then
    [ -n "${LOCAL_CI_AUTHORIZED_GOPROXY:-}" ] || die "worker jobs require an authorized Go module proxy"
    proxy_source="${LOCAL_CI_AUTHORIZED_GOPROXY}/$job"
    [ -d "$proxy_source" ] && [ ! -L "$proxy_source" ] || die "no authorized Go module proxy for job $job"
  else
    fetch_job_modules
    proxy_source="$job_module_cache/cache/download"
  fi

  module_flags=(-v "$proxy_source:/goproxy:ro"
    -e GOPROXY=file:///goproxy -e GOSUMDB=off -e GOPRIVATE= -e GONOSUMDB=)
  # -mod=mod for an unvendored job only: in a vendored one it would bypass vendor/.
  if ! git cat-file -e "$sha:$(in_dir "$wd" vendor/modules.txt)" 2>/dev/null; then
    module_flags+=(-e GOFLAGS=-mod=mod)
  fi
}

fetch_job_modules() { # populate the caller's temporary job_module_cache on a developer's machine
  command -v go >/dev/null || die "go is not installed on the host, which fetches ${sha:0:12}'s modules"
  if [ -z "$GOMODCACHE_HOST" ]; then
    mkdir -p "${LOCAL_CI_GOMODCACHE:-$work}"
    GOMODCACHE_HOST=$(mktemp -d "${LOCAL_CI_GOMODCACHE:-$work}/gomod.XXXXXXXX")
  fi
  job_module_cache="$GOMODCACHE_HOST/$job"
  mkdir -p "$job_module_cache/cache/download"
  host_goprivate="$(go env GOPRIVATE)"
  if [ -n "$(input goprivate)" ] && [ "$(input goprivate)" != "$host_goprivate" ]; then
    echo "local-ci: ci.yml's goprivate is '$(input goprivate)'; fetching with this machine's GOPRIVATE '$host_goprivate'" >&2
  fi
  echo "local-ci: fetching modules for $job: ${mods[*]:-nothing}${tools[*]:+; tools ${tools[*]}}" >&2
  for dir in ${mods[@]+"${mods[@]}"}; do
    echo "::: job $job: $dir" >> "$out/modules.log"
    (cd "$work/tree/$dir" && host_go_env go mod download) >> "$out/modules.log" 2>&1 \
      || { tail -20 "$out/modules.log" >&2; die "could not download the modules of $dir on the host (log: $out/modules.log)"; }
  done
  for tool in ${tools[@]+"${tools[@]}"}; do
    echo "::: job $job: $tool" >> "$out/modules.log"
    rm -rf "$work/tool" && mkdir -p "$work/tool"
    (cd "$work/tool" && host_go_env go mod init local-ci-tool && host_go_env go get "$tool") >> "$out/modules.log" 2>&1 \
      || { tail -20 "$out/modules.log" >&2; die "could not download $tool on the host (log: $out/modules.log)"; }
  done
  # tidy_check: `go mod tidy` also loads the tests of every dependency's packages, so it needs
  # modules `go mod download` leaves out. Running it here fetches them.
  # -diff writes nothing and runs no module code, and the verdict is the container's to give,
  # so its exit is ignored: a module it could not fetch fails the container's run by name.
  if [ -n "$tidy_dir" ]; then
    echo "::: job $job: $tidy_dir (go mod tidy)" >> "$out/modules.log"
    (cd "$work/tree/$tidy_dir" && host_go_env go mod tidy -diff) >> "$out/modules.log" 2>&1 || true
  fi
}

# A go-ci job's image ($go_version and its inputs). Sets checks_image. Built before its modules
# are fetched, so a job whose pass is reused (prepare_job) fetches nothing.
build_go_image() {
  state images
  checks_image="local-ci-checks:go$go_version-buf$(input buf)-sqlc$(input sqlc_version)-golangci$(input golangci_version)-vuln$(input govulncheck)"
  echo "local-ci: building the checks image for '$job' (Go $go_version)" >&2
  docker build "${build_cpus[@]}" -q --build-arg GO_VERSION="$go_version" --build-arg BUF="$(input buf)" \
    --build-arg SQLC_VERSION="$(input sqlc_version)" --build-arg GOLANGCI_VERSION="$(input golangci_version)" \
    --build-arg GOVULNCHECK="$(input govulncheck)" -t "$checks_image" -t "$run_tag" \
    -f "$shared/local-ci/checks.Dockerfile" "$shared/local-ci" >/dev/null \
    || die "could not build the checks image for Go $go_version"
}

# The image for a node-pnpm-ci or an inline job ($node_version, $pnpm_version and $go_version,
# either of the last two possibly empty). Sets checks_image.
build_node_image() {
  state images
  checks_image="local-ci-node:node$node_version-pnpm${pnpm_version:-none}-go${go_version:-none}"
  echo "local-ci: building the checks image for '$job' (Node $node_version${pnpm_version:+, pnpm $pnpm_version}${go_version:+, Go $go_version})" >&2
  docker build "${build_cpus[@]}" -q --build-arg NODE_VERSION="$node_version" --build-arg PNPM_VERSION="$pnpm_version" \
    --build-arg GO_VERSION="$go_version" -t "$checks_image" -t "$run_tag" -f "$shared/local-ci/node.Dockerfile" "$shared/local-ci" >/dev/null \
    || die "could not build the checks image for Node $node_version${pnpm_version:+, pnpm $pnpm_version}${go_version:+, Go $go_version}"
}

# npm packages: a fetch container, given only the commit's manifests and lockfiles and running
# none of its code (node-fetch.sh), fills this repository's package caches, a Docker volume
# kept between runs, through a proxy that allows only the npm registry. The checks then get a
# COPY of that volume, made for this run and removed after it, and install offline. A copy
# because pnpm opens its store's index for writing, so a read-only mount does not install, and
# a shared writable one would let one commit's code change the packages a later run installs.
fetch_packages() { # <pnpm: 0|1> <npm: 0|1>; adds to job_flags
  local store="local-ci-pnpm-$repo_key" copy="$ns-pnpm-$job" fnet="$ns-fetch-$job" manifests
  state modules
  echo "local-ci: fetching the npm packages of '$job' into the volume $store" >&2
  echo "::: job $job: npm packages" >> "$out/modules.log"
  must_match "repository name" "$repo_name" '^[A-Za-z0-9][A-Za-z0-9_.-]*$'
  docker volume create --label "local-ci.pnpm=$repo_key" "$store" >/dev/null
  docker run "${run_cpus[@]}" --rm --label "local-ci.run=$ns" --user 0 -v "$store:/pnpm" --entrypoint chown "$checks_image" node:node /pnpm
  manifests="$work/manifests-$job"
  # One path a line, unquoted: tar -T reads lines, and quotePath would escape non-ASCII names.
  git -c core.quotePath=false ls-tree -r --name-only "$sha" \
    | grep -E '(^|/)package\.json$|(^|/)package-lock\.json$|^pnpm-lock\.yaml$|^pnpm-workspace\.yaml$' \
    | grep -Ev '(^|/)node_modules/' > "$manifests" || true
  [ "$1" = 0 ] || grep -qx 'pnpm-lock.yaml' "$manifests" || die "${sha:0:12} has no pnpm-lock.yaml, which a frozen install needs"
  docker network create --internal --label "local-ci.run=$ns" "$fnet" >/dev/null
  start_proxy "$fnet" "$fnet-proxy" "$shared/local-ci/npm-allow.txt" "$job"
  if ! tar -C "$work/tree" -T "$manifests" -cf - | docker run "${run_cpus[@]}" --rm -i --label "local-ci.run=$ns" \
    --label "local-ci.job=$job" --network "$fnet" -e HTTPS_PROXY=http://proxy:8888 -e HTTP_PROXY=http://proxy:8888 \
    -e FETCH_PNPM="$1" -e FETCH_NPM="$2" \
    -v "$store:/pnpm" --entrypoint /opt/local-ci/node-fetch.sh "$checks_image" >> "$out/modules.log" 2>&1; then
    docker logs "$fnet-proxy" >> "$out/modules.log" 2>&1 || true
    tail -20 "$out/modules.log" >&2
    die "could not fetch ${sha:0:12}'s npm packages (log: $out/modules.log)"
  fi
  docker rm -f -v "$fnet-proxy" >/dev/null 2>&1 || true
  docker network rm "$fnet" >/dev/null 2>&1 || true

  docker volume create --label "local-ci.run=$ns" "$copy" >/dev/null
  docker run "${run_cpus[@]}" --rm --label "local-ci.run=$ns" --user 0 -v "$store:/s:ro" -v "$copy:/r" --entrypoint sh "$checks_image" \
    -c 'cp -a /s/. /r/ && chown node:node /r' || die "could not copy the package caches for this run"
  # ipv4first: with no IPv6 interface, as on these networks, getaddrinfo leaves ::1 out of
  # `localhost`, while Node would still listen on ::1 for it, so a test that serves on
  # localhost and fetches from it is refused. GitHub's runners have
  # IPv6, where both agree. Not IPv6 on the network instead: whether --internal holds for IPv6
  # depends on the daemon's ip6tables setting. .local-ci.yml `env` can still set its own.
  job_flags+=(-v "$copy:/pnpm" -e pnpm_config_store_dir=/pnpm/store -e pnpm_config_cache_dir=/pnpm/cache
    -e pnpm_config_offline=true -e npm_config_cache=/pnpm/npm -e npm_config_offline=true
    -e npm_config_update_notifier=false -e CI=true -e NODE_OPTIONS=--dns-result-order=ipv4first)
  # pnpm 11 reads pnpm_config_*; pnpm 9 and 10 read only npm_config_* (`pnpm store path` with
  # each prefix: 9.15 and 10.12 follow npm_config_, 11.0 follows pnpm_config_). Without these
  # an older pnpm looks for its store in ~/.local/share/pnpm, finds nothing and, offline,
  # fails. Not for pnpm 11, where npm, run by an inline job, would warn about the unknown keys.
  if [ -n "$pnpm_version" ] && [ "${pnpm_version%%.*}" -lt 11 ]; then
    job_flags+=(-e npm_config_store_dir=/pnpm/store -e npm_config_cache_dir=/pnpm/cache)
  fi
}

# What a job needs beside its image, which prepare_job builds first. A go-ci job ($wd): its
# modules. A node-pnpm-ci job: its packages. An inline job: its Go modules when it sets Go up,
# then its npm packages, pnpm's and npm's both, since its own steps may run either.
prepare_go_job() {
  state modules
  fetch_modules
  job_flags+=(${module_flags[@]+"${module_flags[@]}"})
}
prepare_node_job() {
  fetch_packages 1 0
}
prepare_inline_job() {
  if [ -n "$go_version" ]; then
    state modules
    fetch_modules
    job_flags+=(${module_flags[@]+"${module_flags[@]}"})
  fi
  if [ -n "$pnpm_version" ]; then fetch_packages 1 1; else fetch_packages 0 1; fi
  job_flags+=(--entrypoint /opt/local-ci/inline-checks.sh)
}

# --- reuse: a job whose inputs are as they were at a commit where it passed -------------------
# The fingerprint is everything that decides what the job's checks see and do, so that any
# change to one of them runs the job:
#   inputs      each .local-ci.yml `inputs` path's git object at the commit (null if absent)
#   after       the `after` script's object, which .local-ci.yml names, so it is never left out
#   local_ci    .local-ci.yml's object, whole: services, env, inputs and every other setting
#   ci          .github/workflows/ci.yml's object, whole: the job and anything it could read
#   runner      every file of the ci-workflows checkout this run uses (LOCAL_CI_SHARED): the
#               scripts, Dockerfiles and workflow defaults, so a new v1 runs every job again
#   image       the checks image's layers and config, which change with its toolchain versions
#               and base image. Not its id: with Docker's containerd image store, a rebuild that
#               changes nothing (every layer cached) still gets a new id.
#   base_tree   for a `base: true` job, the tree of the base it reads
# What it cannot see is a file the job reads that `inputs` does not list; that is the risk an
# `inputs` list carries, and why reuse is opt-in per job (local-ci/README.md).
runner_id=""
runner_fingerprint() { # every file under LOCAL_CI_SHARED, path and content, in a fixed order
  local list="$work/runner-files" ids="$work/runner-ids"
  (cd "$shared" && find . -type f -print | LC_ALL=C sort > "$list" && \
    while IFS= read -r path; do printf '%s/%s\n' "$PWD" "$path"; done < "$list" \
      | git hash-object --no-filters --stdin-paths > "$ids") \
    || die "could not fingerprint the ci-workflows files in $shared"
  [ "$(wc -l < "$list")" -eq "$(wc -l < "$ids")" ] || die "could not fingerprint the ci-workflows files in $shared"
  paste "$list" "$ids" | git hash-object --stdin
}
# An `inputs` entry the commit does not have is fingerprinted as missing, which is what makes
# creating it run the job; but a misspelt one stays missing, and fingerprints nothing the job
# reads. So each is named on stderr, and a job none of whose inputs exist is never reused.
inputs_present() { # for the loaded job: 0 when at least one of its inputs is in the commit
  local p any=1
  while IFS= read -r p; do
    if git cat-file -e "$sha:$p" 2>/dev/null; then any=0; else
      echo "local-ci: ci.yml job '$job': inputs entry '$p' is not in ${sha:0:12}; fingerprinted as missing" >&2
    fi
  done < <(jq -r '.[]' <<<"$reuse_inputs")
  return "$any"
}
job_fingerprint() { # for the loaded job, its image built ($checks_image, an image id)
  local p oid paths="{}" after after_oid="" base_tree="" local_ci ci image
  while IFS= read -r p; do
    oid="$(git rev-parse --verify -q "$sha:$p")" || oid=""
    paths="$(jq -c --arg p "$p" --arg o "$oid" '. + {($p): (if $o == "" then null else $o end)}' <<<"$paths")"
  done < <(jq -r '.[]' <<<"$reuse_inputs")
  after="$(input after)"
  if [ -n "$after" ]; then after_oid="$(git rev-parse --verify -q "$sha:$after")" || after_oid=""; fi
  if [ "$(jq -r '.base // false' <<<"$jcfg")" = true ]; then base_tree="$(git rev-parse "$base^{tree}")"; fi
  local_ci="$(git rev-parse "$sha:.local-ci.yml")"
  ci="$(git rev-parse "$sha:.github/workflows/ci.yml")"
  image="$(docker image inspect -f '{{json .RootFS.Layers}} {{json .Config}} {{.Os}}/{{.Architecture}}' "$checks_image")" \
    && [ -n "$image" ] || die "could not read the image $checks_image"
  image="$(git hash-object --stdin <<<"$image")"
  # Kept beside the result, so a job that was not reused can be diffed against the run it was
  # expected to reuse, component by component.
  jq -cnS --arg job "$job" --argjson inputs "$paths" --arg after "$after" --arg after_oid "$after_oid" \
    --arg local_ci "$local_ci" --arg ci "$ci" --arg runner "$runner_id" --arg image "$image" --arg base_tree "$base_tree" \
    '{v: 1, job: $job, inputs: $inputs, after: (if $after == "" then null else {path: $after, object: $after_oid} end),
      local_ci: $local_ci, ci: $ci, runner: $runner, image: $image,
      base_tree: (if $base_tree == "" then null else $base_tree end)}' > "$out/fingerprint-$job.json"
  git hash-object --stdin < "$out/fingerprint-$job.json"
}

# The newest other commit whose run PASSED (status `pass`: not fail-checks, fail-review, error,
# or a fail-review someone accepted) and in which this job itself ran and passed with the same
# fingerprint: not skipped, not reused (the commit it reused from is found directly), not
# missing a step (skipped_inputs), not "could not run". Empty if there is none. These results
# are this machine's own: the commit's code runs in containers that never see the git dir.
reusable_pass() { # <fingerprint>
  local f line best="" files rc=0
  # grep first, a cheap filter over every result: by -r, not a glob, which a long history of
  # results would take past ARG_MAX. A file it could not read is named, and the rest still count.
  files="$(grep -rlF --include=result.json -- "$1" "$results" 2>"$work/reuse-grep.err")" || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "local-ci: ci.yml job '$job': could not read every earlier result: $(head -1 "$work/reuse-grep.err")" >&2
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # A file that is not JSON, or is mid-write, is no pass to reuse.
    line="$(jq -r --arg j "$job" --arg fp "$1" --arg self "$sha" --arg dir "$(basename "$(dirname "$f")")" '
      select(.status == "pass" and .sha == $dir and .sha != $self)
      | select(.checks.jobs[$j] | type == "object" and .fingerprint == $fp and .exit == 0
          and (has("reused_from") or has("skipped_inputs") or has("error") or has("skipped") | not))
      | "\(.created)\t\(.sha)"' "$f" 2>/dev/null)" || continue
    [ -z "$line" ] || [[ "$line" < "$best" ]] || best="$line"
  done <<<"$files"
  printf '%s' "${best#*$'\t'}"
}

# A job's image, modules and packages, from its plan entry ($job, $kind and the kind's fields),
# saved for execute_job: the image's name and the flags its container runs with. One job at a
# time: the jobs of one repository share its package store, which the fetch writes.
#
# A job with .local-ci.yml `inputs` is fingerprinted once its image is built, and when an
# earlier pass of it had the same fingerprint it is not run: its modules and packages are not
# fetched, and result.json records {exit: 0, seconds: 0, reused_from: <that sha>}.
images_built=2  # tags 1 and 2 are reserved for the review and proxy
prepare_job() {
  local checks_image job_flags=() fp from="" run_tag
  # The build also tags the image for this run and job alone. The shared tag moves to whatever
  # is built next (another run's, or a later job's), and an image nothing names is removed, id
  # and all.
  images_built=$((images_built + 1))
  run_tag="local-ci-run:$ns.$images_built"
  case "$kind" in
    go) build_go_image ;;
    node | inline) build_node_image ;;
  esac
  # By id from here on, so the checks run in the image the fingerprint names.
  checks_image="$(docker image inspect -f '{{.Id}}' "$run_tag")" || checks_image=""
  [ -n "$checks_image" ] || die "could not read the id of the image $run_tag"
  # A worker's authorized dependency set can change independently of the commit.
  # Run worker checks every time while that dependency set is outside the fingerprint.
  if [ "$reuse_inputs" != null ] && [ -z "${LOCAL_CI_AUTHORIZED_GOPROXY:-}${LOCAL_CI_WORKSPACE_ID:-}" ]; then
    fp="$(job_fingerprint)"
    printf '%s' "$fp" > "$work/fingerprint-$job"
    if ! inputs_present; then
      echo "local-ci: ci.yml job '$job': none of its inputs is in ${sha:0:12}, so its fingerprint covers nothing it reads; it runs" >&2
    else
      case "${LOCAL_CI_NO_REUSE:-}" in "" | 0) from="$(reusable_pass "$fp")" ;; esac
    fi
    if [ -n "$from" ]; then
      echo "local-ci: ci.yml job '$job': its inputs are as they were at ${from:0:12}, which passed it; reusing that pass (LOCAL_CI_NO_REUSE=1 runs it)" >&2
      printf '::: job %s\nnot run: the pass of %s is reused (fingerprint %s)\n' "$job" "$from" "$fp" >> "$out/checks.log"
      checks_jobs="$(jq -c --arg n "$job" --arg from "$from" --arg fp "$fp" \
        '. + {($n): {exit: 0, seconds: 0, reused_from: $from, fingerprint: $fp}}' <<<"$checks_jobs")"
      : > "$work/reused-$job"
      return 0
    fi
  fi
  case "$kind" in
    go) prepare_go_job ;;
    node) prepare_node_job ;;
    inline) prepare_inline_job ;;
  esac
  # Exported here, once, not in execute_job: jobs execute side by side and export_tree uses
  # one index file.
  if [ "$(jq -r '.base // false' <<<"$jcfg")" = true ]; then
    [ -d "$work/base-tree" ] || export_tree "$base" "$work/base-tree" || die "could not export the files of the base ${base:0:12}"
    job_flags+=(-e "LOCAL_CI_BASE_SHA=$base")
  fi
  printf '%s' "$checks_image" > "$work/image-$job"
  : > "$work/flags-$job"
  [ ${#job_flags[@]} -eq 0 ] || printf '%s\0' "${job_flags[@]}" > "$work/flags-$job"
}

# tmpfs_options <`tar --numeric-owner -tv` listing of a directory>: the options that give a
# tmpfs mounted over it the same owner and mode (a tmpfs is root's otherwise, so a service that
# runs as its image's user could not write there). Fails unless the listing is `./` alone, with
# an owner and mode it can read: GNU tar writes `<perms> <uid>/<gid> ...`, bsdtar
# `<perms> <links> <uid> <gid> ...`.
tmpfs_options() {
  local perms a b c uid gid i t mode=0
  [[ "$1" != *$'\n'* && ( "$1" == *" ./" || "$1" == *" ." ) ]] || return 1
  read -r perms a b c _ <<<"$1"
  case "$a" in
    */*) uid="${a%/*}" gid="${a#*/}" ;;
    *) uid="$b" gid="$c" ;;
  esac
  [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 1
  [[ "$perms" =~ ^d([r-][w-][xsS-]){2}[r-][w-][xtT-] ]] || return 1
  # The three triplets, then the special bit each carries: setuid, setgid, sticky.
  for i in 0 1 2; do
    t="${perms:$((1 + 3 * i)):3}"
    [[ "$t" != r?? ]] || mode=$((mode | 4 << (6 - 3 * i)))
    [[ "$t" != ?w? ]] || mode=$((mode | 2 << (6 - 3 * i)))
    [[ "$t" != ??[xst] ]] || mode=$((mode | 1 << (6 - 3 * i)))
    [[ "$t" != ??[sStT] ]] || mode=$((mode | 04000 >> i))
  done
  printf 'uid=%s,gid=%s,mode=%o\n' "$uid" "$gid" "$mode"
}

# A prepared job's services, on a network of its own, then its checks; its output goes to
# $work/<job>.checks.log and .proxy.log, and its checks' exit to $work/exit-<job>, written only
# when they ran: a job with no exit file is one that could not run. In a subshell of its own,
# so jobs run side by side; a `die` here ends this job, not the run.
execute_job() {
  local net="$ns-job-$job" name image ready ok after checks_image no_proxy=localhost,127.0.0.1
  local names=() images=() tmpfss=() vols=() aliases=() job_flags=() i f job_exit tmpfs tmpfs_flags
  local probe shipped options
  local log="$work/$job.checks.log" proxy_log="$work/$job.proxy.log"
  after="$(input after)"
  checks_image="$(cat "$work/image-$job")"
  while IFS= read -r -d '' f; do job_flags+=("$f"); done < "$work/flags-$job"

  echo "local-ci: checks on ${sha:0:12}: ci.yml job '$job' ($kind), then ${after:-no after script} (log: $out/checks.log)" >&2
  mkdir -p "$work/checks-$job"
  cp -R "$work/tree" "$work/checks-$job/tree"
  [ "$(jq -r '.base // false' <<<"$jcfg")" != true ] || cp -R "$work/base-tree" "$work/checks-$job/base"
  printf '%s\n' "$inputs" > "$work/checks-$job/inputs.json"
  docker network create --internal --label "local-ci.run=$ns" "$net" >/dev/null
  start_proxy "$net" "$net-proxy" "$shared/local-ci/checks-allow.txt" "$job"

  while IFS=$'\t' read -r name image; do
    [ -n "$name" ] || continue
    must_match "service name" "$name" "$name_re"
    # Positional after the flags, so an image starting with `-` would be read as one.
    must_match "service image" "$image" '^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'
    names+=("$name")
    images+=("$image")
    # A path the image declares a VOLUME at, and ships nothing in, gets a tmpfs with the
    # directory's owner and mode: a test
    # database is throwaway, is faster in memory, and would otherwise be an anonymous volume on
    # disk for every run. One the image does ship files in keeps its anonymous volume, which
    # starts with those files where a tmpfs would start empty (`rm -v`, and the sweep, remove
    # it). What is there is read from a container created and never started, so the image
    # needs no shell.
    docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null \
      || die "could not pull $image for service $name of job $job"
    vols=()
    while IFS= read -r f; do
      [[ "$f" =~ ^/[A-Za-z0-9._/-]*$ ]] || die "service $name's image $image declares a VOLUME at '$f', which is not a plain path"
      vols+=("$f")
    done < <(docker image inspect -f '{{json .Config.Volumes}}' "$image" | jq -r '(. // {}) | keys[]')
    tmpfs=""
    if [ ${#vols[@]} -gt 0 ]; then
      probe="$(docker create --label "local-ci.run=$ns" --label "local-ci.job=$job" "$image")" \
        || die "could not create a container of $image for service $name of job $job"
      for f in "${vols[@]}"; do
        # Only a directory read as empty (it lists as `./` alone) gets a tmpfs. Anything else,
        # including a probe that failed, keeps the volume: a tmpfs over files the image ships
        # breaks the service, where a volume merely costs disk until it is removed.
        shipped="$(docker cp "$probe:$f/." - 2>/dev/null | tar --numeric-owner -tvf - 2>/dev/null)" || shipped="(could not read)"
        if options="$(tmpfs_options "$shipped")"; then tmpfs="${tmpfs:+$tmpfs }$f:$options"; fi
      done
      docker rm -f -v "$probe" >/dev/null 2>&1 || true
    fi
    tmpfss+=("$tmpfs")
    aliases+=(--network-alias "$name")
    no_proxy="$no_proxy,$name"
  done < <(jq -r '.services // {} | to_entries[] | "\(.key)\t\(.value.image)"' <<<"$jcfg")

  # The services and the checks share one network namespace, as a GitHub job's steps reach its
  # services on localhost: a test that insists on a database on this machine
  # finds one at 127.0.0.1. A holder container owns the namespace and carries each service's
  # name as an alias, so `postgres:5432` reaches it too. Two services cannot share a port.
  docker run "${run_cpus[@]}" -d --label "local-ci.run=$ns" --label "local-ci.job=$job" --name "$net--pod" \
    --network "$net" ${aliases[@]+"${aliases[@]}"} --entrypoint tail "$proxy_image" -f /dev/null >/dev/null
  for i in ${names[@]+"${!names[@]}"}; do
    name="${names[$i]}"
    env_flags_from "$(jq -c --arg n "$name" '.services[$n].env' <<<"$jcfg")"
    tmpfs_flags=()
    for f in ${tmpfss[$i]}; do tmpfs_flags+=(--tmpfs "$f"); done
    docker run "${run_cpus[@]}" -d --label "local-ci.run=$ns" --label "local-ci.job=$job" --name "$net-$name" \
      --network "container:$net--pod" ${tmpfs_flags[@]+"${tmpfs_flags[@]}"} \
      ${env_flags[@]+"${env_flags[@]}"} "${images[$i]}" >/dev/null
    # Runs in the service's own container, which has no credential and no route out.
    ready="$(jq -r --arg n "$name" '.services[$n].ready // ""' <<<"$jcfg")"
    if [ -n "$ready" ]; then
      ok=""
      for _ in $(seq 1 60); do
        if docker exec "$net-$name" sh -c "$ready" >/dev/null 2>&1; then ok=1; break; fi
        sleep 1
      done
      [ -n "$ok" ] || die "service $name of job $job did not become ready in 60s ($ready)"
    fi
  done

  env_flags_from "$(jq -c '.env' <<<"$jcfg")"

  # No build cache kept between runs: the commit's code can write to it, and Go trusts a cache
  # entry by its key, so one commit could plant a result a later commit's build would use.
  # In an `if`, so a failing check is a result here rather than an ERR.
  if (ulimit -f 32768; tar -C "$work/checks-$job" -cf - . | docker run "${run_cpus[@]}" --rm -i --label "local-ci.run=$ns" \
    --label "local-ci.job=$job" --network "container:$net--pod" \
    -e SHA="$sha" -e HTTPS_PROXY=http://proxy:8888 -e HTTP_PROXY=http://proxy:8888 -e NO_PROXY="$no_proxy" \
    ${job_flags[@]+"${job_flags[@]}"} ${env_flags[@]+"${env_flags[@]}"} \
    "$checks_image" > "$log" 2>&1); then
    job_exit=0
  else
    job_exit=$?
  fi
  docker logs "$net-proxy" > "$proxy_log" 2>&1 || true
  docker ps -aq --filter "label=local-ci.run=$ns" --filter "label=local-ci.job=$job" \
    | xargs docker rm -f -v >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  # This job's own copy of the package caches only: another job may still be using its own.
  docker volume rm "$ns-pnpm-$job" >/dev/null 2>&1 || true
  rm -rf "$work/checks-$job"
  echo "$job_exit" > "$work/exit-$job"
}

# --- checks -----------------------------------------------------------------------------------
# Every job is prepared first, one at a time (image, modules, packages), then all of them run
# side by side, each on its own network with its own services, as CI's jobs do; the run waits
# for every one, as CI does, so a failure in one does not hide another's. A job's log goes into
# checks.log, under `::: job <name>`, when it finishes. LOCAL_CI_PARALLEL=0, or a bash older
# than 5.1 (no `wait -n -p`), runs them one at a time instead, through the same code.
: > "$out/checks.log"
: > "$out/checks-proxy.log"
: > "$out/modules.log"
if [ "$skipped" != "{}" ]; then
  echo "local-ci: CI-only, not run here: $(jq -r 'to_entries | map("\(.key) (\(.value))") | join(", ")' <<<"$skipped")" >&2
fi
[ -z "${review_only:-}" ] || echo "local-ci: review only ($review_only); no checks run here" >&2
parallel=1
if [ "${LOCAL_CI_PARALLEL:-1}" = 0 ] || ((BASH_VERSINFO[0] < 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] < 1))); then
  parallel=0
fi
t_checks=$SECONDS
n_jobs="$(jq length <<<"$plan")"
load_entry() { # <index>: that plan entry's fields, as the job functions read them
  local entry
  entry="$(jq -c --argjson i "$1" '.[$i]' <<<"$plan")"
  job="$(jq -r .name <<<"$entry")"
  jcfg="$(jq -c .cfg <<<"$entry")"
  kind="$(jq -r .kind <<<"$entry")"
  inputs="$(jq -c .inputs <<<"$entry")"
  wd="$(jq -r '.wd // ""' <<<"$entry")"
  go_version="$(jq -r '.go_version // ""' <<<"$entry")"
  node_version="$(jq -r '.node_version // ""' <<<"$entry")"
  pnpm_version="$(jq -r '.pnpm_version // ""' <<<"$entry")"
  reuse_inputs="$(jq -c '.reuse_inputs // null' <<<"$entry")"
}
# By index, not `while read`: anything in a job that read stdin would eat the remaining entries.
# A job whose pass prepare_job reused is recorded there and not run below.
to_run=""
runner_id="$(runner_fingerprint)"
for ((i = 0; i < n_jobs; i++)); do
  load_entry "$i"
  prepare_job
  [ -f "$work/reused-$job" ] || to_run="${to_run:+$to_run,}$job"
done

job="$to_run"
state checks
pids=()
names=()
job_t0=()
finish() { # <index into names>: that job's logs and exit, into the run's
  local j="${names[$1]}" e="" fp=""
  { echo "::: job $j"; cat "$work/$j.checks.log" 2>/dev/null || true; } >> "$out/checks.log"
  { echo "::: job $j"; cat "$work/$j.proxy.log" 2>/dev/null || true; } >> "$out/checks-proxy.log"
  [ ! -f "$work/exit-$j" ] || e="$(cat "$work/exit-$j")"
  # Recorded for a job with inputs whether it passed or not; only a pass is ever reused.
  [ ! -f "$work/fingerprint-$j" ] || fp="$(cat "$work/fingerprint-$j")"
  checks_jobs="$(jq -c --arg n "$j" --arg e "$e" --argjson s "$((SECONDS - job_t0[$1]))" --arg fp "$fp" \
    --argjson si "$(jq -c --arg n "$j" 'map(select(.name == $n))[0].cfg.skip_inputs // {}' <<<"$plan")" \
    '. + {($n): ((if $e == "" then {error: "could not run", seconds: $s} else {exit: ($e | tonumber), seconds: $s} end)
                 + (if $si == {} then {} else {skipped_inputs: $si} end)
                 + (if $fp == "" then {} else {fingerprint: $fp} end))}' <<<"$checks_jobs")"
}
for ((i = 0; i < n_jobs; i++)); do
  load_entry "$i"
  [ ! -f "$work/reused-$job" ] || continue
  job_t0+=("$SECONDS")
  names+=("$job")
  (execute_job) &
  pids+=("$!")
  if [ "$parallel" = 0 ]; then
    wait "$!" || true
    # The index into names, which leaves out reused jobs, not into the plan.
    finish "$((${#names[@]} - 1))"
  fi
done
if [ "$parallel" = 1 ]; then
  # Only the pids still running: `wait -n` given one that already finished returns it again at
  # once, every time, so a job that ended early would be counted for the others.
  running=("${pids[@]}")
  while [ "${#running[@]}" -gt 0 ]; do
    done_pid=""
    wait -n -p done_pid "${running[@]}" || true
    if [ -z "$done_pid" ]; then
      # Never seen, but no job may go unrecorded: a missing one would let the run pass. Wait
      # for each left, one by one, and record them all.
      for p in "${running[@]}"; do
        wait "$p" || true
        for i in "${!pids[@]}"; do
          if [ "${pids[$i]}" = "$p" ]; then finish "$i"; fi
        done
      done
      break
    fi
    for i in "${!pids[@]}"; do
      if [ "${pids[$i]}" = "$done_pid" ]; then finish "$i"; fi
    done
    left=()
    for p in "${running[@]}"; do [ "$p" = "$done_pid" ] || left+=("$p"); done
    running=(${left[@]+"${left[@]}"})
  done
fi
checks_s=$((SECONDS - t_checks))

failed="$(jq -r 'to_entries | map(select(.value.exit != null and .value.exit != 0) | .key) | join(", ")' <<<"$checks_jobs")"
broken="$(jq -r 'to_entries | map(select(.value.error != null) | .key) | join(", ")' <<<"$checks_jobs")"
if [ -n "$broken" ]; then
  tail -40 "$out/checks.log" >&2
  die "job(s) $broken could not run (${checks_s}s; log: $out/checks.log)"
fi
if [ -n "$failed" ]; then
  checks_exit="$(jq '[.[] | .exit // 0] | max' <<<"$checks_jobs")"
  write_result fail-checks "$checks_exit" null null
  tail -40 "$out/checks.log" >&2
  echo "local-ci: checks FAILED in $failed (${checks_s}s); no review of code that fails CI" >&2
  exit 1
fi
job=""
reused="$(jq -r 'to_entries | map(select(.value.reused_from != null) | "\(.key) from \(.value.reused_from[:12])") | join(", ")' <<<"$checks_jobs")"
echo "local-ci: checks passed (${checks_s}s${reused:+; reused: $reused})" >&2

# --- review -----------------------------------------------------------------------------------
state review
echo "local-ci: review of ${base:0:12}...${sha:0:12} with $reviewer ${MODEL:-default} ($EFFORT) (log: $out/review.log)" >&2
t0=$SECONDS
docker network create --internal --label "local-ci.run=$ns" "$ns-review" >/dev/null
start_proxy "$ns-review" "$ns-review-proxy" "$review_network_allow"

# NONESSENTIAL_TRAFFIC off: telemetry and update checks would only be refused at the proxy.
if (ulimit -f 32768; tar -C "$work/review" -cf - . | CLAUDE_CODE_OAUTH_TOKEN="${LOCAL_CI_CLAUDE_TOKEN:-}" docker run "${run_cpus[@]}" --rm -i \
  --label "local-ci.run=$ns" --network "$ns-review" \
  -e HTTPS_PROXY=http://proxy:8888 -e HTTP_PROXY=http://proxy:8888 \
  "${review_options[@]}" -e SHA="$sha" -e BASE="$base" -e MODEL="$MODEL" -e EFFORT="$EFFORT" \
  "$review_image" > "$out/review.raw.json" 2> "$out/review.log"); then
  review_exit=0
else
  review_exit=$?
fi
review_s=$((SECONDS - t0))
# Kept beside the result: a refused host is the first thing to look for when a review fails.
docker logs "$ns-review-proxy" > "$out/proxy.log" 2>&1 || true

envelope="$(jq -c . "$out/review.raw.json" 2>/dev/null)" || envelope=null
review="$(jq -ce '.structured_output // (.result | fromjson?) // empty' "$out/review.raw.json" 2>/dev/null)" || review=""
if [ "$review_exit" -ne 0 ] || [ -z "$review" ] || ! jq -e '.findings | type == "array"' <<<"$review" >/dev/null; then
  write_result error 0 null "${envelope:-null}"
  tail -20 "$out/review.log" >&2
  die "the review produced no findings list (exit $review_exit); see $out/review.raw.json"
fi

blocking="$(jq '[.findings[] | select(.severity == "blocking")] | length' <<<"$review")"
if [ "$blocking" -eq 0 ]; then status=pass; else status=fail-review; fi
write_result "$status" 0 "$review" "$envelope"

jq -r '.findings[] | "  [\(.severity)] \(.file):\(.line)  \(.summary)"' <<<"$review" >&2
jq -r '.summary' <<<"$review" >&2
echo "local-ci: $status (checks ${checks_s}s, review ${review_s}s; $out/result.json)" >&2
[ "$status" = pass ] || exit 2
