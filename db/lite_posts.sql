-- lite_posts — a lite-account-aware example app on the l2_framework (issue hive/haf#214).
--
-- It attributes "bridged" Hive comments to lite accounts. A bridged comment is a real L1
-- comment_operation that a "gate" (broadcaster) account posts ON BEHALF of a lite account,
-- marked as such in its json_metadata; a separate L2 `attest_post` op, signed by the lite
-- account, claims authorship. The result is a (gate_author, permlink) -> lite-author
-- mapping that hivemind reads (via the attested_posts view) to render the comment under
-- the lite identity. See docs/investigations/2026-06-29-lite-account-posts-app-m2-spec.md
-- in the haf repo for the full design.
--
-- This is a CONSUMER of the l2_framework (its own schema/context/loop) AND a consumer of
-- the lite_account app (it resolves attest_post authority against lite-account authority
-- via l2.resolve_authority). It depends on BOTH: its loop is gated so it never advances
-- past `l2` or `lite_account`, guaranteeing that when it processes block N the framework's
-- L1 authority state and the lite-account registrations for N are already committed.
--
-- It is intended as the reference "how to write a lite-account-aware app": custom ops +
-- consuming another app's authority + building an index from L1 base data + exposing a
-- read view to a third app (hivemind). It deliberately adds NOTHING to core lite_account
-- and needs NO new HAF C function (it reuses hive.l2_transaction_digest for content hashing
-- and the framework's did:hive fast path to authorize gate self-registration).
--
-- The schema, the HAF context, the custom_json id, and the in-body `app` field are all
-- `lite_posts` (the generic driver requires them equal).
--
-- Operations:
--   register_gate { account }                         -- an L1 account self-declares as a
--       gate so its disavowed comments get indexed. Authorized by (did:hive:account,
--       posting): the gate's own L1 posting key must sign the L2 tx. Scan/throughput
--       optimization only -- NOT a security primitive (see the design doc).
--   attest_post { author, l1_author, permlink, content_hash, content_alg }
--       -- the lite account `author` claims authorship of the CURRENT version of the gate's
--       bridged comment at (l1_author, permlink). Authorized by (did:lite:author, posting).
--       Re-attestable: attesting a later version (after a gate edit) moves the attestation
--       to it; attesting the current version again is applied and changes nothing else.
--   retract_post { author, l1_author, permlink }
--       -- the attester `author` records on chain that it withdraws the bridged comment
--       (its deletion intent), whether or not the gate's L1 delete happened or succeeded.
--       Authorized by (did:lite:author, posting).
--
-- Per-version model: every comment_operation the gate broadcasts for an indexed permlink
-- is a new VERSION (hivemind replaces title/body in place). The row tracks the latest
-- version's hash (current_hash) and the hash the lite account last attested
-- (attested_hash); an attestation is current only while the two are equal, so a gate edit
-- can never carry an old attestation over to words the lite account did not sign. The
-- attester is fixed by the FIRST indexed version. A gate's delete_comment_operation sets
-- deleted_block (cleared again if the permlink is re-created); retract_post sets
-- retracted_block.
--
-- Disavowal marker (placed by the gate in the comment_operation.json_metadata), keyed
-- by this app's custom_json id (so a test namespace never marks release comments):
--   { ..., "lite_posts": { "attester": "<lite-name>", "alg": "lite-comment-v1" } }
-- Presence => the comment is bridged/claimable; `attester` names who may claim it. A
-- comment WITHOUT this marker is an ordinary gate post and cannot be attested.
--
-- content_hash = hive.l2_transaction_digest(content, NULL)  -- i.e. sha256(chain_id ||
--   JCS(content)) -- over the canonical content object
--     { parent_author, parent_permlink, title, body, tags }
--   (`alg` = "lite-comment-v1"). The wallet computes the same value and signs it inside
--   attest_post; we recompute it from the on-chain comment and require a match.

-- ---------------------------------------------------------------------------
-- Context + tables
-- ---------------------------------------------------------------------------

-- Synchronization stages of the context, as l2's: 10k-block ranges while 101+ blocks behind,
-- block by block near head. Without stages HAF hands the context one block per iteration,
-- attaching and detaching it around each one. process_blocks gives the same result for any
-- range size (see index_bridge_comments).
CREATE OR REPLACE FUNCTION sync_stages()
RETURNS hive.application_stages
LANGUAGE sql
STABLE
AS $$
  SELECT ARRAY[
    hive.stage('MASSIVE_PROCESSING', 101, 10000, '10 seconds'),
    hive.live_stage()
  ]::hive.application_stages
$$;

DO $$
DECLARE
  __schema VARCHAR;
  __is_forking BOOLEAN;
  __start_block TEXT;
  __first_block INT;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  __is_forking := COALESCE(current_setting('custom.is_forking', true), 'true')::BOOLEAN;

  IF hive.app_context_exists(__schema) THEN
    RAISE NOTICE 'Context % already exists; skipping install.', __schema;
    RETURN;
  END IF;

  -- Optional start block (custom.start_block = block number, or 'head' for HAF's current
  -- irreversible block): blocks before it are never scanned. Only sound when no op of this
  -- app can precede it (a fresh deployment, or a new custom_json namespace); L1 history the
  -- app relies on (authorities, accounts) comes from the framework, which always syncs from
  -- genesis. HAF lets the block be set only while the context is detached (a context created
  -- with stages always is); the first app_next_iteration attaches it.
  __start_block := NULLIF(current_setting('custom.start_block', true), '');
  IF __start_block IS NOT NULL THEN
    IF __start_block = 'head' THEN
      SELECT consistent_block INTO __first_block FROM hafd.hive_state;
    ELSE
      __first_block := __start_block::INT;
    END IF;
  END IF;

  PERFORM hive.app_create_context(
    _name => __schema, _schema => __schema, _is_forking => __is_forking,
    _stages => sync_stages()
  );
  IF __first_block IS NOT NULL AND __first_block > 1 THEN
    PERFORM hive.app_set_current_block_num(__schema, __first_block - 1);
    RAISE NOTICE 'Context % starts at block % (earlier blocks are not scanned).', __schema, __first_block;
  END IF;

  -- Gate registry: L1 accounts whose disavowed comments we index. This is a
  -- scan/throughput optimization (limits the comment-indexing pass, §4.0 of the design
  -- doc) -- NOT required for security: misattribution is blocked by the named attester +
  -- the attester's signature regardless.
  CREATE TABLE IF NOT EXISTS bridge_gates (
    account_name     TEXT NOT NULL,
    registered_block INT  NOT NULL,
    CONSTRAINT pk_bridge_gates PRIMARY KEY (account_name)
  );
  PERFORM hive.app_register_table(__schema, 'bridge_gates', __schema);

  -- The bridged-comment index AND attestation state in one table: one row per disavowed
  -- gate comment. The row is created when the comment's first marked version is indexed
  -- (claimable); every later gate version of the permlink updates current_hash. PK
  -- (l1_author, permlink) is the forward join key hivemind uses.
  CREATE TABLE IF NOT EXISTS bridge_posts (
    l1_author       TEXT   NOT NULL,   -- gate account that posted the comment
    permlink        TEXT   NOT NULL,
    attester        TEXT   NOT NULL,   -- expected lite name (the FIRST version's marker attester)
    current_hash    BYTEA  NOT NULL,   -- sha256(chain_id || JCS(content)) of the latest version
    comment_op_id   BIGINT NOT NULL,   -- HAF operation id of the latest comment_operation
    comment_block   INT    NOT NULL,
    attested_hash   BYTEA,             -- the version the attester last claimed; NULL until claimed
    attested_block  INT,
    deleted_block   INT,               -- the gate's delete_comment_operation (NULL once re-created)
    retracted_block INT,               -- the attester's retract_post
    CONSTRAINT pk_bridge_posts PRIMARY KEY (l1_author, permlink)
  );
  PERFORM hive.app_register_table(__schema, 'bridge_posts', __schema);

  -- Every indexed version of a bridged comment. The index pass runs over a whole block
  -- range before the range's L2 ops, so bridge_posts.current_hash may already reflect an
  -- edit made AFTER an attest_post in the same range; attest_post/retract_post check the
  -- version current AS OF their own block here instead, which is what block-by-block
  -- processing sees (see version_hash_at).
  CREATE TABLE IF NOT EXISTS bridge_post_versions (
    l1_author     TEXT   NOT NULL,
    permlink      TEXT   NOT NULL,
    comment_op_id BIGINT NOT NULL,
    comment_block INT    NOT NULL,
    content_hash  BYTEA  NOT NULL,
    CONSTRAINT pk_bridge_post_versions PRIMARY KEY (l1_author, permlink, comment_op_id)
  );
  PERFORM hive.app_register_table(__schema, 'bridge_post_versions', __schema);

  -- standardized framework dedup + receipt + multi-part buffer tables
  PERFORM l2.setup_app_tables(__schema);

  -- On-chain identity of this app: the custom_json id it listens on (= the in-body
  -- `app` field = the json_metadata marker key). Defaults to the schema name; a
  -- deployment can override it at install (psql: SET custom.app_id = '...'; installer:
  -- --app-id=NAME) so test traffic lives in its own namespace and never collides with
  -- the release names. Install-time config, not chain state, so deliberately NOT
  -- registered with HAF.
  CREATE TABLE IF NOT EXISTS app_config (
    key   TEXT NOT NULL,
    value TEXT NOT NULL,
    CONSTRAINT pk_app_config PRIMARY KEY (key)
  );
  INSERT INTO app_config (key, value)
  VALUES ('custom_json_id', COALESCE(NULLIF(current_setting('custom.app_id', true), ''), __schema))
  ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

  -- Partial index on hafd.operations for our custom_jsons. Only registered here: hived's
  -- index controller builds it CONCURRENTLY (so the install never holds the lock hived's
  -- writer needs), and an id with no operations yet is kept until its type appears.
  PERFORM hive.register_custom_json_type_index(
    __schema, ARRAY[(SELECT value FROM app_config WHERE key = 'custom_json_id')]
  );
END
$$;

-- Upgrade path for a context created before it had stages (a no-op on a fresh install):
-- HAF has no API to change a context's stages, so they are set directly; the context's next
-- iteration picks the stage for its distance from head. Stages set otherwise are kept.
DO $$
DECLARE
  __schema VARCHAR;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  UPDATE hafd.contexts SET stages = sync_stages()
  WHERE name = __schema AND stages IS NULL;
  IF FOUND THEN
    RAISE NOTICE 'Context % had no synchronization stages; set to %.', __schema, sync_stages();
  END IF;
END
$$;

-- Block processing reads hafd.operations by block range (index_bridge_comments, index_rewards
-- and l2.process_block_range bound every scan by block number) and hafd.blocks by number, all
-- indexes HAF keeps through a keep-monotonic massive sync, so the context can process blocks
-- while hived still replays. It still never runs ahead of l2 and lite_account. Outside the
-- creation block so a reinstall opts in as well.
DO $$
DECLARE
  __schema VARCHAR;
BEGIN
  SHOW SEARCH_PATH INTO __schema;
  IF EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'app_context_set_early_block_processing'
  ) THEN
    PERFORM hive.app_context_set_early_block_processing(ARRAY[__schema]::hive.contexts_group);
  ELSE
    RAISE NOTICE 'HAF has no hive.app_context_set_early_block_processing(); % processes blocks once HAF is ready', __schema;
  END IF;
END
$$;

-- The custom_json id this installation listens on; also the json_metadata key of the
-- disavowal marker (see app_config above).
CREATE OR REPLACE FUNCTION custom_json_id()
RETURNS TEXT
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT value FROM app_config WHERE key = 'custom_json_id'
$$;

-- The rewards ledger: the author payout of every bridged post, credited to the lite account
-- the gate posted it for, and a running total per (gateway, lite account). Public: the
-- gateway service reads it (rewards_total) and lite.get_profile shows the totals. Outside
-- the install block so an existing deployment gets the tables on its next install (a new
-- table needs no ALTER; changing one later does). gateway is the gate (= l1_author); a lite
-- account posting through several gates has one total per gate.
DO $$
DECLARE
  __schema VARCHAR;
BEGIN
  SHOW SEARCH_PATH INTO __schema;

  -- One row per paid-out bridged post (a post pays out once): hbd_value is the
  -- comment_reward_operation's total_payout_value, the author's share in HBD at payout.
  CREATE TABLE IF NOT EXISTS rewards (
    gateway      TEXT          NOT NULL,
    attester     TEXT          NOT NULL,
    l1_author    TEXT          NOT NULL,
    permlink     TEXT          NOT NULL,
    hbd_value    NUMERIC(20,3) NOT NULL,
    payout_block INT           NOT NULL,
    payout_at    TIMESTAMP     NOT NULL,
    CONSTRAINT pk_rewards PRIMARY KEY (l1_author, permlink)
  );
  CREATE TABLE IF NOT EXISTS reward_totals (
    gateway    TEXT          NOT NULL,
    attester   TEXT          NOT NULL,
    hbd_total  NUMERIC(20,3) NOT NULL,
    posts      INT           NOT NULL,
    last_block INT           NOT NULL,
    CONSTRAINT pk_reward_totals PRIMARY KEY (gateway, attester)
  );
  -- idempotent: a table already registered is left as it is
  PERFORM hive.app_register_table(__schema, 'rewards', __schema);
  PERFORM hive.app_register_table(__schema, 'reward_totals', __schema);
END
$$;
CREATE INDEX IF NOT EXISTS idx_reward_totals_attester ON reward_totals (attester);

-- reverse lookup for the future lite "blog"/profile (post-v1); only attested rows.
CREATE INDEX IF NOT EXISTS idx_bridge_posts_attester ON bridge_posts (attester) WHERE attested_block IS NOT NULL;
-- did:lite:<name>/<permlink> -> the gate's post, for DID inputs of the hivemind serving seam
-- (db/hivemind_wrapper.sql). Outside the install block so an existing deployment gets it.
CREATE INDEX IF NOT EXISTS idx_bridge_posts_attester_permlink ON bridge_posts (attester, permlink);

-- The installed lite_posts version (custom.version, set by install_app.sh), reported by
-- lite.get_info; refreshed on every install, including over an existing context.
INSERT INTO app_config (key, value)
VALUES ('version', COALESCE(NULLIF(current_setting('custom.version', true), ''), 'unknown'))
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

-- ---------------------------------------------------------------------------
-- The hivemind contract: a stable read view of validly-attested bridged comments.
-- hivemind (its lite-aware wrapper) LEFT JOINs this on (l1_author, permlink) at SERVING
-- time. Grant SELECT on it to the role hivemind/PostgREST uses (see install_app.sh /
-- README); internal columns (hashes, op ids) stay private. A row whose is_current is
-- false was attested, but the gate has edited the comment since: the on-chain content is
-- not what the lite account signed.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW attested_posts AS
  SELECT l1_author,
         permlink,
         attester                      AS lite_author,
         'did:lite:' || attester       AS lite_author_did,
         attested_block,
         attested_hash = current_hash  AS is_current,
         retracted_block,
         deleted_block
  FROM bridge_posts
  WHERE attested_block IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Comment-indexing pass: record disavowed comments authored by registered gates, every
-- later version of them, and their deletion.
-- Pure state accumulation from L1 base data -- it never inspects a sibling op in the same
-- transaction; attest_post later reads the STATE this builds. Uses the context's own
-- account_operations_view (fork-aware + account-indexed), filtering by the gate as the
-- TRANSACTING (signing) account so we get the gate's OWN comments, not replies to it.
-- ---------------------------------------------------------------------------
--
-- Determinism across batch sizes: a comment is indexed iff its gate was registered in an
-- EARLIER block (registered_block < comment block), never "iff the gate row exists when
-- this pass runs". The context views span the whole range in flight, and process_blocks
-- runs this pass before the range's L2 ops, so without the block comparison the outcome
-- would depend on where range boundaries fall (massive vs live sync). A gate registered
-- INSIDE the range gets its later comments indexed by l2_apply(register_gate) (see
-- there), which calls this with _gate set.
CREATE OR REPLACE FUNCTION index_bridge_comments(_first_block INT, _last_block INT, _gate TEXT DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_posts, hive, hafd, public
AS $$
DECLARE
  __comment_type_id SMALLINT := (SELECT id FROM hafd.operation_types
                                 WHERE name = 'hive::protocol::comment_operation');
  __delete_type_id  SMALLINT := (SELECT id FROM hafd.operation_types
                                 WHERE name = 'hive::protocol::delete_comment_operation');
  -- A bridge comment can only follow its gate's registration, so blocks before the first
  -- registration (or the whole range, when no gate is registered) are skipped outright.
  __first_gate_block INT := (SELECT min(registered_block) FROM bridge_gates
                             WHERE _gate IS NULL OR account_name = _gate);
  __r       RECORD;
  __md      JSONB;
  __content JSONB;
  __hash    BYTEA;
  __known   BOOLEAN;
  __marker  TEXT := custom_json_id();   -- json_metadata key of the disavowal marker
BEGIN
  IF __first_gate_block IS NULL THEN
    RETURN;
  END IF;

  -- Driven by the block range over HAF's (op_type_id, block_num) index: the comment's author
  -- IS its transacting account, so the gate match reads the op body and never touches
  -- account_operations, whose block_num is a computed column the planner cannot bound
  -- (the earlier join scanned all of hafd.operations on a mainnet node).
  -- Versions apply in op order: the first marked one creates the row, later ones update it.
  FOR __r IN
    SELECT ov.id AS operation_id, ov.block_num, ov.op_type_id, ov.body_value AS bv
    FROM operations_view ov                          -- context view: fork-aware
    JOIN bridge_gates g ON g.account_name = ov.body_value->>'author'
    WHERE ov.op_type_id IN (__comment_type_id, __delete_type_id)
      AND ov.block_num BETWEEN GREATEST(_first_block, __first_gate_block + 1) AND _last_block
      AND g.registered_block < ov.block_num          -- registered strictly before the comment
      AND (_gate IS NULL OR g.account_name = _gate)
    ORDER BY ov.id
  LOOP
    IF __r.op_type_id = __delete_type_id THEN
      UPDATE bridge_posts SET deleted_block = __r.block_num
        WHERE l1_author = __r.bv->>'author' AND permlink = __r.bv->>'permlink';
      CONTINUE;
    END IF;

    -- comment json_metadata is a free-form STRING on-chain; tolerate non-JSON.
    __md := NULL;
    BEGIN
      __md := NULLIF(__r.bv->>'json_metadata', '')::jsonb;
    EXCEPTION WHEN others THEN
      __md := NULL;
    END;
    IF __md IS NOT NULL AND jsonb_typeof(__md) <> 'object' THEN
      __md := NULL;
    END IF;

    -- A later version of an indexed permlink counts, marked or not and whatever attester
    -- it names: it replaces the content, so it is what an attestation must now match.
    PERFORM 1 FROM bridge_posts
      WHERE l1_author = __r.bv->>'author' AND permlink = __r.bv->>'permlink';
    __known := FOUND;
    CONTINUE WHEN NOT __known
              AND (__md IS NULL OR (__md->__marker->>'attester') IS NULL);

    __content := jsonb_build_object(
      'parent_author',   __r.bv->>'parent_author',
      'parent_permlink', __r.bv->>'parent_permlink',
      'title',           __r.bv->>'title',
      'body',            __r.bv->>'body',
      'tags',            COALESCE(__md->'tags', '[]'::jsonb)
    );
    __hash := hive.l2_transaction_digest(__content, NULL);

    IF __known THEN
      UPDATE bridge_posts
        SET current_hash = __hash, comment_op_id = __r.operation_id,
            comment_block = __r.block_num, deleted_block = NULL
        WHERE l1_author = __r.bv->>'author' AND permlink = __r.bv->>'permlink';
    ELSE
      INSERT INTO bridge_posts(l1_author, permlink, attester, current_hash, comment_op_id, comment_block)
      VALUES (__r.bv->>'author', __r.bv->>'permlink', __md->__marker->>'attester',
              __hash, __r.operation_id, __r.block_num);
    END IF;

    INSERT INTO bridge_post_versions(l1_author, permlink, comment_op_id, comment_block, content_hash)
    VALUES (__r.bv->>'author', __r.bv->>'permlink', __r.operation_id, __r.block_num, __hash);
  END LOOP;
END
$$;

-- The hash of the bridged comment's version current at _block_num, i.e. the latest one
-- indexed in that block or earlier; NULL if the comment was not indexed yet by then.
-- Block granularity matches block-by-block processing, where a block's comments are
-- indexed before any of its L2 ops run.
CREATE OR REPLACE FUNCTION version_hash_at(_l1_author TEXT, _permlink TEXT, _block_num INT)
RETURNS BYTEA
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT content_hash FROM bridge_post_versions
  WHERE l1_author = _l1_author AND permlink = _permlink AND comment_block <= _block_num
  ORDER BY comment_op_id DESC
  LIMIT 1
$$;

-- ---------------------------------------------------------------------------
-- Payout pass: every comment_reward_operation (a virtual op, in the payout block) of a
-- bridged post in the range adds a rewards row for the attester the gate's marker named --
-- whether the attestation is current, retracted or never made: the gate broadcast the post
-- for that lite account and received the payout on its behalf -- and adds it to the
-- (gateway, attester) total. A gate's own posts have no bridge_posts row and are skipped;
-- a declined payout emits no such op. Re-running a range changes nothing: only newly
-- inserted rows reach the totals. Curation and beneficiary shares are not the author's.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION index_rewards(_first_block INT, _last_block INT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_posts, hive, hafd, public
AS $$
DECLARE
  __reward_type_id SMALLINT := (SELECT id FROM hafd.operation_types
                                WHERE name = 'hive::protocol::comment_reward_operation');
BEGIN
  WITH paid AS (
    INSERT INTO rewards(gateway, attester, l1_author, permlink, hbd_value, payout_block, payout_at)
    SELECT bp.l1_author, bp.attester, bp.l1_author, bp.permlink,
           (ov.body_value->'total_payout_value'->>'amount')::NUMERIC
             / power(10::NUMERIC, (ov.body_value->'total_payout_value'->>'precision')::INT),
           ov.block_num,
           (SELECT b.created_at FROM blocks_view b WHERE b.num = ov.block_num)
    FROM operations_view ov                          -- context view: fork-aware
    JOIN bridge_posts bp ON bp.l1_author = ov.body_value->>'author'
                        AND bp.permlink  = ov.body_value->>'permlink'
    WHERE ov.op_type_id = __reward_type_id
      AND ov.block_num BETWEEN _first_block AND _last_block
    ON CONFLICT (l1_author, permlink) DO NOTHING
    RETURNING gateway, attester, hbd_value, payout_block
  )
  INSERT INTO reward_totals(gateway, attester, hbd_total, posts, last_block)
  SELECT gateway, attester, sum(hbd_value), count(*), max(payout_block)
  FROM paid
  GROUP BY gateway, attester
  ON CONFLICT (gateway, attester) DO UPDATE
    SET hbd_total  = reward_totals.hbd_total + EXCLUDED.hbd_total,
        posts      = reward_totals.posts + EXCLUDED.posts,
        last_block = GREATEST(reward_totals.last_block, EXCLUDED.last_block);
END
$$;

-- The attester's paid-out author rewards through the gateway, in HBD at payout (0 when none).
CREATE OR REPLACE FUNCTION rewards_total(_gateway TEXT, _attester TEXT)
RETURNS NUMERIC
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT COALESCE((SELECT hbd_total FROM reward_totals WHERE gateway = _gateway AND attester = _attester), 0)
$$;

-- ---------------------------------------------------------------------------
-- App callbacks — the only business logic the framework needs.
-- ---------------------------------------------------------------------------

-- Authority each operation requires from the L2 signatures.
--   register_gate : (did:hive:account, posting) -- the gate's own L1 posting key must
--                   sign, so an account can only declare ITSELF a gate. Resolved by the
--                   framework's did:hive fast path; no app resolver involved.
--   attest_post   : (did:lite:author, posting)  -- the lite account claiming authorship.
--   retract_post  : (did:lite:author, posting)  -- the attester withdrawing the comment.
CREATE OR REPLACE FUNCTION l2_op_authority(_op JSONB)
RETURNS TABLE(account TEXT, role TEXT, alt_group INT)
LANGUAGE plpgsql
STABLE
SET search_path TO lite_posts, l2, hive, hafd, public
AS $$
BEGIN
  IF _op->>'method' = 'register_gate' THEN
    RETURN QUERY SELECT 'did:hive:' || (_op->'args'->>'account'), 'posting'::TEXT, NULL::INT;
  ELSIF _op->>'method' IN ('attest_post', 'retract_post') THEN
    RETURN QUERY SELECT 'did:lite:' || (_op->'args'->>'author'), 'posting'::TEXT, NULL::INT;
  ELSE
    RAISE EXCEPTION 'unknown lite_posts method: %', _op->>'method';
  END IF;
END
$$;

-- Apply one already-authorized operation.
CREATE OR REPLACE FUNCTION l2_apply(_op JSONB, _block_num INT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SET search_path TO lite_posts, hive, hafd, public
AS $$
DECLARE
  __bp          bridge_posts%ROWTYPE;
  __attest_hash BYTEA;
  __version     BYTEA;
  __range_end   INT;
BEGIN
  IF _op->>'method' = 'register_gate' THEN
    INSERT INTO bridge_gates(account_name, registered_block)
      VALUES (_op->'args'->>'account', _block_num)
    ON CONFLICT (account_name) DO NOTHING;   -- re-registration is a harmless no-op
    IF FOUND THEN
      -- The range's index pass already ran (before this op) and could not see this gate.
      -- Index its marked comments from the blocks AFTER this one up to the end of the
      -- range in flight, so an attest_post later in the same range finds them -- exactly
      -- what per-block processing would have produced. In live sync the range is this
      -- block, so there is nothing to do. (context_data_view.current_block_num is the
      -- range end: HAF sets it for the whole iteration.)
      SELECT current_block_num INTO __range_end FROM context_data_view;
      IF __range_end > _block_num THEN
        PERFORM index_bridge_comments(_block_num + 1, __range_end, _op->'args'->>'account');
      END IF;
    END IF;

  ELSIF _op->>'method' = 'attest_post' THEN
    -- look the comment up in OUR index (state) -- never a sibling op, never hivemind.
    SELECT * INTO __bp FROM bridge_posts
      WHERE l1_author = _op->'args'->>'l1_author'
        AND permlink  = _op->'args'->>'permlink';
    __version := version_hash_at(_op->'args'->>'l1_author', _op->'args'->>'permlink', _block_num);

    IF __version IS NULL THEN   -- also when indexed only later in the range in flight
      RAISE EXCEPTION 'attest_post: no disavowed bridge comment %/%',
        _op->'args'->>'l1_author', _op->'args'->>'permlink';
    END IF;
    IF __bp.attester <> (_op->'args'->>'author') THEN
      RAISE EXCEPTION 'attest_post: attester mismatch (comment expects %, op claims %)',
        __bp.attester, _op->'args'->>'author';
    END IF;

    -- only the version current at this block can be claimed: a hash of an edited-away
    -- version is as wrong as a made-up one.
    __attest_hash := decode(regexp_replace(_op->'args'->>'content_hash', '^sha256:', ''), 'hex');
    IF __version IS DISTINCT FROM __attest_hash THEN
      RAISE EXCEPTION 'attest_post: content_hash mismatch for %/%',
        _op->'args'->>'l1_author', _op->'args'->>'permlink';
    END IF;

    UPDATE bridge_posts SET attested_hash = __attest_hash, attested_block = _block_num
      WHERE l1_author = __bp.l1_author AND permlink = __bp.permlink;

  ELSIF _op->>'method' = 'retract_post' THEN
    SELECT * INTO __bp FROM bridge_posts
      WHERE l1_author = _op->'args'->>'l1_author'
        AND permlink  = _op->'args'->>'permlink';

    IF version_hash_at(_op->'args'->>'l1_author', _op->'args'->>'permlink', _block_num) IS NULL THEN
      RAISE EXCEPTION 'retract_post: no disavowed bridge comment %/%',
        _op->'args'->>'l1_author', _op->'args'->>'permlink';
    END IF;
    IF __bp.attester <> (_op->'args'->>'author') THEN
      RAISE EXCEPTION 'retract_post: attester mismatch (comment expects %, op claims %)',
        __bp.attester, _op->'args'->>'author';
    END IF;

    UPDATE bridge_posts SET retracted_block = _block_num
      WHERE l1_author = __bp.l1_author AND permlink = __bp.permlink;
  END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- Main loop. Like l2.app_main, but per block range it FIRST indexes disavowed gate
-- comments (so an attest in the range sees its target -- a comment is always in the same
-- or an earlier block than its attest, and within a block its op-id is lower) and THEN
-- runs the framework driver for our custom_jsons. Gated on {l2, lite_account} so we never
-- run ahead of the authority/account state we depend on.
--
-- No SET search_path (must stay non-atomic for app_next_iteration's commits); it inherits
-- the caller's path, which puts this app's schema first so context views / l2_* tables /
-- callbacks resolve unqualified.
-- ---------------------------------------------------------------------------
-- Per-range work (the procedure the HAF application registry records for this app and
-- a generic block-processing driver CALLs; l2.app_main dispatches to it too): index the
-- registered gates' disavowed comments for the range FIRST, then run the L2 ops. A
-- comment is always in the same or an earlier block (and a lower op id) than the
-- attest_post that claims it, so it is indexed before that attestation is processed.
-- The result must not depend on the range size (see index_bridge_comments and the
-- register_gate branch of l2_apply for how a gate registered mid-range is handled).
-- Payouts come LAST, once every bridge comment of the range is indexed (including those of
-- a gate registered mid-range): a payout always follows its comment, so block-by-block
-- processing has indexed the comment by then too.
-- search_path pinned (no transaction control here) so context views / l2_* tables /
-- callbacks resolve unqualified from a driver session as well.
CREATE OR REPLACE PROCEDURE process_blocks(_block_range hive.blocks_range)
LANGUAGE plpgsql
SET search_path TO lite_posts, l2, hive, hafd, public
AS $$
BEGIN
  PERFORM index_bridge_comments(_block_range.first_block, _block_range.last_block);
  PERFORM l2.process_block_range(custom_json_id(), _block_range.first_block, _block_range.last_block, current_schema());
  PERFORM index_rewards(_block_range.first_block, _block_range.last_block);
END
$$;

-- Main loop — the generic framework driver (classic eternal CALL / bounded test form);
-- it dispatches each range to process_blocks above. Gated on {l2, lite_account} by
-- the HAF application registry (registration below).
-- No SET search_path (must stay non-atomic for app_next_iteration's commits).
CREATE OR REPLACE PROCEDURE main(IN _context hive.context_name, IN _max_block INT = NULL)
LANGUAGE plpgsql
AS $$
BEGIN
  CALL l2.app_main(_context, _max_block);
END
$$;

SELECT l2.register_app('lite_posts'::hive.context_name,
                       ARRAY['l2', 'lite_account']::hive.context_name[],
                       'lite_posts.process_blocks');
