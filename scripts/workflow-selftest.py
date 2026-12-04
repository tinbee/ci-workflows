#!/usr/bin/env python3
"""Exercise workflow shell steps with local repositories and fake service CLIs."""

import json
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"


def script(workflow, job, step):
    data = json.loads(subprocess.check_output(["yq", "-o=json", ".", str(WORKFLOWS / f"{workflow}.yml")]))
    return next(item["run"] for item in data["jobs"][job]["steps"] if item.get("name") == step)


class Fixture:
    def __init__(self, directory):
        self.root = Path(directory)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": directory,
            "RUNNER_TEMP": directory,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file",
            "GIT_AUTHOR_NAME": "CI fixture",
            "GIT_COMMITTER_NAME": "CI fixture",
            "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
            "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
            "GITHUB_REPOSITORY": "example/fixture",
            "GITHUB_OUTPUT": str(self.root / "outputs"),
        }

    def mock(self, command, body):
        file = self.bin / command
        file.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body)
        file.chmod(0o755)

    def run(self, command, *, status=0, **env):
        result = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", command], cwd=self.root,
            env=self.env | env, text=True, capture_output=True,
        )
        if result.returncode != status:
            raise AssertionError(f"Expected exit {status}, got {result.returncode}\n{result.stdout}{result.stderr}")
        return result.stdout


def release(f):
    f.run('git init -q --bare remote && git init -q -b main && git commit -qm initial --allow-empty '
          '&& git tag v1 && git tag v1.0.0 && git push -q remote main --tags')
    initial = f.run("git rev-parse HEAD").strip()
    f.run('git commit -qm fix --allow-empty && git push -q remote main')
    head = f.run("git rev-parse HEAD").strip()
    tag = script("release", "release", "Tag the release and move v1")
    origin = 'remote="git@github.com:${GITHUB_REPOSITORY}.git"'
    assert origin in tag
    tag = tag.replace(origin, 'remote="$PWD/remote"')
    hook = f.root / "remote/hooks/update"
    hook.write_text('#!/bin/sh\n[ "$1" != refs/tags/v1 ]\n')
    hook.chmod(0o755)
    f.run(tag, RELEASE_DEPLOY_KEY="fixture", status=1)
    assert f.run('git --git-dir=remote tag --list').split() == ["v1", "v1.0.0"]
    assert f.run('git --git-dir=remote rev-parse v1').strip() == initial
    hook.unlink()
    f.run(tag, RELEASE_DEPLOY_KEY="fixture")
    assert f.run('git --git-dir=remote rev-parse v1 v1.0.1').split() == [head, head]
    f.run(tag, RELEASE_DEPLOY_KEY="fixture")


def environment_exports(f):
    build_env = {
        "VITE_API_URL": "https://api.example.invalid",
        "VITE_CLERK_PUBLISHABLE_KEY": "pk_test_public0",
        "BUILD_LABEL": "release=build-0",
        "BUILD_RETRIES": 0,
        "EMPTY_VALUE": "",
    }
    expected = "".join(f"{key}={value}\n" for key, value in build_env.items())
    jobs = [
        ("deploy-s3-cloudfront", "build"),
        ("go-ci", "CI"),
        ("node-pnpm-ci", "ci"),
        ("deploy-gh-pages", "build"),
    ]
    invalid_inputs = [
        {**build_env, "INVALID": f"before{control}after"}
        for control in ("\r", "\n", "\0")
    ] + [
        {**build_env, "BAD-NAME": "value"},
        {**build_env, "TRAILING_NEWLINE\n": "value"},
        ["value"],
    ]
    for workflow, job in jobs:
        export_env = script(workflow, job, "Set env from env_json input")
        env_file = f.root / f"{workflow}-env"
        f.run(export_env, ENV_JSON=json.dumps(build_env, indent=2), GITHUB_ENV=str(env_file))
        assert env_file.read_text() == expected
        for invalid in invalid_inputs:
            f.run(export_env, ENV_JSON=json.dumps(invalid), GITHUB_ENV=str(env_file), status=5)
            assert env_file.read_text() == expected


