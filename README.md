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

### Rewards ledger

The payout of a bridged post goes to the gate (its L1 author). `lite_posts` records which
lite account it was earned for: the block-range pass that indexes the gates' comments also
reads the range's `comment_reward_operation` virtual ops, and for each one whose
`(author, permlink)` is a `bridge_posts` row it adds a row to `rewards` and the amount to
`reward_totals`:

- `rewards(gateway, attester, l1_author, permlink, hbd_value, payout_block, payout_at)`, PK
  `(l1_author, permlink)` — a post pays out once. `gateway` is the gate, `attester` the lite
  account its marker names, `hbd_value` the op's `total_payout_value`: the author's payout in
  HBD-equivalent at payout. Curation and beneficiary shares are not the author's and are not
  counted; a declined payout emits no op and has no row.
- `reward_totals(gateway, attester, hbd_total, posts, last_block)`, PK `(gateway, attester)` —
  the running sum per gateway: a lite account posting through several gates has one total per
  gate.

The attester is credited whatever the attestation's state at payout — current, edited
since, retracted, or never claimed: the gate broadcast the post for that lite account and
received the payout on its behalf. A gate's own (unmarked) posts are not in the ledger.
Both tables are registered with the HAF context, so a fork rewinds them with the rest of
the app's state; re-running a range adds nothing (only newly inserted rows reach the
totals). The pass runs after the range's L2 ops, so a gate registered mid-range has its
comments indexed before their payouts are read, as block-by-block processing would.

The ledger is public: the gateway service reads the tables, or
`lite_posts.rewards_total(_gateway, _attester) RETURNS NUMERIC` (0 when none), and
`lite.get_profile` of a lite account carries the totals as `stats.rewards`.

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
                         --hivemind-role=hivemind_user   # optional: grants + turns on the hivemind serving seam
