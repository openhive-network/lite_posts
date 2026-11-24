"""Testnet integration test for the lite_posts app (M2 — bridged-comment attestation).

Exercises the whole flow end to end against a testnet HAF with all four apps installed
(l2_framework `l2`, lite_account, reputation_tracker `reptracker_app`, lite_posts):

  1. a GATE (an L1 account) self-registers via `register_gate`, authorized by its OWN L1
     posting key (did:hive fast path) -- a wrong signer must fail.
  2. the gate posts real comment_operations, some carrying the disavowal marker
     {"lite_posts":{"attester":"<lite-name>", "alg":"lite-comment-v1"}} in json_metadata
     (the marker key = the lite_posts custom_json id of the deployment).
     lite_posts indexes ONLY marked comments authored by REGISTERED gates.
  3. a lite account claims a marked comment via `attest_post`, signed by its posting key;
     the app checks the named attester + a content_hash recomputed from the on-chain
     comment, and records the attestation. The attested_posts view is what hivemind reads.

Scenarios (all comments posted by the registered gate unless noted):
  happy         : alice attests its marked comment with the right hash -> attested_posts row.
  attester-jump : bob attests a comment whose marker names alice           -> rejected.
  content-hash  : alice attests with a wrong content_hash                    -> rejected.
  double        : alice attests its comment twice, same hash        -> both applied (re-attestable).
  bad-signer    : alice's attestation signed by bob's posting key        -> auth_failed.
  mid-batch     : a gate registers, posts and is attested within ONE multi-block batch
                  (the context given a batching stage, as a replay would) -> indexed and
                  attested, exactly as block-by-block processing yields.
  non-disavowed : attest a comment with NO marker                           -> rejected.
  unreg-gate    : attest a marked comment from an UNregistered account      -> rejected
                  (never indexed -> the registry filter working).
  self-auth     : register_gate for another account, wrong signer          -> auth_failed.
  gateway-url   : gate1 registers without gateway_url (NULL), then re-registers with one
                  after posting -> the URL is stored, registered_block and the indexed
                  comments unchanged, the comments still attestable; in the mid-batch range
                  gate3 registers with a URL and re-registers with another -> the same row
                  block-by-block processing gives; gate4's invalid URLs (scheme, over 512
                  bytes) are stored as NULL, a re-registration clearing a valid one.

Per-version scenarios (a gate edit = another comment_operation for the same permlink):
  edit-reattest : gate edits an attested comment -> not current; alice attests the new hash
                  -> current again, attested_block advanced.
  edit-stale    : gate edits, nobody re-attests -> stays attested, not current; alice
                  attesting the OLD hash -> rejected (content_hash mismatch).
  edit-unmark   : the edit drops the marker -> not current; alice can still attest it (the
                  attester is fixed by the first version).
  reattest      : alice attests the current hash again (new nonce) -> applied, no change.
  retract       : alice retracts its post -> retracted_block; bob retracting alice's,
                  retracting an unknown post -> rejected; signed by bob's key -> auth_failed.
  delete        : gate deletes an attested reply -> deleted_block, row kept; the gate
                  re-posts the permlink -> deleted_block cleared, not current.
  batch-edit    : in ONE batched range alice attests, then the gate edits, then alice
                  re-sends the old hash -> the first attest applies (it named the version
                  current at its block), the second is rejected; a retract_post sent BEFORE
                  its comment exists is rejected although the range indexes the comment.

Rewards ledger (phase 7): alice's attested root posts through gate1 and gate3, its retracted
reply, and a gate's own (unmarked) reply are voted; both nodes restart with their clocks
past the testnet's 1-hour cashout window, so the next block pays them out. rewards gets one
row per bridged post (hbd_value = the comment_reward_operation's total_payout_value), none
for the gate's own post; reward_totals one row per gate; lite.get_profile carries the totals
as stats.rewards ({} for bob); re-running the payout range changes nothing.

Lite reputation ledger (phase 8, against the real reputation_tracker): a fresh gate's only
post, attested by carol, is voted -- an upvote, the same vote changed, a downvote from a voter
below carol and one from a voter above her -- and, driving all four loops block by block,
carol's raw lite reputation equals the gate's reputation_tracker reputation after every
block (the gate is the L1 control author: the same votes, credited to both). Votes on a
never-attested post and before an attestation count nothing; a gate delete and a
retract_post undo the post's counted votes (a vote after the retraction counts nothing); the
whole chain re-indexed as one range gives the block-by-block tables. Phase 9 serves it:
native author_reputation and verdicts, lite.get_profile, and sort=created dropping a grayed
lite author's posts (refilling the page) while a grayed gate's put-back keeps only the posts
of non-grayed lite authors.

Hivemind serving seam (phase 4 and the end of phase 5, against a stubbed hivemind_endpoints):
  lite_posts.intercept returns NULL for what it does not serve, renders bridge.* /
  condenser_api.* in compat mode (attribution header) and lite.* in native mode (DIDs, no
  reputation mute), translates DID inputs, keeps a grayed gate's attested posts in
  get_ranked_posts sort=created (global, tag, community; limit and cursor), serves the
  vote-free _v2 form of each post call (lite.* and bridge.*; the put-back and lite rendering
  in that shape, top_votes validated), answers lite.get_info; serves a lite account's posts / comments / replies (lite.get_account_posts)
  and profile (lite.get_profile, a gate's flagged as a gateway) without a plan that walks
  hafd.blocks (EXPLAIN: every block-table scan carries an equality on num); install_app.sh
  --hivemind-role grants it and turns hivemind.lite_intercept on. An extension registered with
  register_intercept_extension adds and pre-empts lite.* methods and merges into
  lite.get_info, keeps doing so across a reinstall (and its role grant), and is gone once
  unregistered; a registration naming a missing function is refused.

register_account (a lite_account op) needs no L2 signature; register_gate/attest_post
(lite_posts ops) are signed over the framework digest (hive.l2_transaction_digest), so
signer and verifier agree on chain_id by construction.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from decimal import Decimal
from pathlib import Path
from typing import Any

import pytest
import test_tools as tt
from schemas.operations.custom_json_operation import CustomJsonOperation
from schemas.operations.delete_comment_operation import DeleteCommentOperation
from sqlalchemy.exc import DBAPIError
from sqlalchemy.sql import text

from haf_local_tools.haf_node.monolithic_workaround import apply_block_log_type_to_monolithic_workaround
from haf_local_tools.system.haf import connect_nodes

# This repo (lite_posts) and its three dependency checkouts. Env vars because run_e2e_test.sh
# copies this test out of the repo into the HAF tree, so __file__ no longer points here.
REPO_ROOT = Path(os.getenv("LITE_POSTS_DIR", Path(__file__).resolve().parents[2]))
L2_FRAMEWORK_DIR = Path(os.getenv("L2_FRAMEWORK_DIR", REPO_ROOT.parent / "l2_framework"))
LITE_ACCOUNT_DIR = Path(os.getenv("LITE_ACCOUNT_DIR", REPO_ROOT.parent / "lite_account"))
REPUTATION_TRACKER_DIR = os.getenv("REPUTATION_TRACKER_DIR", "")
LP_SCHEMA = "lite_posts"      # schema / HAF context (fixed)
LA_SCHEMA = "lite_account"
RT_SCHEMA = "reptracker_app"  # reputation_tracker's schema / context (its install default)
# custom_json ids (= in-body `app`; LP is also the json_metadata marker key). Overridable
# so the test can run in a separate on-chain namespace (e.g. lite_posts_test), exactly
# as a test deployment would.
LP = os.getenv("LITE_POSTS_APP_ID", LP_SCHEMA)
LA = os.getenv("LITE_ACCOUNT_APP_ID", LA_SCHEMA)


# --------------------------------------------------------------------------- #
# install / drive
# --------------------------------------------------------------------------- #
def install_reptracker(url: str) -> None:
    """Install reputation_tracker from a staged copy of REPUTATION_TRACKER_DIR: its installer
    reads a version file that generate_version_sql.sh writes from git, which a read-only or
    .git-less checkout cannot give."""
    stage = Path(tempfile.mkdtemp()) / "reputation_tracker"
    shutil.copytree(REPUTATION_TRACKER_DIR, stage, ignore=shutil.ignore_patterns(".git"))
    version = stage / "scripts" / "set_version_in_sql.pgsql"
    if not version.exists():
        version.write_text("TRUNCATE TABLE version; INSERT INTO version(git_hash) VALUES ('e2e');\n")
    # it creates its schema as reptracker_owner, a HAF application owner: HAF's own database
    # grants that group CREATE, the harness's per-test database does not
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-c",
                    "DO $$ BEGIN EXECUTE format('GRANT CREATE ON DATABASE %I TO hive_applications_owner_group',"
                    " current_database()); END $$"], check=True)
    subprocess.run([str(stage / "scripts" / "install_app.sh"), f"--postgres-url={url}"], check=True)


def install_apps(haf_node) -> None:
    """Install l2_framework (schema `l2`), lite_account, reputation_tracker, then lite_posts."""
    url = haf_node.database_url
    for d, app_id in ((L2_FRAMEWORK_DIR, None), (LITE_ACCOUNT_DIR, LA)):
        args = [str(d / "scripts" / "install_app.sh"), f"--postgres-url={url}"]
        if app_id is not None:
            args.append(f"--app-id={app_id}")
        subprocess.run(args, check=True)
    install_reptracker(url)
    subprocess.run([str(REPO_ROOT / "scripts" / "install_app.sh"), f"--postgres-url={url}", f"--app-id={LP}"],
                   check=True)


def _run_loop(url: str, schema: str, head: int, role: str | None = None) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as f:
        if role is not None:
            f.write(f"SET ROLE {role};\n")
        f.write(f"SET search_path TO {schema}, hive, hafd, public;\n")
        f.write(f"CALL main('{schema}'::hive.context_name, {head});\n")
        path = f.name
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-f", path], check=True)


def drive_dependencies(haf_node: Any, head: int) -> None:
    # dependency order: framework (L1 authority) -> lite_account (lite authority) ->
    # reputation_tracker (L1 reputation; its own role, as its process_blocks.sh runs it)
    _run_loop(haf_node.database_url, "l2", head)
    _run_loop(haf_node.database_url, LA_SCHEMA, head)
    _run_loop(haf_node.database_url, RT_SCHEMA, head, role="reptracker_owner")


def drive_to_head(haf_node: Any, head: int) -> None:
    # the dependencies, then lite_posts (indexes gate comments + processes attestations +
    # counts the votes on attested posts); HAF never lets it run ahead of them.
    drive_dependencies(haf_node, head)
    _run_loop(haf_node.database_url, LP_SCHEMA, head)


# --------------------------------------------------------------------------- #
# L2 tx / op builders
# --------------------------------------------------------------------------- #
def signed_fields(app: str, operations: list, expiration: str, nonce: str | None = None) -> dict:
    sf = {"app": app, "version": 1, "operations": operations, "expiration": expiration}
    if nonce is not None:
        sf["nonce"] = nonce
    return sf


def signer(wallet):
    from test_tools.__private.user_handles.get_implementation import get_implementation
    from test_tools.__private.wallet.wallet import Wallet
    bk = get_implementation(wallet, Wallet).beekeeper_wallet
    return lambda digest_hex, public_key: bk.sign_digest(sig_digest=digest_hex, key=public_key)


def digest_hex(session, sf: dict) -> str:
    return session.execute(
        text("SELECT encode(hive.l2_transaction_digest(CAST(:sf AS jsonb), NULL), 'hex')"),
        {"sf": json.dumps(sf)},
    ).scalar()


def signed_tx(session, sign, app: str, operations: list, expiration: str, keys: list[str],
              nonce: str | None = None) -> dict:
    sf = signed_fields(app, operations, expiration, nonce)
    return {**sf, "signatures": [sign(digest_hex(session, sf), pk) for pk in keys]}


def unsigned_tx(app: str, operations: list, expiration: str) -> dict:
    return {**signed_fields(app, operations, expiration), "signatures": []}


def key_member(stm: str, weight: int = 1) -> dict:
    return {"member": {"type": "secp256k1", "value": stm}, "weight": weight}


def authority(keys: list[str], threshold: int = 1) -> dict:
    return {"weight_threshold": threshold, "key_auths": [key_member(k) for k in keys], "account_auths": []}


def register_account_op(name: str, owner: dict, posting: dict) -> dict:
    return {"method": "register_account", "args": {"name": name, "owner": owner, "posting": posting}}


def register_gate_op(account: str, gateway_url: Any = None) -> dict[str, Any]:
    args: dict[str, Any] = {"account": account} if gateway_url is None else {"account": account, "gateway_url": gateway_url}
    return {"method": "register_gate", "args": args}


def retract_op(author: str, l1_author: str, permlink: str) -> dict:
    return {"method": "retract_post", "args": {"author": author, "l1_author": l1_author, "permlink": permlink}}


def attest_op(author: str, l1_author: str, permlink: str, content_hash_hex: str) -> dict:
    return {"method": "attest_post",
            "args": {"author": author, "l1_author": l1_author, "permlink": permlink,
                     "content_hash": content_hash_hex, "content_alg": "lite-comment-v1"}}


def content_hash(session, parent_author: str, parent_permlink: str, title: str, body: str,
                 tags: list[str]) -> str:
    """The value the wallet signs and the app recomputes: hex of
    hive.l2_transaction_digest({parent_author,parent_permlink,title,body,tags}, NULL)."""
    content = {"parent_author": parent_author, "parent_permlink": parent_permlink,
               "title": title, "body": body, "tags": tags}
    return session.execute(
        text("SELECT encode(hive.l2_transaction_digest(CAST(:c AS jsonb), NULL), 'hex')"),
        {"c": json.dumps(content)},
    ).scalar()


def future_iso(node, minutes: int = 30) -> str:
    head_time = tt.Time.parse(node.api.database.get_dynamic_global_properties().time)
    return tt.Time.serialize(head_time + tt.Time.minutes(minutes),
                             format_=tt.TimeFormats.DEFAULT_FORMAT_WITH_MILLIS)[:19]


# --------------------------------------------------------------------------- #
# queries
# --------------------------------------------------------------------------- #
def gate_registered(session, account: str) -> bool:
    return session.execute(
        text("SELECT 1 FROM lite_posts.bridge_gates WHERE account_name = :a"), {"a": account}
    ).scalar() is not None


def gate_row(session: Any, account: str) -> tuple[int, str | None] | None:
    """(registered_block, gateway_url) of a registered gate, or None."""
    row = session.execute(text("SELECT registered_block, gateway_url FROM lite_posts.bridge_gates WHERE account_name = :a"),
                          {"a": account}).one_or_none()
    return None if row is None else (row[0], row[1])


def register_gate_blocks(session: Any, account: str) -> list[int]:
    """The blocks of the custom_jsons carrying a register_gate for the account, in chain order."""
    return [b for (b,) in session.execute(text(
        "SELECT o.block_num FROM hive.operations_view o"
        " JOIN hafd.operation_types t ON t.id = o.op_type_id"
        " WHERE t.name = 'hive::protocol::custom_json_operation' AND o.body::jsonb->'value'->>'id' = :app"
        "   AND ((o.body::jsonb->'value'->>'json')::jsonb)->'operations'"
        "       @> jsonb_build_array(jsonb_build_object('method', 'register_gate', 'args', jsonb_build_object('account', :a)))"
        " ORDER BY o.id"), {"app": LP, "a": account}).fetchall()]


def bridge_indexed(session, l1_author: str, permlink: str) -> bool:
    return session.execute(
        text("SELECT 1 FROM lite_posts.bridge_posts WHERE l1_author=:a AND permlink=:p"),
        {"a": l1_author, "p": permlink},
    ).scalar() is not None


def attested_did(session, l1_author: str, permlink: str):
    return session.execute(
        text("SELECT lite_author_did FROM lite_posts.attested_posts WHERE l1_author=:a AND permlink=:p"),
        {"a": l1_author, "p": permlink},
    ).scalar()


def bridge_row(session, l1_author: str, permlink: str):
    """The bridge_posts row (hashes hex-encoded), or None if not indexed."""
    return session.execute(
        text("SELECT encode(current_hash, 'hex') AS current_hash, encode(attested_hash, 'hex') AS attested_hash, "
             "attested_block, deleted_block, retracted_block "
             "FROM lite_posts.bridge_posts WHERE l1_author=:a AND permlink=:p"),
        {"a": l1_author, "p": permlink},
    ).mappings().one_or_none()


def attested_row(session, l1_author: str, permlink: str):
    """The attested_posts row hivemind reads, or None."""
    return session.execute(
        text("SELECT lite_author_did, attested_block, is_current, retracted_block, deleted_block "
             "FROM lite_posts.attested_posts WHERE l1_author=:a AND permlink=:p"),
        {"a": l1_author, "p": permlink},
    ).mappings().one_or_none()


def receipt_errors(session, after_block: int) -> list[str]:
    return [e for (e,) in session.execute(text(
        "SELECT error FROM lite_posts.l2_receipts WHERE block_num > :b AND status = 'rejected' ORDER BY l1_op_id"),
        {"b": after_block}).fetchall()]


def lite_rep(session: Any, name: str) -> tuple[int, bool] | None:
    """(reputation, is_implicit) of a lite account in the lite reputation ledger, or None."""
    row = session.execute(text("SELECT reputation, is_implicit FROM lite_posts.lite_reputations WHERE name = :n"),
                          {"n": name}).one_or_none()
    return None if row is None else (row[0], row[1])


def l1_rep(session: Any, name: str) -> tuple[int, bool] | None:
    """(reputation, is_implicit) of an L1 account as reputation_tracker computed it, or None."""
    row = session.execute(text(
        f"SELECT ar.reputation, ar.is_implicit FROM {RT_SCHEMA}.account_reputations ar"
        " JOIN hive.accounts_view av ON av.id = ar.account_id WHERE av.name = :n"), {"n": name}).one_or_none()
    return None if row is None else (row[0], row[1])


def lite_rep_value(session: Any, name: str) -> int:
    """The raw lite reputation of a lite account that has one."""
    row = lite_rep(session, name)
    assert row is not None, name
    return row[0]


def counted_votes(session: Any, l1_author: str, permlink: str) -> int:
    return int(session.execute(text("SELECT count(*) FROM lite_posts.lite_active_votes WHERE l1_author = :a AND permlink = :p"),
                           {"a": l1_author, "p": permlink}).scalar())


def receipt_counts(session, after_block: int) -> dict:
    rows = session.execute(text(
        "SELECT status, count(*) FROM lite_posts.l2_receipts WHERE block_num > :b GROUP BY status"),
        {"b": after_block}).fetchall()
    return {status: n for status, n in rows}


# --------------------------------------------------------------------------- #
# hivemind serving seam (db/hivemind_wrapper.sql) against a stubbed hivemind
# --------------------------------------------------------------------------- #
# No synced hivemind here: the hivemind_endpoints functions the wrappers call return canned
# posts from a table, with the stock argument validation the wrappers rely on, and the
# hivemind_postgrest_utilities error helpers raise hivemind's JSON-RPC error shape. The
# hivemind_app relations and lookup helpers the `created` put-back reads are views over the
# same canned posts (post id = 1000 - ord, so `ord` order is hivemind's id-descending order).
HIVEMIND_STUB_SQL = r"""
CREATE SCHEMA IF NOT EXISTS hivemind_postgrest_utilities;
CREATE SCHEMA IF NOT EXISTS hivemind_endpoints;
CREATE SCHEMA IF NOT EXISTS hivemind_app;
GRANT USAGE ON SCHEMA hivemind_postgrest_utilities, hivemind_endpoints, hivemind_app TO PUBLIC;

CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.raise_parameter_validation_exception(_m TEXT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
BEGIN RAISE EXCEPTION '%', jsonb_build_object('code', -32602, 'message', 'Assert Exception:' || _m); END $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.raise_method_not_found_exception(_m TEXT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
BEGIN RETURN hivemind_postgrest_utilities.raise_parameter_validation_exception('unknown method: ' || _m); END $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.raise_unexpected_keyword_exception(_m TEXT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
BEGIN RETURN hivemind_postgrest_utilities.raise_parameter_validation_exception(
  'got an unexpected keyword argument ''' || _m || ''''); END $f$;

-- canned hivemind content: `root` is the get_discussion it belongs to, `ranked` whether
-- get_ranked_posts / get_account_posts list it (in `ord` order)
CREATE TABLE IF NOT EXISTS hivemind_endpoints.stub_posts (
  ord INT PRIMARY KEY, root TEXT NOT NULL, ranked BOOLEAN NOT NULL, post JSONB NOT NULL);
GRANT SELECT ON hivemind_endpoints.stub_posts TO PUBLIC;
-- the authors whose reputation the stub puts below hivemind's gray line, and per-author raw
-- reputations (0 for anyone else)
CREATE TABLE IF NOT EXISTS hivemind_endpoints.stub_grayed (name TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS hivemind_endpoints.stub_reputations (name TEXT PRIMARY KEY, reputation BIGINT NOT NULL);

-- hivemind's own (hivemind_postgrest_utilities/rep_log10.sql)
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.rep_log10(IN _rep BIGINT)
  RETURNS NUMERIC
  LANGUAGE sql
  IMMUTABLE
AS
$BODY$
  SELECT CASE WHEN _rep = 0 THEN 25::NUMERIC ELSE
    ROUND((
      (CASE WHEN _rep < 0 THEN -1 ELSE 1 END)
      * GREATEST(
          FLOOR(LOG(ABS(_rep::FLOAT8)))
          + ( (LOG(FLOOR(ABS(_rep::FLOAT8) / 10^(FLOOR(LOG(ABS(_rep::FLOAT8))) - 3))) + 1e-8)
            - FLOOR(LOG(FLOOR(ABS(_rep::FLOAT8) / 10^(FLOOR(LOG(ABS(_rep::FLOAT8))) - 3))) + 1e-8) )
          - 9, 0) * 9 + 25
    )::NUMERIC, 2)
  END
$BODY$;

-- is_grayed by hivemind's line (hive_accounts_view.sql)
CREATE OR REPLACE VIEW hivemind_app.hive_accounts_view AS
  SELECT r.id, r.name, r.reputation, r.reputation <= -464800000000 AS is_grayed
  FROM (
    SELECT dense_rank() OVER (ORDER BY a.name)::INT AS id, a.name,
           COALESCE((SELECT sr.reputation FROM hivemind_endpoints.stub_reputations sr WHERE sr.name = a.name),
                    CASE WHEN EXISTS (SELECT 1 FROM hivemind_endpoints.stub_grayed g WHERE g.name = a.name)
                         THEN -464800000000 ELSE 0 END) AS reputation
    FROM (SELECT DISTINCT post->>'author' AS name FROM hivemind_endpoints.stub_posts) a) r;
CREATE OR REPLACE VIEW hivemind_app.hive_permlink_data AS
  SELECT ord AS id, post->>'permlink' AS permlink FROM hivemind_endpoints.stub_posts;
CREATE OR REPLACE VIEW hivemind_app.hive_communities AS
  SELECT dense_rank() OVER (ORDER BY c.name)::INT AS id, c.name
  FROM (SELECT DISTINCT post->>'community' AS name FROM hivemind_endpoints.stub_posts WHERE post ? 'community') c;
CREATE OR REPLACE VIEW hivemind_app.hive_tag_data AS
  SELECT dense_rank() OVER (ORDER BY t.tag)::INT AS id, t.tag
  FROM (SELECT DISTINCT jsonb_array_elements_text(post->'json_metadata'->'tags') AS tag FROM hivemind_endpoints.stub_posts) t;
CREATE OR REPLACE VIEW hivemind_app.live_posts_view AS
  SELECT 1000 - p.ord AS id, ha.id AS author_id, p.ord AS permlink_id, hc.id AS community_id,
         COALESCE((p.post->'stats'->>'is_pinned')::BOOLEAN, False) AS is_pinned,
         COALESCE((SELECT bit_or(1 << r::INT) FROM jsonb_array_elements_text(p.post->'stats'->'muted_reasons') AS r
                   WHERE r::INT < 3), 0) AS muted_reasons
  FROM hivemind_endpoints.stub_posts p
  JOIN hivemind_app.hive_accounts_view ha ON ha.name = p.post->>'author'
  LEFT JOIN hivemind_app.hive_communities hc ON hc.name = p.post->>'community'
  WHERE p.ranked;
-- every live post and comment (hivemind's live_posts_view is its depth-0 subset)
CREATE OR REPLACE VIEW hivemind_app.live_posts_comments_view AS
  SELECT 1000 - p.ord AS id, ha.id AS author_id, p.ord AS permlink_id,
         (SELECT 1000 - pp.ord FROM hivemind_endpoints.stub_posts pp
          WHERE pp.post->>'author' = p.post->>'parent_author' AND pp.post->>'permlink' = p.post->>'parent_permlink') AS parent_id,
         CASE WHEN p.post->>'parent_author' = '' THEN 0 ELSE 1 END AS depth
  FROM hivemind_endpoints.stub_posts p
  JOIN hivemind_app.hive_accounts_view ha ON ha.name = p.post->>'author';
CREATE OR REPLACE VIEW hivemind_app.hive_post_tags AS
  SELECT 1000 - p.ord AS post_id, ht.id AS tag_id
  FROM hivemind_endpoints.stub_posts p
  CROSS JOIN LATERAL jsonb_array_elements_text(p.post->'json_metadata'->'tags') AS t(tag)
  JOIN hivemind_app.hive_tag_data ht ON ht.tag = t.tag;
CREATE TABLE IF NOT EXISTS hivemind_app.muted_accounts_by_id_view (observer_id INT, muted_id INT);
CREATE TABLE IF NOT EXISTS hivemind_app.hive_roles (account_id INT, community_id INT, role_id INT);
GRANT SELECT ON ALL TABLES IN SCHEMA hivemind_app TO PUBLIC;

CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.get_max_posts_per_call_limit()
RETURNS INTEGER LANGUAGE sql IMMUTABLE AS $f$ SELECT 20 $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.check_community(_name TEXT)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $f$ SELECT COALESCE(_name ~ '^hive-[123]\d{4,6}$', False) $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.find_account_id(_account TEXT, _check BOOLEAN)
RETURNS INT LANGUAGE sql STABLE AS $f$
  SELECT COALESCE((SELECT id FROM hivemind_app.hive_accounts_view WHERE name = _account), 0) $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.find_tag_id(_tag_name TEXT, _check BOOLEAN)
RETURNS INT LANGUAGE plpgsql STABLE AS $f$
DECLARE __id INT := (SELECT id FROM hivemind_app.hive_tag_data WHERE tag = _tag_name);
BEGIN
  IF __id IS NULL AND _check THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception('Tag ' || _tag_name || ' does not exist');
  END IF;
  RETURN COALESCE(__id, 0);
END $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.find_comment_id(_author TEXT, _permlink TEXT, _check BOOLEAN)
RETURNS INT LANGUAGE plpgsql STABLE AS $f$
DECLARE __id INT;
BEGIN
  IF COALESCE(_author, '') = '' AND COALESCE(_permlink, '') = '' THEN
    RETURN 0;
  END IF;
  SELECT 1000 - ord INTO __id FROM hivemind_endpoints.stub_posts
  WHERE post->>'author' = _author AND post->>'permlink' = _permlink;
  IF __id IS NULL AND _check THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'Post ' || _author || '/' || _permlink || ' does not exist');
  END IF;
  RETURN COALESCE(__id, 0);
END $f$;

CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.invalid_account_exception(_m TEXT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
BEGIN RETURN hivemind_postgrest_utilities.raise_parameter_validation_exception(_m); END $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.parse_integer_argument_from_json(_params JSONB, _arg_name TEXT, _exception_on_unset_field BOOLEAN)
RETURNS INTEGER LANGUAGE sql IMMUTABLE AS $f$ SELECT (NULLIF(_params->>_arg_name, ''))::NUMERIC::INT $f$;
CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.valid_number(
  _num INT, _default_num INT, _lbound INT DEFAULT NULL, _ubound INT DEFAULT NULL, _name TEXT DEFAULT 'integer value')
RETURNS INT LANGUAGE plpgsql IMMUTABLE AS $f$
BEGIN
  _num := COALESCE(_num, _default_num);
  IF (_lbound IS NOT NULL AND _num < _lbound) OR (_ubound IS NOT NULL AND _num > _ubound) THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception(
      _name || ' = ' || _num || ' outside valid range [' || COALESCE(_lbound::TEXT, '') || ':' || COALESCE(_ubound::TEXT, '') || ']');
  END IF;
  RETURN _num;
END $f$;

-- the stock validation the wrappers rely on: positional args map onto the expected names,
-- an unknown keyword is rejected, and account-position args must be L1 names (no DID)
CREATE OR REPLACE FUNCTION hivemind_endpoints.stub_validate(_params JSONB, _expected TEXT[])
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
DECLARE __k TEXT;
BEGIN
  IF jsonb_typeof(_params) = 'array' THEN
    SELECT jsonb_object_agg(_expected[i], _params->(i - 1)) INTO _params
    FROM generate_series(1, jsonb_array_length(_params)) AS i;
  END IF;
  FOR __k IN SELECT jsonb_object_keys(_params) LOOP
    IF NOT __k = ANY(_expected) THEN
      PERFORM hivemind_postgrest_utilities.raise_unexpected_keyword_exception(__k);
    END IF;
  END LOOP;
  FOREACH __k IN ARRAY ARRAY['author', 'start_author', 'account', 'observer'] LOOP
    IF _params->>__k LIKE '%:%' THEN
      PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception('invalid account char');
    END IF;
  END LOOP;
  RETURN _params;
END $f$;

CREATE OR REPLACE FUNCTION hivemind_postgrest_utilities.validate_json_arguments(
  _given_args JSONB, _expected_args JSON, _min_args_number INT, _special_errors_if_type_not_valid JSONB)
RETURNS JSONB LANGUAGE sql IMMUTABLE AS $f$
  SELECT hivemind_endpoints.stub_validate(_given_args, ARRAY(SELECT json_object_keys(_expected_args))) $f$;

-- ranked / account posts after the start post, in `ord` order, up to `limit`; a `tag` is a
-- community (hive-NNNNN) or a json_metadata tag, and sort=created drops grayed authors
-- outside a community, as hivemind's created selection does
CREATE OR REPLACE FUNCTION hivemind_endpoints.stub_ranked(_params JSONB, _account TEXT)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE
  __start INT := 0;
  __tag   TEXT := COALESCE(NULLIF(_params->>'tag', 'all'), '');
  __comm  BOOLEAN := hivemind_postgrest_utilities.check_community(__tag);
BEGIN
  IF COALESCE(_params->>'start_author', '') <> '' THEN
    SELECT ord INTO __start FROM hivemind_endpoints.stub_posts
    WHERE post->>'author' = _params->>'start_author' AND post->>'permlink' = _params->>'start_permlink';
    IF __start IS NULL THEN
      PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception(
        'Post ' || (_params->>'start_author') || '/' || (_params->>'start_permlink') || ' does not exist');
    END IF;
  END IF;
  RETURN COALESCE((SELECT jsonb_agg(r.post ORDER BY r.ord) FROM (
    SELECT ord, post FROM hivemind_endpoints.stub_posts
    WHERE ranked AND ord > __start AND (_account IS NULL OR post->>'author' = _account)
      AND (__tag = '' OR (__comm AND post->>'community' = __tag)
           OR (NOT __comm AND COALESCE(post->'json_metadata'->'tags' ? __tag, False)))
      AND NOT (_params->>'sort' = 'created' AND NOT __comm
               AND post->>'author' IN (SELECT name FROM hivemind_app.hive_accounts_view WHERE is_grayed))
    ORDER BY ord
    LIMIT COALESCE((_params->>'limit')::INT, 20)) r), '[]');
END $f$;

CREATE OR REPLACE FUNCTION hivemind_endpoints.stub_post(_params JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __post JSONB;
BEGIN
  SELECT post INTO __post FROM hivemind_endpoints.stub_posts
  WHERE post->>'author' = _params->>'author' AND post->>'permlink' = _params->>'permlink';
  IF __post IS NULL THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'Post ' || (_params->>'author') || '/' || (_params->>'permlink') || ' does not exist');
  END IF;
  RETURN __post;
END $f$;

-- hivemind's argument list for a votes mode: _votes_mode 1 (the *_v2 methods) takes
-- top_votes, at hivemind's position (before the args in _after)
CREATE OR REPLACE FUNCTION hivemind_endpoints.stub_args(_args TEXT[], _votes_mode SMALLINT, _after TEXT[])
RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $f$
  SELECT CASE WHEN _votes_mode = 0 THEN _args
              ELSE ARRAY(SELECT a FROM unnest(_args) a WHERE NOT a = ANY(_after)) || 'top_votes'::TEXT
                   || ARRAY(SELECT a FROM unnest(_args) WITH ORDINALITY u(a, o) WHERE a = ANY(_after) ORDER BY o) END $f$;

-- hivemind's vote-free post shape for _votes_mode 1, from the canned active_votes
-- ({voter, rshares, percent}): active_votes goes, observer_vote is the observer's vote (null
-- when none), top_votes (0..10, validated as hivemind does) the largest |rshares| first
CREATE OR REPLACE FUNCTION hivemind_endpoints.stub_votes(_post JSONB, _params JSONB, _votes_mode SMALLINT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $f$
DECLARE
  __top INT;
  __votes JSONB := COALESCE(_post->'active_votes', '[]');
BEGIN
  IF _votes_mode = 0 OR _post IS NULL THEN
    RETURN _post;
  END IF;
  __top := hivemind_postgrest_utilities.valid_number(
    hivemind_postgrest_utilities.parse_integer_argument_from_json(_params, 'top_votes', False), 0, 0, 10, 'top_votes');
  _post := (_post - 'active_votes') || jsonb_build_object('observer_vote',
    (SELECT jsonb_build_object('rshares', v->'rshares', 'percent', v->'percent')
     FROM jsonb_array_elements(__votes) v WHERE v->>'voter' = _params->>'observer' LIMIT 1));
  IF __top > 0 THEN
    _post := _post || jsonb_build_object('top_votes', COALESCE((
      SELECT jsonb_agg(t.v ORDER BY t.o) FROM (
        SELECT jsonb_build_object('voter', v->'voter', 'rshares', v->'rshares', 'percent', v->'percent') AS v,
               row_number() OVER (ORDER BY abs((v->>'rshares')::BIGINT) DESC, v->>'voter') AS o
        FROM jsonb_array_elements(__votes) v) t
      WHERE t.o <= __top), '[]'));
  END IF;
  RETURN _post;
END $f$;

CREATE OR REPLACE FUNCTION hivemind_endpoints.bridge_api_get_post(_params JSONB, _votes_mode SMALLINT DEFAULT 0)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __p JSONB := hivemind_endpoints.stub_validate(_params,
  hivemind_endpoints.stub_args(ARRAY['author', 'permlink', 'observer'], _votes_mode, '{}'));
BEGIN
  RETURN hivemind_endpoints.stub_votes(hivemind_endpoints.stub_post(__p), __p, _votes_mode);
END $f$;

CREATE OR REPLACE FUNCTION hivemind_endpoints.bridge_api_get_discussion(_params JSONB, _votes_mode SMALLINT DEFAULT 0)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __p JSONB := hivemind_endpoints.stub_validate(_params,
  hivemind_endpoints.stub_args(ARRAY['author', 'permlink', 'observer', 'muted_reasons_filter'], _votes_mode, '{}'));
BEGIN
  PERFORM hivemind_endpoints.stub_post(__p);
  RETURN (SELECT jsonb_object_agg((post->>'author') || '/' || (post->>'permlink'), hivemind_endpoints.stub_votes(post, __p, _votes_mode))
          FROM hivemind_endpoints.stub_posts WHERE root = (__p->>'author') || '/' || (__p->>'permlink'));
END $f$;

CREATE OR REPLACE FUNCTION hivemind_endpoints.bridge_api_get_ranked_posts(_params JSONB, _votes_mode SMALLINT DEFAULT 0)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __p JSONB := hivemind_endpoints.stub_validate(_params, hivemind_endpoints.stub_args(
  ARRAY['sort', 'start_author', 'start_permlink', 'limit', 'tag', 'observer', 'muted_reasons_filter', 'truncate_body'], _votes_mode, '{truncate_body}'));
BEGIN
  RETURN (SELECT COALESCE(jsonb_agg(hivemind_endpoints.stub_votes(p.post, __p, _votes_mode) ORDER BY p.ord), '[]')
          FROM jsonb_array_elements(hivemind_endpoints.stub_ranked(__p, NULL)) WITH ORDINALITY AS p(post, ord));
END $f$;

CREATE OR REPLACE FUNCTION hivemind_endpoints.bridge_api_get_account_posts(_params JSONB, _votes_mode SMALLINT DEFAULT 0)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __p JSONB := hivemind_endpoints.stub_validate(_params, hivemind_endpoints.stub_args(
  ARRAY['sort', 'account', 'start_author', 'start_permlink', 'limit', 'observer', 'truncate_body', 'include_own', 'community'],
  _votes_mode, '{truncate_body, include_own, community}'));
BEGIN
  RETURN (SELECT COALESCE(jsonb_agg(hivemind_endpoints.stub_votes(p.post, __p, _votes_mode) ORDER BY p.ord), '[]')
          FROM jsonb_array_elements(hivemind_endpoints.stub_ranked(__p, __p->>'account')) WITH ORDINALITY AS p(post, ord));
END $f$;

-- a profile for any author of the canned posts; hivemind's error for anyone else
CREATE OR REPLACE FUNCTION hivemind_endpoints.bridge_api_get_profile(_params JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE
  __p  JSONB := hivemind_endpoints.stub_validate(_params, ARRAY['account', 'observer']);
  __id INT := (SELECT id FROM hivemind_app.hive_accounts_view WHERE name = __p->>'account');
BEGIN
  IF __id IS NULL THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception(
      jsonb_build_array(jsonb_build_object(__p->>'account', 'account does not exist'))::TEXT);
  END IF;
  RETURN jsonb_build_object('id', __id, 'name', __p->>'account', 'created', '2026-01-01T00:00:00',
    'active', '2026-01-02T00:00:00', 'post_count', 3, 'reputation', 50, 'blacklists', '[]'::JSONB,
    'stats', jsonb_build_object('rank', 7, 'following', 1, 'followers', 2),
    'metadata', jsonb_build_object('profile', jsonb_build_object('name', __p->>'account')));
END $f$;

-- condenser objects carry no `stats`; replies are the direct children
CREATE OR REPLACE FUNCTION hivemind_endpoints.condenser_api_get_content(_params JSONB, _get_replies BOOLEAN, _content_additions BOOLEAN)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
DECLARE __p JSONB := hivemind_endpoints.stub_validate(_params, ARRAY['author', 'permlink', 'observer']);
BEGIN
  IF _content_additions IS NOT TRUE THEN
    PERFORM hivemind_postgrest_utilities.raise_parameter_validation_exception('condenser_api must pass _content_additions');
  END IF;
  IF _get_replies THEN
    RETURN COALESCE((SELECT jsonb_agg(post - 'stats' ORDER BY ord) FROM hivemind_endpoints.stub_posts
                     WHERE post->>'parent_author' = __p->>'author' AND post->>'parent_permlink' = __p->>'permlink'), '[]');
  END IF;
  RETURN hivemind_endpoints.stub_post(__p) - 'stats';
END $f$;
"""
HIVEMIND_ROLE = "lite_posts_hm_test"

# A lite_posts extension app (as lite_social is), installed as its own installer would: the
# grants to hivemind's role are the extension's.
LITE_EXT_SQL = f"""
CREATE SCHEMA IF NOT EXISTS lite_ext;
CREATE OR REPLACE FUNCTION lite_ext.intercept(_api TEXT, _method TEXT, _params JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $f$
BEGIN
  IF _api = 'lite' AND _method = 'get_frob' THEN
    RETURN '{{"frob": 42}}'::JSONB;
  END IF;
  IF _api = 'lite' AND _method = 'get_profile' AND _params->>'account' = 'did:lite:bob' THEN
    RETURN '{{"name": "bob by lite_ext"}}'::JSONB;
  END IF;
  RETURN NULL;
END $f$;
CREATE OR REPLACE FUNCTION lite_ext.info()
RETURNS JSONB LANGUAGE sql STABLE AS $f$
  SELECT '{{"methods": ["get_profile", "get_frob"], "apps": {{"frob": "lite_ext"}}, "version": "ext-1"}}'::JSONB
$f$;
GRANT USAGE ON SCHEMA lite_ext TO {HIVEMIND_ROLE};
GRANT EXECUTE ON FUNCTION lite_ext.intercept(TEXT, TEXT, JSONB), lite_ext.info() TO {HIVEMIND_ROLE};
"""


def install_hivemind_stub(url: str) -> None:
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-q", "-f", "-"],
                   input=HIVEMIND_STUB_SQL, text=True, check=True)


def set_stub_posts(session, rows: list[tuple[str, bool, dict]]) -> None:
    """Replace the canned hivemind posts: (get_discussion root, listed by ranked/account posts, post)."""
    session.execute(text("TRUNCATE hivemind_endpoints.stub_posts"))
    for ord_, (root, ranked, post) in enumerate(rows, start=1):
        session.execute(text("INSERT INTO hivemind_endpoints.stub_posts VALUES (:o, :r, :k, CAST(:p AS jsonb))"),
                        {"o": ord_, "r": root, "k": ranked, "p": json.dumps(post)})
    session.commit()


def stub_post(author: str, permlink: str, parent: str, body: str, gray: bool = False,
              replies: tuple[str, ...] = ()) -> dict:
    parent_author, parent_permlink = parent.split("/")
    return {"author": author, "permlink": permlink, "parent_author": parent_author,
            "parent_permlink": parent_permlink, "body": body, "url": f"/test/@{author}/{permlink}",
            "author_reputation": 50, "stats": {"gray": gray, "hide": False}, "replies": list(replies)}


def intercept(session, api: str, method: str, params) -> dict | list | None:
    res = session.execute(text("SELECT lite_posts.intercept(:a, :m, CAST(:p AS jsonb))::text"),
                          {"a": api, "m": method, "p": None if params is None else json.dumps(params)}).scalar()
    return None if res is None else json.loads(res)


def intercept_error(session, api: str, method: str, params) -> dict:
    """The JSON-RPC error object the intercept raises (hivemind's home returns it as `error`)."""
    with pytest.raises(DBAPIError) as err:
        intercept(session, api, method, params)
    session.rollback()   # the harness session autocommits; this only clears a failed transaction
    return json.loads(err.value.orig.diag.message_primary)


def stock(session, fn: str, params, *extra: bool):
    """What the stubbed hivemind endpoint itself returns."""
    args = "".join(f", {'true' if e else 'false'}" for e in extra)
    return json.loads(session.execute(
        text(f"SELECT hivemind_endpoints.{fn}(CAST(:p AS jsonb){args})::text"), {"p": json.dumps(params)}).scalar())


def unbounded_block_scans(session, query: str, params: dict) -> list[dict]:
    """The scans of HAF's block tables in the query's plan that carry no equality on `num`.

    A scan whose only condition on hafd.blocks is the context bound (`num <= ...`) or a range is
    fine on a testnet and the whole table on mainnet. The plan's shape shows it whatever the
    table size.
    """
    plan = session.execute(text(f"EXPLAIN (VERBOSE, FORMAT JSON) {query}"), params).scalar()
    plan = json.loads(plan) if isinstance(plan, str) else plan
    found, todo = [], [plan[0]["Plan"]]
    while todo:
        node = todo.pop()
        todo.extend(node.get("Plans", []))
        if node.get("Schema") == "hafd" and node.get("Relation Name") in ("blocks", "blocks_reversible"):
            conds = " ".join(node.get(k, "") for k in ("Index Cond", "Recheck Cond", "Filter"))
            if not re.search(r"\bnum = ", conds):
                found.append({k: node.get(k) for k in ("Node Type", "Relation Name", "Index Cond", "Filter")})
    return found


def header(lite: str, gate: str, url: str) -> str:
    return f"> Written by lite account **{lite}**, posted via **{gate}**. [View properly](https://hive.blog{url})\n\n"


# --------------------------------------------------------------------------- #
# test
# --------------------------------------------------------------------------- #
# phases 1-7 alone take most of the harness's default 600 s; the reputation phases drive all
# four loops block by block on top of that
@pytest.mark.timeout(1800)
def test_lite_posts_attestation(haf_node, record_property):
    if not REPUTATION_TRACKER_DIR:
        pytest.fail("REPUTATION_TRACKER_DIR must name a reputation_tracker checkout (installed before lite_posts)")
    init_node = tt.InitNode()
    apply_block_log_type_to_monolithic_workaround(init_node)
    init_node.run()
    connect_nodes(init_node, haf_node)
    haf_node.run(wait_for_live=True)
    session = haf_node.session
    install_apps(haf_node)

    wallet = tt.Wallet(attach_to=init_node)
    sign = signer(wallet)
    relay = "initminer"   # broadcasts the custom_jsons (pays RC)

    # --- L1 gate accounts (their posting keys must be framework-tracked) ---
    gate_owner = tt.Account("gate1", secret="owner")
    gate_post = tt.Account("gate1", secret="posting")
    gate2_post = tt.Account("gate2", secret="posting")
    gate3_post = tt.Account("gate3", secret="posting")   # phase 6: registers mid-batch
    wallet.api.create_account_with_keys("initminer", "gate1", "{}",
                                        gate_owner.public_key, gate_owner.public_key,
                                        gate_post.public_key, gate_owner.public_key)
    wallet.api.create_account_with_keys("initminer", "gate2", "{}",
                                        gate_owner.public_key, gate_owner.public_key,
                                        gate2_post.public_key, gate_owner.public_key)
    wallet.api.create_account_with_keys("initminer", "gate3", "{}",
                                        gate_owner.public_key, gate_owner.public_key,
                                        gate3_post.public_key, gate_owner.public_key)
    # freshly created accounts have 0 RC; the gates must author comment_operations, so
    # power them up (vesting -> RC available immediately; only governance voting is delayed).
    for g in ("gate1", "gate2", "gate3"):
        wallet.api.transfer_to_vesting("initminer", g, tt.Asset.Test(100))
    wallet.api.import_key(gate_post.private_key)   # gate posts comments + signs register_gate

    # --- lite-account keys ---
    alice_owner, alice_post = tt.Account("alice", secret="o"), tt.Account("alice", secret="p")
    bob_owner, bob_post = tt.Account("bob", secret="o"), tt.Account("bob", secret="p")
    for a in (alice_post, bob_post):
        wallet.api.import_key(a.private_key)

    def broadcast(app_id: str, tx: dict) -> None:
        op = CustomJsonOperation(required_auths=[], required_posting_auths=[relay],
                                 id_=app_id, json_=json.dumps(tx))
        wallet.send([op], broadcast=True, blocking=True)

    # ===================================================================== #
    # Phase 1: gate self-registration. A gate's comments are indexed only from the block
    # AFTER its registration (phase 6 shows that holds within one batch too).
    # ===================================================================== #
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate1")],
                            future_iso(init_node), [gate_post.public_key]))
    # wrong signer: gate1's key trying to register gate2 -> auth_failed
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate2")],
                            future_iso(init_node), [gate_post.public_key]))

    init_node.wait_number_of_blocks(3)
    h1 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(h1)
    drive_to_head(haf_node, h1)

    assert gate_registered(session, "gate1")
    assert not gate_registered(session, "gate2")   # wrong signer
    gate1_block = register_gate_blocks(session, "gate1")[0]
    assert gate_row(session, "gate1") == (gate1_block, None)   # today's op shape: no gateway_url
    assert receipt_counts(session, 0).get("auth_failed", 0) >= 1

    # ===================================================================== #
    # Phase 2: register lite accounts, post comments, index them.
    # ===================================================================== #
    exp = future_iso(init_node)
    for name, owner, post in (("alice", alice_owner, alice_post), ("bob", bob_owner, bob_post)):
        broadcast(LA, unsigned_tx(LA, [register_account_op(name, authority([owner.public_key]),
                                                           authority([post.public_key]))], exp))

    # The bridged comments are REPLIES to a base post (parent_author/permlink below):
    # Hive limits ROOT posts to one per 5 min per author (HIVE_MIN_ROOT_COMMENT_INTERVAL),
    # whereas replies only need HIVE_MIN_REPLY_INTERVAL (3s) apart. One root base post by
    # initminer is fine; the gate then replies to it several times, spaced past 3s.
    PARENT_A, PARENT_P, TITLE, BODY, TAGS = "initminer", "base", "t", "b", ["test"]
    wallet.api.post_comment("initminer", "base", "", "test", "base", "body", "{}")

    def marked_meta(attester: str) -> str:
        return json.dumps({LP: {"attester": attester, "alg": "lite-comment-v1"}, "tags": TAGS})

    def post_comment(author: str, permlink: str, meta: str, body: str = BODY) -> None:
        # cli_wallet (C++) path, so parent_author/etc. don't hit the strict Python schema.
        # The same permlink again is an edit (a new version of the comment).
        wallet.api.post_comment(author, permlink, PARENT_A, PARENT_P, TITLE, body, meta)
        init_node.wait_number_of_blocks(2)   # clear the per-author 3s reply interval

    post_comment("gate1", "p-happy", marked_meta("alice"))    # -> alice attests OK
    post_comment("gate1", "p-jump", marked_meta("alice"))     # -> bob attests (mismatch)
    post_comment("gate1", "p-hash", marked_meta("alice"))     # -> alice attests wrong hash
    post_comment("gate1", "p-double", marked_meta("alice"))   # -> alice attests twice
    post_comment("gate1", "p-badsig", marked_meta("alice"))   # -> alice attests, bob's key signs
    post_comment("gate1", "p-nomark", json.dumps({"tags": TAGS}))  # no marker -> not indexed
    # a marked comment from an UNregistered account (gate2) -> not indexed (registry filter)
    wallet.api.import_key(gate2_post.private_key)
    post_comment("gate2", "p-unreg", marked_meta("alice"))
    # gate1 re-registers with its gateway's URL after posting: only the URL changes, the
    # comments above stay indexed (and are attested in phase 3)
    GATE1_URL = "https://gate1.example/lite-gateway-api"
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate1", GATE1_URL)],
                            future_iso(init_node), [gate_post.public_key]))

    init_node.wait_number_of_blocks(3)
    h2 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(h2)
    drive_to_head(haf_node, h2)

    assert gate_row(session, "gate1") == (gate1_block, GATE1_URL)
    assert len(register_gate_blocks(session, "gate1")) == 2 and register_gate_blocks(session, "gate1")[1] > gate1_block

    # indexing: marked gate1 comments are indexed; the no-marker and unregistered-gate ones are not.
    for pl in ("p-happy", "p-jump", "p-hash", "p-double", "p-badsig"):
        assert bridge_indexed(session, "gate1", pl), pl
    assert not bridge_indexed(session, "gate1", "p-nomark")   # no disavowal marker
    assert not bridge_indexed(session, "gate2", "p-unreg")    # gate2 not registered
    # none attested yet
    assert attested_did(session, "gate1", "p-happy") is None

    # ===================================================================== #
    # Phase 3: attestations.
    # ===================================================================== #
    ch = content_hash(session, PARENT_A, PARENT_P, TITLE, BODY, TAGS)
    exp = future_iso(init_node)

    def attest(author: str, l1_author: str, permlink: str, ch_hex: str, key: str, nonce: str | None = None) -> None:
        broadcast(LP, signed_tx(session, sign, LP, [attest_op(author, l1_author, permlink, ch_hex)],
                                exp, [key], nonce=nonce))

    def retract(author: str, l1_author: str, permlink: str, key: str) -> None:
        broadcast(LP, signed_tx(session, sign, LP, [retract_op(author, l1_author, permlink)], exp, [key]))

    attest("alice", "gate1", "p-happy", ch, alice_post.public_key)              # applied
    attest("bob", "gate1", "p-jump", ch, bob_post.public_key)              # rejected: attester mismatch
    attest("alice", "gate1", "p-hash", "00" * 32, alice_post.public_key)       # rejected: content_hash mismatch
    attest("alice", "gate1", "p-double", ch, alice_post.public_key)             # applied
    # second attest of p-double: a nonce makes it a DISTINCT L2 tx (passes framework dedup);
    # attesting the current version again is applied (attestation is per version).
    attest("alice", "gate1", "p-double", ch, alice_post.public_key, nonce="retry")  # applied
    attest("alice", "gate1", "p-nomark", ch, alice_post.public_key)            # rejected: not a bridge comment
    attest("alice", "gate2", "p-unreg", ch, alice_post.public_key)             # rejected: gate2 not indexed
    attest("alice", "gate1", "p-badsig", ch, bob_post.public_key)              # auth_failed: not alice's key

    init_node.wait_number_of_blocks(3)
    h3 = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(h3)
    drive_to_head(haf_node, h3)

    # --- the happy path is attested, under the DID; the double is attested once ---
    assert attested_did(session, "gate1", "p-happy") == "did:lite:alice"
    assert attested_did(session, "gate1", "p-double") == "did:lite:alice"
    # --- everything else stayed unattested ---
    assert attested_did(session, "gate1", "p-jump") is None      # attester mismatch
    assert attested_did(session, "gate1", "p-hash") is None      # content mismatch
    assert attested_did(session, "gate1", "p-badsig") is None    # wrong signer

    # receipts for phase 3: 3 applied (p-happy, p-double x2); p-badsig fails authority; the rest rejected.
    c = receipt_counts(session, h2)
    assert c.get("applied", 0) == 3, c
    assert c.get("rejected", 0) == 4, c   # jump, hash, nomark, unreg
    assert c.get("auth_failed", 0) == 1, c   # badsig

    # ===================================================================== #
    # Phase 4: the hivemind serving seam (lite_posts.intercept) over the REAL attested row
    # (gate1/p-happy -> alice; gate1/p-jump indexed, never attested), with a STUBBED
    # hivemind so we don't need a synced one in this harness.
    # ===================================================================== #
    url = haf_node.database_url
    install_hivemind_stub(url)
    happy = stub_post("gate1", "p-happy", "initminer/base", "orig body", gray=True,
                      replies=("realuser/re-1", "gate1/p-jump"))
    re1 = stub_post("realuser", "re-1", "gate1/p-happy", "nice")
    jump = stub_post("gate1", "p-jump", "gate1/p-happy", "unattested", gray=True)
    plain = stub_post("realuser", "plain", "initminer/base", "plain")
    set_stub_posts(session, [("gate1/p-happy", True, happy), ("gate1/p-happy", True, re1),
                             ("gate1/p-happy", True, jump), ("realuser/plain", False, plain)])
    happy_header = header("alice", "gate1", happy["url"])

    # installer: --hivemind-role grants the seam and turns it on for the database
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-c", f"CREATE ROLE {HIVEMIND_ROLE} NOLOGIN"], check=True)
    subprocess.run([str(REPO_ROOT / "scripts" / "install_app.sh"), f"--postgres-url={url}",
                    f"--app-id={LP}", f"--hivemind-role={HIVEMIND_ROLE}"], check=True)
    fresh = subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=on", "-qtA", "-c", f"""
         SELECT current_setting('hivemind.lite_intercept', true);
         SELECT setconfig::text FROM pg_db_role_setting
           WHERE setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database()) AND setrole = 0;
         SET ROLE {HIVEMIND_ROLE};
         SELECT lite_posts.intercept('lite', 'get_post', '{{"author": "did:lite:alice", "permlink": "p-happy"}}')->>'author';
         SELECT lite_posts.intercept('lite', 'get_info', '{{}}')->'apps'->>'posts';"""],
        capture_output=True, text=True, check=True).stdout.splitlines()
    assert fresh[0] == "on", fresh
    assert "hivemind.lite_intercept=on" in fresh[1], fresh
    assert fresh[-2:] == ["did:lite:alice", LP], fresh   # the granted role can serve, as hivemind would

    # not ours -> NULL, hivemind runs its stock path
    assert intercept(session, "bridge", "get_profile", {}) is None
    assert intercept(session, "hive", "db_head_state", None) is None

    # compat (bridge.*, condenser_api.*): header on the attested current post, nothing else changes
    thread = {"author": "gate1", "permlink": "p-happy"}
    compat = intercept(session, "bridge", "get_discussion", thread)
    raw = stock(session, "bridge_api_get_discussion", thread)
    assert compat.keys() == raw.keys() == {"gate1/p-happy", "realuser/re-1", "gate1/p-jump"}, compat
    assert compat["gate1/p-happy"] == {**raw["gate1/p-happy"], "body": happy_header + "orig body"}, compat
    assert compat["realuser/re-1"] == raw["realuser/re-1"] and compat["gate1/p-jump"] == raw["gate1/p-jump"]
    assert intercept(session, "bridge", "get_post", thread) == {**happy, "body": happy_header + "orig body"}
    ranked = intercept(session, "bridge", "get_ranked_posts", {"sort": "created"})
    assert ranked == [{**happy, "body": happy_header + "orig body"}, re1, jump], ranked
    by_account = intercept(session, "bridge", "get_account_posts", {"sort": "posts", "account": "gate1"})
    assert by_account == [{**happy, "body": happy_header + "orig body"}, jump], by_account
    condenser = {k: v for k, v in happy.items() if k != "stats"}
    assert intercept(session, "condenser_api", "get_content", thread) == {**condenser, "body": happy_header + "orig body"}
    base = {"author": "initminer", "permlink": "base"}
    replies = intercept(session, "condenser_api", "get_content_replies", base)
    assert replies == [{**condenser, "body": happy_header + "orig body"},
                       {k: v for k, v in plain.items() if k != "stats"}], replies
    # no attested post in the result -> hivemind's own JSONB, unchanged
    for api, method, fn, params, extra in (
            ("bridge", "get_discussion", "bridge_api_get_discussion", {"author": "realuser", "permlink": "plain"}, ()),
            ("bridge", "get_post", "bridge_api_get_post", {"author": "gate1", "permlink": "p-jump"}, ()),
            ("condenser_api", "get_content_replies", "condenser_api_get_content", thread, (True, True))):
        assert session.execute(text(
            f"SELECT lite_posts.intercept(:a, :m, CAST(:p AS jsonb))::text"
            f" = hivemind_endpoints.{fn}(CAST(:p AS jsonb){''.join(', true' for _ in extra)})::text"),
            {"a": api, "m": method, "p": json.dumps(params)}).scalar() is True, (api, method)

    # native (lite.*): DIDs in author positions, reputation 25, not grayed, same shape otherwise
    native = intercept(session, "lite", "get_discussion", thread)
    assert native.keys() == {"did:lite:alice/p-happy", "realuser/re-1", "gate1/p-jump"}, native
    assert native["did:lite:alice/p-happy"] == {**happy, "author": "did:lite:alice", "author_reputation": 25,
                                                "stats": {"gray": False, "hide": False}}, native
    assert native["realuser/re-1"] == {**re1, "parent_author": "did:lite:alice"}, native
    assert native["gate1/p-jump"] == {**jump, "parent_author": "did:lite:alice"}, native   # still grayed: not attested
    lite_happy = native["did:lite:alice/p-happy"]
    assert intercept(session, "lite", "get_ranked_posts", {"sort": "created"}) == \
        [lite_happy, native["realuser/re-1"], native["gate1/p-jump"]]
    assert intercept(session, "lite", "get_account_posts", {"sort": "posts", "account": "gate1"}) == \
        [lite_happy, native["gate1/p-jump"]]
    assert intercept(session, "lite", "get_post", thread) == lite_happy
    # a reply naming an attested post is rewritten too
    set_stub_posts(session, [("gate1/p-jump", True, {**jump, "replies": ["gate1/p-happy"]}),
                             ("gate1/p-jump", True, happy)])
    rekeyed = intercept(session, "lite", "get_discussion", {"author": "gate1", "permlink": "p-jump"})
    assert rekeyed["gate1/p-jump"]["replies"] == ["did:lite:alice/p-happy"], rekeyed
    set_stub_posts(session, [("gate1/p-happy", True, happy), ("gate1/p-happy", True, re1),
                             ("gate1/p-happy", True, jump), ("realuser/plain", False, plain)])

    # DIDs on the way in (named parameters): author / start_author resolve to the gate's post
    did_thread = {"author": "did:lite:alice", "permlink": "p-happy"}
    assert intercept(session, "lite", "get_discussion", did_thread) == native
    assert intercept(session, "bridge", "get_post", did_thread) == {**happy, "body": happy_header + "orig body"}
    assert intercept(session, "condenser_api", "get_content", did_thread)["author"] == "gate1"
    after_happy = {"start_author": "did:lite:alice", "start_permlink": "p-happy"}
    # the page after the lite post: its parent is not in the result, so it stays the gate
    assert intercept(session, "lite", "get_ranked_posts", {"sort": "created", **after_happy}) == [re1, jump]
    assert intercept(session, "bridge", "get_account_posts",
                     {"sort": "posts", "account": "gate1", **after_happy}) == [jump]
    # an observer DID is no observer (the stub, like hivemind, rejects a DID as an account)
    assert intercept(session, "lite", "get_post", {**thread, "observer": "did:lite:bob"}) == lite_happy
    assert intercept_error(session, "lite", "get_post", {"author": "did:lite:alice", "permlink": "p-jump"}) == \
        {"code": -32602, "message": "Assert Exception:lite post not found: did:lite:alice/p-jump"}
    assert intercept_error(session, "bridge", "get_ranked_posts",
                           {"sort": "created", "start_author": "did:lite:bob", "start_permlink": "p-happy"}) == \
        {"code": -32602, "message": "Assert Exception:lite post not found: did:lite:bob/p-happy"}
    # a lite account's posts are lite.* only (see the end of phase 5); other DIDs have none
    for api, account in (("bridge", "did:lite:alice"), ("lite", "did:hive:alice")):
        assert intercept_error(session, api, "get_account_posts", {"sort": "posts", "account": account}) == \
            {"code": -32602, "message": "Assert Exception:lite account blogs are not served yet"}, (api, account)
    # the positional form reaches hivemind untouched
    assert intercept_error(session, "bridge", "get_post", ["did:lite:alice", "p-happy"])["message"] == \
        "Assert Exception:invalid account char"

    # `created` and a grayed gate. hivemind's created selection drops every post of a grayed
    # author outside communities, so without the seam a gate whose reputation falls would
    # take all the lite posts it relayed with it. The seam puts back the gate's current
    # attested posts (gate1/p-double, gate1/p-happy) in hivemind's order, within the scope,
    # cursor and limit; the gate's own unattested post (gate1/p-jump) stays out.
    comm = "hive-123456"

    def created_post(author: str, permlink: str, tags: list[str], community: str | None = None) -> dict:
        post = {**stub_post(author, permlink, "/test", f"body of {permlink}"), "json_metadata": {"tags": tags}}
        return post if community is None else {**post, "community": community}

    def grayed(post: dict) -> dict:   # hivemind's object for a grayed author (reputation below 1)
        return {**post, "author_reputation": 0, "blacklists": ["reputation-0"],
                "stats": {"gray": True, "hide": False, "muted_reasons": [3]}}

    r_new = created_post("realuser", "c-new", ["test"], comm)
    g_double = grayed(created_post("gate1", "p-double", ["test"], comm))
    g_jump = grayed(created_post("gate1", "p-jump", ["test"], comm))
    r_mid = created_post("realuser", "c-mid", ["test"])
    g_happy = grayed(created_post("gate1", "p-happy", ["other"]))
    r_old = created_post("realuser", "c-old", ["test"])
    set_stub_posts(session, [(f"{p['author']}/{p['permlink']}", True, p)
                             for p in (r_new, g_double, g_jump, r_mid, g_happy, r_old)])

    def as_compat(post: dict) -> dict:
        return {**post, "body": header("alice", "gate1", post["url"]) + post["body"]}

    def as_native(post: dict) -> dict:   # no reputation verdict on a lite author
        return {**post, "author": "did:lite:alice", "author_reputation": 25, "blacklists": [],
                "stats": {"gray": False, "hide": False}}

    created = {"sort": "created"}
    # no grayed gate: hivemind's selection as is, and the bench line for that path
    assert intercept(session, "bridge", "get_ranked_posts", created) == \
        [r_new, as_compat(g_double), g_jump, r_mid, as_compat(g_happy), r_old]

    def ms_per_call(sql: str, n: int = 200) -> float:
        t0 = time.perf_counter()
        for _ in range(n):
            session.execute(text(sql), {"p": json.dumps(created)}).scalar()
        return (time.perf_counter() - t0) * 1000 / n

    seam_ms = ms_per_call("SELECT lite_posts.intercept('bridge', 'get_ranked_posts', CAST(:p AS jsonb))::text")
    stock_ms = ms_per_call("SELECT hivemind_endpoints.bridge_api_get_ranked_posts(CAST(:p AS jsonb))::text")
    bench = f"seam {seam_ms:.3f} ms/call, stock {stock_ms:.3f} ms/call"
    tt.logger.info(f"bench bridge.get_ranked_posts sort=created, no grayed gate: {bench}")
    record_property("bench_created_no_grayed_gate", bench)   # e2e.xml

    session.execute(text("INSERT INTO hivemind_endpoints.stub_grayed VALUES ('gate1')"))
    session.commit()
    assert stock(session, "bridge_api_get_ranked_posts", created) == [r_new, r_mid, r_old]
    assert intercept(session, "bridge", "get_ranked_posts", created) == \
        [r_new, as_compat(g_double), r_mid, as_compat(g_happy), r_old]
    assert intercept(session, "lite", "get_ranked_posts", created) == \
        [r_new, as_native(g_double), r_mid, as_native(g_happy), r_old]
    # limit and cursor (a DID cursor too); the positional form gets the same
    assert intercept(session, "lite", "get_ranked_posts", {**created, "limit": 2}) == [r_new, as_native(g_double)]
    assert intercept(session, "lite", "get_ranked_posts", ["created", "", "", 2]) == [r_new, as_native(g_double)]
    assert intercept(session, "lite", "get_ranked_posts",
                     {**created, "limit": 2, "start_author": "did:lite:alice", "start_permlink": "p-double"}) == \
        [r_mid, as_native(g_happy)]
    assert intercept(session, "bridge", "get_ranked_posts",
                     {**created, "limit": 2, "start_author": "realuser", "start_permlink": "c-mid"}) == \
        [as_compat(g_happy), r_old]
    # tag scope
    assert stock(session, "bridge_api_get_ranked_posts", {**created, "tag": "test"}) == [r_new, r_mid, r_old]
    assert intercept(session, "bridge", "get_ranked_posts", {**created, "tag": "test"}) == \
        [r_new, as_compat(g_double), r_mid, r_old]
    assert intercept(session, "lite", "get_ranked_posts", {**created, "tag": "other"}) == [as_native(g_happy)]
    # community scope: hivemind keeps grayed authors there; nothing is added twice, and the
    # gate's own post keeps its reputation mute where an attested one loses it
    in_comm = {**created, "tag": comm}
    assert stock(session, "bridge_api_get_ranked_posts", in_comm) == [r_new, g_double, g_jump]
    assert intercept(session, "bridge", "get_ranked_posts", in_comm) == [r_new, as_compat(g_double), g_jump]
    assert intercept(session, "lite", "get_ranked_posts", in_comm) == [r_new, as_native(g_double), g_jump]
    assert intercept(session, "lite", "get_post", {"author": "gate1", "permlink": "p-jump"})["stats"] == \
        {"gray": True, "hide": False, "muted_reasons": [3]}
    assert intercept(session, "lite", "get_post", {"author": "gate1", "permlink": "p-double"}) == as_native(g_double)
    # another mute reason stays, and keeps the post gray
    muted = {**g_double, "stats": {**g_double["stats"], "muted_reasons": [0, 3]}}
    set_stub_posts(session, [("gate1/p-double", True, muted)])
    assert intercept(session, "lite", "get_post", {"author": "gate1", "permlink": "p-double"})["stats"] == \
        {"gray": True, "hide": False, "muted_reasons": [0]}

    # The vote-free _v2 forms (lite.* and bridge.*): hivemind's endpoint in votes mode 1, so
    # no active_votes, the observer's vote and, on request, the top votes; the put-back and
    # the rendering come out in the same shape, while the full forms keep active_votes.
    votes = [{"voter": "realuser", "rshares": 500, "percent": 5000},
             {"voter": "v-small", "rshares": 10, "percent": 100},
             {"voter": "v-down", "rshares": -900, "percent": -10000},
             {"voter": "initminer", "rshares": 300, "percent": 3000}]

    def with_votes(post: dict[str, Any]) -> dict[str, Any]:
        return {**post, "active_votes": votes, "stats": {**post["stats"], "total_votes": len(votes)}}

    def vote_free(post: dict[str, Any], observer_vote: dict[str, int] | None = None,
                  top: list[dict[str, Any]] | None = None) -> dict[str, Any]:
        out = {**{k: v for k, v in post.items() if k != "active_votes"}, "observer_vote": observer_vote}
        return out if top is None else {**out, "top_votes": top}

    set_stub_posts(session, [(f"{p['author']}/{p['permlink']}", True, with_votes(p))
                             for p in (r_new, g_double, g_jump, r_mid, g_happy, r_old)])
    mine = {"rshares": 500, "percent": 5000}
    top3 = [{"voter": "v-down", "rshares": -900, "percent": -10000}, {"voter": "realuser", "rshares": 500, "percent": 5000},
            {"voter": "initminer", "rshares": 300, "percent": 3000}]
    watched = {**created, "observer": "realuser"}
    full = intercept(session, "lite", "get_ranked_posts", watched)
    assert full == [with_votes(p) for p in (r_new, as_native(g_double), r_mid, as_native(g_happy), r_old)], full
    lite_v2 = intercept(session, "lite", "get_ranked_posts_v2", watched)
    assert lite_v2 == [vote_free(p, mine) for p in full], lite_v2   # the put-back lite posts included
    assert all("active_votes" not in p and p["stats"]["total_votes"] == len(votes) for p in lite_v2), lite_v2
    assert intercept(session, "lite", "get_ranked_posts_v2", {**created, "observer": "gate1", "top_votes": 3}) == \
        [vote_free(p, None, top3) for p in full]
    # positional: top_votes sits before truncate_body, as in hivemind's _v2 argument list
    assert intercept(session, "lite", "get_ranked_posts_v2", ["created", "", "", 2, "", "realuser", [], 3]) == \
        [vote_free(p, mine, top3) for p in full[:2]]
    compat_full = intercept(session, "bridge", "get_ranked_posts", watched)
    assert compat_full == [with_votes(p) for p in (r_new, as_compat(g_double), r_mid, as_compat(g_happy), r_old)]
    assert intercept(session, "bridge", "get_ranked_posts_v2", watched) == [vote_free(p, mine) for p in compat_full]
    double = {"author": "gate1", "permlink": "p-double", "observer": "realuser"}
    assert intercept(session, "lite", "get_post_v2", {**double, "author": "did:lite:alice", "top_votes": 1}) == \
        vote_free(with_votes(as_native(g_double)), mine, top3[:1])
    assert intercept(session, "bridge", "get_post_v2", double) == vote_free(with_votes(as_compat(g_double)), mine)
    assert intercept(session, "lite", "get_discussion_v2", double) == \
        {"did:lite:alice/p-double": vote_free(with_votes(as_native(g_double)), mine)}
    assert intercept(session, "lite", "get_account_posts_v2", {"sort": "posts", "account": "gate1"}) == \
        [vote_free(with_votes(as_native(g_double))), vote_free(with_votes(g_jump)), vote_free(with_votes(as_native(g_happy)))]
    # top_votes: 0..10 on the _v2 forms only
    for bad in (11, -1):
        assert intercept_error(session, "lite", "get_ranked_posts_v2", {**created, "top_votes": bad})["message"] == \
            f"Assert Exception:top_votes = {bad} outside valid range [0:10]", bad
    assert intercept_error(session, "lite", "get_ranked_posts", {**created, "top_votes": 3})["message"] == \
        "Assert Exception:got an unexpected keyword argument 'top_votes'"
    # no attested post in the result -> hivemind's own _v2 JSONB, unchanged
    assert session.execute(text(
        "SELECT lite_posts.intercept('bridge', 'get_post_v2', CAST(:p AS jsonb))::text"
        " = hivemind_endpoints.bridge_api_get_post(CAST(:p AS jsonb), 1::SMALLINT)::text"),
        {"p": json.dumps({"author": "realuser", "permlink": "c-new", "observer": "realuser"})}).scalar() is True
    session.execute(text("DELETE FROM hivemind_endpoints.stub_grayed"))
    session.commit()

    # lite.get_info: the capability probe; any other lite.* method is hivemind's unknown method
    info = intercept(session, "lite", "get_info", {})
    assert isinstance(info, dict), info
    assert info.keys() == {"version", "modes", "render_base", "apps", "methods"}, info
    assert re.fullmatch(r"[0-9a-f]{7,8}", info["version"]), info
    assert info["modes"] == ["compat", "native"] and info["render_base"] == "https://hive.blog", info
    assert info["apps"] == {"posts": LP}, info
    lite_methods = ["get_discussion", "get_post", "get_ranked_posts", "get_account_posts", "get_profile",
                    "get_discussion_v2", "get_post_v2", "get_ranked_posts_v2", "get_account_posts_v2"]
    assert info["methods"] == lite_methods, info
    # every method the node lists is documented in the OpenAPI spec
    spec_paths = json.loads((REPO_ROOT / "openapi" / "lite-api.json").read_text())["paths"]
    assert isinstance(info, dict), info
    assert {f"/lite/{m}" for m in info["methods"]} <= spec_paths.keys(), info
    assert intercept_error(session, "lite", "get_info", {"x": 1})["message"] == \
        "Assert Exception:got an unexpected keyword argument 'x'"
    assert intercept_error(session, "lite", "no_such_method", {}) == \
        {"code": -32602, "message": "Assert Exception:unknown method: lite.no_such_method"}

    # ===================================================================== #
    # Phase 5: per-version attestation, block by block. Every later comment_operation the
    # gate sends for an indexed permlink is a new version: the attestation stops being
    # current until alice attests that version.
    # ===================================================================== #
    BODY2 = "b2"
    ch2 = content_hash(session, PARENT_A, PARENT_P, TITLE, BODY2, TAGS)
    assert ch2 != ch

    def drive() -> int:
        init_node.wait_number_of_blocks(3)
        h = init_node.get_last_block_number()
        haf_node.wait_for_block_with_number(h)
        drive_to_head(haf_node, h)
        return h

    def delete_comment(author: str, permlink: str) -> None:
        wallet.send([DeleteCommentOperation(author=author, permlink=permlink)], broadcast=True, blocking=True)

    # 5a: the new comments, then alice attests the version-1 hash (same content as phase 2)
    for pl in ("p-edit", "p-stale", "p-unmark", "p-retract", "p-retract2", "p-delete"):
        post_comment("gate1", pl, marked_meta("alice"))
    h5a = drive()
    exp = future_iso(init_node)
    for pl in ("p-edit", "p-stale", "p-unmark", "p-delete"):
        attest("alice", "gate1", pl, ch, alice_post.public_key)
    happy_block = attested_row(session, "gate1", "p-happy")["attested_block"]
    attest("alice", "gate1", "p-happy", ch, alice_post.public_key, nonce="again")   # reattest-current
    h5b = drive()

    for pl in ("p-edit", "p-stale", "p-unmark", "p-delete", "p-happy"):
        assert attested_row(session, "gate1", pl)["is_current"] is True, pl
    happy = bridge_row(session, "gate1", "p-happy")
    assert happy["attested_block"] > happy_block, (happy, happy_block)
    assert happy["current_hash"] == happy["attested_hash"] == ch, happy
    edit_block = attested_row(session, "gate1", "p-edit")["attested_block"]
    c = receipt_counts(session, h5a)
    assert c == {"applied": 5}, c

    # 5b: gate edits (marker kept / dropped), deletes, and retract_posts
    post_comment("gate1", "p-edit", marked_meta("alice"), body=BODY2)
    post_comment("gate1", "p-stale", marked_meta("alice"), body=BODY2)
    post_comment("gate1", "p-unmark", json.dumps({"tags": TAGS}), body=BODY2)
    delete_comment("gate1", "p-delete")
    retract("alice", "gate1", "p-retract", alice_post.public_key)     # applied
    retract("bob", "gate1", "p-retract2", bob_post.public_key)        # rejected: alice is the attester
    retract("alice", "gate1", "p-nosuch", alice_post.public_key)      # rejected: unknown post
    retract("alice", "gate1", "p-retract2", bob_post.public_key)      # auth_failed: not alice's key
    h5c = drive()

    for pl in ("p-edit", "p-stale", "p-unmark"):
        row = attested_row(session, "gate1", pl)
        assert row["lite_author_did"] == "did:lite:alice" and row["is_current"] is False, (pl, row)
        assert bridge_row(session, "gate1", pl)["current_hash"] == ch2, pl
    deleted = attested_row(session, "gate1", "p-delete")
    assert deleted["deleted_block"] is not None and deleted["is_current"] is True, deleted
    assert bridge_row(session, "gate1", "p-retract")["retracted_block"] is not None
    assert bridge_row(session, "gate1", "p-retract2")["retracted_block"] is None
    assert not bridge_indexed(session, "gate1", "p-nosuch")
    c = receipt_counts(session, h5b)
    assert c == {"applied": 1, "rejected": 2, "auth_failed": 1}, c
    errors = receipt_errors(session, h5b)
    assert any("attester mismatch" in e for e in errors) and any("no disavowed" in e for e in errors), errors

    # 5c: re-attest the edits (the stale hash fails), and the gate re-posts the deleted permlink
    #     and two more lite posts for the account reads below: alice's p-reply3, bob's p-bob
    post_comment("gate1", "p-reply3", marked_meta("alice"))
    post_comment("gate1", "p-bob", marked_meta("bob"))
    attest("alice", "gate1", "p-edit", ch2, alice_post.public_key)                  # applied
    attest("alice", "gate1", "p-stale", ch, alice_post.public_key, nonce="stale")   # rejected: old version
    attest("alice", "gate1", "p-unmark", ch2, alice_post.public_key)                # applied
    attest("alice", "gate1", "p-reply3", ch, alice_post.public_key)                 # applied
    attest("bob", "gate1", "p-bob", ch, bob_post.public_key)                        # applied
    post_comment("gate1", "p-delete", marked_meta("alice"), body=BODY2)
    h5 = drive()

    edited = attested_row(session, "gate1", "p-edit")
    assert edited["is_current"] is True and edited["attested_block"] > edit_block, (edited, edit_block)
    assert attested_row(session, "gate1", "p-stale")["is_current"] is False
    assert attested_row(session, "gate1", "p-unmark")["is_current"] is True
    reposted = attested_row(session, "gate1", "p-delete")
    assert reposted["deleted_block"] is None and reposted["is_current"] is False, reposted
    c = receipt_counts(session, h5c)
    assert c == {"applied": 4, "rejected": 1}, c
    errors = receipt_errors(session, h5c)
    assert len(errors) == 1 and "content_hash mismatch" in errors[0], errors

    # the seam renders a non-current version as stock hivemind output in both modes, a
    # current one as alice's
    stale = stub_post("gate1", "p-stale", "initminer/base", BODY2, gray=True)
    edit = stub_post("gate1", "p-edit", "gate1/p-stale", BODY2, gray=True)
    set_stub_posts(session, [("gate1/p-stale", True, stale), ("gate1/p-stale", True, edit)])
    stale_thread = {"author": "gate1", "permlink": "p-stale"}
    native = intercept(session, "lite", "get_discussion", stale_thread)
    assert native["gate1/p-stale"] == stale, native
    assert native["did:lite:alice/p-edit"]["author"] == "did:lite:alice", native
    assert native["did:lite:alice/p-edit"]["parent_author"] == "gate1", native   # parent not current
    compat = intercept(session, "bridge", "get_discussion", stale_thread)
    assert compat["gate1/p-stale"] == stale, compat
    assert compat["gate1/p-edit"]["body"] == header("alice", "gate1", edit["url"]) + BODY2, compat
    assert intercept(session, "condenser_api", "get_content", stale_thread) == \
        {k: v for k, v in stale.items() if k != "stats"}
    # the stale version is no target for a DID input either
    assert intercept_error(session, "lite", "get_post", {"author": "did:lite:alice", "permlink": "p-stale"})["message"] == \
        "Assert Exception:lite post not found: did:lite:alice/p-stale"

    # lite account reads. alice's current attested posts are gate1's p-happy, p-double, p-edit
    # (edited, then re-attested), p-unmark and p-reply3; bob's is gate1's p-bob. Where they sit
    # comes from hivemind (the stub; newest first): p-edit and p-happy are roots, p-double
    # replies to alice's own p-happy, p-unmark to bob's p-bob, p-reply3 to a plain L1 post;
    # p-stale (no longer current) is a root that stays out.
    r_plain = stub_post("realuser", "plain", "/test", "plain")
    re_a = stub_post("realuser", "re-a", "gate1/p-edit", "re a")
    l_reply3 = stub_post("gate1", "p-reply3", "realuser/plain", BODY)
    l_unmark = stub_post("gate1", "p-unmark", "gate1/p-bob", BODY2)
    l_bob = stub_post("gate1", "p-bob", "gate1/p-happy", BODY)
    l_double = stub_post("gate1", "p-double", "gate1/p-happy", BODY)
    l_stale = stub_post("gate1", "p-stale", "/test", BODY2, gray=True)
    l_edit = stub_post("gate1", "p-edit", "/test", BODY2, gray=True)
    l_happy = stub_post("gate1", "p-happy", "/test", BODY)
    set_stub_posts(session, [(f"{p['author']}/{p['permlink']}", True, p)
                             for p in (re_a, l_reply3, l_unmark, l_bob, l_double, l_stale, l_edit, r_plain, l_happy)])

    def lite(post: dict, did: str = "did:lite:alice", parent: str | None = None) -> dict:
        out = {**post, "author": did, "author_reputation": 25, "stats": {"gray": False, "hide": False}}
        return out if parent is None else {**out, "parent_author": parent}

    alice = {"account": "did:lite:alice"}
    by_sort = {
        "posts": [lite(l_edit), lite(l_happy)],
        "comments": [lite(l_reply3), lite(l_unmark, parent="did:lite:bob"), lite(l_double, parent="did:lite:alice")],
        "replies": [{**re_a, "parent_author": "did:lite:alice"},
                    lite(l_bob, did="did:lite:bob", parent="did:lite:alice"), lite(l_double, parent="did:lite:alice")],
    }
    for sort, want in by_sort.items():
        assert intercept(session, "lite", "get_account_posts", {"sort": sort, **alice}) == want, sort
        first = intercept(session, "lite", "get_account_posts", {"sort": sort, **alice, "limit": 2})
        assert first == want[:2], (sort, first)
        cursor = {"start_author": first[-1]["author"], "start_permlink": first[-1]["permlink"]}
        second = intercept(session, "lite", "get_account_posts", {"sort": sort, **alice, "limit": 2, **cursor})
        assert first + second == want, (sort, second)
    # an observer DID is no observer; truncate_body as hivemind applies it
    assert intercept(session, "lite", "get_account_posts", {"sort": "posts", **alice, "observer": "did:lite:bob"}) == \
        by_sort["posts"]
    assert [p["body"] for p in intercept(session, "lite", "get_account_posts",
                                         {"sort": "posts", **alice, "truncate_body": 1})] == ["b", "b"]
    for sort in ("blog", "feed"):
        assert intercept_error(session, "lite", "get_account_posts", {"sort": sort, **alice})["message"] == \
            "Assert Exception:lite account blogs/feeds need lite social", sort
    assert intercept_error(session, "lite", "get_account_posts", {"sort": "posts", "account": "did:lite:nobody"}) == \
        {"code": -32602, "message": "Assert Exception:Account did:lite:nobody does not exist"}
    assert intercept_error(session, "lite", "get_account_posts", {"sort": "posts", **alice, "limit": 0})["message"] == \
        "Assert Exception:limit = 0 outside valid range [1:20]"
    # an L1 account (a gate too) is hivemind's listing, rendered as before
    assert intercept(session, "lite", "get_account_posts", {"sort": "posts", "account": "realuser"}) == [re_a, r_plain]
    # the vote-free form: every row fetched vote-free, top_votes validated as hivemind does
    assert intercept(session, "lite", "get_account_posts_v2",
                     {"sort": "posts", **alice, "observer": "realuser", "top_votes": 2}) == \
        [vote_free(p, None, []) for p in by_sort["posts"]]
    assert intercept(session, "lite", "get_account_posts_v2", {"sort": "replies", **alice}) == \
        [vote_free(p) for p in by_sort["replies"]]
    assert intercept_error(session, "lite", "get_account_posts_v2", {"sort": "posts", **alice, "top_votes": 11})["message"] == \
        "Assert Exception:top_votes = 11 outside valid range [0:10]"
    assert intercept_error(session, "lite", "get_account_posts", {"sort": "posts", **alice, "top_votes": 2})["message"] == \
        "Assert Exception:got an unexpected keyword argument 'top_votes'"

    def block_time(block: int) -> str:
        return session.execute(text("SELECT to_char(created_at, 'YYYY-MM-DD\"T\"HH24:MI:SS')"
                                    f" FROM {LA_SCHEMA}.blocks_view WHERE num = :b"), {"b": block}).scalar()

    def registered(name: str) -> int:
        return session.execute(text(f"SELECT created_block FROM {LA_SCHEMA}.lite_accounts WHERE name = :n"),
                               {"n": name}).scalar()

    last_attest = session.execute(text(
        "SELECT max(attested_block) FROM lite_posts.attested_posts WHERE lite_author = 'alice' AND is_current")).scalar()
    profile = intercept(session, "lite", "get_profile", alice)
    assert isinstance(profile["id"], int) and profile["id"] < 0, profile
    assert profile == {"id": profile["id"], "name": "did:lite:alice", "created": block_time(registered("alice")),
                       "active": block_time(last_attest), "post_count": 5, "reputation": 25, "blacklists": [],
                       "stats": {"rank": 0, "following": 0, "followers": 0, "rewards": {}},
                       "metadata": {"profile": {"name": "alice", "about": "Lite account (via gate1)"}}}, profile
    assert intercept(session, "lite", "get_profile", {**alice, "observer": "did:lite:bob"}) == profile
    bob = intercept(session, "lite", "get_profile", {"account": "did:lite:bob"})
    assert bob["id"] < 0 and bob["id"] != profile["id"] and bob["post_count"] == 1, bob
    assert intercept_error(session, "lite", "get_profile", {"account": "did:lite:nobody"}) == \
        {"code": -32602, "message": 'Assert Exception:[{"did:lite:nobody": "account does not exist"}]'}
    assert intercept_error(session, "lite", "get_profile", {**alice, "x": 1})["message"] == \
        "Assert Exception:got an unexpected keyword argument 'x'"
    # a gate is hivemind's profile flagged as a gateway, with its gateway's URL; any other L1
    # account is hivemind's own
    assert intercept(session, "lite", "get_profile", {"account": "gate1"}) == \
        {**stock(session, "bridge_api_get_profile", {"account": "gate1"}),
         "lite": {"gateway": True, "gateway_url": GATE1_URL, "pools": []}}
    assert intercept(session, "lite", "get_profile", {"account": "realuser"}) == \
        stock(session, "bridge_api_get_profile", {"account": "realuser"})
    assert intercept(session, "bridge", "get_profile", {"account": "gate1"}) is None
    # the profile and the account check of lite.get_account_posts read the block tables by
    # point lookups only (on mainnet anything else walks all of hafd.blocks past the timeout)
    for query, params in (
        ("SELECT * FROM lite_posts.lite_profiles WHERE name = :n AND did = :d", {"n": "alice", "d": "did:lite:alice"}),
        ("SELECT EXISTS (SELECT 1 FROM lite_posts.lite_profiles lp WHERE lp.name = :n)", {"n": "alice"}),
    ):
        assert unbounded_block_scans(session, query, params) == [], query
    unbounded = unbounded_block_scans(session, f"SELECT max(b.created_at) FROM {LA_SCHEMA}.blocks_view b"
                                      " WHERE b.num >= :b", {"b": registered("alice")})
    assert any(u["Relation Name"] == "blocks" for u in unbounded), unbounded   # the guard sees a walk

    # An extension app serving through the seam (as lite_social does): it adds lite.get_frob,
    # pre-empts lite.get_profile for bob only, and survives a lite_posts reinstall.
    subprocess.run(["psql", url, "-v", "ON_ERROR_STOP=on", "-q", "-f", "-"],
                   input=LITE_EXT_SQL, text=True, check=True)
    session.execute(text("SELECT lite_posts.register_intercept_extension('lite_ext', 'intercept', 'info')"))
    session.commit()

    def check_extension() -> None:
        assert intercept(session, "lite", "get_frob", {}) == {"frob": 42}
        assert intercept(session, "lite", "get_profile", {"account": "did:lite:bob"}) == {"name": "bob by lite_ext"}
        assert intercept(session, "lite", "get_profile", alice) == profile
        assert intercept(session, "bridge", "get_post", plain_ref) == stock(session, "bridge_api_get_post", plain_ref)
        assert intercept(session, "bridge", "get_profile", {"account": "gate1"}) is None
        info = intercept(session, "lite", "get_info", {})
        assert isinstance(info, dict), info
        assert info["methods"] == [*lite_methods, "get_frob"], info
        assert info["apps"] == {"posts": LP, "frob": "lite_ext"}, info
        assert info["extensions"] == [{"schema": "lite_ext", "version": "ext-1"}], info

    plain_ref = {"author": "realuser", "permlink": "plain"}
    set_stub_posts(session, [("realuser/plain", False, plain)])
    check_extension()
    # the hot path reads no table to find the extensions
    plan = json.dumps(session.execute(text(
        "EXPLAIN (VERBOSE, FORMAT JSON) SELECT lite_posts.intercept('lite', 'get_info', '{}')")).scalar())
    assert "intercept_extensions" not in plan, plan
    assert "intercept_extensions" not in session.execute(text(
        "SELECT pg_get_functiondef('lite_posts.intercept(text, text, jsonb)'::regprocedure)")).scalar()
    # a reinstall over the database rebuilds the dispatcher from the registrations and keeps
    # the recorded role's grant
    subprocess.run([str(REPO_ROOT / "scripts" / "install_app.sh"), f"--postgres-url={url}", f"--app-id={LP}"],
                   check=True)
    check_extension()
    assert session.execute(text("SELECT value FROM lite_posts.app_config WHERE key = 'hivemind_role'")).scalar() == \
        HIVEMIND_ROLE
    as_role = subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=on", "-qtA", "-c", f"""
         SET ROLE {HIVEMIND_ROLE};
         SELECT lite_posts.intercept('lite', 'get_frob', '{{}}')::text;
         SELECT lite_posts.intercept('lite', 'get_info', '{{}}')->'apps'->>'frob';"""],
        capture_output=True, text=True, check=True).stdout.splitlines()
    assert as_role[-2:] == ['{"frob": 42}', "lite_ext"], as_role
    # a registration naming a missing function is refused and changes nothing
    for args in ("'lite_ext', 'no_such_fn', 'info', 5", "'lite_ext', 'intercept', 'no_such_fn', 5",
                 "'lite_ext', 'info', NULL, 5"):   # info exists, but not as (TEXT, TEXT, JSONB)
        with pytest.raises(DBAPIError, match="does not exist"):
            session.execute(text(f"SELECT lite_posts.register_intercept_extension({args})"))
        session.rollback()
    assert session.execute(text("SELECT priority FROM lite_posts.intercept_extensions"
                                " WHERE schema_name = 'lite_ext'")).scalar() == 100
    check_extension()
    session.execute(text("SELECT lite_posts.unregister_intercept_extension('lite_ext')"))
    session.commit()
    assert intercept_error(session, "lite", "get_frob", {}) == \
        {"code": -32602, "message": "Assert Exception:unknown method: lite.get_frob"}
    assert intercept(session, "lite", "get_profile", {"account": "did:lite:bob"}) == bob
    info = intercept(session, "lite", "get_info", {})
    assert info.keys() == {"version", "modes", "render_base", "apps", "methods"}, info
    assert "get_frob" not in info["methods"] and info["apps"] == {"posts": LP}, info

    # ===================================================================== #
    # Phase 6: determinism across batch sizes. A gate registers, posts a marked comment
    # and the lite account attests it, all BEFORE lite_posts processes any of those
    # blocks -- and the context is given a batching stage (as a replay deployment would),
    # so they land in ONE multi-block range. Block-by-block processing (phases 1-3) indexes
    # the comment because the gate is registered by then; a range-wide index pass that
    # runs before the range's ops would miss it. The app must behave identically.
    # Likewise for versions: that pass also sees an edit made AFTER an attest in the range,
    # and a comment posted AFTER a retract_post of it; both ops must still be judged
    # against the comment as it was at their own block.
    # ===================================================================== #
    wallet.api.import_key(gate3_post.private_key)
    GATE3_URL, GATE3_URL2 = "https://gate3.example", "http://gate3.example:8080/api"
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate3", GATE3_URL)],
                            future_iso(init_node), [gate3_post.public_key]))
    init_node.wait_number_of_blocks(1)                       # comment strictly after the registration block
    post_comment("gate3", "p-batch", marked_meta("alice"))   # same content as phase 2 -> same hash
    attest("alice", "gate3", "p-batch", ch, alice_post.public_key)
    retract("alice", "gate1", "p-batch-late", alice_post.public_key)   # rejected: not posted yet
    post_comment("gate1", "p-batch-edit", marked_meta("alice"))
    attest("alice", "gate1", "p-batch-edit", ch, alice_post.public_key)                 # applied: v1 current
    init_node.wait_number_of_blocks(1)                       # the edit strictly after the attest's block
    post_comment("gate1", "p-batch-edit", marked_meta("alice"), body=BODY2)
    attest("alice", "gate1", "p-batch-edit", ch, alice_post.public_key, nonce="stale")  # rejected: v2 current
    post_comment("gate1", "p-batch-late", marked_meta("alice"))
    # gate3 re-registers in the same range, after p-batch: the URL changes, nothing else
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate3", GATE3_URL2)],
                            future_iso(init_node), [gate3_post.public_key]))
    init_node.wait_number_of_blocks(1)
    h6 = init_node.get_last_block_number()
    assert h6 - h5 >= 4, (h5, h6)

    # a batching stage processes irreversible blocks only: wait until HAF has them
    init_node.wait_for_irreversible_block(h6)
    haf_node.wait_for_block_with_number(h6)
    tt.logger.info(f"phase 6: waiting for HAF irreversible >= {h6}")
    for _ in range(120):
        if (session.execute(text("SELECT hive.app_get_irreversible_block()")).scalar() or 0) >= h6:
            break
        time.sleep(1)
    else:
        raise AssertionError("HAF irreversible block did not reach h6")

    # dependencies first (block by block, as before); lite_posts itself is still at h5
    drive_dependencies(haf_node, h6)
    assert session.execute(text("SELECT hive.app_get_current_block_num(:c)"), {"c": LP_SCHEMA}).scalar() == h5
    # give lite_posts a batching stage that kicks in 2+ blocks behind: [h5+1 .. h6] becomes
    # one range (the shipped stage batches only 101+ blocks behind, more than this phase has)
    session.execute(text("""
        UPDATE hafd.contexts
        SET stages = ARRAY[hive.stage('MASSIVE_PROCESSING', 2, 10000, '10 seconds'),
                           hafd.live_stage()]::hafd.application_stages
        WHERE name = :c"""), {"c": LP_SCHEMA})
    session.commit()
    _run_loop(haf_node.database_url, LP_SCHEMA, h6)

    # it really ran as a batch (HAF logs the stage switch) ...
    stages_used = session.execute(text(
        "SELECT array_agg(application_stage::text) FROM hafd.contexts_log "
        "WHERE context_name = :c AND event_type = 'STATE_CHANGED' AND application_block >= :b"),
        {"c": LP_SCHEMA, "b": h5}).scalar() or []
    assert "MASSIVE_PROCESSING" in stages_used, stages_used
    # ... and the outcome equals block-by-block processing: indexed + attested
    gate3_blocks = register_gate_blocks(session, "gate3")
    assert len(gate3_blocks) == 2 and h5 < gate3_blocks[0] < gate3_blocks[1] <= h6, (h5, gate3_blocks, h6)
    # the row block-by-block processing gives (as gate1's in phases 1-2): the first
    # registration's block, the latest URL
    assert gate_row(session, "gate3") == (gate3_blocks[0], GATE3_URL2)
    assert bridge_indexed(session, "gate3", "p-batch")
    assert attested_did(session, "gate3", "p-batch") == "did:lite:alice"
    batch_edit = bridge_row(session, "gate1", "p-batch-edit")
    assert batch_edit["attested_hash"] == ch and batch_edit["current_hash"] == ch2, batch_edit
    assert attested_row(session, "gate1", "p-batch-edit")["is_current"] is False
    assert bridge_row(session, "gate1", "p-batch-late")["retracted_block"] is None
    c = receipt_counts(session, h5)
    # both register_gates + both v1 attests; the stale attest + the early retract
    assert c == {"applied": 4, "rejected": 2}, c
    errors = receipt_errors(session, h5)
    assert len(errors) == 2 and any("content_hash mismatch" in e for e in errors) \
        and any("retract_post: no disavowed" in e for e in errors), errors

    # ===================================================================== #
    # Phase 7: the rewards ledger. Votes on alice's attested root posts through two gates,
    # on its retracted reply (it still pays its attester) and on a gate's own unmarked
    # reply (no attester: not in the ledger); then both nodes restart with their clocks past
    # the testnet's 1-hour cashout window, so the next block pays them out.
    # ===================================================================== #
    voter = "voter"
    wallet.api.create_account("initminer", voter, "{}")
    wallet.api.transfer_to_vesting("initminer", voter, tt.Asset.Test(1_000_000))   # voting mana now
    ch_root = content_hash(session, "", TAGS[0], TITLE, BODY, TAGS)
    wallet.api.post_comment("gate1", "p-paid", "", TAGS[0], TITLE, BODY, marked_meta("alice"))
    wallet.api.post_comment("gate3", "p-paid3", "", TAGS[0], TITLE, BODY, marked_meta("alice"))
    init_node.wait_number_of_blocks(2)
    post_comment("gate1", "p-own", json.dumps({"tags": TAGS}))
    exp = future_iso(init_node)
    attest("alice", "gate1", "p-paid", ch_root, alice_post.public_key)
    attest("alice", "gate3", "p-paid3", ch_root, alice_post.public_key)
    for author, pl in (("gate1", "p-paid"), ("gate3", "p-paid3"), ("gate1", "p-retract"), ("gate1", "p-own")):
        wallet.api.vote(voter, author, pl, 100)
        init_node.wait_number_of_blocks(1)
    h7 = drive()
    assert attested_row(session, "gate1", "p-paid")["is_current"] is True
    assert attested_row(session, "gate3", "p-paid3")["is_current"] is True
    assert session.execute(text("SELECT count(*) FROM lite_posts.rewards")).scalar() == 0

    jump = tt.OffsetTimeControl(offset="+70m")
    init_node.restart(time_control=jump)
    haf_node.restart(time_control=jump)
    h7_paid = drive()

    paid: dict[tuple[str, str], tuple[Decimal, int]] = {}
    for block, body in session.execute(text(
            "SELECT o.block_num, o.body::text FROM hive.operations_view o"
            " JOIN hafd.operation_types t ON t.id = o.op_type_id"
            " WHERE t.name = 'hive::protocol::comment_reward_operation' AND o.block_num > :b"), {"b": h7}):
        v = json.loads(body)["value"]
        tpv = v["total_payout_value"]
        paid[(v["author"], v["permlink"])] = (Decimal(tpv["amount"]).scaleb(-tpv["precision"]), block)
    assert paid.keys() == {("gate1", "p-paid"), ("gate3", "p-paid3"), ("gate1", "p-retract"), ("gate1", "p-own")}, paid
    assert all(value > 0 for value, _ in paid.values()), paid

    def ledger() -> tuple[list[tuple[object, ...]], list[tuple[object, ...]]]:
        rows = session.execute(text(
            "SELECT r.gateway, r.attester, r.l1_author, r.permlink, r.hbd_value, r.payout_block,"
            "       r.payout_at = b.created_at"
            " FROM lite_posts.rewards r JOIN hive.blocks_view b ON b.num = r.payout_block"
            " ORDER BY r.l1_author, r.permlink")).all()
        totals = session.execute(text(
            "SELECT gateway, attester, hbd_total, posts, last_block FROM lite_posts.reward_totals"
            " ORDER BY gateway, attester")).all()
        return [tuple(r) for r in rows], [tuple(t) for t in totals]

    def ledger_row(gate: str, pl: str) -> tuple[object, ...]:
        return (gate, "alice", gate, pl, *paid[(gate, pl)], True)

    rows, totals = ledger()
    assert rows == [ledger_row("gate1", "p-paid"), ledger_row("gate1", "p-retract"), ledger_row("gate3", "p-paid3")], rows
    gate1_total = paid[("gate1", "p-paid")][0] + paid[("gate1", "p-retract")][0]
    gate3_total = paid[("gate3", "p-paid3")][0]
    assert totals == [
        ("gate1", "alice", gate1_total, 2, max(paid[("gate1", "p-paid")][1], paid[("gate1", "p-retract")][1])),
        ("gate3", "alice", gate3_total, 1, paid[("gate3", "p-paid3")][1]),
    ], totals

    def rewards_total(gate: str, lite_name: str) -> Decimal:
        total = session.execute(text("SELECT lite_posts.rewards_total(:g, :a)"), {"g": gate, "a": lite_name}).scalar()
        assert isinstance(total, Decimal), total
        return total

    assert rewards_total("gate1", "alice") == gate1_total
    assert rewards_total("gate3", "alice") == gate3_total
    assert rewards_total("gate1", "bob") == 0

    alice_profile = intercept(session, "lite", "get_profile", alice)
    bob_profile = intercept(session, "lite", "get_profile", {"account": "did:lite:bob"})
    assert isinstance(alice_profile, dict) and isinstance(bob_profile, dict), (alice_profile, bob_profile)
    assert alice_profile["stats"]["rewards"] == {"gate1": float(gate1_total), "gate3": float(gate3_total)}
    assert bob_profile["stats"]["rewards"] == {}

    # the payout range again: a post pays out once, so nothing is added
    session.execute(text("SELECT lite_posts.index_rewards(:a, :b)"), {"a": h7 + 1, "b": h7_paid})
    session.commit()
    assert ledger() == (rows, totals)

    # alice's attested posts were voted above: her votes count toward her lite reputation,
    # the vote on her retracted, never-attested p-retract does not
    assert lite_rep_value(session, "alice") > 0
    assert counted_votes(session, "gate1", "p-retract") == 0

    # ===================================================================== #
    # Phase 8: the lite reputation ledger against reputation_tracker. gate4 is a fresh gate
    # whose ONLY post is carol's attested p-rep, so every vote on it is credited both to gate4
    # (by reputation_tracker) and to carol (by lite_posts): gate4 is the L1 control author.
    # rlo's reputation is below carol's (a dust upvote), rhi's above it (the voter's upvote, as
    # carol gets, plus rlo's).
    # ===================================================================== #
    gate4_post = tt.Account("gate4", secret="posting")
    wallet.api.create_account_with_keys("initminer", "gate4", "{}",
                                        gate_owner.public_key, gate_owner.public_key,
                                        gate4_post.public_key, gate_owner.public_key)
    wallet.api.transfer_to_vesting("initminer", "gate4", tt.Asset.Test(100))
    wallet.api.import_key(gate4_post.private_key)
    for name in ("rlo", "rhi"):   # stake enough for their downvotes to clear the vote dust threshold
        wallet.api.create_account("initminer", name, "{}")
        wallet.api.transfer_to_vesting("initminer", name, tt.Asset.Test(500_000))
    carol_owner, carol_post = tt.Account("carol", secret="o"), tt.Account("carol", secret="p")
    dave_owner, dave_post = tt.Account("dave", secret="o"), tt.Account("dave", secret="p")
    for a in (carol_post, dave_post):
        wallet.api.import_key(a.private_key)
    exp = future_iso(init_node)
    for name, owner, post in (("carol", carol_owner, carol_post), ("dave", dave_owner, dave_post)):
        broadcast(LA, unsigned_tx(LA, [register_account_op(name, authority([owner.public_key]),
                                                           authority([post.public_key]))], exp))
    # not http(s): registered all the same, without a URL
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate4", "ftp://gate4.example")], exp,
                            [gate4_post.public_key]))
    init_node.wait_number_of_blocks(1)

    post_comment("rlo", "rlo-post", json.dumps({"tags": TAGS}))
    post_comment("rhi", "rhi-post", json.dumps({"tags": TAGS}))
    wallet.api.vote("gate2", "rlo", "rlo-post", 100)
    wallet.api.vote("initminer", "rhi", "rhi-post", 100)
    wallet.api.vote(voter, "rhi", "rhi-post", 100)
    init_node.wait_number_of_blocks(1)
    wallet.api.vote("rlo", "rhi", "rhi-post", 100)
    post_comment("gate4", "p-rep", marked_meta("carol"))
    for pl in ("p-rep-unatt", "p-rep-late", "p-rep-del", "p-rep-ret"):
        post_comment("gate1", pl, marked_meta("dave"))
    exp = future_iso(init_node)
    attest("carol", "gate4", "p-rep", ch, carol_post.public_key)
    attest("dave", "gate1", "p-rep-del", ch, dave_post.public_key)
    attest("dave", "gate1", "p-rep-ret", ch, dave_post.public_key)
    init_node.wait_number_of_blocks(1)
    wallet.api.vote(voter, "gate1", "p-rep-unatt", 100)   # never attested: gate1's alone
    wallet.api.vote(voter, "gate1", "p-rep-late", 50)     # before its attestation: gate1's alone
    drive()
    assert lite_rep(session, "carol") is None and l1_rep(session, "gate4") is None
    assert lite_rep(session, "dave") is None
    assert counted_votes(session, "gate1", "p-rep-unatt") == counted_votes(session, "gate1", "p-rep-late") == 0
    gate4_block = register_gate_blocks(session, "gate4")[0]
    assert gate_row(session, "gate4") == (gate4_block, None)
    rhi_rep = l1_rep(session, "rhi")
    assert rhi_rep is not None and rhi_rep[0] > 0 and rhi_rep[1] is False
    assert l1_rep(session, "rlo") == (0, False)

    # 512 bytes is the longest URL kept; one byte more is invalid and clears it again
    gate4_url = "https://gate4.example/" + "a" * (512 - len("https://gate4.example/"))
    exp = future_iso(init_node)
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate4", gate4_url)], exp, [gate4_post.public_key]))
    attest("dave", "gate1", "p-rep-late", ch, dave_post.public_key)
    h8 = drive()
    assert gate_row(session, "gate4") == (gate4_block, gate4_url)
    assert attested_row(session, "gate1", "p-rep-late")["is_current"] is True
    assert lite_rep(session, "dave") is None   # the earlier vote stays gate1's

    # parity: the same votes at gate4 (L1, reputation_tracker) and carol (lite), block by block
    wallet.api.vote(voter, "gate4", "p-rep", 30)
    init_node.wait_number_of_blocks(1)
    wallet.api.vote(voter, "gate4", "p-rep", 100)        # a changed vote: the 30% is undone first
    init_node.wait_number_of_blocks(1)
    wallet.api.vote("rlo", "gate4", "p-rep", -100)       # rlo is below carol: not counted
    init_node.wait_number_of_blocks(1)
    wallet.api.vote("rhi", "gate4", "p-rep", -50)        # rhi is above carol: counted
    init_node.wait_number_of_blocks(3)                   # every vote is in a block by now
    h8_votes = init_node.get_last_block_number()
    haf_node.wait_for_block_with_number(h8_votes)
    seen: list[int] = []
    for block in range(h8 + 1, h8_votes + 1):
        drive_to_head(haf_node, block)
        lite_now, l1_now = lite_rep(session, "carol"), l1_rep(session, "gate4")
        assert lite_now == l1_now, (block, lite_now, l1_now)
        if lite_now is not None and (not seen or seen[-1] != lite_now[0]):
            seen.append(lite_now[0])
    standing = {n: l1_rep(session, n) for n in ("rlo", "rhi", "gate4")}
    assert counted_votes(session, "gate4", "p-rep") == 3, (seen, standing)
    # three changes: the upvote, its change to 100%, rhi's downvote (rlo's changed nothing)
    assert len(seen) == 3 and 0 < seen[0] < seen[1] and seen[2] < seen[1], (seen, standing)
    scaling = session.execute(text("SELECT reptracker_backend.reputation_scaling_bits()")).scalar()
    first_vote = session.execute(text(
        "SELECT (o.body::jsonb->'value'->>'rshares')::BIGINT FROM hive.operations_view o"
        " JOIN hafd.operation_types t ON t.id = o.op_type_id"
        " WHERE t.name = 'hive::protocol::effective_comment_vote_operation'"
        "   AND o.body::jsonb->'value'->>'author' = 'gate4' AND o.block_num > :b ORDER BY o.id LIMIT 1"),
        {"b": h8}).scalar()
    assert seen[0] == first_vote >> scaling, (seen, first_vote, scaling)
    # lite_posts writes nothing to reputation_tracker: carol has no L1 row
    assert l1_rep(session, "carol") is None

    # a gate delete undoes the post's counted votes (a deleted post takes no more votes)
    wallet.api.vote(voter, "gate1", "p-rep-late", 100)   # changed, attested now: counted (from 0)
    broadcast(LP, signed_tx(session, sign, LP, [register_gate_op("gate4", gate4_url + "a")], future_iso(init_node),
                            [gate4_post.public_key]))
    drive()
    assert gate_row(session, "gate4") == (gate4_block, None)
    assert len(register_gate_blocks(session, "gate4")) == 3
    dave_base = lite_rep_value(session, "dave")
    assert dave_base > 0
    wallet.api.vote("rhi", "gate1", "p-rep-del", -100)
    drive()
    assert lite_rep_value(session, "dave") < dave_base and counted_votes(session, "gate1", "p-rep-del") == 1
    delete_comment("gate1", "p-rep-del")
    drive()
    assert lite_rep_value(session, "dave") == dave_base and counted_votes(session, "gate1", "p-rep-del") == 0
    with pytest.raises(Exception):
        wallet.api.vote(voter, "gate1", "p-rep-del", 100)

    # a retract_post undoes them too, and a vote after it counts nothing
    wallet.api.vote(voter, "gate1", "p-rep-ret", 100)
    drive()
    assert lite_rep_value(session, "dave") > dave_base and counted_votes(session, "gate1", "p-rep-ret") == 1
    exp = future_iso(init_node)
    retract("dave", "gate1", "p-rep-ret", dave_post.public_key)
    drive()
    assert lite_rep_value(session, "dave") == dave_base and counted_votes(session, "gate1", "p-rep-ret") == 0
    wallet.api.vote("rhi", "gate1", "p-rep-ret", -100)
    drive()
    assert lite_rep_value(session, "dave") == dave_base and counted_votes(session, "gate1", "p-rep-ret") == 0

    # the whole chain re-indexed as ONE range gives the tables block-by-block processing built
    # (in a rolled-back transaction: the ledger is left as it is)
    lp_block = session.execute(text("SELECT hive.app_get_current_block_num(:c)"), {"c": LP_SCHEMA}).scalar()
    rerun = subprocess.run(
        ["psql", url, "-v", "ON_ERROR_STOP=on", "-qtA", "-f", "-"], input=f"""
         BEGIN;
         CREATE TEMP VIEW reps_now AS SELECT name, reputation, is_implicit FROM lite_posts.lite_reputations;
         CREATE TEMP VIEW votes_now AS SELECT l1_author, permlink, voter_id, rshares FROM lite_posts.lite_active_votes;
         CREATE TEMP TABLE reps AS TABLE reps_now;     -- (HAF's hive_rowid column left out)
         CREATE TEMP TABLE votes AS TABLE votes_now;
         DELETE FROM lite_posts.lite_reputations;
         DELETE FROM lite_posts.lite_active_votes;
         SELECT lite_posts.index_reputation(1, {lp_block});
         SELECT (SELECT count(*) FROM reps), (SELECT count(*) FROM votes),
                (SELECT count(*) FROM ((TABLE reps EXCEPT TABLE reps_now) UNION ALL (TABLE reps_now EXCEPT TABLE reps)) d),
                (SELECT count(*) FROM ((TABLE votes EXCEPT TABLE votes_now) UNION ALL (TABLE votes_now EXCEPT TABLE votes)) d);
         SELECT jsonb_build_object('block_by_block', (SELECT jsonb_agg(r) FROM reps r),
                                   'one_range', (SELECT jsonb_agg(r) FROM reps_now r),
                                   'votes_block_by_block', (SELECT jsonb_agg(v) FROM votes v),
                                   'votes_one_range', (SELECT jsonb_agg(v) FROM votes_now v));
         ROLLBACK;""",
        capture_output=True, text=True, check=True).stdout.splitlines()
    counts = next(line for line in rerun if re.fullmatch(r"\d+\|\d+\|\d+\|\d+", line))
    n_reps, n_votes, rep_diff, vote_diff = (int(x) for x in counts.split("|"))
    assert n_reps >= 3 and n_votes >= 3, rerun   # alice, carol, dave; carol's three, dave's one
    assert rep_diff == vote_diff == 0, rerun

    # ===================================================================== #
    # Phase 9: serving the lite reputation (stubbed hivemind). carol's is the real one above;
    # dave is set below hivemind's gray line directly (no testnet stake gets a lite account
    # there in a few votes); bob has no reputation row and renders as before.
    # ===================================================================== #
    def rep_log10(raw: int) -> float:
        return float(session.execute(text("SELECT hivemind_postgrest_utilities.rep_log10(:r)"), {"r": raw}).scalar())

    gray = -500_000_000_000
    session.execute(text("UPDATE lite_posts.lite_reputations SET reputation = :r WHERE name = 'dave'"), {"r": gray})
    session.commit()
    assert session.execute(text("SELECT reputation, is_grayed FROM lite_posts.lite_profiles WHERE name = 'dave'")).one() == \
        (gray, True)
    assert lite_rep(session, "bob") is None

    def native_by(post: dict[str, Any], name: str) -> dict[str, Any]:   # hivemind's verdicts for the lite author's reputation
        row = lite_rep(session, name)
        rep = 25 if row is None else rep_log10(row[0])
        out = {**post, "author": f"did:lite:{name}", "author_reputation": rep, "stats": {**post["stats"], "gray": False}}
        if row is not None and row[0] <= -464800000000:
            out = {**out, "blacklists": ["reputation-0"], "stats": {**out["stats"], "gray": True, "muted_reasons": [3]}}
        return out

    def compat_by(post: dict[str, Any], name: str) -> dict[str, Any]:
        return {**post, "body": header(name, post["author"], post["url"]) + post["body"]}

    s_rep = created_post("gate4", "p-rep", ["test"])
    s_late = created_post("gate1", "p-rep-late", ["test"], comm)
    s_bob = created_post("gate1", "p-bob", ["test"])
    set_stub_posts(session, [(f"{p['author']}/{p['permlink']}", True, p) for p in (s_rep, s_late, s_bob)])
    carol_rep = rep_log10(lite_rep_value(session, "carol"))
    assert intercept(session, "lite", "get_post", {"author": "gate4", "permlink": "p-rep"}) == \
        {**s_rep, "author": "did:lite:carol", "author_reputation": carol_rep, "stats": {"gray": False, "hide": False}}
    assert intercept(session, "lite", "get_discussion", {"author": "did:lite:carol", "permlink": "p-rep"}) == \
        {"did:lite:carol/p-rep": native_by(s_rep, "carol")}
    assert intercept(session, "lite", "get_post", {"author": "gate1", "permlink": "p-rep-late"}) == \
        {**s_late, "author": "did:lite:dave", "author_reputation": rep_log10(gray), "blacklists": ["reputation-0"],
         "stats": {"gray": True, "hide": False, "muted_reasons": [3]}}
    assert rep_log10(gray) < 1
    # no reputation row: exactly as before (25, no verdicts); compat mode: only the header
    assert intercept(session, "lite", "get_post", {"author": "gate1", "permlink": "p-bob"}) == \
        {**s_bob, "author": "did:lite:bob", "author_reputation": 25, "stats": {"gray": False, "hide": False}}
    assert intercept(session, "bridge", "get_post", {"author": "gate1", "permlink": "p-rep-late"}) == \
        compat_by(s_late, "dave")
    def profile_reputation(did: str) -> Any:
        profile = intercept(session, "lite", "get_profile", {"account": did})
        assert isinstance(profile, dict), profile
        return profile["reputation"]

    assert profile_reputation("did:lite:carol") == carol_rep
    assert profile_reputation("did:lite:dave") == rep_log10(gray)
    assert profile_reputation("did:lite:bob") == 25
    # a gate whose registration named no valid URL
    assert intercept(session, "lite", "get_profile", {"account": "gate4"}) == \
        {**stock(session, "bridge_api_get_profile", {"account": "gate4"}),
         "lite": {"gateway": True, "gateway_url": None, "pools": []}}

    # created: dave's post leaves it in every scope although gate1 is not grayed, gate1's other
    # lite posts (alice's) stay; a short page is refilled from hivemind
    a_double = created_post("gate1", "p-double", ["test"], comm)
    a_happy = created_post("gate1", "p-happy", ["test"])
    r_new, r_mid, r_old = (created_post("realuser", pl, ["test"]) for pl in ("c-new", "c-mid", "c-old"))
    listing = (r_new, a_double, s_late, r_mid, a_happy, r_old)
    set_stub_posts(session, [(f"{p['author']}/{p['permlink']}", True, p) for p in listing])
    assert stock(session, "bridge_api_get_ranked_posts", created) == list(listing)
    kept_compat = [r_new, compat_by(a_double, "alice"), r_mid, compat_by(a_happy, "alice"), r_old]
    kept_native = [r_new, native_by(a_double, "alice"), r_mid, native_by(a_happy, "alice"), r_old]
    for scope in ({}, {"tag": "test"}):
        assert intercept(session, "bridge", "get_ranked_posts", {**created, **scope}) == kept_compat, scope
        assert intercept(session, "lite", "get_ranked_posts", {**created, **scope}) == kept_native, scope
    assert stock(session, "bridge_api_get_ranked_posts", {**created, "tag": comm}) == [a_double, s_late]
    assert intercept(session, "bridge", "get_ranked_posts", {**created, "tag": comm}) == [compat_by(a_double, "alice")]
    assert intercept(session, "lite", "get_ranked_posts", {**created, "tag": comm}) == [native_by(a_double, "alice")]
    assert intercept(session, "lite", "get_ranked_posts", {**created, "limit": 3}) == kept_native[:3]
    assert intercept(session, "bridge", "get_ranked_posts_v2", {**created, "limit": 3}) == \
        [vote_free(p) for p in kept_compat[:3]]
    # a lite author's own listing is not filtered
    assert intercept(session, "lite", "get_account_posts", {"sort": "posts", "account": "did:lite:dave"}) == \
        [native_by(s_late, "dave")]

    # a grayed gate: the put-back returns its current attested posts of non-grayed lite authors
    # only; muted_reasons_filter's reputation bit is judged against the lite author
    session.execute(text("INSERT INTO hivemind_endpoints.stub_grayed VALUES ('gate1')"))
    session.commit()
    assert stock(session, "bridge_api_get_ranked_posts", created) == [r_new, r_mid, r_old]
    filters: list[dict[str, Any]] = [created, {**created, "muted_reasons_filter": [3]}]
    for params in filters:
        assert stock(session, "bridge_api_get_ranked_posts", params) == [r_new, r_mid, r_old]
        assert intercept(session, "bridge", "get_ranked_posts", params) == kept_compat, params
        assert intercept(session, "lite", "get_ranked_posts", params) == kept_native, params
    assert intercept(session, "lite", "get_ranked_posts", {**created, "tag": "test"}) == kept_native
    session.execute(text("DELETE FROM hivemind_endpoints.stub_grayed"))
    session.commit()
