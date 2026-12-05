#!/usr/bin/env bash
# Tests for run.sh's reuse of a job's pass (.local-ci.yml `inputs`). No Docker, no network, no
# token: `docker` is a fake that records which jobs' checks ran and decides their verdict from
# the files it is given, and the review is a fake that answers with no findings, or a blocking
# one when FAKE_REVIEW_BLOCKING=1. run.sh itself runs unchanged, against a throwaway consumer
# repository, with this checkout's local-ci/, review/ and workflows as its LOCAL_CI_SHARED.
#
#   ./local-ci/selftest.sh
#
# Every "reused" case is paired with a "runs" case that differs in one thing, so a reuse that
# is never taken, or always taken, fails one of the pair.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

for cmd in git jq yq; do
  command -v "$cmd" >/dev/null || {
    echo "$cmd is required" >&2
    exit 2
  }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state"
export FAKE_STATE="$WORK/state"
: >"$FAKE_STATE/ran.log"
: >"$FAKE_STATE/reviewed.log"

# The user's git config (hooks, signing) has no business in the throwaway repository.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.invalid
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.invalid

# What consumer-local-ci.sh extracts, from this checkout instead of a tag.
SHARED="$WORK/shared"
mkdir -p "$SHARED/.github/workflows"
cp -R "$ROOT/local-ci" "$ROOT/review" "$ROOT/review-rules" "$SHARED/"
cp "$ROOT/.github/workflows/go-ci.yml" "$ROOT/.github/workflows/node-pnpm-ci.yml" "$SHARED/.github/workflows/"

# --- the fake ----------------------------------------------------------------------------------
# Every docker call run.sh makes succeeds and prints nothing, except:
#   image inspect   the content (layers and config) from the tag and FAKE_IMAGE_SALT, so a test
#                   can change the image; and a NEW id on every `.Id` inspect, as Docker's
#                   containerd image store gives a rebuild that changed nothing
#   run -d          a container id
#   run, checks     (the one given -e SHA=): reads the tar, appends "<sha> <job>" to ran.log and
#                   its image to checks-images.log, and exits 1 when the tree has a file named
#                   FAIL.<job>
#   run, review     (the local-ci-review image): appends the sha to reviewed.log, keeps the
#                   changed-file list, and answers as the review container does
#   run -i, other   (the package fetch): reads its stdin
#   run -d          also appends its arguments to detached.log (the services' --tmpfs flags)
#   image inspect   of .Config.Volumes: postgres images declare /var/lib/postgresql/data, seeded
#                   ones /seed (cp finds a file there) and /scratch (empty); the empty
#                   directories are owned by 1000:1001, mode 700, but /scratch 3750 and
#                   postgres's 1777
#   ps/network ls/volume ls  with a .Label format: the run labels in FAKE_STATE/labels (the
#                   sweep's view of the host); filtered by local-ci.run=<ns>: one id, c:<ns>,
#                   n:<ns> or v:<ns>
#   rm, network rm, volume rm  append what they were given to removed.log
#   build           a local-ci-run tag is kept in tags (`image ls` lists them, `image rm` drops
#                   them), and inspects as the other tag of its build; inspected refs go to
#                   inspected.log
#   info --format   FAKE_NCPU (8) and FAKE_CPUSET (true)
#   run, build      their arguments, one call a line, go to calls.log
cat >"$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
sub="$1"
shift
labelled() { # <prefix> <args...>: the id of what a local-ci.run=<ns> filter selects
  local p="$1" a
  shift
  case "$*" in *'.Label'*) cat "$FAKE_STATE/labels" 2>/dev/null || true; return 0 ;; esac
  for a in "$@"; do
    case "$a" in label=local-ci.run=*) echo "$p:${a#label=local-ci.run=}" ;; esac
  done
}
case "$sub" in run | build) printf '%s %s\n' "$sub" "$*" >>"$FAKE_STATE/calls.log" ;; esac
case "$sub" in
  info) case "$*" in *NCPU*) echo "${FAKE_NCPU-8} ${FAKE_CPUSET-true}" ;; esac ;;
  ps) labelled c "$@" ;;
  create) echo probe ;;
  cp)
    if [[ "$1" == *:/scratch/. ]]; then
      # Write the intended mode directly to the archive. The host may strip setgid
      # from a directory created by an unprivileged test process.
      perl -MArchive::Tar -e '
        my $tar = Archive::Tar->new;
        $tar->add_data("./", "", {type => 5, uid => 1000, gid => 1001, mode => 03750});
        binmode STDOUT;
        print $tar->write;
      '
      exit 0
    fi
    # What the image ships at a VOLUME: files under /seed, nothing anywhere else.
    d="$(mktemp -d)"
    # And /unreadable, where the copy fails: unknown, so it must not get a tmpfs either.
    mode=700
    case "$1" in
      *:/seed/.) echo shipped >"$d/f" ;;
      *:/unreadable/.) rm -rf "$d"; exit 1 ;;
      *:/var/lib/postgresql/data/.) mode=1777 ;;
    esac
    chmod "$mode" "$d"
    # Not root's, as in an image whose service runs as its own user.
    case "$(tar --version)" in
      *"GNU tar"*) tar --owner=1000 --group=1001 -cf - -C "$d" . ;;
      *) tar --uid 1000 --gid 1001 -cf - -C "$d" . ;;
    esac
    chmod 700 "$d"
    rm -rf "$d" ;;
  rm) echo "rm $*" >>"$FAKE_STATE/removed.log" ;;
  network | volume)
    case "$1" in
      ls) shift; labelled "${sub:0:1}" "$@" ;;
      rm) shift; echo "$sub rm $*" >>"$FAKE_STATE/removed.log" ;;
    esac ;;
  build)
    shared="" prev=""
    for a in "$@"; do
      if [ "$prev" = -t ]; then
        case "$a" in
          local-ci-run:*) echo "${a#local-ci-run:}" >>"$FAKE_STATE/tags"; echo "${a#local-ci-run:} $shared" >>"$FAKE_STATE/alias" ;;
          *) shared="$a" ;;
        esac
      fi
      prev="$a"
    done ;;
  image)
    case "$1" in
      ls) cat "$FAKE_STATE/tags" 2>/dev/null || true; exit 0 ;;
      rm)
        shift
        echo "image rm $*" >>"$FAKE_STATE/removed.log"
        for a in "$@"; do
          grep -vx -- "${a#local-ci-run:}" "$FAKE_STATE/tags" >"$FAKE_STATE/tags.new" || true
          mv "$FAKE_STATE/tags.new" "$FAKE_STATE/tags"
        done
        exit 0 ;;
    esac
    [ "$1" = inspect ] || exit 0
    ref="${!#}"
    case "$*" in *.Id*) echo "$ref" >>"$FAKE_STATE/inspected.log" ;; esac
    case "$ref" in
      local-ci-run:*)
        ref="$(awk -v t="${ref#local-ci-run:}" '$1 == t { r = $2 } END { print r }' "$FAKE_STATE/alias")"
        [ -n "$ref" ] || exit 1 ;;
    esac
    case "$*" in
      *Volumes*)
        case "$ref" in
          postgres*) echo '{"/var/lib/postgresql/data":{}}' ;;
          seeded*) echo '{"/seed":{},"/scratch":{},"/unreadable":{}}' ;;
          *) echo null ;;
        esac
        exit 0 ;;
    esac
    case "$ref" in
      sha256:*) content="${ref#sha256:}" content="${content%.*}" ;; # an id this fake gave out
      *) content="$(printf '%s %s' "$ref" "${FAKE_IMAGE_SALT:-}" | git hash-object --stdin)" ;;
    esac
    case "$*" in
      *.Id*)
        echo x >>"$FAKE_STATE/ids"
        printf 'sha256:%s.%s\n' "$content" "$(wc -l <"$FAKE_STATE/ids" | tr -d ' ')" ;;
      *) printf '["sha256:%s"] {} linux/arm64\n' "$content" ;;
    esac ;;
  run)
    if [ "${!#}" = check ]; then
      [ "${FAKE_CODEX_CHECK_FAIL:-}" != 1 ]
      exit $?
    fi
    job="" sha="" interactive=0 detach=0 review=0
    for a in "$@"; do
      case "$a" in
        local-ci.job=*) job="${a#local-ci.job=}" ;;
        SHA=*) sha="${a#SHA=}" ;;
        -i) interactive=1 ;;
        -d) detach=1 ;;
        local-ci-run:*.1) review=1 ;;
      esac
    done
    if [ "$review" = 1 ]; then
      d="$(mktemp -d)"
      tar -xf - -C "$d"
      echo "$sha" >>"$FAKE_STATE/reviewed.log"
      cp "$d/files.txt" "$FAKE_STATE/review-files.txt"
      if [ -d "$d/.trusted-project" ]; then
        cp "$d/project_context.txt" "$FAKE_STATE/review-project-context.txt"
        cp "$d/.trusted-project/docs/review-rules/README.md" "$FAKE_STATE/review-project-rules.txt"
      fi
      rm -rf "$d"
      if [ "${FAKE_REVIEW_BLOCKING:-}" = 1 ]; then
        f='[{"file":"x","line":1,"severity":"blocking","summary":"fake","failure_scenario":"f","fix":"f"}]'
      else
        f='[]'
      fi
      jq -nc --argjson f "$f" '{structured_output: {findings: $f, rules_read: [], summary: "fake review"}, num_turns: 1, total_cost_usd: 0}'
    elif [ -n "$sha" ]; then
      d="$(mktemp -d)"
      tar -xf - -C "$d"
      echo "$sha $job" >>"$FAKE_STATE/ran.log"
      echo "${!#}" >>"$FAKE_STATE/checks-images.log"
      bad="$(find "$d/tree" -name "FAIL.$job" | head -1)"
      rm -rf "$d"
      echo "fake checks for $job"
      [ -z "$bad" ] || exit 1
    elif [ "$interactive" = 1 ]; then
      cat >/dev/null
    elif [ "$detach" = 1 ]; then
      echo "$*" >>"$FAKE_STATE/detached.log"
      echo fake-container
    fi ;;
  *) ;;