# also: --app-id=NAME (custom_json id, e.g. lite_posts_test for a test namespace) and
#       --start-block=NUMBER|head (first block to scan; only for a fresh deployment or a new
#       namespace -- earlier blocks, and the gate comments in them, are never indexed) and
#       --render-base=URL (the attribution header's "view properly" base, see below)
```

Then run the loop (the usual HAF app pattern):

```sql
CALL lite_posts.main('lite_posts');
```

The context syncs in stages, as `l2` does: 10k-block ranges (`MASSIVE_PROCESSING`) while 101+
blocks behind head, then block by block (`live`). It also opts into HAF early block
processing (when the HAF has `hive.app_context_set_early_block_processing`), so it can
process blocks while hived still replays. It still never runs ahead of `l2` and `lite_account`.
HAF has no API to change a context's stages. A context created before the app declared them
(`hafd.contexts.stages` NULL, so HAF delivered one block per iteration) gets them from the
next `install_app.sh` run. That run sets them directly in `hafd.contexts`, and the loop
switches stage on its next iteration. No reinstall or resync is needed.

## Hivemind serving seam

`db/hivemind_wrapper.sql` (installed by `install_app.sh`) renders bridged lite posts through
hivemind's own read API. It makes **zero edits to hivemind's functions**: each wrapper calls
the stock `hivemind_endpoints.*` function and rewrites the returned JSONB from
`lite_posts.attested_posts`.

### The intercept

`lite_posts.intercept(_api TEXT, _method TEXT, _params JSONB) RETURNS JSONB` is the single
entry point hivemind's PostgREST dispatcher calls first, when its `hivemind.lite_intercept`
GUC is `on`. It returns **NULL** for any `(api, method)` it does not handle — a `CASE` on the
two text arguments, no table access — and hivemind then runs its stock path (registered
extensions are asked first, see [Extending the serving seam](#extending-the-serving-seam)). Errors are
raised through hivemind's own `hivemind_postgrest_utilities.raise_*` helpers, so
`hivemind_endpoints.home` returns them as standard JSON-RPC error objects.

| api | methods | mode |
|---|---|---|
| `bridge` | `get_discussion`, `get_post`, `get_ranked_posts`, `get_account_posts` | compat |
| `bridge` | `get_discussion_v2`, `get_post_v2`, `get_ranked_posts_v2`, `get_account_posts_v2` — vote-free (see [Vote-free post calls](#vote-free-post-calls-_v2)) | compat |
| `condenser_api` | `get_content`, `get_content_replies` | compat |
| `lite` | `get_discussion`, `get_post`, `get_ranked_posts`, `get_account_posts` — the parameters and response shape of the `bridge` method of the same name | native |
| `lite` | `get_discussion_v2`, `get_post_v2`, `get_ranked_posts_v2`, `get_account_posts_v2` — the `lite` method's parameters plus `top_votes`, vote-free | native |
| `lite` | `get_profile` — `bridge.get_profile`'s parameters (see [Lite account reads](#lite-account-reads)) | native |
| `lite` | `get_info` (params `{}`) | capability probe |
| `lite` | anything else | hivemind's unknown-method error |

The mode follows the api prefix only — no HTTP header and no extra parameter, since drone
caches by method + params and hivemind rejects unknown keyword arguments. On a node that
installs this, stock `bridge.*` / `condenser_api.*` calls are therefore rendered in compat mode.

- **compat** — the apparent author stays the gate L1 account (links, routes and account
  lookups keep working); `body` of an attested post gets the header
  `> Written by lite account **<name>**, posted via **<gate>**. [View properly](<render_base><url>)`.
  Nothing else changes.
- **native** — `author` → `did:lite:<name>`; `parent_author` → the DID when the parent is
  itself an attested post in the same result (the only place it can be known);
  `author_reputation` → `25` (no L1 reputation backs a lite author), and the gate's
  reputation verdicts are re-derived from it, i.e. dropped: `MUTED_REPUTATION` (`3`) leaves
  `stats.muted_reasons` (the key goes when nothing else is left), `reputation-0` /
  `reputation-1` leave `blacklists`, and `stats.gray` is `true` only while another mute
  reason remains (community moderation / type / parent, the community role mute);
  `stats.hide` stays as hivemind computed it; `get_discussion` result keys and `replies`
  entries → `did:lite:<name>/<permlink>`.

**`created` and grayed gates (both modes).** hivemind's `created` selection drops every
post of a grayed author unconditionally (global and tag scope; its community scope does
not), so a shared gate whose reputation falls would take every lite post it relayed out of
`created`. For `get_ranked_posts` with `sort=created` the seam puts back the **current
attested posts of grayed gates** (`bridge_gates` × hivemind's `hive_accounts_view.is_grayed`)
that hivemind's phase one would otherwise have selected: live root posts after the
`start_author`/`start_permlink` cursor, in the community (unpinned) or tag, not by an
account the observer muted, passing `muted_reasons_filter` (but for the reputation bit).
Each is rendered by hivemind's `bridge_api_get_post` (`truncate_body` applied the same
way), merged in hivemind's order (pinned first, then post id descending), and the page is
trimmed to `limit`; then rendered in the request's mode like any attested post. With no
grayed gate this costs one lookup and the result is hivemind's JSONB, unchanged. `tag=my`
(the observer's communities) is not covered. The gate's own unattested posts stay out.

Only a **current** attestation counts: a post the gate edited after the lite account
attested is rendered as stock hivemind output in both modes. Each response costs one
`attested_posts` join over the posts it contains; a response with no attested post is
returned unchanged (the same JSONB value).

### Vote-free post calls (`_v2`)

Each of the four post calls has a `_v2` form under both `lite.*` (native) and `bridge.*`
(compat), mirroring hivemind's `bridge.*_v2` (hivemind `docs/bridge-votes.md`). It takes the
counterpart's parameters plus `top_votes` (integer 0–10, default 0), and is served exactly
like the counterpart, except that every hivemind endpoint call — hivemind's own listing, each
`created` put-back post, each row of a lite author's listing — passes `_votes_mode = 1`, the
mode hivemind's `_v2` methods use. So votes are never aggregated, and each post object has:

- no `active_votes` key;
- `observer_vote`: `{"rshares", "percent"}` when `observer` voted on the (L1) post, else
  `null` — always `null` for a DID observer, which is no observer;
- `top_votes` only when `top_votes` > 0: up to that many `{voter, rshares, percent}`, largest
  `|rshares|` first;
- `stats.total_votes`, the vote count.

The rendering (compat header, native DIDs and reputation) never touches these keys, so an
attested post, the put-back and `lite.get_account_posts_v2` with `account = did:lite:<name>`
come out in that same shape. `top_votes` is validated by hivemind (the lite account listing
validates it the same way itself); outside 0–10 is hivemind's parameter error, and on the
full forms it is an unexpected keyword, as in hivemind. The full forms' responses are
unchanged. A node without the `_v2` forms answers `unknown method` (`lite.*`), so a client
falls back to the full form; `lite.get_info`'s `methods` lists them. hivemind's dispatcher
hands every method name to the intercept before its own routing, so `bridge.*_v2` needs
nothing on the hivemind side.

### DIDs on the way in

For the named-parameter (object) form — positional and `call` forms pass through untouched:

- `author` (`get_post`, `get_discussion`, `get_content*`) and `start_author`
  (`get_ranked_posts`, `get_account_posts`) of the form `did:lite:<name>` resolve, with
  `permlink` / `start_permlink`, to the gate of the current attested post (index
  `bridge_posts (attester, permlink)`); none → parameter-validation error
  `lite post not found: did:lite:<name>/<permlink>`.
- `account` (`get_account_posts`) as `did:lite:<name>` in `lite.*` → the lite author's
  listing (below); any other DID, or a lite one in `bridge.*` → `lite account blogs are not
  served yet`.
- `observer` as a DID → `''` (lite users cannot be observers until lite social exists).

### Lite account reads

`lite.get_account_posts` with `account = did:lite:<name>` (named parameters; `sort`,
`account`, `start_author`, `start_permlink`, `limit`, `observer`, `truncate_body`) lists the
lite author's **current** attested posts as hivemind holds them (`live_posts_comments_view`,
so a post the gate deleted is gone):

| `sort` | rows |
|---|---|
| `posts` | their root posts (`parent_author = ''` on L1) |
| `comments` | their replies |
| `replies` | hivemind's children of any of their posts, by anyone (lite repliers as DIDs; authors an L1 `observer` muted left out) |
| `blog`, `feed` | refused: `lite account blogs/feeds need lite social` |
| anything else | refused: `Unsupported sort for a lite account, valid sorts: posts, comments, replies` |

Newest (highest hivemind post id) first. The cursor `start_author`/`start_permlink` names a
row as it was **rendered** — a DID for an attested post, resolved like any DID input — and
the next page starts strictly below it; `limit` (default 20, 1..hivemind's max) and
`truncate_body` are validated as hivemind does, `include_own` / `community` are rejected as
unexpected, an `observer` DID is no observer. Each row is hivemind's `bridge_api_get_post`
object rendered in native mode, with every parent that is a current attested post named by
its DID (on any page, not only when the parent is in the same result). An unregistered lite
name gets hivemind's `Account did:lite:<name> does not exist`. An L1 `account` (a gate's
too) is hivemind's own listing, rendered as before.

`lite.get_profile` with `account = did:lite:<name>` returns a hivemind-shaped profile from
the `lite_profiles` view:

```json
{"id": -123456, "name": "did:lite:<name>", "created": "<registration block time>",
 "active": "<block time of the latest current attestation>", "post_count": 5, "reputation": 25,
 "blacklists": [], "stats": {"rank": 0, "following": 0, "followers": 0, "rewards": {"<gate>": 1.234}},
 "metadata": {"profile": {"name": "<name>", "about": "Lite account (via <gate>, <gate>)"}}}
