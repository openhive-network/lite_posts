-- lite_posts — hivemind lite-aware wrapper (S3b).
--
-- A serving-time wrapper over hivemind's own `bridge_api_get_discussion` that renders
-- bridged comments under their lite identity, reading the lite_posts.attested_posts view.
-- It makes ZERO edits to hivemind's functions: it calls the stock endpoint and rewrites
-- the returned JSONB. Install it AFTER both hivemind and lite_posts are present in the DB
-- (same HAF cluster); expose the lite_posts schema to PostgREST (or route to it from
-- hivemind's dispatcher) so clients can call it. See
-- docs/investigations/2026-06-25-lite-accounts-hivemind-integration.md (haf repo).
--
-- Two modes (integration doc §5/§7):
--   compat (default, _native=false): apparent author stays the gate L1 account (so every
--     account-name field, link and route keeps working); a short attribution header is
--     injected into the rendered body. Complete, coherent threads; nothing breaks.
--   native (opt-in, _native=true): the caller understands DIDs, so the attested author (and
--     any attested parent / reply reference / result-map key) is rewritten to
--     did:lite:<name>, and author_reputation is set to a neutral default (lite authors have
--     no L1 reputation backing). Same response shape otherwise.
--
-- The "view properly" link points at a community render site: default https://hive.blog,
-- overridable per node via `SET lite_posts.render_base = 'https://…'` (a GUC).

CREATE OR REPLACE FUNCTION lite_posts.bridge_get_discussion(_params JSONB, _native BOOLEAN DEFAULT FALSE)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SET search_path TO lite_posts, hive, hafd, public
AS $$
DECLARE
  __raw   JSONB;
  __remap JSONB;   -- "author/permlink" -> "did:lite:<name>" for attested posts in this result
  __out   JSONB := '{}'::JSONB;
  __k     TEXT;
  __post  JSONB;
  __newk  TEXT;
  __did   TEXT;
  __pkey  TEXT;
  __base  TEXT := COALESCE(current_setting('lite_posts.render_base', true), 'https://hive.blog');
BEGIN
  __raw := hivemind_endpoints.bridge_api_get_discussion(_params);
  IF __raw IS NULL OR __raw = '{}'::JSONB THEN
    RETURN COALESCE(__raw, '{}'::JSONB);
  END IF;

  -- which posts in this result are validly-attested bridged comments (restricted join).
  -- Only a CURRENT attestation counts: a version the gate edited after the lite account
  -- attested renders as unverified gateway content, under the gate. (The e2e harness
  -- checks this against a stubbed hivemind endpoint only, not a synced hivemind.)
  SELECT COALESCE(jsonb_object_agg(kk.key, ap.lite_author_did), '{}'::JSONB)
    INTO __remap
  FROM jsonb_object_keys(__raw) AS kk(key)
  JOIN lite_posts.attested_posts ap
    ON ap.l1_author = split_part(kk.key, '/', 1)
   AND ap.permlink  = split_part(kk.key, '/', 2)
   AND ap.is_current;

  IF __remap = '{}'::JSONB THEN
    RETURN __raw;   -- no lite posts here -> passthrough (identical to stock hivemind)
  END IF;

  FOR __k, __post IN SELECT key, value FROM jsonb_each(__raw) LOOP
    __newk := __k;

    IF _native THEN
      -- self: DID author + rewritten result-map key + synthesized reputation
      IF __remap ? __k THEN
        __did  := __remap ->> __k;
        __post := jsonb_set(__post, '{author}', to_jsonb(__did));
        __post := jsonb_set(__post, '{author_reputation}', to_jsonb(25));  -- lite: neutral default
        __newk := __did || '/' || (__post ->> 'permlink');
      END IF;

      -- parent: if the parent is an attested lite post, show its DID
      IF (__post ? 'parent_author') AND (__post ? 'parent_permlink') THEN
        __pkey := (__post ->> 'parent_author') || '/' || (__post ->> 'parent_permlink');
        IF __remap ? __pkey THEN
          __post := jsonb_set(__post, '{parent_author}', to_jsonb(__remap ->> __pkey));
        END IF;
      END IF;

      -- replies: rewrite any "author/permlink" refs that point to attested lite posts
      IF jsonb_typeof(__post -> 'replies') = 'array' AND jsonb_array_length(__post -> 'replies') > 0 THEN
        __post := jsonb_set(__post, '{replies}', (
          SELECT COALESCE(jsonb_agg(
            CASE WHEN __remap ? ref
                 THEN to_jsonb((__remap ->> ref) || '/' || split_part(ref, '/', 2))
                 ELSE to_jsonb(ref) END), '[]'::JSONB)
          FROM jsonb_array_elements_text(__post -> 'replies') AS ref));
      END IF;

    ELSE
      -- compat (default): keep the gate as apparent author; inject an attribution header
      IF __remap ? __k THEN
        __did  := __remap ->> __k;
        __post := jsonb_set(__post, '{body}', to_jsonb(
          '> Written by lite account **' || split_part(__did, ':', 3)
          || '**, posted via **' || split_part(__k, '/', 1) || '**. '
          || '[View properly](' || __base || COALESCE(__post ->> 'url', '') || ')'
          || E'\n\n' || COALESCE(__post ->> 'body', '')));
      END IF;
    END IF;

    __out := __out || jsonb_build_object(__newk, __post);
  END LOOP;

  RETURN __out;
END
$$;

-- Let the PostgREST/hivemind DB role call the wrapper (schema USAGE is granted by
-- install_app.sh --hivemind-role for attested_posts; repeated here is harmless).
DO $$
BEGIN
  IF current_setting('lite_posts.grant_role', true) IS NOT NULL
     AND current_setting('lite_posts.grant_role', true) <> '' THEN
    EXECUTE format('GRANT USAGE ON SCHEMA lite_posts TO %I', current_setting('lite_posts.grant_role'));
    EXECUTE format('GRANT EXECUTE ON FUNCTION lite_posts.bridge_get_discussion(JSONB, BOOLEAN) TO %I',
                   current_setting('lite_posts.grant_role'));
  END IF;
END
$$;
