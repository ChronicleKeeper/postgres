CREATE TABLE search_smoke_documents (
    id integer PRIMARY KEY,
    content text NOT NULL,
    visible boolean NOT NULL,
    tenant_id integer NOT NULL,
    kind text NOT NULL
);
INSERT INTO search_smoke_documents VALUES
    (1, repeat('dragon ', 40), false, 1, 'compendium'),
    (2, 'A dragon guards the ancient tower.', true, 1, 'compendium'),
    (3, 'A dragon dragon guards the tower.', true, 1, 'compendium'),
    (4, 'A dragon guards ' || repeat('forgotten maps ', 12), true, 1, 'compendium'),
    (5, repeat('dragon ', 40), true, 2, 'compendium'),
    (6, repeat('dragon ', 40), true, 1, 'session'),
    (7, 'A dragon dragon dragon guards the tower.', true, 1, 'compendium');
INSERT INTO search_smoke_documents
    SELECT id, 'A quiet market opens at dawn.', id % 2 = 0, 2, 'session'
    FROM generate_series(100, 399) id;
CREATE INDEX search_smoke_documents_bm25
    ON search_smoke_documents USING bm25 (content) WITH (text_config = 'english');

CREATE TABLE search_smoke_vectors (
    id integer PRIMARY KEY,
    embedding halfvec(3) NOT NULL,
    visible boolean NOT NULL,
    tenant_id integer NOT NULL
);
INSERT INTO search_smoke_vectors VALUES
    (1, '[1,0,0]', false, 1),
    (2, '[1,0.01,0]', true, 1),
    (3, '[1,0.1,0]', true, 1),
    (4, '[1,0.2,0]', true, 1),
    (5, '[1,0.001,0]', true, 2),
    (7, '[1,0.3,0]', true, 1);
INSERT INTO search_smoke_vectors
    SELECT id, ('[' || cos(angle) || ',' || sin(angle) || ',0]')::halfvec,
        id % 2 = 0, 2
    FROM (
        SELECT id, 0.35 + (id - 100) * 5.45 / 299 AS angle
        FROM generate_series(100, 399) id
    ) directions;
CREATE INDEX search_smoke_vectors_hnsw
    ON search_smoke_vectors USING hnsw (embedding halfvec_cosine_ops);

CREATE ROLE search_smoke_reader;
GRANT SELECT ON search_smoke_documents, search_smoke_vectors TO search_smoke_reader;
ALTER TABLE search_smoke_documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE search_smoke_vectors ENABLE ROW LEVEL SECURITY;
CREATE POLICY search_smoke_documents_policy ON search_smoke_documents TO search_smoke_reader
    USING (visible AND tenant_id = (SELECT current_setting('search_smoke.tenant_id')::integer));
CREATE POLICY search_smoke_vectors_policy ON search_smoke_vectors TO search_smoke_reader
    USING (visible AND tenant_id = (SELECT current_setting('search_smoke.tenant_id')::integer));

CREATE TABLE search_smoke_indexes AS
    SELECT c.oid, c.relname, pg_relation_filenode(c.oid) AS filenode
    FROM pg_class c
    WHERE c.relname IN ('search_smoke_documents_bm25', 'search_smoke_vectors_hnsw');

CREATE FUNCTION assert_search_smoke_indexes() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM search_smoke_indexes) <> 2 OR EXISTS (
        SELECT 1 FROM search_smoke_indexes original
        LEFT JOIN pg_class current ON current.oid = original.oid
        LEFT JOIN pg_index state ON state.indexrelid = current.oid
        WHERE current.oid IS NULL
           OR current.relname <> original.relname
           OR pg_relation_filenode(current.oid) IS DISTINCT FROM original.filenode
           OR state.indisvalid IS DISTINCT FROM true
           OR state.indisready IS DISTINCT FROM true
    ) THEN
        RAISE EXCEPTION 'An existing search index was replaced, rebuilt, or invalidated';
    END IF;
END $$;

CREATE FUNCTION assert_search_smoke_plan(statement text, expected_index text, ordered boolean DEFAULT true) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb;
    scan jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, VERBOSE, FORMAT JSON) ' || statement INTO plan;
    scan := jsonb_path_query_first(plan, '$.** ? (@."Index Name" == $name)',
        jsonb_build_object('name', expected_index));
    IF scan IS NULL OR (ordered AND NOT (scan ? 'Order By'))
       OR (scan->>'Actual Loops')::numeric <= 0
       OR (scan->>'Actual Rows')::numeric <= 0 THEN
        RAISE EXCEPTION 'Expected an executed scan of index %, got %', expected_index, plan;
    END IF;
END $$;