```

`created` is the block time of the registration in `lite_account`'s registry; `active` falls
back to it while there is no current attestation; `post_count` counts the current attested
posts (roots and replies) the gate has not deleted, and `about` names their gates (empty
when there are none). `stats.rewards` is the [rewards ledger](#rewards-ledger)'s total per
gateway, in HBD (`{}` before the first payout). `id` is app-local: `-1` minus the first 28 bits of `md5(name)` —
stable and negative, so never a hivemind account id (two lite accounts may, rarely, share
one). An unregistered name, or any other DID, gets hivemind's
`[{"<account>": "account does not exist"}]`. For an L1 account it is hivemind's
`bridge_api_get_profile`, plus `"lite": {"gateway": true, "pools": []}` when the account is a
registered gate (`bridge_gates`); `pools` stays empty, as lite_posts keeps no pools.
`bridge.get_profile` is not intercepted: compat frontends keep the stock profile.

### `lite.get_info`

```json
{"version": "<lite_posts commit>", "modes": ["compat", "native"], "render_base": "https://hive.blog",
 "apps": {"posts": "<custom_json id>"},
 "methods": ["get_discussion", "get_post", "get_ranked_posts", "get_account_posts", "get_profile",
             "get_discussion_v2", "get_post_v2", "get_ranked_posts_v2", "get_account_posts_v2"]}
