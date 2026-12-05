# local-ci

A repo's CI checks and a cold-context review run on a commit **before it is
pushed**, each in a throwaway container. GitHub CI still runs on the push and stays the merge
gate. This exists so review rounds happen before CI, instead of each round waiting on a CI
run and a label.

```sh
make local-ci                                        # checks + review of HEAD against origin/main
scripts/local-ci.sh accept <sha> "<why it is wrong>"  # override a fail-review
```

Claude is the default reviewer. On a trusted Local CI machine, set
`LOCAL_CI_REVIEWER=codex` to use Codex with a ChatGPT subscription session.
From the `ci-workflows` checkout, sign in to the review container once:

```sh
docker build -t local-ci-codex-review -f review/local/codex.Dockerfile review
docker run --rm --mount type=volume,source=local-ci-codex-auth,target=/home/node/.codex \
  local-ci-codex-review login
```

Enable device code login in your ChatGPT security settings and enter the code
from the terminal in your browser. The runner keeps the refreshed session in
the `local-ci-codex-auth` volume. Repeat the login command on that machine if
Codex can no longer refresh it. Keep the volume private and persist it on the
runner. The checks containers have no access to the volume.

In the consumer checkout, run `LOCAL_CI_REVIEWER=codex make local-ci` or
`LOCAL_CI_REVIEWER=codex pnpm local-ci`, depending on its normal entry point.
The Docker host must allow Codex to create an inner user namespace for its
read-only tools. Local CI verifies that isolation before running checks.
Codex gets literal `project_context` from merged review workflow callers and
standard `docs/review-rules` from the
reviewed commit's common history with `origin/main`. Fetch that branch if
the checkout is missing the common commit.

Exit `0` pass, `1` checks failed, `2` blocking findings, `3` could not run. The result, with
findings, timings and the review's cost, is in `$(git rev-parse --git-common-dir)/local-ci/<sha>/result.json`.
The result records an attempt ID, the head and base commits, and the workflow and runner revisions.
One run owns the result at a time. A new attempt invalidates the prior pass before work starts.
Each review the model answered also appends one line to `local-ci/costs.jsonl` beside the
results (`created`, `sha`, `status`, `model`, `effort`, `seconds`, `cost_usd`, the API price
the Claude CLI reports): the cost history, which a re-run replacing `result.json` or a
deleted result does not lose.
A pre-push hook refuses a branch whose tip has not passed or been accepted
against the workflow revision resolved by the current shim (`git push --no-verify` skips it).

While a run is going, `state.json` beside the result says where it is: `phase` (`waiting`,
only while it waits for a run slot, then `preparing`, `modules`, `images`, `checks`, `review`,
then `done` with `exit` and `finished`), plus the
run's `pid` and `ns`, the label on every container and network it starts, and, from
`modules` to `checks`, the ci.yml `job` being worked on. `branch` is the branch the commit
was on when the run started (`<branch>~<n>` behind its tip), kept for after a squash-merge
deletes it and no ref names the commit any more. To cancel a run: TERM the pid
and `docker rm -f -v` the containers labelled `local-ci.run=<ns>` (bash defers the TERM until
the running command ends; removing the containers ends it).
The overall deadline defaults to 3600 seconds (`LOCAL_CI_TIMEOUT_SECONDS`).
Containers default to 4 GiB and 512 processes (`LOCAL_CI_MEMORY` and `LOCAL_CI_PIDS`).
Docker logs rotate, and attached check and review logs have a fixed size limit.

