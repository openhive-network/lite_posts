# lite_posts under AIDEV

AIDEV verifies changes to this repository through the slots in `project.yaml`,
integrates them into `aidev/integration`, and hands that off to `master` through a
merge request: `aidev handoff lite-posts --session <name>` opens or updates the merge
request and starts the GitLab pipeline on `aidev/integration`. Merge it **keeping the
source branch**: this project deletes source branches on merge by default, and
`aidev/integration` must survive (it is protected for that reason).

GitLab CI doesn't run for AIDEV branches (`ai/*`, `session/*`, pushes to
`aidev/integration`); see `.gitlab-ci.yml` `workflow:`. It still gates the merge into
`master`.

## Branches

- `aidev/integration` — the integration branch. Automated work lands here and nowhere else.
- `ai/*` — one branch per task, created and deleted by the platform. Do not commit to them.
- `session/*` — a session's accumulated work, landed on the integration branch as a batch.

## Suites

`.aidev/run-checks.sh <suite> <step>...` runs the named steps and writes junit under
`test-results/<suite>/` (`junit.xml`, one case per step, plus the pytest reports);
the exit code is the verdict.

| Step | What |
|---|---|
| `static` | `shellcheck` on every `*.sh` (CI's `lint_bash_scripts`, but failing on findings); `scripts/check_openapi.py` (CI's `check_openapi_spec`: `openapi/lite-api.json` valid OpenAPI, naming exactly the `lite.*` methods served); `sqlfluff lint` over `db/` and `tests/`, report-only as CI's `lint_sql_scripts` is (a skipped case names the count, `sql-lint.json` has the findings) |
| `install` | the l2_framework and lite_account baked into the image (`/l2_framework/scripts/install_app.sh`, `/lite_account/scripts/install_app.sh`), then `scripts/install_app.sh`, into the image's HAF database; then the app once more: a reinstall (what a haf_api_node `up` does) must find the context and skip. The app install includes the hivemind serving seam (`db/hivemind_wrapper.sql`), which must install without hivemind; a third run with `--hivemind-role` naming a missing role must warn, not fail |
| `e2e` | `tests/integration/test_lite_posts.py` under HAF's test-tools harness, as `scripts/run_e2e_test.sh` runs it in CI (it spins its own hived testnet and database, installs the framework, lite_account and the app) → `e2e.xml` |

| Slot | Steps | Time |
|---|---|---|
| quick, coverage | static, install | about a minute |
| baseline | install | |
| full, canary | static, install, e2e | minutes |

There are no unit tests: the app's behaviour is only covered end to end.

`static` and `system` are unbound: AIDEV runs neither for a project. `coverage` repeats
quick: there is no coverage tooling for SQL, and preflight needs the slot bound.

## The runtime image

Every suite runs in the digest-pinned
`registry.gitlab.syncad.com/hive/lite_posts/aidev-tests` image of
`runtime/Dockerfile`, as `docker run --network none --user 1000:1000 -v <workspace>:/work`:
the HAF **testnet** image (its PostgreSQL, hive_fork_manager with the L2 primitives,
hived) with the entrypoint cleared, plus git, shellcheck, sqlfluff, rfc8785, psycopg, openapi-spec-validator,
poetry, the HAF test-tools harness (a HAF develop checkout under `/haf_src`, its
`tests/integration/haf-local-tools` env installed, as CI's `test_e2e` clones develop) and the two apps
this one installs on (`/l2_framework` and `/lite_account`: hive/l2_framework and
hive/lite_account master at the Dockerfile's `L2_FRAMEWORK_COMMIT` / `LITE_ACCOUNT_COMMIT`) — everything
`scripts/run_e2e_test.sh` installs into a CI container at run time, baked in because the
suites run without network. It is hive/haf's own runtime pattern: `run-checks.sh` starts
PostgreSQL through `/home/hived/docker_entrypoint.sh --execute-maintenance-script=…`,
which needs the image's sudo-capable `hived` user, **uid 1000** — the uid AIDEV's hosts
run the container as; under any other uid the PostgreSQL-backed steps fail with that reason.

Run a slot by hand the way AIDEV does:

```bash
docker run --rm --network none --user 1000:1000 -v "$PWD:/work" -w /work \
  registry.gitlab.syncad.com/hive/lite_posts/aidev-tests@sha256:<digest from project.yaml> \
  .aidev/run-checks.sh quick static install
```

### Re-pinning

`runtime/Dockerfile` is the image's only input (`environment.inputs`): its `FROM` pins the
HAF testnet image by digest, `HAF_COMMIT` the HAF develop commit whose harness is
baked in (CI's `test_e2e` runs develop's harness against the same image, so it follows
develop and is not moved together with the image), and `L2_FRAMEWORK_COMMIT` / `LITE_ACCOUNT_COMMIT` the two apps the suites install
on (follow hive/l2_framework and hive/lite_account master, as CI's `L2_FRAMEWORK_COMMIT`
and `LITE_ACCOUNT_COMMIT` do). A Dockerfile change needs a rebuild and the new digest in
`project.yaml`'s `environment.image` in the same commit (AIDEV refuses a commit that
moves one without the other):

```bash
.aidev/runtime/build.sh --push   # registry digest if aidev-<input hash> exists, else build + push
```

Build through the region's registry cache on a fleet host (`AIDEV_IMAGE_CACHE_BY_REGION`,
see aidev's docs/operations/onboarding-an-external-project.md, *Images*); from a
workstation the script builds straight from registry.gitlab.syncad.com.
