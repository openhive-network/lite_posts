# lite_posts

A lite-account-aware HAF app (issue [hive/haf#214](https://gitlab.syncad.com/hive/haf/-/issues/214))
that attributes **bridged Hive comments** to **lite accounts**, so hivemind/UIs can render
a comment posted by a broadcaster on someone's behalf under that user's lite identity.

It is the reference **"how to write a lite-account-aware app"**: custom L2 ops + consuming
another app's authority + building an index from L1 base data + exposing a read view to a
third app (hivemind). It adds nothing to core `lite_account` and needs no new HAF C function.

## What it does

A **gate** (a normal L1 account run by a broadcaster) posts a real `comment_operation` on
behalf of a lite account, marking it in `json_metadata`:

```json
{ "lite_bridge": { "attester": "brave-otter-4823", "alg": "lite-comment-v1" } }
```

The lite account then **claims** authorship with an `attest_post` L2 op signed by its
posting key. `lite_posts` validates the claim and records a `(gate_author, permlink) ->
lite-author` mapping in `bridge_posts`, exposed to hivemind via the `attested_posts` view.

A comment **without** the marker is an ordinary gate post and cannot be attested. A claim
can only come from the named `attester`, and only the gate's own L1 posting key can declare
that account a gate — so you cannot attest a post you did not author.

### Operations

| op | args | authority | effect |
|---|---|---|---|
| `register_gate` | `{ account }` | `(did:hive:account, posting)` — the gate's own L1 key | adds `account` to `bridge_gates` (so its disavowed comments get indexed) |
| `attest_post` | `{ author, l1_author, permlink, content_hash, content_alg }` | `(did:lite:author, posting)` | marks the current version of the bridged comment `(l1_author, permlink)` attested by `author`; re-attestable (after an edit, or again for the same version) |
| `retract_post` | `{ author, l1_author, permlink }` | `(did:lite:author, posting)` | records the attester's withdrawal of the bridged comment (`retracted_block`), independent of whether the gate's L1 delete happened |

`content_hash = hive.l2_transaction_digest(content, NULL)` — i.e. `sha256(chain_id ||
JCS(content))` over the canonical content object `{ parent_author, parent_permlink, title,
body, tags }` (`content_alg = "lite-comment-v1"`). The wallet computes the same value and
signs it inside `attest_post`; the app recomputes it from the on-chain comment and requires
a match.

### Versions, edits and deletes

Every `comment_operation` the gate broadcasts for an indexed permlink is a new **version**
(hivemind replaces the content in place). `bridge_posts` keeps the latest version's hash
(`current_hash`) and the hash the lite account last attested (`attested_hash`): an
attestation is **current** only while they are equal, so a gate edit can never carry an
attestation over to content the lite account did not sign. Any later gate version makes
the attestation non-current, with or without the marker; the attester is fixed by the
first indexed version. `attest_post` must name the version current at its own block (a
stale hash is rejected as a mismatch); `bridge_post_versions` keeps every version so the
outcome is the same however blocks are batched. A gate's `delete_comment_operation` sets
`deleted_block` (re-creating the permlink is a new version and clears it); `retract_post`
sets `retracted_block`.

## Dependencies

- A running **HAF** built with the l2_framework crypto C functions.
- The **l2_framework** app installed (schema/context `l2`).
- The **lite_account** app installed (schema/context `lite_account`).

`lite_posts`' loop is gated on `{l2, lite_account}`, so when it processes block N the
framework's L1 authority state and the lite-account registrations for N are already
committed and visible.

## Install

```bash
./scripts/install_app.sh --postgres-url="postgresql://haf_admin@haf:5432/haf_block_log" \
                         --hivemind-role=hivemind_user   # optional: grants SELECT on attested_posts
# also: --app-id=NAME (custom_json id, e.g. lite_posts_test for a test namespace) and
#       --start-block=NUMBER|head (first block to scan; only for a fresh deployment or a new
#       namespace -- earlier blocks, and the gate comments in them, are never indexed)
```

Then run the loop (the usual HAF app pattern):

```sql
CALL lite_posts.main('lite_posts');
```

## hivemind integration

`db/hivemind_wrapper.sql` provides `lite_posts.bridge_get_discussion(_params, _native)` — a
**serving-time wrapper** over hivemind's own `hivemind_endpoints.bridge_api_get_discussion`
that reads `lite_posts.attested_posts` and rewrites the returned JSONB. It makes **zero
edits to hivemind's functions** (S3b); install it after both hivemind and lite_posts:

```bash
./scripts/install_hivemind_wrapper.sh --postgres-url="postgresql://haf_admin@haf:5432/haf_block_log" \
    --hivemind-role=hivemind_user \      # GRANT EXECUTE (for PostgREST)
    --render-base=https://hive.blog      # optional: "view properly" link base (overridable per node)
```

Two modes:
- **compat (default, `_native=false`)** — apparent author stays the gate L1 account (links,
  routes and account lookups keep working); a short attribution header is injected into the
  body. Complete, coherent threads; lite-unaware clients are unaffected.
- **native (opt-in, `_native=true`)** — the attested author (and any attested parent / reply
  reference / result-map key) becomes `did:lite:<name>`, with a neutral default
  `author_reputation`. Same response shape otherwise; the caller must understand DIDs.

To reach it from clients, expose the `lite_posts` schema to PostgREST (or route to it from
hivemind's dispatcher). Design: `docs/investigations/2026-06-25-lite-accounts-hivemind-integration.md`
and `2026-06-29-lite-account-posts-app-m2-spec.md` (haf repo).

## Testing

`tests/integration/test_lite_posts.py` is a testnet integration test run under the HAF
test-tools harness (`scripts/run_e2e_test.sh`, wired into `.gitlab-ci.yml`). It installs
all three apps, has a gate self-register (and rejects a wrong signer), posts marked and
unmarked comments, registers lite accounts, attests, drives all three loops, and asserts
the `bridge_posts` index, the `attested_posts` view, and the receipts — covering the happy
path plus attester-mismatch, content-hash-mismatch, double-attest, non-disavowed, and
unregistered-gate rejections, and the per-version cases: edit then re-attest, an edit nobody
re-attests, a stale-hash re-attest, an edit that drops the marker, re-attesting the current
version, `retract_post` (and its wrong-attester / unknown-post / wrong-signer rejections),
and a gate delete followed by a re-post — block by block and in one batched range.

It needs a testnet HAF image carrying the l2 crypto C functions and checkouts of
`l2_framework` + `lite_account`:

```bash
HAF_TESTNET_IMAGE=<testnet-haf-with-l2-crypto> \
HAF_SRC_DIR=/path/to/haf \
L2_FRAMEWORK_DIR=/path/to/l2_framework \
LITE_ACCOUNT_DIR=/path/to/lite_account \
  ./scripts/run_e2e_test.sh
```

## Tables

- `bridge_gates(account_name, …)` — registered gate accounts (a scan/throughput
  optimization for the indexing pass; not a security primitive).
- `bridge_posts(l1_author, permlink, attester, current_hash, comment_op_id, comment_block,
  attested_hash, attested_block, deleted_block, retracted_block)` — one row per disavowed
  gate comment, tracking its latest version; `attested_*` set when claimed.
- `bridge_post_versions(l1_author, permlink, comment_op_id, comment_block, content_hash)` —
  every indexed version, for checking an attestation against the version current at its block.
- `attested_posts` (view) — the stable read surface for hivemind: one row per attested post
  with `is_current`, `retracted_block` and `deleted_block`.

The per-version columns replaced the single `content_hash` without a migration: a
deployment installed before them must be reinstalled (drop the `lite_posts` context and
schema, then install again). The only one, steem-16's test namespace, is reinstalled on
bounce.
- framework-provided `l2_seen_digests`, `l2_receipts`, `l2_multipart_parts`.