**At most `LOCAL_CI_MAX_RUNS` runs (default 2) go at once on one host** (per user, as the locks
live under `$HOME`); the rest wait for a
slot, saying which repo and commit hold each one. Runs at once share the same CPUs, so they
finish no sooner than in turn, and a starved run fails timing-sensitive tests that pass alone
(ci-workflows#91). A run takes its slot once its config has been read and checked, before any
image, module or container, and holds it to its exit, review included. A slot is an `flock` on
`<LOCAL_CI_LOCKS_DIR>/slot-<n>` (default `~/.cache/local-ci/locks`) that the kernel releases when
the run's process and its children end, however they end, so a killed run never leaves a slot
taken. Raise the limit on a bigger machine. The other knobs are per run: `LOCAL_CI_CPUS` (its
CPUs, below) and `LOCAL_CI_PARALLEL=0` (its jobs one at a time).

**A run keeps to its share of the CPUs.** Every container it runs and every image it builds is
pinned (`--cpuset-cpus`) to one set of `LOCAL_CI_CPUS` CPUs: by default Docker's CPU count ÷
`LOCAL_CI_MAX_RUNS`, rounded down. Jobs in parallel share the set, so one that finishes leaves
its CPUs to the rest. Slot 1 takes the first CPUs and each later slot the next, so runs overlap
only when their sets add up to more than Docker has. At the default, the runs allowed at once
still use all of Docker's CPUs between them; to leave some free for the rest of the machine,
set it lower (on 8 CPUs with 2 runs, `LOCAL_CI_CPUS=3` leaves 2). A run alone gets only its
own share too. Give runs on one host the same settings: each computes its set from its own.

Go, `nproc` and Node's `availableParallelism()` (so Jest's and Vitest's default workers) see
the set's size; Node's `os.cpus()` still lists every CPU, and workers sized from it share the
set. Outside the bound: what the host itself runs (module fetches) and image pulls. It needs a
Docker that can pin containers to CPUs, and buildx 0.35 with BuildKit 0.31 or later for the
builds. A `LOCAL_CI_CPUS` above Docker's count, or more runs than CPUs without it, stops the
run.

**A run leaves nothing behind**, however it ends:

- A service gets a `--tmpfs` at each path its image declares a `VOLUME` at and ships no files
  in, with that directory's owner and mode, so a database writes nothing to disk (and runs in
  memory) and a service that runs as its image's user can write there. A `VOLUME` the image does
  ship files in, or whose owner and mode cannot be read, keeps its anonymous volume, which
  starts with what the image has. Every container removal is `docker rm -v`, which takes those
  volumes with it.
- Each checks, review and proxy image is also tagged `local-ci-run:<ns>.<n>` for the run that built it, so a later
  build of the same configuration cannot remove it before the run is over. The run removes the
  tag when it ends.
- Every run holds an `flock` on `<LOCAL_CI_LOCKS_DIR>/run-<ns>` for its whole life, and first
  removes the containers, networks and volumes labelled `local-ci.run`, and the `local-ci-run`
  image tags, of any run whose lock it can take: a run killed, crashed or cut off by a Docker
  restart skipped its own cleanup. A run from before these locks has no lock file, and counts as
  over when the pid its `ns` ends in is gone. It says `removed what run <ns> left behind` for
  each.

Anonymous volumes left by runs before this can be listed with
`docker volume ls -qf dangling=true`. Persistent npm stores are keyed by checkout and workspace. Temporary Go module caches
are removed with the run.

## What runs

**Checks: every ci.yml job, as the commit's own ci.yml defines it.** A go-ci.yml or node-pnpm-ci.yml job runs its workflow's steps, with
the inputs it passes over the defaults from the supplied workflow ref. The shim defaults
to `v1`. Set `LOCAL_CI_WORKFLOWS_REF` to the ref in `ci.yml` when it differs
from the runner ref (`LOCAL_CI_RULES_REF`).

- `go-checks.sh`: go-ci's steps in go-ci's order (generate + drift check, lint, golangci-lint,
  gofmt, tidy, build, test with `-count=1`, govulncheck, post).
- `node-checks.sh`: node-pnpm-ci's steps in its order (install, pre-check, format check, lint,
  typecheck, build, test), with Node at the commit's `node_version_file` (else `node_version`),
  pnpm at `package.json`'s `packageManager`, and `CI=true`. Not `coverage_command`, which CI
  runs only on a push to the default branch, nor the turbo remote cache.

- `inline-checks.sh`: a job ci.yml writes inline runs its own `run:` steps, in order, each in its
  `working-directory`, with the job's env, then the step's, then `.local-ci.yml` `env` over both,
  and under GitHub's command line for its `shell` (`bash -e` unnamed, `bash -eo pipefail` for
  `bash`, `sh -e`). Its setup actions choose the image: `actions/checkout`,
  `pnpm/action-setup` (pnpm from `packageManager`), `actions/setup-node` and `actions/setup-go`
  (their version files or versions). Any other action, a step's `if:`, a `container:` or a matrix
  stops the run naming it, as do services ci.yml gives the job that `.local-ci.yml` does not.
  A job-level `if:` stops it too, except `true` and `github.event_name == 'pull_request'`: a
  pre-push run stands for the pull request the commit becomes, so a pull-request-only job runs.