esac
FAKE
chmod +x "$WORK/bin/docker"
export PATH="$WORK/bin:$PATH"
# Only what each test sets: a LOCAL_CI_NO_REUSE or LOCAL_CI_PARALLEL the caller exported would
# change what is being tested.
unset LOCAL_CI_NO_REUSE LOCAL_CI_PARALLEL LOCAL_CI_MODEL LOCAL_CI_EFFORT LOCAL_CI_GOMODCACHE \
  LOCAL_CI_RULES_REF LOCAL_CI_RULES_REPO FAKE_IMAGE_SALT FAKE_REVIEW_BLOCKING LOCAL_CI_MAX_RUNS \
  LOCAL_CI_CPUS FAKE_NCPU FAKE_CPUSET
# Its own locks, never the host's: a real run on this machine must not wait on these, nor
# these on it.
export LOCAL_CI_CLAUDE_TOKEN=fake LOCAL_CI_SHARED="$SHARED" LOCAL_CI_LOCKS_DIR="$WORK/locks"
unset LOCAL_CI_REVIEWER FAKE_CODEX_CHECK_FAIL

# --- the consumer -------------------------------------------------------------------------------
# Four jobs, the reusable ones first, so a run that skips a job also shifts the ones after it:
#   back   inline, inputs: [backend/]
#   web    node-pnpm-ci, inputs: [frontend/, package.json, pnpm-lock.yaml], after: scripts/after.sh
#   cmp    inline, inputs: [backend], base: true
#   plain  inline, no inputs: runs every time, as before; services db (postgres), cache (no
#          VOLUME) and seed (a VOLUME with files, one without)
REPO="$WORK/repo"
mkdir -p "$REPO/.github/workflows" "$REPO/backend" "$REPO/frontend" "$REPO/scripts"
cd "$REPO"
git init -q -b main
cat >.github/workflows/ci.yml <<'EOF'
on: [push]
jobs:
  back:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ./backend/check.sh
  web:
    uses: tinbee/ci-workflows/.github/workflows/node-pnpm-ci.yml@v1
  cmp:
    runs-on: ubuntu-latest
    steps:
      - run: ./backend/compare.sh
  plain:
    runs-on: ubuntu-latest
    steps:
      - run: echo plain
