# The image AIDEV runs this project's checks in (`environment.image` in
# .aidev/project.yaml): the HAF *testnet* image itself, as hive/haf's own runtime is
# the HAF image, so the checks run against the PostgreSQL, extension (with the L2
# primitives) and hived the app and the l2_framework + lite_account it consumes target. Only the entrypoint is cleared, so
# AIDEV's argv (.aidev/run-checks.sh …) runs as given; run-checks.sh starts PostgreSQL
# through /home/hived/docker_entrypoint.sh, as the e2e script does in CI.
#
# On top of the base, what scripts/run_e2e_test.sh installs into the container at run
# time (the suites run with --network none, so it has to be here): git, shellcheck,
# sqlfluff (CI's lint_sql_scripts, at a release that runs on the image's Python 3.14), rfc8785 + psycopg (tests/jcs), openapi-spec-validator (scripts/check_openapi.py), pipx + poetry and the
# HAF test-tools harness (haf_src/tests/integration/haf-local-tools) of HAF develop at
# HAF_COMMIT, as CI's test_e2e clones it (HAF_COMMIT: develop), installed as the image's `hived` user (uid 1000, the
# uid AIDEV runs the container as) — and the l2_framework, lite_account and reputation_tracker checkouts the e2e installs first
# (CI's L2_FRAMEWORK_*, LITE_ACCOUNT_* and REPUTATION_TRACKER_* clones), pinned here by commit.
#
# Base: hive/haf/testnet:c7f79db4 = HAF develop c7f79db4 (hive develop 03e81875 with the
# p2p hardening and peer expansion on by default, the L2 digest/pubkey C functions). The digest
# is held by the aidev kept pin testnet:pin-v-l2-c7f79db4 (made by `aidev image pin`), which
# hive/haf's registry cleanup keeps and CI's HAF_TESTNET_IMAGE references; see aidev
# docs/operations/upstream-image-pins.md. HAF_COMMIT pins only the harness and follows HAF
# develop, not the base image's commit, as CI pairs develop's harness with this image: the
# test module uses what develop's haf-local-tools lock installs (since haf#568 the wax
# test-tools on hiveio-api, without hiveio-schemas). L2_FRAMEWORK_COMMIT and LITE_ACCOUNT_COMMIT follow
# hive/l2_framework and hive/lite_account master, REPUTATION_TRACKER_COMMIT hive/reputation_tracker
# develop (the formula lite reputation ports). Build with .aidev/runtime/build.sh.
FROM registry.gitlab.syncad.com/hive/haf/testnet@sha256:b4640649f8464cb5d3daa18dce1dd8630ce7f816bc3c90b817b105bf02051459

ARG HAF_COMMIT=b6540cd90b89017017ed3de711e8a9c8f928f4b8
ARG L2_FRAMEWORK_COMMIT=c3c16f6068a2f6fc5c12fed894b65bc036fa6473
ARG LITE_ACCOUNT_COMMIT=65826681142cb658bb6ba899175c616b2599590f
ARG REPUTATION_TRACKER_COMMIT=1ec5907eab1c31963c2312ffc2dca2acb0c799e4
ARG POETRY_VERSION=2.1.3
ARG SQLFLUFF_VERSION=4.4.0
ARG OPENAPI_SPEC_VALIDATOR_VERSION=0.9.0

USER root
# The base image's pip is pointed at an internal cache (pypi-cache.syncad.com) that
# only CI hosts reach; build from public PyPI. poetry has its own sources.
ENV PIP_INDEX_URL=https://pypi.org/simple PIP_TRUSTED_HOST=
RUN apt-get update \
    && apt-get install -y --no-install-recommends git shellcheck \
    && rm -rf /var/lib/apt/lists/* \
    && python3.14 -m pip install -q --break-system-packages "sqlfluff==${SQLFLUFF_VERSION}" rfc8785 "psycopg[binary]" \
       "openapi-spec-validator==${OPENAPI_SPEC_VALIDATOR_VERSION}" \
    && mkdir /haf_src /l2_framework /lite_account /reputation_tracker && chown hived:users /haf_src /l2_framework /lite_account /reputation_tracker

# The suites reach PostgreSQL over localhost TCP as haf_admin (test-tools' DB_URL);
# the entrypoint renders this into pg_hba.conf, as run_e2e_test.sh patches it in CI.
ENV PG_ACCESS="host all all 127.0.0.1/32 trust\nhost all all ::1/128 trust"

USER hived
# The harness tree is written into at run time (generated_during_* dirs, the staged
# test modules), so it is cloned and owned by hived.
RUN cd /haf_src \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/haf.git \
    && git fetch -q --depth 1 origin "${HAF_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
# The apps this one depends on (hive/l2_framework and hive/lite_account master at
# L2_FRAMEWORK_COMMIT / LITE_ACCOUNT_COMMIT, hive/reputation_tracker develop at
# REPUTATION_TRACKER_COMMIT): the e2e installs them before the app, as CI's test_e2e
# does from clones.
RUN cd /l2_framework \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/l2_framework.git \
    && git fetch -q --depth 1 origin "${L2_FRAMEWORK_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
RUN cd /lite_account \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/lite_account.git \
    && git fetch -q --depth 1 origin "${LITE_ACCOUNT_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
RUN cd /reputation_tracker \
    && git init -q && git remote add origin https://gitlab.syncad.com/hive/reputation_tracker.git \
    && git fetch -q --depth 1 origin "${REPUTATION_TRACKER_COMMIT}" && git checkout -q FETCH_HEAD \
    && rm -rf .git
RUN python3.14 -m pip install -q --user --break-system-packages pipx \
    && python3.14 -m pipx install "poetry==${POETRY_VERSION}" \
    && cd /haf_src/tests/integration/haf-local-tools \
    && "$HOME/.local/bin/poetry" install \
    && "$HOME/.local/bin/poetry" run pip install -q rfc8785 "psycopg[binary]"

ENTRYPOINT []
CMD ["bash"]
