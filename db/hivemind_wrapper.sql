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
--     did:lite:<name>, author_reputation a neutral 25, stats.gray false.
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

-- One post object under _attested (as returned by attested_in). Pure: no table access.
CREATE OR REPLACE FUNCTION lite_posts.render_post(_post JSONB, _attested JSONB, _native BOOLEAN, _render_base TEXT)
RETURNS JSONB
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  __key  TEXT := (_post->>'author') || '/' || (_post->>'permlink');
  __lite TEXT := _attested->>__key;
  __pkey TEXT;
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
    _post := jsonb_set(_post, '{author_reputation}', to_jsonb(25));  -- no L1 reputation backs a lite author
    -- a grayed gate must not gray its lite authors' posts; hide / community mute stay as computed
    IF jsonb_typeof(_post->'stats') = 'object' THEN
      _post := jsonb_set(_post, '{stats,gray}', 'false'::JSONB);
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
  __attested JSONB;
  __base     TEXT := lite_posts.render_base();
BEGIN
  IF jsonb_typeof(_posts) IS DISTINCT FROM 'array' THEN
    RETURN _posts;
  END IF;
  __attested := lite_posts.attested_in(_posts);
  IF __attested IS NULL THEN
    RETURN _posts;
  END IF;
  RETURN (SELECT jsonb_agg(lite_posts.render_post(p.post, __attested, _native, __base) ORDER BY p.ord)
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
  __attested JSONB;
  __base     TEXT := lite_posts.render_base();
BEGIN
  IF jsonb_typeof(_discussion) IS DISTINCT FROM 'object' THEN
    RETURN _discussion;
  END IF;
  __attested := lite_posts.attested_in((SELECT jsonb_agg(value) FROM jsonb_each(_discussion)));
  IF __attested IS NULL THEN
    RETURN _discussion;
  END IF;
  RETURN (SELECT jsonb_object_agg(
                   CASE WHEN _native AND __attested ? d.key
                        THEN 'did:lite:' || (__attested->>d.key) || '/' || (d.value->>'permlink')
                        ELSE d.key END,
                   lite_posts.render_post(d.value, __attested, _native, __base))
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

CREATE OR REPLACE FUNCTION lite_posts.serve_bridge(_method TEXT, _params JSONB, _native BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  _params := lite_posts.translate_params(_params);
  CASE _method
    WHEN 'get_discussion' THEN
      RETURN lite_posts.render_discussion(hivemind_endpoints.bridge_api_get_discussion(_params), _native);
    WHEN 'get_post' THEN
      RETURN lite_posts.render_one(hivemind_endpoints.bridge_api_get_post(_params), _native);
    WHEN 'get_ranked_posts' THEN
      RETURN lite_posts.render_posts(hivemind_endpoints.bridge_api_get_ranked_posts(_params), _native);
    WHEN 'get_account_posts' THEN
      RETURN lite_posts.render_posts(hivemind_endpoints.bridge_api_get_account_posts(_params), _native);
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

-- lite.get_info: the capability probe a client runs once per node.
CREATE OR REPLACE FUNCTION lite_posts.get_info(_params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path TO lite_posts, public
AS $$
DECLARE
  __extra TEXT;
BEGIN
  IF jsonb_typeof(_params) = 'object' THEN
    SELECT k INTO __extra FROM jsonb_object_keys(_params) AS k LIMIT 1;
    IF __extra IS NOT NULL THEN
      RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_unexpected_keyword_exception(__extra);
    END IF;
  END IF;
  RETURN jsonb_build_object(
    'version',     (SELECT value FROM app_config WHERE key = 'version'),
    'modes',       jsonb_build_array('compat', 'native'),
    'render_base', render_base(),
    'apps',        jsonb_build_object('posts', custom_json_id()),
    'methods',     jsonb_build_array('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts'));
END
$$;

-- The entry point hivemind's dispatcher calls before its own dispatch. NULL = not handled.
-- The unhandled path is a CASE on the two text arguments with no table access; no SET
-- clause either (all names are qualified), so it stays as cheap as a PL/pgSQL call gets.
CREATE OR REPLACE FUNCTION lite_posts.intercept(_api TEXT, _method TEXT, _params JSONB)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
  CASE _api
    WHEN 'bridge' THEN
      IF _method IN ('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts') THEN
        RETURN lite_posts.serve_bridge(_method, _params, False);
      END IF;
    WHEN 'condenser_api' THEN
      IF _method = 'get_content' THEN
        RETURN lite_posts.serve_condenser_content(False, _params);
      ELSIF _method = 'get_content_replies' THEN
        RETURN lite_posts.serve_condenser_content(True, _params);
      END IF;
    WHEN 'lite' THEN
      IF _method IN ('get_discussion', 'get_post', 'get_ranked_posts', 'get_account_posts') THEN
        RETURN lite_posts.serve_bridge(_method, _params, True);
      ELSIF _method = 'get_info' THEN
        RETURN lite_posts.get_info(_params);
      END IF;
      RAISE EXCEPTION '%', hivemind_postgrest_utilities.raise_method_not_found_exception('lite.' || _method);
    ELSE
      NULL;
  END CASE;
  RETURN NULL;
END
$$;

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
  EXECUTE format('GRANT USAGE ON SCHEMA lite_posts TO %I', __role);
  EXECUTE format('GRANT SELECT ON lite_posts.attested_posts, lite_posts.app_config TO %I', __role);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
      lite_posts.intercept(TEXT, TEXT, JSONB),
      lite_posts.serve_bridge(TEXT, JSONB, BOOLEAN),
      lite_posts.serve_condenser_content(BOOLEAN, JSONB),
      lite_posts.get_info(JSONB),
      lite_posts.translate_params(JSONB),
      lite_posts.resolve_lite_author(TEXT, TEXT),
      lite_posts.render_discussion(JSONB, BOOLEAN),
      lite_posts.render_posts(JSONB, BOOLEAN),
      lite_posts.render_one(JSONB, BOOLEAN),
      lite_posts.render_post(JSONB, JSONB, BOOLEAN, TEXT),
      lite_posts.attested_in(JSONB),
      lite_posts.render_base(),
      lite_posts.custom_json_id()
    TO %I', __role);
  EXECUTE format('ALTER DATABASE %I SET hivemind.lite_intercept = %L', current_database(), 'on');
END
$$;