CREATE FUNCTION assert_search_smoke_results(use_rls boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    document_filter text;
    statement text;
    expected_ids integer[];
    actual_ids integer[];
    expected_scores double precision[];
    actual_scores double precision[];
    excluded_score double precision;
BEGIN
    IF use_rls AND (current_user <> 'search_smoke_reader'
        OR NOT row_security_active('search_smoke_documents'::regclass)
        OR NOT row_security_active('search_smoke_vectors'::regclass)) THEN
        RAISE EXCEPTION 'RLS smoke assertions require the restricted reader';
    END IF;

    PERFORM set_config('enable_seqscan', 'off', true);

    WITH scores AS MATERIALIZED (
        SELECT id, visible, tenant_id, kind,
            content <@> to_bm25query('dragon', 'search_smoke_documents_bm25') AS score
        FROM search_smoke_documents
    ), ranked AS (
        SELECT id, score FROM scores
        WHERE visible AND tenant_id = 1 AND kind = 'compendium'
        ORDER BY score, id LIMIT 3
    )
    SELECT array_agg(id ORDER BY score, id), array_agg(score ORDER BY score, id)
    INTO expected_ids, expected_scores FROM ranked;
    IF cardinality(expected_ids) IS DISTINCT FROM 3
       OR EXISTS (SELECT 1 FROM unnest(expected_scores) score WHERE score >= 0) THEN
        RAISE EXCEPTION 'BM25 fixture must contain three eligible ranked matches';
    END IF;
    IF NOT use_rls THEN
        SELECT min(content <@> to_bm25query('dragon', 'search_smoke_documents_bm25'))
        INTO excluded_score FROM search_smoke_documents
        WHERE NOT visible OR tenant_id <> 1 OR kind <> 'compendium';
        IF excluded_score IS NULL OR excluded_score >= expected_scores[1] THEN
            RAISE EXCEPTION 'BM25 fixture must exclude a stronger ranking match';
        END IF;
    END IF;

    document_filter := CASE WHEN use_rls THEN 'kind = ''compendium'''
        ELSE 'visible AND tenant_id = 1 AND kind = ''compendium''' END;
    statement := format($query$
        SELECT id, content <@> to_bm25query('dragon', 'search_smoke_documents_bm25') AS score
        FROM search_smoke_documents WHERE %s
        ORDER BY score, id LIMIT 3
    $query$, document_filter);
    PERFORM assert_search_smoke_plan(statement, 'search_smoke_documents_bm25');
    EXECUTE 'SELECT array_agg(id ORDER BY score, id), array_agg(score ORDER BY score, id) FROM ('
        || statement || ') ranked' INTO actual_ids, actual_scores;
    IF actual_ids IS DISTINCT FROM expected_ids OR EXISTS (
        SELECT 1 FROM generate_subscripts(expected_scores, 1) i
        WHERE actual_scores[i] IS NULL
           OR abs(actual_scores[i] - expected_scores[i]) > 0.000001
    ) THEN
        RAISE EXCEPTION 'Filtered BM25 index results %/% differ from standalone scoring %/% (RLS=%)',
            actual_ids, actual_scores, expected_ids, expected_scores, use_rls;
    END IF;

    PERFORM assert_search_smoke_hnsw(use_rls);
END $$;

CREATE FUNCTION assert_search_smoke_hnsw(use_rls boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    vector_filter text;
    statement text;
    expected_ids integer[];
    actual_ids integer[];
    excluded_score double precision;
    nearest_eligible_score double precision;
BEGIN
    IF use_rls AND (current_user <> 'search_smoke_reader'
        OR NOT row_security_active('search_smoke_vectors'::regclass)) THEN
        RAISE EXCEPTION 'RLS HNSW assertions require the restricted reader';
    END IF;
    PERFORM set_config('enable_seqscan', 'off', true);
    PERFORM set_config('hnsw.iterative_scan', 'strict_order', true);
    PERFORM set_config('hnsw.ef_search', '1000', true);

    WITH distances AS MATERIALIZED (
        SELECT id, visible, tenant_id, embedding <=> '[1,0,0]'::halfvec AS distance
        FROM search_smoke_vectors
    ), ranked AS (
        SELECT id, distance FROM distances WHERE visible AND tenant_id = 1
        ORDER BY distance, id LIMIT 3
    )
    SELECT array_agg(id ORDER BY distance, id) INTO expected_ids FROM ranked;
    IF cardinality(expected_ids) IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'HNSW fixture must contain three eligible neighbors';
    END IF;
    IF NOT use_rls THEN
        WITH distances AS MATERIALIZED (
            SELECT visible, tenant_id, embedding <=> '[1,0,0]'::halfvec AS distance
            FROM search_smoke_vectors
        )
        SELECT min(distance) FILTER (WHERE NOT visible OR tenant_id <> 1),
            min(distance) FILTER (WHERE visible AND tenant_id = 1)
        INTO excluded_score, nearest_eligible_score FROM distances;
        IF excluded_score IS NULL OR nearest_eligible_score IS NULL
           OR excluded_score >= nearest_eligible_score THEN
            RAISE EXCEPTION 'HNSW fixture must exclude a closer neighbor (% versus %)',
                excluded_score, nearest_eligible_score;
        END IF;
    END IF;
    vector_filter := CASE WHEN use_rls THEN 'true' ELSE 'visible AND tenant_id = 1' END;
    statement := format($query$
        SELECT id, embedding <=> '[1,0,0]'::halfvec AS distance
        FROM search_smoke_vectors WHERE %s
        ORDER BY distance LIMIT 3
    $query$, vector_filter);
    PERFORM assert_search_smoke_plan(statement, 'search_smoke_vectors_hnsw');
    EXECUTE 'SELECT array_agg(id ORDER BY distance, id) FROM (' || statement || ') ranked'
        INTO actual_ids;
    IF actual_ids IS DISTINCT FROM expected_ids THEN
        RAISE EXCEPTION 'Filtered HNSW results % differ from exact search % (RLS=%)',
            actual_ids, expected_ids, use_rls;
    END IF;
END $$;

ANALYZE search_smoke_documents;
ANALYZE search_smoke_vectors;
