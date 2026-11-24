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
| `register_gate` | `{ account, gateway_url? }` | `(did:hive:account, posting)` — the gate's own L1 key | adds `account` to `bridge_gates` (so its disavowed comments get indexed from the next block on), with `gateway_url`; a re-registration only replaces `gateway_url` (see below) |
| `attest_post` | `{ author, l1_author, permlink, content_hash, content_alg }` | `(did:lite:author, posting)` | marks the current version of the bridged comment `(l1_author, permlink)` attested by `author`; re-attestable (after an edit, or again for the same version) |
| `retract_post` | `{ author, l1_author, permlink }` | `(did:lite:author, posting)` | records the attester's withdrawal of the bridged comment (`retracted_block`), independent of whether the gate's L1 delete happened |

`gateway_url` is the public base URL of the gateway that holds the gate's posting key, the one
an edit or delete of the gate's bridged posts has to go through; `lite.get_profile` of the gate
returns it. It is valid when it is a JSON string holding an absolute `http://` or `https://`
URL (scheme case-insensitive, a non-empty host part, no ASCII whitespace or control
characters) of at most 512 bytes; an absent or invalid value is stored as NULL and the
registration is applied anyway. Registering a gate again sets `gateway_url` to that
operation's value (absent or invalid clears it) and keeps `registered_block`, so which of the
gate's comments are indexed does not change.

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

### Lite reputation ledger

A lite account cannot vote and nothing pays it, but the L1 votes on the posts it attested
land on chain like any other (reputation_tracker credits them to the gate, the post's L1
author). `lite_posts` credits them to the lite author as well, with reputation_tracker's own
formula, so a lite reputation means what an L1 one means and a downvote can hit one lite
account rather than the whole gate. Per block range, after the range's L2 ops, it reads the
three operations reputation_tracker reads on `bridge_posts` rows, in chain order:

- `effective_comment_vote_operation` — counts toward the attester only while the post is
  **claimed as of the vote's block**: attested in that block or earlier and not retracted by
  then. Whether the attestation is still current does not matter (the author claimed the
  post; against a gate that altered it the remedy is `retract_post`). A vote on a marked
  comment that was never attested, or cast before the attestation, is the gate's alone. This
  is stricter than the rewards ledger, which credits the marker's attester regardless: the
  attestation is what stops a gate from pinning downvotes on a lite account that never
  signed anything. A counted vote undoes the voter's previous counted vote on the post and
  applies the new one, through `reptracker_backend.calculate_account_reputations` ported to
  the pair (lite author, L1 voter): the author's state is `lite_reputations`, the voter's
  `reputation` / `is_implicit` is `reptracker_app.account_reputations` by its
  `hive.accounts_view` id, the scaling `reptracker_backend.reputation_scaling_bits()`.
- `delete_comment_operation` by the gate, and the attester's first `retract_post` — the
  post's counted votes are undone (`rshares` 0) and forgotten.
- `comment_payout_update_operation` — the post's counted votes are forgotten (final).

Tables, registered with the HAF context (a fork rewinds them):

- `lite_reputations(name, reputation, is_implicit)` — the raw reputation per lite account,
  as `reptracker_app.account_reputations` per L1 account.
- `lite_active_votes(l1_author, permlink, voter_id, rshares)` — the counted vote per voter and
  post.
- `reputation_claims(l1_author, permlink, attested_block, retracted_block)` — the first
  attestation and first retraction of each post (`bridge_posts` keeps the latest), so each
  vote is judged as of its own block and a range gives what block-by-block processing gives.

The voter's standing is reputation_tracker's committed state when lite_posts processes the
range: exact in live sync, where both apps are within a few blocks; during a catch-up
reputation_tracker may be ahead (it keeps no history), and a voter's later reputation then
decides whether its downvote counts. Only downvotes and negative-reputation voters are
affected.