```

`version` is the image's commit, i.e. its tag: the 8-char short sha `install_app.sh` recorded
(`LITE_POSTS_VERSION`, set in the image from the build commit by `scripts/build_images.sh` and
cut to 8 chars; outside the image `git rev-parse --short=8 HEAD`, else `unknown`).

With an extension registered (below), `methods` also lists the extension's methods, `apps`
its apps, and `"extensions": [{"schema": "<schema>", "version": <its info's version>}, ...]`
names each one; the key is absent while none is.

### Extending the serving seam

There is one lite serving surface, the `lite.*` family above; another lite app (e.g.
`lite_social`) extends it from its own install instead of replacing `lite_posts.intercept`:

```sql
SELECT lite_posts.register_intercept_extension('lite_social', 'intercept', 'info', 100);
SELECT lite_posts.unregister_intercept_extension('lite_social');
```

- `<schema>.<intercept>(_api TEXT, _method TEXT, _params JSONB) RETURNS JSONB` has the
  intercept's contract: NULL = not handled, a raised hivemind error is the response. It sees
  every call before lite_posts does, so it can add `lite.<method>`s (lite_posts' unknown-method
  error is raised only after every extension declined) or pre-empt one lite_posts serves.
- `<schema>.<info>() RETURNS JSONB` (optional) returns
  `{"methods": [...], "apps": {...}, "version": ...}`, merged into `lite.get_info`.
- Extensions are asked in ascending priority (default 100; ties by schema name). Registering
  an existing schema again updates its row.
- Registration checks both functions exist with those signatures (it raises, and changes
  nothing, otherwise) and runs as the installing admin.
- **Grants are the extension's**: its installer must `GRANT USAGE ON SCHEMA <schema>` and
  `GRANT EXECUTE` on both functions (and whatever they read) to hivemind's role; lite_posts
  does not know that role at the extension's install time.

The registrations live in `lite_posts.intercept_extensions` (install-time configuration like
`app_config`, not registered with HAF), but serving never reads it:
`lite_posts.rebuild_intercept()` (run by register / unregister and by every lite_posts
install) regenerates `lite_posts.intercept` and `lite_posts.extension_infos()` with each
extension's call written in. A lite_posts reinstall therefore keeps every registered
extension, and the rebuild re-grants both functions to the role `--hivemind-role` recorded
(`app_config` key `hivemind_role`). An extension that drops its functions must unregister
first, or every intercepted call fails.

### Switches and grants

- `install_app.sh --hivemind-role=NAME` grants `NAME` (hivemind's PostgREST role) `USAGE`
  on schema `lite_posts`, `SELECT` on `attested_posts`, `bridge_gates`, `app_config` and
  `lite_profiles` (a view, so the role needs nothing on `lite_account` or HAF), `EXECUTE` on the
  intercept and its wrappers, and turns the seam on:
  `ALTER DATABASE <db> SET hivemind.lite_intercept = 'on'`. A role that does not exist (a
  HAF without hivemind) is skipped with a warning, and the seam stays off.
- Off switch (hivemind untouched): `ALTER DATABASE <db> RESET hivemind.lite_intercept`.
- `--render-base=URL` sets the database default of the `lite_posts.render_base` GUC
  (unset: `https://hive.blog`).
- Database-level GUCs reach a session only when it connects: pooled connections
  (pgbouncer) pick a change up when they reconnect.

hivemind's functions are resolved at call time (PL/pgSQL), so the install order of hivemind
and lite_posts does not matter; only the grants need the role to exist.

Until hivemind's dispatcher calls the intercept (hive/hivemind issue "PostgREST dispatch:
optional lite_posts serving intercept"), it is reachable only by a direct SQL call, e.g.
`SELECT lite_posts.intercept('lite', 'get_discussion', '{"author": "did:lite:alice", "permlink": "p"}')`.

**Hivemind version.** The `hivemind_endpoints.*` signatures the wrappers call
(`bridge_api_get_discussion|get_post|get_ranked_posts|get_account_posts(_params JSONB, _votes_mode SMALLINT DEFAULT 0)`,
called with an explicit `_votes_mode`: `0` for the full forms, `1` — hivemind's vote-free mode, taking `top_votes` — for the `_v2` forms;
`condenser_api_get_content(_params JSONB, _get_replies BOOLEAN, _content_additions BOOLEAN)`,
`bridge_api_get_profile(_params JSONB)`)
and the `raise_*` helpers (with `invalid_account_exception`) are hivemind internals, not a
stable contract; so are what the `created` put-back and the lite account reads use:
`validate_json_arguments`, `find_comment_id`, `find_account_id`, `find_tag_id`,
`check_community`, `get_max_posts_per_call_limit`, `valid_number`,
`parse_integer_argument_from_json` and `hivemind_app.hive_accounts_view` / `live_posts_view`
/ `live_posts_comments_view` (`id`, `author_id`, `permlink_id`, `parent_id`, `depth`) /
`hive_permlink_data` / `hive_post_tags` / `hive_communities` / `muted_accounts_by_id_view` /
`hive_roles`. They were checked
against hivemind `7e9a4bb72d4d8da1018125e60411887c69a3764f` (develop, 2026-10-18), and the
`_votes_mode` / `top_votes` contract against `7061b7db1e294d1f74c45b7ae10a65cc9ca7eacb`
(develop, 2026-11-06; the `_v2` forms need a hivemind that has its own `bridge.*_v2`
methods, on an older one they fail with its unexpected-keyword or argument error), by reading the source; the CI test runs against a stub of them. Re-check them on every hivemind bump.

Design: `docs/investigations/2026-06-25-lite-accounts-hivemind-integration.md`,
`2026-06-29-lite-account-posts-app-m2-spec.md` and
`2026-10-15-lite-accounts-implementation-plan.md` §2 (haf repo).

### OpenAPI spec

`openapi/lite-api.json` is the OpenAPI 3.1 document of the whole `lite.*` family — lite_posts'
methods (tag `lite_posts`) and lite_social's (tag `lite_social`) — written the way
haf_api_node's JSON-RPC specs are: `servers: [{url: "/"}]`, one path `/lite/<method>` per
method, the request body the call's `params`, the response its `result`. Compat-mode
`bridge.*` / `condenser_api.*` belong to hivemind's spec and are not in it.

`scripts/build_images.sh` builds it, next to the app image, into
`<registry>/lite_posts/openapi-spec:<short sha>` (plus `:latest` and the tag, as the app image):
nginx serving the file at `/openapi.json` (and `/`) on port 80, healthchecked with
`wget --spider 127.0.0.1:80/openapi.json`. haf_api_node lists it in its Swagger UI through the
service's `io.hive.swagger.url` label.

`scripts/check_openapi.py` (CI's `check_openapi_spec`, AIDEV's static step) fails when the
document is not valid OpenAPI, or when its methods and those served diverge: lite_posts'
from the `WHEN 'lite'` branch of `lite_posts.intercept` and `lite.get_info`'s list in
`db/hivemind_wrapper.sql`, lite_social's from `openapi/lite_social_methods.txt` (lite_social's
README method table; lite_social is not installed here). Adding or removing a `lite.*`
method means updating the spec (and, for lite_social's, that list) in the same change.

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
and a gate delete followed by a re-post — block by block and in one batched range — and
the rewards ledger: attested posts through two gates, a retracted one and a gate's own post
voted and paid out — both nodes restarted with a libfaketime clock past the testnet's 1-hour
cashout window — (rows, totals, `rewards_total`, `stats.rewards`) and a re-run of the payout
range. A fork rewinding a payout is left to HAF's table registration: the single-witness
harness cannot fork. The
hivemind serving seam is checked against a stubbed `hivemind_endpoints` (no synced hivemind
in CI): every intercepted method in both modes, DID input translation and its errors, a
grayed gate's attested posts in `created` (scopes, limit, cursor, the reputation mute), a
lite author's `posts` / `comments` / `replies` (paged by DID cursor) and the refusals,
`lite.get_profile` for a lite author, a gate and a plain account, `lite.get_info`, `install_app.sh --hivemind-role` (grants + GUC, from a fresh connection), and a registered extension (new and pre-empted `lite.*` methods, the `get_info` merge, surviving a reinstall, unregistering, a refused registration).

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
- `rewards(gateway, attester, l1_author, permlink, hbd_value, payout_block, payout_at)` and
  `reward_totals(gateway, attester, hbd_total, posts, last_block)` — the
  [rewards ledger](#rewards-ledger). Created outside the install block, so installing over an
  existing deployment adds them (an existing table is left as it is: changing one needs an
  in-place `ALTER`).
- `attested_posts` (view) — the stable read surface for hivemind: one row per attested post
  with `is_current`, `retracted_block` and `deleted_block`.

The per-version columns replaced the single `content_hash` without a migration: a
deployment installed before them must be reinstalled (drop the `lite_posts` context and
schema, then install again). The only one, steem-16's test namespace, is reinstalled on
bounce.
- framework-provided `l2_seen_digests`, `l2_receipts`, `l2_multipart_parts`.
