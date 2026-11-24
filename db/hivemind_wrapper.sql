-- lite_posts — the hivemind serving seam.
--
-- hivemind's PostgREST dispatcher calls lite_posts.intercept(api, method, params) first
-- (when its `hivemind.lite_intercept` GUC is on); a non-NULL result is the response, NULL
-- means "not ours" and hivemind runs its stock path. The wrappers call hivemind's own
-- hivemind_endpoints.* functions and rewrite the returned JSONB from the
-- lite_posts.attested_posts view; they make ZERO edits to hivemind's functions.
--
-- Two modes, chosen by the api prefix (no header, no extra parameter: drone caches by
-- method + params and hivemind rejects unknown keyword arguments):
--   compat  (`bridge.*`, `condenser_api.*`): the apparent author stays the gate L1 account
--     (every account-name field, link and route keeps working); an attribution header is
--     prepended to the body of each attested post.
--   native  (`lite.*`, same method names and parameters as `bridge.*`): the attested author
--     (and any attested parent / reply reference / result-map key) becomes
--     did:lite:<name>, author_reputation the lite author's (rep_log10 of its raw reputation
--     in lite_reputations; a neutral 25 while it has none), and the gate's reputation
--     verdicts are re-derived from it by hivemind's rules: MUTED_REPUTATION (3) in
--     stats.muted_reasons only for a grayed lite author (the key goes when nothing is left),
--     'reputation-0' / 'reputation-1' in blacklists for a displayed reputation below / equal
--     to 1, and stats.gray is true while the lite author is grayed or another mute reason
--     remains (community moderation / type / parent, community role mute).
-- Votes: each of the four post calls also has a vote-free `_v2` form (`lite.*` and `bridge.*`,
-- the counterpart's parameters plus `top_votes`), served by calling hivemind's endpoint with
-- the votes mode its own `bridge.*_v2` methods use (1); every hivemind post object a wrapper
-- adds (the created put-back, a lite author's listing) is fetched in the same mode. The
-- rendering never touches the vote keys, so a lite post keeps the shape the mode gave it.
-- Both modes: bridge.get_ranked_posts sort=created drops the posts of GRAYED lite authors, as
-- hivemind drops a grayed L1 author's, and puts back the other current attested posts of
-- GRAYED gates, which hivemind's created selection drops by author reputation (global and
-- tag scope; see ranked_posts).
-- Only a CURRENT attestation counts: a version the gate edited after the lite account
-- attested is rendered exactly as stock hivemind output, in both modes.
--
-- Everything referencing hivemind is PL/pgSQL, resolved at call time, so this file installs
-- (and the app works) on a HAF without hivemind; the hivemind_endpoints.* signatures used
-- here are hivemind internals, verified against the hivemind commit named in README.md.
--
-- The "view properly" link points at a community render site: default https://hive.blog,
-- overridable per node with the `lite_posts.render_base` GUC.

DROP FUNCTION IF EXISTS lite_posts.bridge_get_discussion(JSONB, BOOLEAN);
DROP FUNCTION IF EXISTS lite_posts.serve_bridge(TEXT, JSONB, BOOLEAN);
DROP FUNCTION IF EXISTS lite_posts.ranked_posts(JSONB);
DROP FUNCTION IF EXISTS lite_posts.lite_account_posts(JSONB);
DROP FUNCTION IF EXISTS lite_posts.render_post(JSONB, JSONB, BOOLEAN, TEXT);

CREATE OR REPLACE FUNCTION lite_posts.render_base()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
  SELECT COALESCE(NULLIF(current_setting('lite_posts.render_base', true), ''), 'https://hive.blog')
$$;

-- "l1_author/permlink" -> lite account name, for the posts of _posts (a JSONB array of post
-- objects) that carry a current attestation; NULL when none does. The single attested_posts
-- lookup of a response.
CREATE OR REPLACE FUNCTION lite_posts.attested_in(_posts JSONB)
RETURNS JSONB
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT jsonb_object_agg(ap.l1_author || '/' || ap.permlink, ap.lite_author)
  FROM jsonb_array_elements(_posts) AS p(post)
  JOIN attested_posts ap
    ON ap.l1_author = p.post->>'author'
   AND ap.permlink  = p.post->>'permlink'
   AND ap.is_current
$$;

-- hivemind's gray line: the largest raw reputation rep_log10 shows below 1.0 (is_grayed in
-- hivemind's hive_accounts_view.sql).
CREATE OR REPLACE FUNCTION lite_posts.gray_line()
RETURNS BIGINT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT -464800000000::BIGINT
$$;

-- lite account name -> raw reputation, for the lite authors named in _attested (as returned by
-- attested_in) that have one; NULL when none has.
CREATE OR REPLACE FUNCTION lite_posts.reputations_in(_attested JSONB)
RETURNS JSONB
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT jsonb_object_agg(lr.name, lr.reputation)
  FROM lite_reputations lr
  WHERE lr.name IN (SELECT a.value FROM jsonb_each_text(_attested) AS a)
$$;

-- _posts (a JSONB array of post objects) without the current attested posts of grayed lite
-- authors, in order.
CREATE OR REPLACE FUNCTION lite_posts.drop_grayed_lite(_posts JSONB)
RETURNS JSONB
LANGUAGE sql
STABLE
SET search_path TO lite_posts, public
AS $$
  SELECT COALESCE(jsonb_agg(p.post ORDER BY p.ord), '[]'::JSONB)
  FROM jsonb_array_elements(_posts) WITH ORDINALITY AS p(post, ord)
  WHERE NOT EXISTS (
    SELECT 1
    FROM attested_posts ap
    JOIN lite_reputations lr ON lr.name = ap.lite_author
    WHERE ap.l1_author = p.post->>'author'
      AND ap.permlink = p.post->>'permlink'
      AND ap.is_current
      AND lr.reputation <= gray_line())
$$;

-- One post object under _attested (as returned by attested_in) and _reputations (as returned
-- by reputations_in; native mode). Pure: no table access.
CREATE OR REPLACE FUNCTION lite_posts.render_post(_post JSONB, _attested JSONB, _native BOOLEAN, _render_base TEXT,
                                                  _reputations JSONB DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  __key  TEXT := (_post->>'author') || '/' || (_post->>'permlink');
  __lite    TEXT := _attested->>__key;
  __pkey    TEXT;
  __reasons JSONB;
  __raw     BIGINT;
  __rep     NUMERIC;
  __grayed  BOOLEAN;
  __verdict TEXT;
BEGIN
  IF NOT _native THEN
    IF __lite IS NOT NULL THEN
      _post := jsonb_set(_post, '{body}', to_jsonb(
        '> Written by lite account **' || __lite
        || '**, posted via **' || (_post->>'author') || '**. '
        || '[View properly](' || _render_base || COALESCE(_post->>'url', '') || ')'
        || E'\n\n' || COALESCE(_post->>'body', '')));
    END IF;
    RETURN _post;
  END IF;

  IF __lite IS NOT NULL THEN
    _post := jsonb_set(_post, '{author}', to_jsonb('did:lite:' || __lite));
    -- the lite author's reputation; a neutral 25 while no counted vote has given it one
    __raw := (_reputations->>__lite)::BIGINT;
    __rep := CASE WHEN __raw IS NULL THEN 25 ELSE hivemind_postgrest_utilities.rep_log10(__raw) END;
    __grayed := COALESCE(__raw <= lite_posts.gray_line(), False);
    _post := jsonb_set(_post, '{author_reputation}', to_jsonb(__rep));
    -- the gate's reputation verdicts go with its reputation; the lite author's own are
    -- re-derived as hivemind's create_bridge_post_object derives them
    __verdict := CASE WHEN __rep < 1 THEN 'reputation-0' WHEN __rep = 1 THEN 'reputation-1' END;
    IF jsonb_typeof(_post->'blacklists') = 'array' THEN
      _post := jsonb_set(_post, '{blacklists}', COALESCE(
        (SELECT jsonb_agg(b.entry ORDER BY b.ord)
         FROM jsonb_array_elements(_post->'blacklists') WITH ORDINALITY AS b(entry, ord)
         WHERE b.entry NOT IN ('"reputation-0"'::JSONB, '"reputation-1"'::JSONB)),
        '[]'::JSONB));
    END IF;
    IF __verdict IS NOT NULL THEN
      _post := jsonb_set(_post, '{blacklists}', COALESCE(_post->'blacklists', '[]'::JSONB) || to_jsonb(__verdict));
    END IF;
    IF jsonb_typeof(_post->'stats') = 'object' THEN
      __reasons := (SELECT jsonb_agg(r.reason ORDER BY r.ord)
                    FROM jsonb_array_elements(_post->'stats'->'muted_reasons') WITH ORDINALITY AS r(reason, ord)
                    WHERE r.reason <> '3'::JSONB);   -- MUTED_REPUTATION
      IF __grayed THEN   -- in hivemind's place: after the mask's reasons, before the role mute (4)
        __reasons := (SELECT jsonb_agg(r.reason ORDER BY (r.reason #>> '{}')::INT)
                      FROM jsonb_array_elements(COALESCE(__reasons, '[]'::JSONB) || '[3]'::JSONB) AS r(reason));
      END IF;
      _post := jsonb_set(_post, '{stats}', (_post->'stats') - 'muted_reasons'
        || CASE WHEN __reasons IS NULL THEN '{}'::JSONB ELSE jsonb_build_object('muted_reasons', __reasons) END
        || jsonb_build_object('gray', __reasons IS NOT NULL));
    END IF;
  END IF;

  -- a parent is known to be a lite post only when it is in the same result
  __pkey := (_post->>'parent_author') || '/' || (_post->>'parent_permlink');
  IF _attested ? __pkey THEN
    _post := jsonb_set(_post, '{parent_author}', to_jsonb('did:lite:' || (_attested->>__pkey)));
  END IF;

  IF jsonb_typeof(_post->'replies') = 'array' AND jsonb_array_length(_post->'replies') > 0 THEN
    _post := jsonb_set(_post, '{replies}', (
      SELECT jsonb_agg(CASE WHEN _attested ? r.ref
                            THEN to_jsonb('did:lite:' || (_attested->>r.ref) || '/' || split_part(r.ref, '/', 2))
                            ELSE to_jsonb(r.ref) END
                       ORDER BY r.ord)
      FROM jsonb_array_elements_text(_post->'replies') WITH ORDINALITY AS r(ref, ord)));
  END IF;
  RETURN _post;
END
$$;

-- The rendering core: a JSONB array of post objects (get_ranked_posts, get_account_posts,
-- get_content_replies; get_post / get_content as a one-element array). Returns _posts
-- itself when none of them is a current attested post.
CREATE OR REPLACE FUNCTION lite_posts.render_posts(_posts JSONB, _native BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __attested    JSONB;
  __reputations JSONB;
  __base        TEXT := lite_posts.render_base();
BEGIN
  IF jsonb_typeof(_posts) IS DISTINCT FROM 'array' THEN
    RETURN _posts;
  END IF;
  __attested := lite_posts.attested_in(_posts);
  IF __attested IS NULL THEN
    RETURN _posts;
  END IF;
  IF _native THEN
    __reputations := lite_posts.reputations_in(__attested);
  END IF;
  RETURN (SELECT jsonb_agg(lite_posts.render_post(p.post, __attested, _native, __base, __reputations) ORDER BY p.ord)
          FROM jsonb_array_elements(_posts) WITH ORDINALITY AS p(post, ord));
END
$$;

-- A single post object (or NULL).
CREATE OR REPLACE FUNCTION lite_posts.render_one(_post JSONB, _native BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  IF jsonb_typeof(_post) IS DISTINCT FROM 'object' THEN
    RETURN _post;
  END IF;
  RETURN lite_posts.render_posts(jsonb_build_array(_post), _native)->0;
END
$$;

-- get_discussion's "author/permlink" -> post map; in native mode an attested post's key
-- becomes "did:lite:<name>/<permlink>", matching the rewritten `replies` references.
CREATE OR REPLACE FUNCTION lite_posts.render_discussion(_discussion JSONB, _native BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __attested    JSONB;
  __reputations JSONB;
  __base        TEXT := lite_posts.render_base();
BEGIN
  IF jsonb_typeof(_discussion) IS DISTINCT FROM 'object' THEN
    RETURN _discussion;
  END IF;
  __attested := lite_posts.attested_in((SELECT jsonb_agg(value) FROM jsonb_each(_discussion)));
  IF __attested IS NULL THEN
    RETURN _discussion;
  END IF;
  IF _native THEN
    __reputations := lite_posts.reputations_in(__attested);
  END IF;
  RETURN (SELECT jsonb_object_agg(
                   CASE WHEN _native AND __attested ? d.key
                        THEN 'did:lite:' || (__attested->>d.key) || '/' || (d.value->>'permlink')
                        ELSE d.key END,
                   lite_posts.render_post(d.value, __attested, _native, __base, __reputations))
          FROM jsonb_each(_discussion) AS d);
END
$$;

-- The gate's l1_author of the current attested post did:lite:<name>/<permlink>; raises
-- hivemind's parameter-validation error when there is none. Should two gates carry the same
-- lite account's permlink, the most recently attested wins.
CREATE OR REPLACE FUNCTION lite_posts.resolve_lite_author(_did TEXT, _permlink TEXT)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SET search_path TO lite_posts, public
AS $$
DECLARE
  __l1_author TEXT;
BEGIN
  SELECT ap.l1_author INTO __l1_author
  FROM attested_posts ap
  WHERE ap.lite_author = substr(_did, length('did:lite:') + 1)
    AND ap.permlink = _permlink
    AND ap.is_current
  ORDER BY ap.attested_block DESC
  LIMIT 1;
  IF __l1_author IS NULL THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'lite post not found: ' || _did || '/' || COALESCE(_permlink, ''));
  END IF;
  RETURN __l1_author;
END
$$;

-- Translates DIDs in author-position inputs of the named-parameter (object) form to what
-- hivemind understands; the positional and `call` forms pass through untouched.
CREATE OR REPLACE FUNCTION lite_posts.translate_params(_params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  IF jsonb_typeof(_params) IS DISTINCT FROM 'object' OR _params ? 'used_call_keyword' THEN
    RETURN _params;
  END IF;
  IF _params->>'account' LIKE 'did:%' THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'lite account blogs are not served yet');
  END IF;
  IF _params->>'author' LIKE 'did:lite:%' THEN
    _params := jsonb_set(_params, '{author}', to_jsonb(
      lite_posts.resolve_lite_author(_params->>'author', _params->>'permlink')));
  END IF;
  IF _params->>'start_author' LIKE 'did:lite:%' THEN
    _params := jsonb_set(_params, '{start_author}', to_jsonb(
      lite_posts.resolve_lite_author(_params->>'start_author', _params->>'start_permlink')));
  END IF;
  -- lite users cannot be observers until lite social exists
  IF _params->>'observer' LIKE 'did:%' THEN
    _params := jsonb_set(_params, '{observer}', '""'::JSONB);
  END IF;
  RETURN _params;
END
$$;

-- bridge_api_get_ranked_posts, with sort=created judged by the lite author's reputation where a
-- post has one:
--   - the current attested posts of GRAYED lite authors are dropped, in every scope (as
--     hivemind drops a grayed L1 author's outside communities and gray-marks it inside), even
--     when the gate is not grayed; the page is refilled from hivemind past the last post it
--     returned, so `limit` still holds while there are posts;
--   - the current attested posts of GRAYED gates whose lite author is not grayed are put
--     back. hivemind's created selection drops every post of a grayed author unconditionally
--     (global and tag scope; its community scope does not, and there this adds nothing),
--     which would take every lite post a shared gate relayed out of `created` once the gate's
--     reputation falls. The put-back rows follow hivemind's own phase one otherwise: live root
--     posts, the start_author/start_permlink cursor (post id), the community (not pinned) or
--     tag, the observer's muted accounts, muted_reasons_filter (its reputation bit, 8, judged
--     against the lite author: a grayed one is never put back), `limit`; they are rendered by
--     bridge_api_get_post (truncate_body applied the same way), merged in hivemind's order
--     (pinned first, then post id descending) and the whole trimmed to `limit`.
-- Without a grayed gate or grayed lite author this is one bridge_gates x hive_accounts_view
-- lookup and one lite_reputations index probe on top of hivemind's call, and the result is
-- hivemind's JSONB, unchanged. tag=my (the observer's communities) gets the drop, not the
-- put-back. _votes_mode is hivemind's (0: active_votes, 1: vote-free with top_votes), used for
-- hivemind's calls and every put-back post alike.
CREATE OR REPLACE FUNCTION lite_posts.ranked_posts(_params JSONB, _votes_mode SMALLINT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __posts        JSONB := hivemind_endpoints.bridge_api_get_ranked_posts(_params, _votes_mode);
  __page         JSONB;
  __grayed_gate  BOOLEAN;
  __p            JSONB;
  __votes        JSONB;
  __tag          TEXT;
  __observer     TEXT;
  __limit        INT;
  __truncate     INT;
  __mask         INT;
  __post_id      INT;
  __observer_id  INT;
  __community_id INT;
  __tag_id       INT;
  __extra        JSONB;
BEGIN
  -- hivemind accepted _params, so this normalization (positional / call forms to named, in
  -- hivemind's argument order for the mode) cannot raise
  __p := hivemind_postgrest_utilities.validate_json_arguments(_params, (CASE WHEN _votes_mode = 0
    THEN '{"sort": "string", "start_author": "string", "start_permlink": "string", "limit": "number", "tag": "string", "observer": "string", "muted_reasons_filter": "array", "truncate_body": "number"}'
    ELSE '{"sort": "string", "start_author": "string", "start_permlink": "string", "limit": "number", "tag": "string", "observer": "string", "muted_reasons_filter": "array", "top_votes": "number", "truncate_body": "number"}'
    END)::JSON,
    1, '{"start_permlink": "permlink must be string"}'::JSONB);
  IF __p->>'sort' IS DISTINCT FROM 'created' THEN
    RETURN __posts;
  END IF;
  __grayed_gate := EXISTS (
    SELECT 1
    FROM lite_posts.bridge_gates g
    JOIN hivemind_app.hive_accounts_view ha ON ha.name = g.account_name
    WHERE ha.is_grayed);
  IF NOT __grayed_gate AND NOT EXISTS (
       SELECT 1 FROM lite_posts.lite_reputations lr WHERE lr.reputation <= lite_posts.gray_line()) THEN
    RETURN __posts;
  END IF;

  __limit := COALESCE((__p->>'limit')::NUMERIC::INT, least(20, hivemind_postgrest_utilities.get_max_posts_per_call_limit()));
  -- each refill pages on from hivemind's last post, so this ends once hivemind has no more
  __page := __posts;
  __posts := lite_posts.drop_grayed_lite(__page);
  WHILE jsonb_array_length(__posts) < __limit AND jsonb_array_length(__page) >= __limit LOOP
    __page := hivemind_endpoints.bridge_api_get_ranked_posts(jsonb_strip_nulls(__p) || jsonb_build_object(
      'start_author', __page->-1->>'author', 'start_permlink', __page->-1->>'permlink', 'limit', __limit), _votes_mode);
    __posts := __posts || lite_posts.drop_grayed_lite(__page);
  END LOOP;
  IF jsonb_array_length(__posts) > __limit THEN
    __posts := (SELECT jsonb_agg(p.post ORDER BY p.ord)
                FROM jsonb_array_elements(__posts) WITH ORDINALITY AS p(post, ord)
                WHERE p.ord <= __limit);
  END IF;

  __tag := COALESCE(__p->>'tag', '');
  IF NOT __grayed_gate OR __tag = 'my' THEN
    RETURN __posts;
  END IF;
  __observer := COALESCE(__p->>'observer', '');
  __truncate := COALESCE((__p->>'truncate_body')::NUMERIC::INT, 0);
  IF jsonb_typeof(__p->'muted_reasons_filter') = 'array' THEN
    __mask := (SELECT bit_or(1 << r::INT) FROM jsonb_array_elements_text(__p->'muted_reasons_filter') AS r);
  END IF;
  __mask := COALESCE(__mask, 0);
  __votes := CASE WHEN _votes_mode = 0 THEN '{}'::JSONB
                  ELSE jsonb_build_object('top_votes', COALESCE((__p->>'top_votes')::NUMERIC::INT, 0)) END;
  __post_id := hivemind_postgrest_utilities.find_comment_id(
    COALESCE(__p->>'start_author', ''), COALESCE(__p->>'start_permlink', ''), True);
  __observer_id := hivemind_postgrest_utilities.find_account_id(__observer, True);
  IF hivemind_postgrest_utilities.check_community(__tag) THEN
    __community_id := (SELECT id FROM hivemind_app.hive_communities WHERE name = __tag LIMIT 1);
    -- a pinned start post pages the unpinned list from its top, as hivemind does
    IF (SELECT hp.is_pinned FROM hivemind_app.live_posts_view hp WHERE hp.id = __post_id) THEN
      __post_id := 0;
    END IF;
  ELSIF __tag NOT IN ('', 'all') THEN
    __tag_id := hivemind_postgrest_utilities.find_tag_id(__tag, True);
  END IF;

  SELECT jsonb_agg(jsonb_build_object('id', r.id, 'post',
           CASE WHEN __truncate > 0 THEN jsonb_set(r.post, '{body}', to_jsonb(left(r.post->>'body', __truncate)))
                ELSE r.post END))
  INTO __extra
  FROM (
    SELECT e.id,
           hivemind_endpoints.bridge_api_get_post(jsonb_build_object('author', e.l1_author, 'permlink', e.permlink)
             || CASE WHEN __observer = '' THEN '{}'::JSONB ELSE jsonb_build_object('observer', __observer) END
             || __votes, _votes_mode) AS post
    FROM (
      SELECT hp.id, ap.l1_author, ap.permlink
      FROM lite_posts.attested_posts ap
      JOIN hivemind_app.hive_accounts_view ha ON ha.name = ap.l1_author
      JOIN hivemind_app.hive_permlink_data hpd ON hpd.permlink = ap.permlink
      JOIN hivemind_app.live_posts_view hp ON hp.author_id = ha.id AND hp.permlink_id = hpd.id
      WHERE ap.is_current
        AND ha.is_grayed
        AND NOT EXISTS (
              SELECT 1 FROM lite_posts.lite_reputations lr
              WHERE lr.name = ap.lite_author AND lr.reputation <= lite_posts.gray_line())
        AND (__post_id = 0 OR hp.id < __post_id)
        AND (__community_id IS NULL OR (hp.community_id = __community_id AND NOT hp.is_pinned))
        AND (__tag_id IS NULL OR EXISTS (
              SELECT 1 FROM hivemind_app.hive_post_tags hpt WHERE hpt.post_id = hp.id AND hpt.tag_id = __tag_id))
        AND (__observer_id = 0 OR NOT EXISTS (
              SELECT 1 FROM hivemind_app.muted_accounts_by_id_view WHERE observer_id = __observer_id AND muted_id = ha.id))
        AND (hp.muted_reasons & __mask) = 0
        AND NOT ((__mask & 16) <> 0 AND EXISTS (
              SELECT 1 FROM hivemind_app.hive_roles hr
              WHERE hr.account_id = ha.id AND hr.community_id = hp.community_id AND hr.role_id = -2))
      ORDER BY hp.id DESC
      LIMIT __limit
    ) e
  ) r;
  IF __extra IS NULL THEN
    RETURN __posts;
  END IF;

  RETURN (
    WITH listed AS (
      SELECT h.post,
             COALESCE((h.post->'stats'->>'is_pinned')::BOOLEAN, False) AS pinned,
             hivemind_postgrest_utilities.find_comment_id(h.post->>'author', h.post->>'permlink', False) AS id
      FROM jsonb_array_elements(__posts) AS h(post)
    ), merged AS (
      SELECT l.post, l.pinned, l.id FROM listed l
      UNION ALL
      SELECT x.item->'post', False, (x.item->>'id')::INT
      FROM jsonb_array_elements(__extra) AS x(item)
      WHERE NOT EXISTS (SELECT 1 FROM listed l WHERE l.id = (x.item->>'id')::INT)
      ORDER BY 2 DESC, 3 DESC
      LIMIT __limit
    )
    SELECT jsonb_agg(m.post ORDER BY m.pinned DESC, m.id DESC) FROM merged m);
END
$$;

-- Per lite account, what lite.get_profile reports: the registration (lite_account's registry,
-- block time from lite_account's own context, which has always processed that block), and
-- over its current attested posts not deleted by the gate: their count, the gates that carry
-- them, and the block time of the latest attestation; its rewards ledger totals per
-- gateway (HBD, paid-out author rewards; {} while none); and its raw reputation from the lite
-- reputation ledger (0 while none) with hivemind's gray verdict on it. `id` is app-local: -1 minus the first
-- 28 bits of md5(name), stable across installs and negative, so never a hivemind account id
-- (two lite accounts may, rarely, share one). A view so hivemind's role needs no grant on
-- lite_account or the HAF block tables.
-- The block times are correlated point reads on the block views, a probe of hafd.blocks by
-- num on any HAF (before haf#339 a join pushed no equality through the views' UNION and
-- walked hafd.blocks up to the context's bound).
CREATE OR REPLACE VIEW lite_posts.lite_profiles AS
  SELECT la.name,
         'did:lite:' || la.name                                   AS did,
         -1 - ('x' || substr(md5(la.name), 1, 7))::BIT(28)::INT   AS id,
         (SELECT b.created_at FROM lite_account.blocks_view b WHERE b.num = la.created_block) AS created_at,
         (SELECT b.created_at FROM lite_posts.blocks_view b WHERE b.num = s.last_block)     AS active_at,
         s.post_count,
         s.gates,
         COALESCE((SELECT jsonb_object_agg(rt.gateway, rt.hbd_total ORDER BY rt.gateway)
                   FROM lite_posts.reward_totals rt WHERE rt.attester = la.name), '{}'::JSONB) AS rewards,
         COALESCE(lr.reputation, 0)                               AS reputation,
         COALESCE(lr.reputation, 0) <= lite_posts.gray_line()     AS is_grayed
  FROM lite_account.lite_accounts la
  LEFT JOIN lite_posts.lite_reputations lr ON lr.name = la.name
  CROSS JOIN LATERAL (
    SELECT count(*)::INT AS post_count,
           max(ap.attested_block) AS last_block,
           array_agg(DISTINCT ap.l1_author ORDER BY ap.l1_author) AS gates
    FROM lite_posts.attested_posts ap
    WHERE ap.lite_author = la.name AND ap.is_current AND ap.deleted_block IS NULL
  ) s;

-- Native mode: names every parent that is a current attested post by its DID. render_posts
-- can know only the parents in the same result; a lite author's own listing names its
-- parents whatever page they are on.
CREATE OR REPLACE FUNCTION lite_posts.render_lite_parents(_posts JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __parents JSONB := lite_posts.attested_in((
    SELECT jsonb_agg(jsonb_build_object('author', p.post->>'parent_author', 'permlink', p.post->>'parent_permlink'))
    FROM jsonb_array_elements(_posts) AS p(post)));
BEGIN
  IF __parents IS NULL THEN
    RETURN _posts;
  END IF;
  RETURN (SELECT jsonb_agg(CASE WHEN __parents ? ((p.post->>'parent_author') || '/' || (p.post->>'parent_permlink'))
                                THEN jsonb_set(p.post, '{parent_author}', to_jsonb('did:lite:'
                                       || (__parents->>((p.post->>'parent_author') || '/' || (p.post->>'parent_permlink')))))
                                ELSE p.post END
                           ORDER BY p.ord)
          FROM jsonb_array_elements(_posts) WITH ORDINALITY AS p(post, ord));
END
$$;

-- lite.get_account_posts for account = did:lite:<name> (named parameters only), over the lite
-- author's current attested posts as hivemind holds them (live_posts_comments_view):
--   posts    their root posts (depth 0);
--   comments their replies;
--   replies  hivemind's children of any of them (by anyone; authors the observer muted left out).
-- Newest (highest post id) first; the start_author/start_permlink cursor names a rendered
-- post (a DID for an attested one, resolved by translate_params) and pages strictly below
-- its id; limit and truncate_body are validated as hivemind does. Each row is hivemind's
-- bridge_api_get_post object, rendered native with every lite parent named by its DID.
-- blog / feed need lite social and are refused, as are include_own and community. An
-- unregistered lite name gets hivemind's unknown-account error. _votes_mode is hivemind's: with
-- 1, top_votes (0..10) is taken and validated as hivemind does, and each row is fetched
-- vote-free.
CREATE OR REPLACE FUNCTION lite_posts.lite_account_posts(_params JSONB, _votes_mode SMALLINT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __did         TEXT := _params->>'account';
  __name        TEXT := substr(_params->>'account', length('did:lite:') + 1);
  __max         INT  := hivemind_postgrest_utilities.get_max_posts_per_call_limit();
  __p           JSONB;
  __sort        TEXT;
  __limit       INT;
  __truncate    INT;
  __observer    TEXT;
  __observer_id INT;
  __post_id     INT;
  __votes       JSONB := '{}'::JSONB;
  __posts       JSONB;
BEGIN
  -- the DID account stays out of hivemind's validation, which takes no DID for an account
  __p := hivemind_postgrest_utilities.validate_json_arguments(lite_posts.translate_params(_params - 'account'), (CASE WHEN _votes_mode = 0
    THEN '{"sort": "string", "account": "string", "start_author": "string", "start_permlink": "string", "limit": "number", "observer": "string", "truncate_body": "number", "include_own": "boolean", "community": "string"}'
    ELSE '{"sort": "string", "account": "string", "start_author": "string", "start_permlink": "string", "limit": "number", "observer": "string", "top_votes": "number", "truncate_body": "number", "include_own": "boolean", "community": "string"}'
    END)::JSON,
    1, '{"start_permlink": "permlink must be string"}'::JSONB);
  __sort := __p->>'sort';
  IF __sort IN ('blog', 'feed') THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'lite account blogs/feeds need lite social');
  ELSIF __sort IS NULL OR __sort NOT IN ('posts', 'comments', 'replies') THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_parameter_validation_exception(
      'Unsupported sort for a lite account, valid sorts: posts, comments, replies');
  END IF;
  IF __p->>'include_own' IS NOT NULL THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_unexpected_keyword_exception('include_own');
  ELSIF __p->>'community' IS NOT NULL THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_unexpected_keyword_exception('community');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM lite_posts.lite_profiles lp WHERE lp.name = __name) THEN
    RAISE EXCEPTION '%', hivemind_postgrest_utilities.invalid_account_exception('Account ' || __did || ' does not exist');
  END IF;

  __limit := hivemind_postgrest_utilities.valid_number(
    hivemind_postgrest_utilities.parse_integer_argument_from_json(__p, 'limit', False), least(20, __max), 1, __max, 'limit');
  __truncate := hivemind_postgrest_utilities.valid_number(
    hivemind_postgrest_utilities.parse_integer_argument_from_json(__p, 'truncate_body', False), 0, 0, NULL, 'truncate_body');
  IF _votes_mode <> 0 THEN
    __votes := jsonb_build_object('top_votes', hivemind_postgrest_utilities.valid_number(
      hivemind_postgrest_utilities.parse_integer_argument_from_json(__p, 'top_votes', False), 0, 0, 10, 'top_votes'));
  END IF;
  __post_id := hivemind_postgrest_utilities.find_comment_id(
    COALESCE(__p->>'start_author', ''), COALESCE(__p->>'start_permlink', ''), True);
  __observer := COALESCE(__p->>'observer', '');
  __observer_id := hivemind_postgrest_utilities.find_account_id(__observer, True);

  WITH mine AS MATERIALIZED (
    SELECT hp.id, hp.depth
    FROM lite_posts.attested_posts ap
    JOIN hivemind_app.hive_accounts_view ha ON ha.name = ap.l1_author
    JOIN hivemind_app.hive_permlink_data hpd ON hpd.permlink = ap.permlink
    JOIN hivemind_app.live_posts_comments_view hp ON hp.author_id = ha.id AND hp.permlink_id = hpd.id
    WHERE ap.lite_author = __name AND ap.is_current
  ), listed AS (
    SELECT m.id FROM mine m
    WHERE (__sort = 'posts' AND m.depth = 0) OR (__sort = 'comments' AND m.depth > 0)
    UNION ALL
    SELECT hc.id
    FROM mine m
    JOIN hivemind_app.live_posts_comments_view hc ON hc.parent_id = m.id
    WHERE __sort = 'replies'
      AND (__observer_id = 0 OR NOT EXISTS (
            SELECT 1 FROM hivemind_app.muted_accounts_by_id_view WHERE observer_id = __observer_id AND muted_id = hc.author_id))
  ), page AS (
    SELECT l.id FROM listed l
    WHERE __post_id = 0 OR l.id < __post_id
    ORDER BY l.id DESC
    LIMIT __limit
  )
  SELECT jsonb_agg(CASE WHEN __truncate > 0 THEN jsonb_set(r.post, '{body}', to_jsonb(left(r.post->>'body', __truncate)))
                        ELSE r.post END
                   ORDER BY r.id DESC)
  INTO __posts
  FROM (
    SELECT pg.id,
           hivemind_endpoints.bridge_api_get_post(jsonb_build_object('author', ha.name, 'permlink', hpd.permlink)
             || CASE WHEN __observer = '' THEN '{}'::JSONB ELSE jsonb_build_object('observer', __observer) END
             || __votes, _votes_mode) AS post
    FROM page pg
    JOIN hivemind_app.live_posts_comments_view hp ON hp.id = pg.id
    JOIN hivemind_app.hive_accounts_view ha ON ha.id = hp.author_id
    JOIN hivemind_app.hive_permlink_data hpd ON hpd.id = hp.permlink_id
  ) r;

  RETURN lite_posts.render_lite_parents(lite_posts.render_posts(COALESCE(__posts, '[]'::JSONB), True));
END
$$;

-- lite.get_profile. account = did:lite:<name> (named parameters): a hivemind-shaped profile
-- from lite_profiles: reputation rep_log10 of the lite author's raw reputation (25 while it
-- has none), no blacklists, follow stats 0 and the per-gateway
-- rewards totals, `active` the latest
-- current attestation (the registration while there is none), metadata.profile naming the
-- gates; an unregistered name (or any other DID) gets hivemind's "account does not exist"
-- error. Any other account is hivemind's own profile, plus `lite: {gateway: true,
-- gateway_url, pools: []}` for a registered gate: gateway_url the URL its latest register_gate
-- named (null when none was valid); lite_posts keeps no pools, so the list stays empty until
-- something does.
CREATE OR REPLACE FUNCTION lite_posts.get_profile(_params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __did     TEXT;
  __lp      lite_posts.lite_profiles%ROWTYPE;
  __profile JSONB;
  __gate    lite_posts.bridge_gates%ROWTYPE;
BEGIN
  IF jsonb_typeof(_params) = 'object' AND NOT _params ? 'used_call_keyword' AND _params->>'account' LIKE 'did:%' THEN
    __did := _params->>'account';
    PERFORM hivemind_postgrest_utilities.validate_json_arguments(lite_posts.translate_params(_params - 'account'),
      '{"account": "string", "observer": "string"}'::JSON, 0, NULL);
    SELECT * INTO __lp FROM lite_posts.lite_profiles lp
    WHERE lp.name = substr(__did, length('did:lite:') + 1) AND lp.did = __did;
    IF NOT FOUND THEN
      RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_parameter_validation_exception(
        jsonb_build_array(jsonb_build_object(__did, 'account does not exist'))::TEXT);
    END IF;
    RETURN jsonb_build_object(
      'id',         __lp.id,
      'name',       __lp.did,
      'created',    to_char(__lp.created_at, 'YYYY-MM-DD"T"HH24:MI:SS'),
      'active',     to_char(COALESCE(__lp.active_at, __lp.created_at), 'YYYY-MM-DD"T"HH24:MI:SS'),
      'post_count', __lp.post_count,
      'reputation', hivemind_postgrest_utilities.rep_log10(__lp.reputation),
      'blacklists', '[]'::JSONB,
      'stats',      jsonb_build_object('rank', 0, 'following', 0, 'followers', 0, 'rewards', __lp.rewards),
      'metadata',   jsonb_build_object('profile', jsonb_build_object(
                      'name',  __lp.name,
                      'about', CASE WHEN __lp.gates IS NULL THEN ''
                                    ELSE 'Lite account (via ' || array_to_string(__lp.gates, ', ') || ')' END)));
  END IF;

  __profile := hivemind_endpoints.bridge_api_get_profile(lite_posts.translate_params(_params));
  SELECT * INTO __gate FROM lite_posts.bridge_gates g WHERE g.account_name = __profile->>'name';
  IF FOUND THEN
    __profile := __profile || jsonb_build_object('lite', jsonb_build_object(
      'gateway', True, 'gateway_url', __gate.gateway_url, 'pools', '[]'::JSONB));
  END IF;
  RETURN __profile;
END
$$;

-- _method is the non-_v2 name; _votes_mode is hivemind's: 0 for it, 1 for its _v2 form. The
-- default keeps extensions' three-argument calls (lite_social) serving the full form.
CREATE OR REPLACE FUNCTION lite_posts.serve_bridge(_method TEXT, _params JSONB, _native BOOLEAN, _votes_mode SMALLINT DEFAULT 0)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  IF _native AND _method = 'get_account_posts' AND jsonb_typeof(_params) = 'object'
     AND NOT _params ? 'used_call_keyword' AND _params->>'account' LIKE 'did:lite:%' THEN
    RETURN lite_posts.lite_account_posts(_params, _votes_mode);
  END IF;
  _params := lite_posts.translate_params(_params);
  CASE _method
    WHEN 'get_discussion' THEN
      RETURN lite_posts.render_discussion(hivemind_endpoints.bridge_api_get_discussion(_params, _votes_mode), _native);
    WHEN 'get_post' THEN
      RETURN lite_posts.render_one(hivemind_endpoints.bridge_api_get_post(_params, _votes_mode), _native);
    WHEN 'get_ranked_posts' THEN
      RETURN lite_posts.render_posts(lite_posts.ranked_posts(_params, _votes_mode), _native);
    WHEN 'get_account_posts' THEN
      RETURN lite_posts.render_posts(hivemind_endpoints.bridge_api_get_account_posts(_params, _votes_mode), _native);
  END CASE;
END
$$;

-- condenser_api.get_content / get_content_replies, called exactly as
-- hivemind_postgrest_utilities.get_condenser_api_method does. Compat only.
CREATE OR REPLACE FUNCTION lite_posts.serve_condenser_content(_get_replies BOOLEAN, _params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __raw JSONB := hivemind_endpoints.condenser_api_get_content(
                   lite_posts.translate_params(_params), _get_replies, /* _content_additions */ True);
BEGIN
  IF _get_replies THEN
    RETURN lite_posts.render_posts(__raw, False);
  END IF;
  RETURN lite_posts.render_one(__raw, False);
END
$$;

-- lite.get_info: the capability probe a client runs once per node. Each registered
-- extension's info adds its `methods` (deduplicated, in order) and `apps`; `extensions`
-- (schema and version of each) is present once one is registered.
CREATE OR REPLACE FUNCTION lite_posts.get_info(_params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path TO lite_posts, public
AS $$
DECLARE
  __extra      TEXT;
  __methods    JSONB := jsonb_build_array('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts', 'get_profile',
                                        'get_discussion_v2', 'get_post_v2', 'get_ranked_posts_v2', 'get_account_posts_v2');
  __apps       JSONB := jsonb_build_object('posts', custom_json_id());
  __extensions JSONB := '[]'::JSONB;
  __ext        JSONB;
  __method     JSONB;
  __info       JSONB;
BEGIN
  IF jsonb_typeof(_params) = 'object' THEN
    SELECT k INTO __extra FROM jsonb_object_keys(_params) AS k LIMIT 1;
    IF __extra IS NOT NULL THEN
      RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_unexpected_keyword_exception(__extra);
    END IF;
  END IF;
  FOR __ext IN SELECT jsonb_array_elements(extension_infos()) LOOP
    __info := COALESCE(__ext->'info', '{}'::JSONB);
    FOR __method IN SELECT jsonb_array_elements(COALESCE(__info->'methods', '[]'::JSONB)) LOOP
      IF NOT __methods @> jsonb_build_array(__method) THEN
        __methods := __methods || jsonb_build_array(__method);
      END IF;
    END LOOP;
    __apps := __apps || COALESCE(__info->'apps', '{}'::JSONB);
    __extensions := __extensions || jsonb_build_array(jsonb_build_object(
      'schema', __ext->'schema', 'version', __info->'version'));
  END LOOP;
  RETURN jsonb_build_object(
    'version',     (SELECT value FROM app_config WHERE key = 'version'),
    'modes',       jsonb_build_array('compat', 'native'),
    'render_base', render_base(),
    'apps',        __apps,
    'methods',     __methods)
    || CASE WHEN __extensions = '[]'::JSONB THEN '{}'::JSONB
            ELSE jsonb_build_object('extensions', __extensions) END;
END
$$;

-- Extension apps (e.g. lite_social) that serve through the same seam: install-time
-- configuration like app_config, deliberately NOT registered with HAF. Registered with
-- register_intercept_extension; the dispatcher (intercept) and extension_infos are
-- generated from it by rebuild_intercept, so serving never reads this table.
CREATE TABLE IF NOT EXISTS lite_posts.intercept_extensions (
  priority           INT  NOT NULL,
  schema_name        TEXT NOT NULL,
  intercept_function TEXT NOT NULL,   -- <schema>.<fn>(_api TEXT, _method TEXT, _params JSONB) RETURNS JSONB
  info_function      TEXT,            -- <schema>.<fn>() RETURNS JSONB, merged into lite.get_info
  CONSTRAINT pk_intercept_extensions PRIMARY KEY (schema_name)
);

-- (Re)generates lite_posts.intercept, the entry point hivemind's dispatcher calls before its
-- own dispatch (NULL = not handled), and lite_posts.extension_infos, from
-- intercept_extensions. Each registered extension's intercept is called first, in
-- (priority, schema) order, and answers when it returns non-NULL; then lite_posts' own
-- dispatch, whose unknown-`lite.*` error stays last. Both functions are plain PL/pgSQL
-- with the extensions' calls written in: no table access per call, and no SET clause (all
-- names are qualified), so the unhandled path stays as cheap as a PL/pgSQL call gets.
-- Re-grants EXECUTE on both to the role recorded in app_config (`hivemind_role`).
CREATE OR REPLACE FUNCTION lite_posts.rebuild_intercept()
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $rebuild$
DECLARE
  __calls TEXT;
  __infos TEXT;
  __role  TEXT;
BEGIN
  SELECT
    COALESCE(string_agg(format(
      E'  __r := %I.%I(_api, _method, _params);\n  IF __r IS NOT NULL THEN\n    RETURN __r;\n  END IF;\n',
      e.schema_name, e.intercept_function), '' ORDER BY e.priority, e.schema_name), ''),
    COALESCE(string_agg(format('jsonb_build_object(%L, %L, %L, %s)', 'schema', e.schema_name, 'info',
      COALESCE(format('%I.%I()', e.schema_name, e.info_function), 'NULL::JSONB')),
      ', ' ORDER BY e.priority, e.schema_name), '')
  INTO __calls, __infos
  FROM lite_posts.intercept_extensions e;

  EXECUTE format($tmpl$
CREATE OR REPLACE FUNCTION lite_posts.intercept(_api TEXT, _method TEXT, _params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  __r JSONB;
BEGIN
%s  CASE _api
    WHEN 'bridge' THEN
      IF _method IN ('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts') THEN
        RETURN lite_posts.serve_bridge(_method, _params, False, 0::SMALLINT);
      ELSIF _method IN ('get_discussion_v2', 'get_post_v2', 'get_ranked_posts_v2', 'get_account_posts_v2') THEN
        RETURN lite_posts.serve_bridge(left(_method, -3), _params, False, 1::SMALLINT);
      END IF;
    WHEN 'condenser_api' THEN
      IF _method = 'get_content' THEN
        RETURN lite_posts.serve_condenser_content(False, _params);
      ELSIF _method = 'get_content_replies' THEN
        RETURN lite_posts.serve_condenser_content(True, _params);
      END IF;
    WHEN 'lite' THEN
      IF _method IN ('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts') THEN
        RETURN lite_posts.serve_bridge(_method, _params, True, 0::SMALLINT);
      ELSIF _method IN ('get_discussion_v2', 'get_post_v2', 'get_ranked_posts_v2', 'get_account_posts_v2') THEN
        RETURN lite_posts.serve_bridge(left(_method, -3), _params, True, 1::SMALLINT);
      ELSIF _method = 'get_profile' THEN
        RETURN lite_posts.get_profile(_params);
      ELSIF _method = 'get_info' THEN
        RETURN lite_posts.get_info(_params);
      END IF;
      RAISE EXCEPTION '%%', hivemind_postgrest_utilities.raise_method_not_found_exception('lite.' || _method);
    ELSE
      NULL;
  END CASE;
  RETURN NULL;
END
$$;
$tmpl$, __calls);

  -- {"schema": ..., "info": <its info function's result, or null>} of every extension, in
  -- dispatch order.
  EXECUTE format($tmpl$
CREATE OR REPLACE FUNCTION lite_posts.extension_infos()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  RETURN jsonb_build_array(%s);
END
$$;
$tmpl$, __infos);

  SELECT value INTO __role FROM lite_posts.app_config WHERE key = 'hivemind_role';
  IF __role IS NOT NULL AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = __role) THEN
    EXECUTE format('GRANT EXECUTE ON FUNCTION lite_posts.intercept(TEXT, TEXT, JSONB), lite_posts.extension_infos() TO %I', __role);
  END IF;
END
$rebuild$;

-- Registers (or re-registers) extension _schema: its _intercept_function
-- (_api TEXT, _method TEXT, _params JSONB) RETURNS JSONB is called before lite_posts' own
-- dispatch (lower _priority first), its optional _info_function() RETURNS JSONB
-- ({"methods": [...], "apps": {...}, "version": ...}) is merged into lite.get_info. Raises,
-- changing nothing, when a function does not exist with that signature. The extension's
-- installer grants hivemind's role USAGE on _schema and EXECUTE on both functions.
CREATE OR REPLACE FUNCTION lite_posts.register_intercept_extension(
  _schema TEXT, _intercept_function TEXT, _info_function TEXT DEFAULT NULL, _priority INT DEFAULT 100)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
  __fn REGPROCEDURE;
BEGIN
  __fn := to_regprocedure(format('%I.%I(text, text, jsonb)', _schema, _intercept_function));
  IF __fn IS NULL OR (SELECT prorettype FROM pg_proc WHERE oid = __fn) <> 'jsonb'::REGTYPE THEN
    RAISE EXCEPTION 'intercept function %.%(TEXT, TEXT, JSONB) RETURNS JSONB does not exist',
      quote_ident(_schema), quote_ident(_intercept_function);
  END IF;
  IF _info_function IS NOT NULL THEN
    __fn := to_regprocedure(format('%I.%I()', _schema, _info_function));
    IF __fn IS NULL OR (SELECT prorettype FROM pg_proc WHERE oid = __fn) <> 'jsonb'::REGTYPE THEN
      RAISE EXCEPTION 'info function %.%() RETURNS JSONB does not exist',
        quote_ident(_schema), quote_ident(_info_function);
    END IF;
  END IF;
  INSERT INTO lite_posts.intercept_extensions (priority, schema_name, intercept_function, info_function)
  VALUES (_priority, _schema, _intercept_function, _info_function)
  ON CONFLICT (schema_name) DO UPDATE
    SET priority = EXCLUDED.priority, intercept_function = EXCLUDED.intercept_function,
        info_function = EXCLUDED.info_function;
  PERFORM lite_posts.rebuild_intercept();
END
$$;

-- Removes extension _schema from the dispatcher (a no-op for one not registered).
CREATE OR REPLACE FUNCTION lite_posts.unregister_intercept_extension(_schema TEXT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $$
BEGIN
  DELETE FROM lite_posts.intercept_extensions WHERE schema_name = _schema;
  PERFORM lite_posts.rebuild_intercept();
END
$$;

-- The dispatcher is always generated, so a reinstall over an existing database keeps every
-- registered extension.
SELECT lite_posts.rebuild_intercept();

-- Grants for the role hivemind's PostgREST runs as, and the switch that turns the seam on
-- (a database default: pooled connections pick it up only when they reconnect; the off
-- switch is `ALTER DATABASE <db> RESET hivemind.lite_intercept`). Set
-- custom.hivemind_role in the same session to apply them (install_app.sh --hivemind-role);
-- a role that does not exist (a HAF without hivemind) is skipped with a warning.
DO $$
DECLARE
  __role TEXT := NULLIF(current_setting('custom.hivemind_role', true), '');
BEGIN
  IF __role IS NULL THEN
    RETURN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = __role) THEN
    RAISE WARNING 'role % does not exist: no lite_posts grants, hivemind.lite_intercept left unchanged', __role;
    RETURN;
  END IF;
  -- rebuild_intercept re-grants the generated functions to it
  INSERT INTO lite_posts.app_config (key, value) VALUES ('hivemind_role', __role)
  ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
  EXECUTE format('GRANT USAGE ON SCHEMA lite_posts TO %I', __role);
  EXECUTE format('GRANT SELECT ON lite_posts.attested_posts, lite_posts.bridge_gates, lite_posts.app_config, lite_posts.lite_profiles, lite_posts.lite_reputations TO %I', __role);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
      lite_posts.intercept(TEXT, TEXT, JSONB),
      lite_posts.serve_bridge(TEXT, JSONB, BOOLEAN, SMALLINT),
      lite_posts.ranked_posts(JSONB, SMALLINT),
      lite_posts.lite_account_posts(JSONB, SMALLINT),
      lite_posts.get_profile(JSONB),
      lite_posts.render_lite_parents(JSONB),
      lite_posts.serve_condenser_content(BOOLEAN, JSONB),
      lite_posts.get_info(JSONB),
      lite_posts.extension_infos(),
      lite_posts.translate_params(JSONB),
      lite_posts.resolve_lite_author(TEXT, TEXT),
      lite_posts.render_discussion(JSONB, BOOLEAN),
      lite_posts.render_posts(JSONB, BOOLEAN),
      lite_posts.render_one(JSONB, BOOLEAN),
      lite_posts.render_post(JSONB, JSONB, BOOLEAN, TEXT, JSONB),
      lite_posts.attested_in(JSONB),
      lite_posts.reputations_in(JSONB),
      lite_posts.drop_grayed_lite(JSONB),
      lite_posts.gray_line(),
      lite_posts.render_base(),
      lite_posts.custom_json_id()
    TO %I', __role);
  EXECUTE format('ALTER DATABASE %I SET hivemind.lite_intercept = %L', current_database(), 'on');
END
$$;