def site(f):
    stage = script("deploy-s3-cloudfront", "build", "Validate and stage site files")
    env = {"SOURCE": "dist", "GITHUB_WORKSPACE": str(f.root), "EXCLUDES": "private/*"}
    dist = f.root / "dist"
    dist.mkdir()
    f.run(stage, **env, status=1)
    (dist / "index.html").write_text("public fixture\n")
    (dist / ".env").write_text("fixture setting\n")
    (dist / "private").mkdir()
    (dist / "private/example.txt").write_text("excluded fixture\n")
    (dist / "alias").symlink_to("index.html")
    f.run(stage, **env, status=1)
    (dist / "alias").unlink()
    f.run(stage, **env)
    output = (f.root / "outputs").read_text().splitlines()[0].removeprefix("path=")
    assert [path.name for path in Path(output).iterdir()] == ["index.html"]

    validate = script("deploy-s3-cloudfront", "deploy", "Validate deployment inputs and artifact")
    f.run(validate, SOURCE=output, FIXUPS="", OVERRIDES="")
    (Path(output) / "public0.html").write_text("public fixture\n")
    fixed_type = json.dumps([{"path": "public0.html", "content_type": "text/html"}])
    f.run(validate, SOURCE=output, FIXUPS=fixed_type, OVERRIDES="")
    f.run(validate, SOURCE=output, FIXUPS=fixed_type.replace("public0.html", "../public0.html"), OVERRIDES="", status=1)

    sync = script("deploy-s3-cloudfront", "deploy", "Sync to S3 (multi-pass with cache-control overrides)")
    f.mock("aws", 'printf "%s\\n" "$*" >> calls\n')
    f.run(sync, SOURCE=output, BUCKET="fixture", DEST_PREFIX="site", DEFAULT_CC="", OVERRIDES="")
    calls = (f.root / "calls").read_text()
    assert "s3://fixture/site/ --no-follow-symlinks" in calls and "--delete" not in calls


def migration(f):
    detect = script("db-migration-callout", "callout", "Detect changed migration files")
    f.mock("git", 'if [ "$1" = cat-file ]; then exit 0; fi\nexit 128\n')
    f.run(detect, GLOBS="migrations/*.sql", BASE_SHA="base", status=128)
    assert not (f.root / "outputs").exists()


def bump(f):
    patch = script("go-toolchain-bump", "bump", "Edit, commit, open the pull request")
    f.mock("git", '[[ "$1" = ls-remote ]]\necho "fixture existing branch"\n')
    f.mock("gh", '''
      case "$1 $2" in
        'pr list') if [[ "$*" == *'--head'* && -f created ]]; then echo 'https://example.invalid/pr/1'; fi ;;
        'pr create') test ! -f created; touch created; echo 'https://example.invalid/pr/1' ;;
        *) exit 99 ;;
      esac
    ''')
    env = {"APP_SLUG": "fixture", "OLD": "1.27.4", "NEW": "1.27.5", "BRANCH": "go-toolchain/go1.27.5",
           "WORK_DIR": ".", "EXTRA_FILES": "", "AUTO_MERGE": "false", "MERGE_METHOD": "squash"}
    assert "Opened" in f.run(patch, **env)
    assert "Using existing PR" in f.run(patch, **env)


def generated(f):
    f.run('git init -q && mkdir generated && touch generated/old.go && git add . && git commit -qm initial')
    verify = script("go-ci", "CI", "Generated code is current")
    verify = verify.replace("${{ inputs.generated_paths }}", "generated")
    generate = "${{ inputs.generate_command }}"
    f.run(verify.replace(generate, ":"))
    f.run(verify.replace(generate, "touch generated/new.go"), status=1)


def review(f):
    prepare = script("claude-review", "review", "Prepare review paths and diff")
    f.run("git init -q .review-source && printf 'initial\\n' > .review-source/example.txt "
          '&& git -C .review-source add . && git -C .review-source commit -qm initial')
    base = f.run("git -C .review-source rev-parse HEAD").strip()
    f.run("printf 'changed\\n' > .review-source/example.txt "
          "&& touch .review-source/bunfig.toml && git -C .review-source add . && git -C .review-source commit -qm update")
    head = f.run("git -C .review-source rev-parse HEAD").strip()
    f.run(prepare, BASE=base, HEAD_SHA=head)
    assert not (f.root / "bunfig.toml").exists() and not (f.root / "source/.git").exists()
    assert (f.root / "source/bunfig.toml").exists()
    assert "+changed" in (f.root / ".review-context/pr.diff").read_text()

    publish = script("claude-review", "publish", "Publish findings for the reviewed commit")
    f.mock("gh", '''
      case "$2" in
        */pulls/7) echo "$CURRENT" ;;
        */pulls/7/reviews) jq -e '.commit_id == "abcdef" and .comments[0].line == 1' "$6" >/dev/null
                           echo 123 ;;
        *) exit 99 ;;
      esac
    ''')
    finding = {"file": "foo", "line": 1, "severity": "blocking", "summary": "summary",
               "failure_scenario": "scenario", "fix": "fix"}
    result = json.dumps({"summary": "one finding", "findings": [finding]})
    f.run(publish, PR="7", SHA="abcdef", CURRENT="other", FINDINGS=result, status=1)
    f.run(publish, PR="7", SHA="abcdef", CURRENT="abcdef", FINDINGS="", status=5)
    assert "Published review 123 for abcdef" in f.run(
        publish, PR="7", SHA="abcdef", CURRENT="abcdef", FINDINGS=result,
    )


if __name__ == "__main__":
    for check in [release, environment_exports, site, migration, bump, generated, review]:
        with tempfile.TemporaryDirectory(prefix="workflows-selftest-") as directory:
            check(Fixture(directory))
        print(f"{check.__name__}: passed")