Then the job's `after` script, for what its `ci.yml` runs outside the workflow. The jobs are
prepared one at a time (image, modules, packages), then run side by side, each in its own
container with its own services and network, and the run waits for all of them, as CI does, so
one job's failure does not hide another's. `LOCAL_CI_PARALLEL=0`, or a bash older than 5.1, runs
them one at a time instead. A job whose services or container could not start is recorded as
`{error: "could not run"}` and the run exits 3. A job's services share its checks
container's network namespace, so they are on `127.0.0.1` as a GitHub job's are, and also
reachable by their names. `result.json` has each job under
`checks.jobs`, as `{exit, seconds}` (with `skipped_inputs` when `.local-ci.yml` left steps
out, and `fingerprint` for a job with `inputs`), `{exit: 0, seconds: 0, reused_from: <sha>,
fingerprint}` for a job whose earlier pass was reused (see [Reusing a pass](#reusing-a-pass-inputs)),
or `{skipped: <reason>}`. Not run locally:

- **`pre_command`**: CI's machine setup such as starting Postgres.
  `.local-ci.yml` `services` replace it.
- **Jobs that call any other workflow, or that an inline job's limits above rule out.** With
  `jobs:`, each is listed as `skip: <reason>`, so the result says what a pass does not cover. Where an inline
  job can run in a go-ci job's container, put its commands in a script that CI and `after`
  both call, so the two cannot drift.

**Review: the same prompt as the `claude-review` label.** `review/core.md` with the
structured ending, the shared `review-rules/` and the caller's `project_context` (see
`../review/README.md`).

## What each container can reach

| | checks | review |
| --- | --- | --- |
| code | the commit (a git bundle) | the commit and its diff |
| network | `--internal`, one per job; a proxy allows `checks-allow.txt` (vuln.go.dev for govulncheck, binaries.prisma.sh for Prisma's engines, fonts.googleapis.com and fonts.gstatic.com for `next/font/google`) | `--internal`; the proxy allows `api.anthropic.com` for Claude or `chatgpt.com` and `auth.openai.com` for Codex |
| Go modules | pre-fetched **on the host** with its own credentials, mounted read-only as `GOPROXY=file://`, and nothing else: every module in the commit (each `go.mod`), and each `go run`/`go install <path>@<version>` in the job's go-ci commands and `after` script, which must name an exact version | none |
| npm packages | a copy, made for this run, of the repository's package caches (the Docker volume `local-ci-pnpm-<checkout-key>`: the pnpm store, and for an inline job an npm cache too); every install is offline | none |
| credentials | none | Claude receives its setup token. Codex receives the ChatGPT session volume, and its tool sandbox denies access to the session file. |
| tools | Go at go.mod's version (its `toolchain` line if it has one, else its `go` line), and buf, sqlc, golangci-lint, govulncheck as ci.yml asks | Claude has Read, Glob, and Grep. Codex has read-only sandboxed commands with networking disabled. |

Every host in `checks-allow.txt` serves fixed files: code in the commit can read from them,
but cannot pass data through them to anyone. A host that fetches on a caller's behalf or
accepts uploads does not belong in that file. That ruled out `buf.build`, which takes a `buf
push` from anyone with a token: buf's remote plugins run on it, so a repo using them needs
local plugins instead, pinned as Go tools (`local: ["go", "tool", "protoc-gen-go"]`, with
`go get -tool ...@vX`), which is also the only way their version is fixed at all.

No public module proxy or package registry is reachable from the checks container:
proxy.golang.org fetches any path it is asked for from wherever that path points, and its
downloads redirect to storage.googleapis.com, which is any bucket; the npm registry accepts a
publish from anyone with a token. Code in the commit could send data out through any of them.

npm packages come from a **fetch container** instead, the only one that reaches
`registry.npmjs.org` (`npm-allow.txt`, and nothing else). It is given the commit's
`package.json` files, `pnpm-lock.yaml`, `pnpm-workspace.yaml` and `package-lock.json` files,
none executable, no other file (not `.npmrc`, which can name programs for pnpm to run). It runs
`pnpm install --frozen-lockfile --ignore-scripts --ignore-pnpmfile` into the store volume, and,
for an inline job, `npm ci --ignore-scripts` for each `package-lock.json` and `npm cache add`
for the registry dependencies of every publishable (named, not private) package, which a
packed tarball of it brings and npm resolves from their ranges. None of the commit's code or
its dependencies' install scripts runs there. The
checks get a copy because pnpm opens its store's index for writing: a read-only mount does not
install, and a shared writable store would let one commit change the packages a later run
installs. The store grows as lockfiles change. The runner prints its volume name during package fetch.

For managed workers, set `LOCAL_CI_WORKSPACE_ID` and supply the trusted path in
`LOCAL_CI_AUTHORIZED_GOPROXY`. The path contains a separate file-proxy directory for
each Go job, selected and provisioned by the scheduler for that workspace and
repository. Worker jobs use those files and disable check reuse. Standalone runs
fetch on the developer host into a temporary cache per job.

The token (`LOCAL_CI_CLAUDE_TOKEN`, a `claude setup-token` token) reaches only the review
container, as `CLAUDE_CODE_OAUTH_TOKEN`. Never export it under that name on the host: it
replaces the login of every interactive `claude`.

## Adopting it in a repo

1. Copy `consumer-local-ci.sh` to `scripts/local-ci.sh`. It finds a ci-workflows checkout
   (`../ci-workflows`, `~/workspace/tinbee/ci-workflows`, or `LOCAL_CI_RULES_REPO`),
   refreshes `v1`, and runs this directory from it.
2. Add `.local-ci.yml` at the root, with every ci.yml job under `jobs:`:

   ```yaml
   jobs:
     go:                        # a ci.yml job that calls go-ci.yml ({} or empty: no settings)
       services:                # at 127.0.0.1, as in CI, and by name; one port each
         postgres:
           image: postgres:17
           env: { POSTGRES_USER: app, POSTGRES_PASSWORD: app, POSTGRES_DB: app_test }
           ready: pg_isready -h 127.0.0.1 -U app -d app_test   # docker exec'd until it passes, 60s
       env:                     # for the checks; wins over ci.yml's env_json, and must set any
                                # key whose env_json value is a ${{ }} expression (vars.X)
         APP_TEST_DATABASE_URL: postgres://app:app@postgres:5432/app_test?sslmode=disable
       after: scripts/integration-test.sh   # optional, from the repo root
       inputs: [backend/, go.work]          # optional: reuse a pass while these are unchanged (below)
     web:                       # a node-pnpm-ci.yml job; the same settings apply
       skip_inputs:             # one of its workflow's *_command inputs stays CI-only
         pre_check_command: needs the npm audit API
     smoke:                     # an inline job: its steps run; services and env as above
     e2e:
       skip: needs a browser    # stays CI-only; the reason goes in the result
   ```

   `skip_inputs` is `skip:` for one step of a go-ci or node-pnpm-ci job: the input runs as
   empty, CI still runs it, and the result lists it under the job's `skipped_inputs`. Only a
   `*_command` input the workflow has, each with a one-line reason; not for an inline job.

   `base: true` (an inline job only) gives the job the files of the base commit, the merge
   base its review diffs against, read-only at `~/work/base`, with `LOCAL_CI_BASE_DIR` and
   `LOCAL_CI_BASE_SHA` set: for a check that compares a change with what it changes, which
   can read the base `openapi.yaml` there in place of `git show`.

   A ci.yml job missing from `jobs:`, or a `jobs:` entry ci.yml does not have, stops the run,
   as does a `jobs:` whose every job is skipped, unless `.local-ci.yml` also says
   `review_only: <reason>` at the top level. Then the run is the review alone: for a repo
   whose checks cannot run here (the Terraform repos fetch private modules over SSH and run
   `terraform init -upgrade` against the registry), the review still comes before the push
   and CI keeps the checks. `review_only` with a job that would run stops the run, so it
   never hides one. The first shape, with `ci_job`, `services`,
   `env` and `after` at the top level, still works: it runs that one go-ci job and does not
   look at the others.

3. `make local-ci` → `scripts/local-ci.sh`. For the hook: `scripts/local-ci.sh install-hook`,
   or, in a repo that versions its hooks with `core.hooksPath`,
   a committed `pre-push` that runs `scripts/local-ci.sh pre-push "$@"`.

A node-pnpm-ci.yml job needs the consumer script from v1.28.0 on, which extracts that workflow
too; an older copy stops with a message saying to update it.

## Reusing a pass: `inputs`

By default every job runs on every commit. A job given `inputs`, the paths it reads, is not run
on a commit where none of what it depends on changed since a commit on which it passed:

```yaml
jobs:
  backend:
    inputs: [backend/, go.work, go.work.sum]
  frontend:
    inputs: [frontend/, package.json, pnpm-lock.yaml, pnpm-workspace.yaml, tsconfig.base.json]
  e2e: {}                       # no inputs: runs every time, as before
```

A commit that changes only `frontend/` then runs `frontend` and reuses `backend`'s last pass,
recorded in `result.json` as `{exit: 0, seconds: 0, reused_from: <sha>, fingerprint}`, so the
result still says which commit's run stands behind it. The review is unchanged: it reads the
whole diff, reused jobs or not. The pre-push hook is unchanged too: it passes a tip whose run
passed, which needs every job to have passed or been reused.

**What is fingerprinted.** A job is reused only when all of these match:

- each `inputs` path's git object at the commit (`git rev-parse <sha>:<path>`, a directory's
  tree or a file's blob); a path the commit does not have counts as missing, so creating it
  runs the job. Each missing entry is named on stderr, since a misspelt one fingerprints
  nothing, and a job none of whose entries exist is never reused;
- the job's `after` script, when it has one;
- `.local-ci.yml` and `.github/workflows/ci.yml`, whole: any change to either runs every job
  that has `inputs`;
- every file of the ci-workflows checkout this run uses (`local-ci/`, `review/`,
  `review-rules/` and the workflows it extracts), so a new `v1` runs every job again;
- the checks image's layers and config, which change with the job's Go, Node or pnpm version
  and its base image (not its id, which a rebuild that changes nothing can still change); the
  checks run by the id read right after the build, not by tag;
- for a `base: true` job, the base commit's tree.

Each run writes these components to `fingerprint-<job>.json` beside its `result.json`; the
fingerprint is that file's git blob id. When a job ran that you expected to be reused, diff
the file with the one from the commit it should have reused.

**Only a pass is reused**: from another commit whose run's `status` is `pass`, in which the job
itself ran (not reused, not skipped) and exited 0. Never from a failed job, a run whose other
checks failed (`fail-checks`), a review that blocked (`fail-review`, and `accepted`, which
overrides one), a run that could not finish (`error`, or a job that could not run), and never
the commit's own earlier result. A job with `skip_inputs` never passed in full, so `inputs`
on it stops the run.

**Each entry** is a file or directory, relative to the repository root, with an optional
trailing `/`. No globs, no absolute paths, no `.` or `..` components and no `//`: such an
entry stops the run, as does an empty list, and an entry that is a symlink at the commit
(whose object is the link, not its target: list the target). A symlink inside a listed
directory is fingerprinted the same way, as the link, so its target must be listed too. `inputs` goes under a job in `jobs:`.

**The risk is an incomplete list.** Nothing checks that `inputs` names everything a job reads.
A job that also reads a file at the root it does not list (a shared `tsconfig.base.json`,
`.golangci.yml`, `go.work`, the root `package.json` or lockfile, `.nvmrc`, a `Makefile`, a
script under `scripts/`) is reused after that file changes, and the pass it reports is a pass
of the old file. List the job's own directories and every root file its tool reads; when in
doubt, list it, since an extra entry costs only a run that could have been reused. GitHub CI
runs every job on the push regardless and stays the merge gate.

CPU settings are not fingerprinted: a pass earned on more CPUs is reused on fewer.

**To run everything**: `LOCAL_CI_NO_REUSE=1 scripts/local-ci.sh` (or `make local-ci` with it set)
runs every job, and still records the fingerprints, so later commits can reuse that run.
Removing a job's `inputs` turns reuse off for that job.