An existing deployment gets the tables on its next install and counts the votes from the
block it resumes at; votes cast before the upgrade are not counted (to count them, reinstall
from the deployment's start block). How the reputation is served: native mode and `created`
under [Hivemind serving seam](#hivemind-serving-seam), `reputation` in
[`lite.get_profile`](#lite-account-reads).

## Dependencies

- A running **HAF** built with the l2_framework crypto C functions.
- The **l2_framework** app installed (schema/context `l2`).
- The **lite_account** app installed (schema/context `lite_account`).
- **reputation_tracker** installed (schema/context `reptracker_app` by default, the name
  hivemind's `docker_entrypoint.sh` uses; `--reptracker-schema=NAME` names another). The
  install is refused, naming the schema, while its context does not exist, as hivemind's
  `install_preconditions.sql` refuses: install reputation_tracker first, then lite_posts.

`lite_posts`' loop is gated on `{l2, lite_account, reputation_tracker}` (registered with
HAF's application registry under the name of the application owning the reputation_tracker
context), so when it processes block N the framework's L1 authority state, the lite-account
registrations and the voters' reputation for N are already committed and visible.

## Install

```bash
./scripts/install_app.sh --postgres-url="postgresql://haf_admin@haf:5432/haf_block_log" \
                         --hivemind-role=hivemind_user   # optional: grants + turns on the hivemind serving seam
# also: --app-id=NAME (custom_json id, e.g. lite_posts_test for a test namespace) and
#       --start-block=NUMBER|head (first block to scan; only for a fresh deployment or a new
#       namespace -- earlier blocks, and the gate comments in them, are never indexed) and
#       --render-base=URL (the attribution header's "view properly" base, see below) and
#       --reptracker-schema=NAME (reputation_tracker's schema/context; default reptracker_app)
```

Then run the loop (the usual HAF app pattern):

```sql
CALL lite_posts.main('lite_posts');
```

The context syncs in stages, as `l2` does: 10k-block ranges (`MASSIVE_PROCESSING`) while 101+
blocks behind head, then block by block (`live`). It also opts into HAF early block
processing (when the HAF has `hive.app_context_set_early_block_processing`), so it can
process blocks while hived still replays. It still never runs ahead of its dependencies.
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
  `author_reputation` → the lite author's: `hivemind_postgrest_utilities.rep_log10` of its
  raw reputation in the [lite reputation ledger](#lite-reputation-ledger) (`25` while it has
  none, so an unvoted lite author renders as before), and the gate's reputation verdicts
  are replaced by the lite author's, by hivemind's rules (`create_bridge_post_object.sql`):
  `reputation-0` / `reputation-1` in `blacklists` when the displayed reputation is below /
  equal to 1, `MUTED_REPUTATION` (`3`) in `stats.muted_reasons` when the lite author is
  grayed (raw reputation at or below hivemind's gray line, `-464800000000`; the key goes when
  nothing is left), and `stats.gray` is `true` while the lite author is grayed or another
  mute reason remains (community moderation / type / parent, the community role mute);
  `stats.hide` stays as hivemind computed it; `get_discussion` result keys and `replies`
  entries → `did:lite:<name>/<permlink>`.

**`created` and lite reputation (both modes).** hivemind's `created` selection drops every
post of a grayed author unconditionally (global and tag scope; its community scope does
not), its one automatic defence against farms. For `get_ranked_posts` with `sort=created`
the seam judges a lite post by its lite author instead:

- The current attested posts of a **grayed lite author** are dropped, in global, tag and
  community scope, even when the gate is not grayed — the mirror of hivemind dropping a
  grayed L1 author's posts. The page is refilled from hivemind past the last post it
  returned, so `limit` still holds while there are posts.
- A shared gate whose reputation falls would take every lite post it relayed out of
  `created`, so the seam puts back the **current attested posts of grayed gates**
  (`bridge_gates` × hivemind's `hive_accounts_view.is_grayed`) **whose lite author is not
  grayed**, that hivemind's phase one would otherwise have selected: live root posts after
  the `start_author`/`start_permlink` cursor, in the community (unpinned) or tag, not by an
  account the observer muted, passing `muted_reasons_filter`, whose reputation bit (`8`,
  reason `3`) is judged against the lite author. Each is rendered by hivemind's
  `bridge_api_get_post` (`truncate_body` applied the same way), merged in hivemind's order
  (pinned first, then post id descending), and the page is trimmed to `limit`; then rendered
  in the request's mode like any attested post. The gate's own unattested posts stay out.

With no grayed gate and no grayed lite author this costs two index lookups and the result
is hivemind's JSONB, unchanged. `tag=my` (the observer's communities) gets the drop, not the
put-back. `lite.get_account_posts` of a lite author is not filtered: a profile keeps listing
its own posts, as hivemind's does for a grayed L1 account.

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
 "active": "<block time of the latest current attestation>", "post_count": 5, "reputation": 31.45,
 "blacklists": [], "stats": {"rank": 0, "following": 0, "followers": 0, "rewards": {"<gate>": 1.234}},
 "metadata": {"profile": {"name": "<name>", "about": "Lite account (via <gate>, <gate>)"}}}
```

`created` is the block time of the registration in `lite_account`'s registry; `active` falls
back to it while there is no current attestation; `post_count` counts the current attested
posts (roots and replies) the gate has not deleted, and `about` names their gates (empty
when there are none). `stats.rewards` is the [rewards ledger](#rewards-ledger)'s total per
gateway, in HBD (`{}` before the first payout). `reputation` is `rep_log10` of the lite
author's raw reputation in the [lite reputation ledger](#lite-reputation-ledger) (`25` while
it has none). `id` is app-local: `-1` minus the first 28 bits of `md5(name)` —
stable and negative, so never a hivemind account id (two lite accounts may, rarely, share
one). An unregistered name, or any other DID, gets hivemind's
`[{"<account>": "account does not exist"}]`. For an L1 account it is hivemind's
`bridge_api_get_profile`, plus `"lite": {"gateway": true, "gateway_url": <url or null>,
"pools": []}` when the account is a registered gate (`bridge_gates`): `gateway_url` is the URL
the gate's latest `register_gate` named (null when it named none or an invalid one), so a
frontend can tell which gateway owns the gate's bridged posts; `pools` stays empty, as
lite_posts keeps no pools.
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
  on schema `lite_posts`, `SELECT` on `attested_posts`, `bridge_gates`, `app_config`,
  `lite_reputations` and `lite_profiles` (a view, so the role needs nothing on `lite_account`
  or HAF), `EXECUTE` on the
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
`hive_roles`, and what lite reputation is rendered with: `rep_log10` and the gray line
(`-464800000000`, `hive_accounts_view.sql`) and the verdict rules of
`create_bridge_post_object.sql`. They were checked
against hivemind `7e9a4bb72d4d8da1018125e60411887c69a3764f` (develop, 2026-10-18), and the
`_votes_mode` / `top_votes` contract against `7061b7db1e294d1f74c45b7ae10a65cc9ca7eacb`
(develop, 2026-11-06; the `_v2` forms need a hivemind that has its own `bridge.*_v2`
methods, on an older one they fail with its unexpected-keyword or argument error), by reading the source; the CI test runs against a stub of them. Re-check them on every hivemind bump.

**reputation_tracker version.** The lite reputation ledger calls
`reptracker_backend.reputation_scaling_bits()`, reads `reptracker_app.account_reputations`
(`account_id`, `reputation`, `is_implicit`) and ports `reptracker_backend.calculate_account_reputations`;
it depends on the application owning the `reptracker_app` context in `hafd.applications`
(`reputation_tracker`). These are reputation_tracker internals, checked against
`1ec5907eab1c31963c2312ffc2dca2acb0c799e4` (develop) by reading the source; the e2e test
runs against that checkout. Re-check them, and the port, on every reputation_tracker bump.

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

The lite reputation ledger is checked against a real reputation_tracker, installed (from a
staged copy of `REPUTATION_TRACKER_DIR`) before lite_posts and driven with the other loops:
a fresh gate's only post, attested by a lite account, is voted block by block (an upvote, a
changed vote, a downvote from a voter below the author and one from a voter above it) and
the lite author's raw reputation equals the gate's in `reptracker_app.account_reputations`
after every block; a never-attested post and a vote before the attestation count nothing; a
gate delete and a `retract_post` undo the post's votes; the whole chain re-indexed as one
range gives the block-by-block tables; and the native rendering, `lite.get_profile` and
`created` (a grayed lite author dropped, the grayed gate's put-back limited to non-grayed
lite authors) follow the ledger.

It needs a testnet HAF image carrying the l2 crypto C functions and checkouts of
`l2_framework`, `lite_account` and `reputation_tracker`:

```bash
HAF_TESTNET_IMAGE=<testnet-haf-with-l2-crypto> \
HAF_SRC_DIR=/path/to/haf \
L2_FRAMEWORK_DIR=/path/to/l2_framework \
LITE_ACCOUNT_DIR=/path/to/lite_account \
REPUTATION_TRACKER_DIR=/path/to/reputation_tracker \
  ./scripts/run_e2e_test.sh
```

## Tables

- `bridge_gates(account_name, registered_block, gateway_url)` — registered gate accounts (a
  scan/throughput optimization for the indexing pass; not a security primitive) and the
  gateway URL of the latest registration. `gateway_url` is added by the install to a
  deployment that predates it (existing rows NULL until the gate re-registers).
  `bridge_gates` is registered with HAF, whose event trigger rebuilds the shadow table on that
  `ALTER` and refuses it while the shadow table holds rows of still-reversible blocks: stop
  block processing, re-run `scripts/install_app.sh`, then restart it. If the install fails
  with "Cannot edit structure of registered tables when some rows are not rewinded", a gate
  registered in a block that was still reversible when the context last ran: restart block
  processing until HAF's irreversible block has passed that registration (the context's own
  iterations clear the shadow rows), then stop it and install again.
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
- `lite_reputations(name, reputation, is_implicit)`, `lite_active_votes(l1_author, permlink,
  voter_id, rshares)` and `reputation_claims(l1_author, permlink, attested_block,
  retracted_block)` — the [lite reputation ledger](#lite-reputation-ledger), created outside
  the install block as the rewards ledger's.
- `attested_posts` (view) — the stable read surface for hivemind: one row per attested post
  with `is_current`, `retracted_block` and `deleted_block`.

The per-version columns replaced the single `content_hash` without a migration: a
deployment installed before them must be reinstalled (drop the `lite_posts` context and
schema, then install again). The only one, steem-16's test namespace, is reinstalled on
bounce.
- framework-provided `l2_seen_digests`, `l2_receipts`, `l2_multipart_parts`.