EOF
LOCAL_CI_YML='jobs:
  back: { inputs: [backend/] }
  web: { inputs: [frontend/, package.json, pnpm-lock.yaml], after: scripts/after.sh }
  cmp: { inputs: [backend], base: true }
  plain: { services: { db: { image: "postgres:17" }, cache: { image: "redis:8" }, seed: { image: "seeded:1" } } }
'
printf '%s' "$LOCAL_CI_YML" >.local-ci.yml
echo '{"name":"consumer","packageManager":"pnpm@10.0.0"}' >package.json
echo 'lockfileVersion: 9.0' >pnpm-lock.yaml
echo 22 >.nvmrc
echo one >backend/main.txt
echo one >frontend/app.txt
echo one >other.txt
echo 'echo after' >scripts/after.sh
git add -A && git commit -qm root
git checkout -qb feat

RESULTS="$(cd "$(git rev-parse --git-common-dir)" && pwd)/local-ci"
FAILED=0
PASSED=0
ok() { PASSED=$((PASSED + 1)); }
fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL: $*" >&2
}

# change <message> <file> [<content>]: commit one change on the current branch; sets SHA.
# The content defaults to something new each time.
n=0
change() {
  n=$((n + 1))
  mkdir -p "$(dirname "$2")"
  if [ "${3+set}" = set ]; then printf '%s\n' "$3" >"$2"; else echo "change $n" >>"$2"; fi
  git add -A && git commit -qm "$1"
  SHA="$(git rev-parse HEAD)"
}

# lci [<env>...] -- [<run.sh args>...]: run.sh; RC is its exit, LOG its output.
LOG="$WORK/run.log"
lci() {
  local envs=()
  while [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  RC=0
  env ${envs[@]+"${envs[@]}"} bash "$SHARED/local-ci/run.sh" "$@" >"$LOG" 2>&1 || RC=$?
}
# run_on <sha> [<env>...]: the usual run, against main.
run_on() {
  local s="$1"
  shift
  lci "$@" -- --base main "$s"
}

result() { jq -c "$2" "$RESULTS/$1/result.json"; }
expect_rc() { # <what> <want>
  if [ "$RC" -eq "$2" ]; then ok; else
    fail "$1: exit $RC, wanted $2"
    sed 's/^/    /' "$LOG" >&2
  fi
}
is() { # <what> <got> <want>
  if [ "$2" = "$3" ]; then ok; else fail "$1: got $2, wanted $3"; fi
}
ran() { grep -qx "$1 $2" "$FAKE_STATE/ran.log"; }
expect_ran() { # <what> <sha> <job>: its checks ran, and the result records a run, not a reuse
  if ran "$2" "$3"; then ok; else fail "$1: $3 did not run on ${2:0:12}"; fi
  is "$1: $3 is recorded as run" "$(result "$2" ".checks.jobs.$3 | has(\"exit\") and (has(\"reused_from\") | not)")" true
}
expect_reused() { # <what> <sha> <job> <from sha>
  if ran "$2" "$3"; then fail "$1: $3 ran on ${2:0:12}"; else ok; fi
  is "$1: $3's entry" "$(result "$2" ".checks.jobs.$3 | {exit, seconds, reused_from}")" \
    "{\"exit\":0,\"seconds\":0,\"reused_from\":\"$4\"}"
}

# --- inputs: is validated where the config is read ----------------------------------------------
git checkout -q -b bad main
refused() { # <what> <.local-ci.yml> <part of the message>
  printf '%s' "$2" >.local-ci.yml
  git add -A && git commit -qm "bad: $1"
  lci -- --base main HEAD
  if [ "$RC" -eq 3 ] && grep -qF -- "$3" "$LOG"; then ok; else
    fail "refuses $1: exit $RC, wanted 3 with '$3'"
    sed 's/^/    /' "$LOG" >&2
  fi
}
jobs_with() { # <back's settings>: the consumer's config with back's replaced
  printf 'jobs:\n  back: %s\n  web: {}\n  cmp: {}\n  plain: {}\n' "$1"
}
refused "an absolute path" "$(jobs_with '{ inputs: [/etc] }')" "jobs.back.inputs entry '/etc'"
refused "a .. component" "$(jobs_with '{ inputs: [backend/../frontend] }')" "leaves the repository"
refused "a leading .." "$(jobs_with '{ inputs: [../x] }')" "jobs.back.inputs entry '../x'"
refused "a glob" "$(jobs_with '{ inputs: ["backend/*.go"] }')" "jobs.back.inputs entry 'backend/*.go'"
refused "the whole tree" "$(jobs_with '{ inputs: [.] }')" "must name a path inside the repository"
refused "a ./ prefix" "$(jobs_with '{ inputs: [./backend] }')" "must name a path inside the repository"
refused "an empty component" "$(jobs_with '{ inputs: [backend//x] }')" "must name a path inside the repository"
refused "an empty list" "$(jobs_with '{ inputs: [] }')" "jobs.back.inputs must be a non-empty list"
refused "a string" "$(jobs_with '{ inputs: backend/ }')" "jobs.back.inputs must be a non-empty list"
refused "an entry with a newline" "$(jobs_with '{ inputs: ["backend\nfrontend"] }')" "jobs.back.inputs must be a non-empty list"
refused "a non-string entry" "$(jobs_with '{ inputs: [1] }')" "jobs.back.inputs must be a non-empty list"
refused "inputs with skip" "$(jobs_with '{ skip: CI only, inputs: [backend/] }')" "takes no other settings"
refused "inputs with skip_inputs" \
  "$(printf 'jobs:\n  back: {}\n  web: { inputs: [frontend/], skip_inputs: { test_command: no } }\n  cmp: {}\n  plain: {}\n')" \
  "a job with skip_inputs always runs"
refused "a top-level inputs beside jobs:" "$(printf 'inputs: [backend/]\n%s' "$(jobs_with '{}')")" "has jobs: and a top-level inputs"
ln -s backend linked
refused "a symlink" "$(jobs_with '{ inputs: [linked] }')" "jobs.back.inputs entry 'linked' is a symlink"
git rm -q linked && git commit -qm "bad: no symlink"
is "nothing ran for a refused config" "$(wc -l <"$FAKE_STATE/ran.log" | tr -d ' ')" 0
git checkout -q feat

# --- reuse ---------------------------------------------------------------------------------------
echo two >frontend/app.txt
change "a: both" backend/main.txt
A="$SHA"
run_on "$A"
expect_rc "first run" 0
for j in back web cmp plain; do expect_ran "first run" "$A" "$j"; done
is "a job with inputs records its fingerprint" "$(result "$A" '.checks.jobs.back.fingerprint | test("^[0-9a-f]{40}$")')" true
is "a job without inputs records none" "$(result "$A" '.checks.jobs.plain | has("fingerprint")')" false
is "its components are kept beside the result" "\"$(git hash-object "$RESULTS/$A/fingerprint-back.json")\"" \
  "$(result "$A" '.checks.jobs.back.fingerprint')"
is "the same inputs, another job: another fingerprint" \
  "$(result "$A" '.checks.jobs.back.fingerprint != .checks.jobs.cmp.fingerprint')" true
# By the id the fingerprint names, not by a tag another run could rebuild meanwhile.
is "the checks run by image id" "$(grep -cv '^sha256:' "$FAKE_STATE/checks-images.log")" 0

change "b: frontend only" frontend/app.txt
B="$SHA"
run_on "$B"
expect_rc "frontend change" 0
expect_reused "frontend change" "$B" back "$A"
expect_reused "frontend change" "$B" cmp "$A"
expect_ran "frontend change" "$B" web
expect_ran "no inputs: runs as before" "$B" plain
is "a reused job keeps its fingerprint" "$(result "$B" '.checks.jobs.back.fingerprint')" "$(result "$A" '.checks.jobs.back.fingerprint')"
is "status with reused jobs" "$(result "$B" .status)" '"pass"'
# The review is of the whole diff, reused jobs or not: backend/main.txt changed on the branch.
if grep -qx "$B" "$FAKE_STATE/reviewed.log" && grep -qx backend/main.txt "$FAKE_STATE/review-files.txt"; then ok; else
  fail "the review of a run with reused jobs is not of the whole diff"
fi
# The pre-push hook passes a tip whose run passed with reused jobs.
RC=0
printf 'refs/heads/feat %s refs/heads/feat %s\n' "$B" 0000000000000000000000000000000000000000 \
  | bash "$SHARED/local-ci/run.sh" pre-push origin url >"$LOG" 2>&1 || RC=$?
expect_rc "pre-push of a pass with reused jobs" 0

change "c: backend" backend/main.txt
C="$SHA"
run_on "$C"
expect_ran "a change inside an input" "$C" back
expect_ran "a change inside an input" "$C" cmp
expect_reused "a change outside its inputs" "$C" web "$B"

change "d: .local-ci.yml" .local-ci.yml "$LOCAL_CI_YML# a comment"
D="$SHA"
run_on "$D"
for j in back web cmp; do expect_ran ".local-ci.yml changed" "$D" "$j"; done

change "e: ci.yml" .github/workflows/ci.yml "$(cat .github/workflows/ci.yml)
# a comment"
E="$SHA"
run_on "$E"
for j in back web cmp; do expect_ran "ci.yml changed" "$E" "$j"; done

change "f: the after script" scripts/after.sh
F="$SHA"
run_on "$F"
expect_ran "the after script changed" "$F" web
expect_reused "the after script changed" "$F" back "$E"

change "g: elsewhere" other.txt
G="$SHA"
run_on "$G" LOCAL_CI_NO_REUSE=1
expect_rc "LOCAL_CI_NO_REUSE=1" 0
for j in back web cmp plain; do expect_ran "LOCAL_CI_NO_REUSE=1" "$G" "$j"; done
is "LOCAL_CI_NO_REUSE=1 still records the fingerprint" "$(result "$G" '.checks.jobs.back.fingerprint')" "$(result "$F" '.checks.jobs.back.fingerprint')"

# Sequentially, through the same code: a reused job ahead of run ones must not shift them.
change "h: sequential" frontend/app.txt
H="$SHA"
run_on "$H" LOCAL_CI_PARALLEL=0
expect_rc "sequential" 0
expect_reused "sequential" "$H" back "$G"
expect_ran "sequential" "$H" web
expect_ran "sequential" "$H" plain
is "sequential: every job is recorded" "$(result "$H" '.checks.jobs | keys')" '["back","cmp","plain","web"]'

# What defines the run, outside the commit: the ci-workflows files and the checks image.
change "i: runner" other.txt
I="$SHA"
echo "# changed" >>"$SHARED/local-ci/README.md"
run_on "$I"
expect_ran "the ci-workflows files changed" "$I" back
change "j: image" other.txt
J="$SHA"
export FAKE_IMAGE_SALT=new
run_on "$J"
expect_ran "the checks image changed" "$J" back
change "k: neither" other.txt
K="$SHA"
run_on "$K"
expect_reused "neither changed" "$K" back "$J"

# A listed path that does not exist is part of the fingerprint: creating it runs the job.
LOCAL_CI_YML="${LOCAL_CI_YML/'back: { inputs: [backend/] }'/'back: { inputs: [backend/, sdk/] }'}"
grep -qF 'inputs: [backend/, sdk/]' <<<"$LOCAL_CI_YML" || { echo "selftest: could not edit the config" >&2; exit 2; }
change "l: list sdk/" .local-ci.yml "$LOCAL_CI_YML"
L="$SHA"
run_on "$L"
expect_rc "sdk/ listed" 0
expect_ran "inputs gained a path" "$L" back
change "m: elsewhere" other.txt
M="$SHA"
run_on "$M"
expect_reused "a missing input still missing" "$M" back "$L"
if grep -qF "inputs entry 'sdk' is not in ${M:0:12}" "$LOG"; then ok; else fail "a missing input is not named"; fi
change "n: create sdk/" sdk/x.txt
N="$SHA"
run_on "$N"
expect_ran "a missing input created" "$N" back
change "o: elsewhere" other.txt
O="$SHA"
run_on "$O"
expect_reused "after creating it" "$O" back "$N"

# base: true: the job also reads the base, so another base runs it; back does not read it.
change "p: elsewhere" other.txt
P="$SHA"
lci -- --base "$O" "$P"
expect_ran "cmp against another base" "$P" cmp
# N, which ran it: O reused N's pass, and a reuse always names the commit that ran the job.
expect_reused "back against another base" "$P" back "$N"

# --- only a pass is reused -----------------------------------------------------------------------
# The job failed: never reused, however often its inputs come back.
change "q: back fails" backend/FAIL.back
Q="$SHA"
run_on "$Q"
expect_rc "a failing job" 1
is "a failing job's status" "$(result "$Q" .status)" '"fail-checks"'
change "r: frontend only" frontend/app.txt
R="$SHA"
run_on "$R"
expect_rc "a failure is not reused" 1
expect_ran "a failure is not reused" "$R" back
git rm -q backend/FAIL.back && git commit -qm "s: back fixed"
S="$(git rev-parse HEAD)"
run_on "$S"
expect_reused "back to the inputs of the last pass that ran it" "$S" back "$N"

# The job passed, in a run that did not: another job failed.
touch frontend/FAIL.web
change "t: backend, and web fails" backend/main.txt
T="$SHA"
run_on "$T"
expect_rc "web fails" 1
is "back passed in a failed run" "$(result "$T" '.checks.jobs.back.exit')" 0
git rm -q frontend/FAIL.web && git commit -qm "u: web fixed"
U="$(git rev-parse HEAD)"
run_on "$U"
expect_rc "web fixed" 0
expect_ran "not from a fail-checks run" "$U" back

# The job passed, and the review blocked: fail-review, then accepted.
change "v: backend" backend/main.txt
V="$SHA"
run_on "$V" FAKE_REVIEW_BLOCKING=1
expect_rc "blocking review" 2
change "w: frontend only" frontend/app.txt
W="$SHA"
run_on "$W" FAKE_REVIEW_BLOCKING=1
expect_rc "blocking review again" 2
expect_ran "not from a fail-review run" "$W" back
lci -- accept "$V" selftest
expect_rc "accept V" 0
lci -- accept "$W" selftest
expect_rc "accept W" 0
change "x: frontend only" frontend/app.txt
X="$SHA"
run_on "$X"
expect_ran "not from an accepted run" "$X" back
change "y: frontend only" frontend/app.txt
Y="$SHA"
run_on "$Y"
expect_reused "from the pass" "$Y" back "$X"

# Within a pass, an entry that is not a run of its own that passed. Each is planted in X's
# result, the only pass with this fingerprint that ran back (Y reused it, and is removed); the
# run each provokes is removed again after.
rm -rf "${RESULTS:?}/$Y"
xres="$RESULTS/$X/result.json"
cp "$xres" "$WORK/x.json"
planted() { # <what> <jq update of X's result>
  jq -c "$2" "$WORK/x.json" >"$xres"
  change "z: $1" frontend/app.txt
  run_on "$SHA"
  expect_ran "not from an entry with $1" "$SHA" back
  rm -rf "${RESULTS:?}/$SHA"
  cp "$WORK/x.json" "$xres"
}
zero=0000000000000000000000000000000000000000
planted "skipped_inputs" '.checks.jobs.back += {skipped_inputs: {test_command: "planted"}}'
planted "an error" '.checks.jobs.back += {error: "could not run"} | del(.checks.jobs.back.exit)'
planted "an error and exit 0" '.checks.jobs.back += {error: "could not run"}'
planted "reused_from" ".checks.jobs.back += {reused_from: \"$zero\"}"
planted "a non-zero exit" '.checks.jobs.back.exit = 1'
planted "a skip and exit 0" '.checks.jobs.back += {skipped: "planted"}'
# The fingerprint is still in the file, under another job, so only the comparison excludes it.
planted "another fingerprint" ".checks.jobs.web.fingerprint = .checks.jobs.back.fingerprint | .checks.jobs.back.fingerprint = \"$zero\""
# Unplanted, the same kind of commit reuses X: the cases above differ from it in the entry alone.
# With another result unreadable, which is named, and does not stop the search.
chmod 000 "$RESULTS/$W/result.json"
change "z: control" frontend/app.txt
run_on "$SHA"
expect_reused "the control" "$SHA" back "$X"
if grep -qF "could not read every earlier result" "$LOG"; then ok; else fail "an unreadable result is not named"; fi
chmod 644 "$RESULTS/$W/result.json"
# Nor is a commit's own earlier result reused: re-running X runs back again.
run_on "$X"
if [ "$(grep -cx "$X back" "$FAKE_STATE/ran.log")" -eq 2 ]; then ok; else fail "re-running X reused its own pass"; fi

# A job none of whose inputs exist (a misspelt list) fingerprints nothing it reads: never reused.
LOCAL_CI_YML="${LOCAL_CI_YML/'back: { inputs: [backend/, sdk/] }'/'back: { inputs: [backnd/] }'}"
grep -qF 'inputs: [backnd/]' <<<"$LOCAL_CI_YML" || { echo "selftest: could not edit the config" >&2; exit 2; }
change "all inputs missing" .local-ci.yml "$LOCAL_CI_YML"
run_on "$SHA"
expect_ran "no input exists" "$SHA" back
change "all inputs missing, again" other.txt
run_on "$SHA"
expect_rc "no input exists, again" 0
expect_ran "no input exists, again" "$SHA" back

# --- what a run leaves behind -------------------------------------------------------------------
# Every container removal takes its anonymous volumes with it; the whole collection, not one call.
if [ -s "$FAKE_STATE/removed.log" ] && ! grep '^rm ' "$FAKE_STATE/removed.log" | grep -qv '^rm -f -v '; then ok; else
  fail "a container removal without -v: $(grep '^rm ' "$FAKE_STATE/removed.log" | grep -v '^rm -f -v ' | head -1)"
fi
# A service whose image declares a VOLUME runs with a tmpfs there; one that declares none gets none.
if grep -q -- '--name .*-plain-db .*--tmpfs /var/lib/postgresql/data:uid=1000,gid=1001,mode=1777 .*postgres:17$' "$FAKE_STATE/detached.log"; then ok; else
  fail "the postgres service has no tmpfs over its VOLUME"
fi
if grep -- '--name .*-plain-cache ' "$FAKE_STATE/detached.log" | grep -q -- --tmpfs; then
  fail "a service with no VOLUME got a tmpfs"
else ok; fi
# An image that declares no VOLUME is no error (jq on `null`), in any run so far.
if grep -rq 'jq: error' "$LOG"; then fail "a jq error in the run: $(grep -m1 'jq: error' "$LOG")"; else ok; fi
# A VOLUME the image ships files in keeps them (no tmpfs); its empty one gets a tmpfs.
seedline="$(grep -- '--name .*-plain-seed ' "$FAKE_STATE/detached.log" | tail -1)"
# The tmpfs takes the directory's owner and mode, or a non-root service cannot write there.
case "$seedline" in
  *"--tmpfs /scratch:uid=1000,gid=1001,mode=3750 "*) ok ;;
  *) fail "an empty VOLUME of a seeded image got no tmpfs with its owner and mode: $seedline" ;;
esac
case "$seedline" in *"--tmpfs /seed"[:\ ]*) fail "a VOLUME the image ships files in got a tmpfs over them" ;; *) ok ;; esac
case "$seedline" in *"--tmpfs /unreadable"[:\ ]*) fail "a VOLUME that could not be read got a tmpfs" ;; *) ok ;; esac
# tmpfs_options reads both tars' listings, whichever one this host has. <listing>|<expected>,
# empty where it must refuse (the VOLUME then keeps its volume).
eval "$(sed -n '/^tmpfs_options() {$/,/^}$/p' "$SHARED/local-ci/run.sh")"
while IFS='|' read -r listing want; do
  is "tmpfs options of '$listing'" "$(tmpfs_options "$listing" || true)" "$want"
done <<'EOF'
drwx------  0 1000   1001        0 Nov 16 02:56 ./|uid=1000,gid=1001,mode=700
drwx------ 1000/1001         0 2026-11-16 02:56 ./|uid=1000,gid=1001,mode=700
drwxr-xr-x 0/0               0 2026-11-16 02:56 ./|uid=0,gid=0,mode=755
drwxrwxrwt  0 999    999         0 Nov 12 15:10 ./|uid=999,gid=999,mode=1777
drwsr-sr-t 5/6               0 2026-11-16 02:56 ./|uid=5,gid=6,mode=7755
drwSr-Sr-T 5/6               0 2026-11-16 02:56 ./|uid=5,gid=6,mode=7644
d-w---x--x 5/6               0 2026-11-16 02:56 ./|uid=5,gid=6,mode=211
drwx------ vmail/vmail       0 2026-11-16 02:56 ./|
-rw-r--r-- 0/0               0 2026-11-16 02:56 ./|
(could not read)|
|
EOF
is "tmpfs options of a directory with a file in it" \
  "$(tmpfs_options $'drwx------ 0/0 0 2026-11-16 02:56 ./\n-rw------- 0/0 1 2026-11-16 02:56 ./f' || true)" ""
# A run removes its own lock file on the way out.
is "no run lock file left by finished runs" "$(find "$WORK/locks" -name 'run-*' | wc -l | tr -d ' ')" 0

# --- locks --------------------------------------------------------------------------------------
LOCKS="$WORK/locks"
# hold <file>: a process holding that lock file, as a run holds its own; HOLDER is its pid.
hold() {
  bash -c 'exec 9>>"$1"
    perl -MFcntl=:flock -e "open(my \$h, \">&=\", 9) or exit 2; flock(\$h, LOCK_EX | LOCK_NB) or exit 1" || exit 1
    printf "other 0123456789ab (pid %s)\n" "$$" >"$1"
    exec sleep 600' _ "$1" &
  HOLDER=$!
  for _ in $(seq 1 50); do grep -q other "$1" 2>/dev/null && return 0; sleep 0.1; done
  echo "selftest: could not hold $1" >&2
  exit 2
}
release() { kill -9 "$HOLDER" 2>/dev/null || true; wait "$HOLDER" 2>/dev/null || true; }
free() { # <file>: 0 when nothing holds its lock
  perl -MFcntl=:flock -e 'open(my $h, ">>", $ARGV[0]) or exit 2; flock($h, LOCK_EX | LOCK_NB) or exit 1' "$1"
}

# Every slot taken: the run waits, saying who holds it, and starts nothing until one is free.
# The holder then dies by SIGKILL, with no cleanup, and that alone frees its slot.
hold "$LOCKS/slot-1"
change "slot: waits" other.txt
( run_on "$SHA" LOCAL_CI_MAX_RUNS=1; echo "$RC" >"$WORK/slot-rc" ) &
bg=$!
for _ in $(seq 1 100); do
  [ "$(jq -r .phase "$RESULTS/$SHA/state.json" 2>/dev/null)" = waiting ] && break
  sleep 0.1
done
is "every slot taken: the run is waiting" "$(jq -r .phase "$RESULTS/$SHA/state.json" 2>/dev/null)" waiting
is "nothing ran while waiting" "$(grep -c "^$SHA " "$FAKE_STATE/ran.log" || true)" 0
release
wait "$bg"
RC="$(cat "$WORK/slot-rc")"
expect_rc "after the holder was killed" 0
expect_ran "after the holder was killed" "$SHA" plain
if grep -qF "waiting for a run slot; all 1 are taken (other 0123456789ab (pid " "$LOG"; then ok; else
  fail "the wait does not name who holds the slot"
fi
if free "$LOCKS/slot-1"; then ok; else fail "a finished run left its slot taken"; fi

# Paired: one slot taken of two, so the run takes the other and does not wait.
hold "$LOCKS/slot-1"
change "slot: one free" other.txt
run_on "$SHA" LOCAL_CI_MAX_RUNS=2
release
expect_rc "a free slot" 0
if grep -q "waiting for a run slot" "$LOG"; then fail "a run waited with a slot free"; else ok; fi
if grep -qF "${SHA:0:12}" "$LOCKS/slot-2"; then ok; else fail "the run did not take slot 2"; fi

for bad in 0 abc -1 1000; do
  lci LOCAL_CI_MAX_RUNS="$bad" -- --base main "$SHA"
  if [ "$RC" -eq 3 ] && grep -qF "LOCAL_CI_MAX_RUNS '$bad'" "$LOG"; then ok; else fail "LOCAL_CI_MAX_RUNS=$bad: exit $RC"; fi
done

# --- CPUs: every container and image build of a run is pinned to its slot's set --------------
# pinned <name> <set>: the last run's calls, every one of them, carry <set>; and the run did
# make each kind of call, so an empty log cannot pass.
pinned() {
  local unpinned
  unpinned="$(grep -v -e "^run --cpuset-cpus $2 " -e "^build --resource cpuset-cpus=$2 " "$FAKE_STATE/calls.log" | head -1)" || true
  is "$1: every run and build is on CPUs $2" "$unpinned" ""
  local kind
  for kind in '^build .*local-ci-review ' '^build .*local-ci-proxy ' '^build .*node.Dockerfile' \
    '^run .*-proxy .*local-ci-run:.*\.2$' '--entrypoint chown' 'node-fetch.sh' '--entrypoint sh' \
    '--entrypoint tail' '--name [^ ]*-plain-db ' ' -e SHA=[^ ]* .* sha256:[^ ]*$' ' local-ci-run:.*\.1$'; do
    if grep -q -e "$kind" "$FAKE_STATE/calls.log"; then ok; else fail "$1: no call matching $kind"; fi
  done
}
cpu_run() { # <name> <env>...: a run in which every job runs, its calls alone in calls.log
  local name="$1"
  shift
  change "cpus: $name" frontend/cpus.txt
  : >"$FAKE_STATE/calls.log"
  run_on "$SHA" LOCAL_CI_NO_REUSE=1 "$@"
  expect_rc "cpus: $name" 0
}
cpu_run "default"
pinned "half of 8 by default, slot 1" 0,1,2,3
hold "$LOCKS/slot-1"
cpu_run "slot 2"
pinned "the next half in slot 2" 4,5,6,7
cpu_run "wraps" LOCAL_CI_CPUS=6
pinned "a set past the last CPU wraps" 6,7,0,1,2,3
release
cpu_run "set" LOCAL_CI_CPUS=3
pinned "LOCAL_CI_CPUS" 0,1,2
cpu_run "floor" FAKE_NCPU=18 LOCAL_CI_MAX_RUNS=4
pinned "the share is rounded down" 0,1,2,3
cpu_run "one each" LOCAL_CI_MAX_RUNS=9 LOCAL_CI_CPUS=1
pinned "more runs than CPUs, with LOCAL_CI_CPUS" 0
# refused <message> <env>...: exit 3 saying <message>, with nothing run or built.
refused() {
  local msg="$1"
  shift
  : >"$FAKE_STATE/calls.log"
  lci "$@" -- --base main "$SHA"
  if [ "$RC" -eq 3 ] && grep -qF "$msg" "$LOG"; then ok; else fail "$*: exit $RC, wanted 3 and '$msg'"; fi
  is "$*: nothing ran or was built" "$(cat "$FAKE_STATE/calls.log")" ""
}
for bad in 0 abc -1 1.5; do refused "LOCAL_CI_CPUS '$bad'" LOCAL_CI_CPUS="$bad"; done
refused "LOCAL_CI_CPUS=9 is more than Docker's 8 CPUs" LOCAL_CI_CPUS=9
refused "leaves a run none of Docker's 8 CPUs" LOCAL_CI_MAX_RUNS=9
refused "cannot pin containers to CPUs" FAKE_CPUSET=false
refused "Docker's CPU count '0'" FAKE_NCPU=0
# The calls the fake consumer never reaches (the Go image) and any added later: every
# `docker run` and `docker build` in run.sh names the run's set. `docker create` is left out:
# its container is never started.
unbounded="$(sed -e :a -e '/\\$/N; s/\\\n//; ta' "$SHARED/local-ci/run.sh" | grep -v '^[[:space:]]*#' |
  grep -E 'docker (run|build) ' | grep -v -E 'docker run "\$\{run_cpus\[@\]\}"|docker build "\$\{build_cpus\[@\]\}"' || true)"
is "no docker run or build in run.sh without the run's CPUs" "$unbounded" ""

# --- images: a run keeps its own until it is over ----------------------------------------------
# The shared tag moves with the next build, and Docker removes an image nothing names.
change "images" frontend/images.txt
: >"$FAKE_STATE/calls.log"
: >"$FAKE_STATE/inspected.log"
: >"$FAKE_STATE/removed.log"
run_on "$SHA" LOCAL_CI_NO_REUSE=1
expect_rc "images" 0
builds="$(grep -c '^build .*node.Dockerfile' "$FAKE_STATE/calls.log" || true)"
is "each job's build has a tag of its own" \
  "$(grep '^build .*node.Dockerfile' "$FAKE_STATE/calls.log" | grep -o -- '-t local-ci-run:local-ci-repo-[0-9]*\.[0-9]* ' | sort -u | wc -l | tr -d ' ')" "$builds"
is "the checks image's id is read by the run's tag" "$(grep -c '^local-ci-run:' "$FAKE_STATE/inspected.log" || true)" "$builds"
is "a finished run keeps no image tag" "$(cat "$FAKE_STATE/tags")" ""
if grep -q '^image rm local-ci-run:local-ci-repo-[0-9]*\.1 ' "$FAKE_STATE/removed.log"; then ok; else
  fail "the run did not remove its image tags"
fi

# --- the sweep: only what a run that is over left behind ----------------------------------------
# 4194305 is above every pid_max (Linux's ceiling is 2^22, macOS's 99999): never a live pid.
gone=4194305
printf '%s\n' "local-ci-legacy-$gone" "local-ci-alive-$$" "local-ci-held-$gone" "local-ci-free-$gone" \
  "not-ours-$gone" "local-ci-free-$gone" >"$FAKE_STATE/labels"
hold "$LOCKS/run-local-ci-held-$gone"
: >"$LOCKS/run-local-ci-free-$gone"
# A run killed before it labelled anything leaves a lock file and nothing else.
: >"$LOCKS/run-local-ci-unlabelled-$gone"
: >"$FAKE_STATE/removed.log"
# Image tags, two of them all a dead run left; a repository name may hold a dot.
printf '%s\n' "local-ci-img.only-$gone.1" "local-ci-img.only-$gone.12" "local-ci-held-$gone.1" \
  "local-ci-alive-$$.1" >"$FAKE_STATE/tags"
change "sweep" other.txt
run_on "$SHA"
release
rm -f "$FAKE_STATE/labels"
expect_rc "a run that sweeps" 0
swept() { grep -qx "$1" "$FAKE_STATE/removed.log"; }
for what in "rm -f -v c:%s" "network rm n:%s" "volume rm v:%s"; do
  # shellcheck disable=SC2059 # the format is the test's own
  for gone_ns in "local-ci-legacy-$gone" "local-ci-free-$gone"; do
    if swept "$(printf "$what" "$gone_ns")"; then ok; else fail "not swept: $(printf "$what" "$gone_ns")"; fi
  done
  # shellcheck disable=SC2059
  for kept in "local-ci-alive-$$" "local-ci-held-$gone" "not-ours-$gone"; do
    if swept "$(printf "$what" "$kept")"; then fail "swept a live or foreign run: $(printf "$what" "$kept")"; else ok; fi
  done
done
if swept "image rm local-ci-run:local-ci-img.only-$gone.1 local-ci-run:local-ci-img.only-$gone.12"; then ok; else
  fail "a dead run's image tags were not swept: $(grep '^image rm' "$FAKE_STATE/removed.log" | head -3)"
fi
is "live runs keep their image tags" "$(sort "$FAKE_STATE/tags" | tr '\n' ' ')" \
  "$(printf '%s\n' "local-ci-alive-$$.1" "local-ci-held-$gone.1" | sort | tr '\n' ' ')"
is "a free lock is swept once, though listed twice" "$(grep -c "^rm -f -v c:local-ci-free-$gone$" "$FAKE_STATE/removed.log")" 1
if [ -e "$LOCKS/run-local-ci-free-$gone" ]; then fail "a swept run's lock file is still there"; else ok; fi
if [ -e "$LOCKS/run-local-ci-held-$gone" ]; then ok; else fail "a live run's lock file was removed"; fi
if [ -e "$LOCKS/run-local-ci-unlabelled-$gone" ]; then fail "a free lock file with no resources is still there"; else ok; fi
rm -f "$LOCKS/run-local-ci-held-$gone"

# Each attempt supersedes the old verdict, including failures before Docker starts.
run_on "$SHA" LOCAL_CI_CLAUDE_TOKEN=
expect_rc "early rerun failure" 3
is "early failure replaces the previous pass" "$(result "$SHA" .status)" '"error"'

# Codex reuses the review path with its own container credential and preflight.
change "Define the reusable review workflow" .github/workflows/claude-review.yml 'jobs:
  review: {runs-on: ubuntu-latest}'
change "Set merged review context in its caller" .github/workflows/review.yml 'jobs:
  claude-review:
    uses: tinbee/ci-workflows/.github/workflows/claude-review.yml@v1
    with:
      project_context: Trusted project context'
change "Set merged review rules" docs/review-rules/README.md 'Trusted project rules'
change "Exclude merged rules from release archives" .gitattributes 'docs/review-rules/README.md export-ignore'
change "Add a fixture outside the top-level workflows" .github/workflows/fixtures/invalid.yml 'jobs: ['
git update-ref refs/remotes/origin/main "$SHA"
change "Revise proposed context" .github/workflows/review.yml 'jobs:
  claude-review:
    uses: tinbee/ci-workflows/.github/workflows/claude-review.yml@v1
    with:
      project_context: Proposed project context'
change "Revise proposed rules" docs/review-rules/README.md 'Proposed project rules'
git config filter.review-rule.smudge 'sed s/Trusted/Transformed/'
change "Configure a checkout filter in the proposed branch" .gitattributes 'docs/review-rules/README.md export-ignore filter=review-rule'
: > "$FAKE_STATE/calls.log"
run_on "$SHA" LOCAL_CI_REVIEWER=codex LOCAL_CI_CLAUDE_TOKEN=
expect_rc "select Codex without a Claude token" 0
is "store the selected provider" "$(result "$SHA" .review.provider)" '"codex"'
is "Codex reads the merged context from the reusable workflow caller" "$(cat "$FAKE_STATE/review-project-context.txt")" 'Trusted project context'
is "Codex receives merged rules without filters or export-ignore" "$(cat "$FAKE_STATE/review-project-rules.txt")" 'Trusted project rules'
git config --unset filter.review-rule.smudge
if grep -q '^build .*codex.Dockerfile ' "$FAKE_STATE/calls.log" &&
   grep -q '^run .*local-ci-codex-auth.*\.1 check$' "$FAKE_STATE/calls.log" &&
   grep -q '^run .*local-ci-codex-auth.*\.1$' "$FAKE_STATE/calls.log" &&
   ! grep '^run ' "$FAKE_STATE/calls.log" | grep -vE '\.1( check)?$' | grep -q local-ci-codex-auth &&
   ! grep -q CLAUDE_CODE_OAUTH_TOKEN "$FAKE_STATE/calls.log"; then
  ok
else
  fail 'Codex did not isolate its credentials to the review image'
fi
run_on "$SHA" LOCAL_CI_REVIEWER=codex FAKE_CODEX_CHECK_FAIL=1
expect_rc "refuse to run when the Codex preflight fails" 3
is "preflight failure invalidates the earlier result" "$(result "$SHA" .status)" '"error"'
run_on "$SHA" LOCAL_CI_REVIEWER=codex LOCAL_CI_WORKSPACE_ID=managed
expect_rc "refuse a personal Codex session on a managed worker" 3

# Worker jobs must use the proxy selected by the host and can hold no ambient fetch.
change "worker CI" .github/workflows/ci.yml 'on: [push]
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/setup-go@v7
        with: {go-version: "1.27.4"}
      - run: go test ./...'
change "worker CI config" .local-ci.yml 'jobs: {go: {}}'
change "worker needs Go dependencies" go.mod $'module example.invalid/demo\n\ngo 1.27.4'
mkdir -p "$WORK/approved/go"
run_on "$SHA" LOCAL_CI_WORKSPACE_ID=workspace-a
expect_rc "worker without approved modules" 3
run_on "$SHA" LOCAL_CI_WORKSPACE_ID=workspace-a LOCAL_CI_AUTHORIZED_GOPROXY="$WORK/approved"
expect_rc "worker with approved modules" 0
if grep -Fq "$WORK/approved/go:/goproxy:ro" "$FAKE_STATE/calls.log"; then ok; else fail 'the approved proxy was not mounted'; fi

deadline_rc=0
perl "$SHARED/local-ci/deadline.pl" 1 sleep 60 >"$WORK/deadline.log" 2>&1 || deadline_rc=$?
is "deadline expires with an infrastructure failure" "$deadline_rc" 3

echo "selftest: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
