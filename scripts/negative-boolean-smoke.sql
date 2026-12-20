CREATE TABLE search_smoke_boolean_documents (id integer PRIMARY KEY, content text NOT NULL);
INSERT INTO search_smoke_boolean_documents VALUES
    (1, 'alpha dragon'),
    (2, ''),
    (3, 'the and or'),
    (4, 'beta market');
CREATE INDEX search_smoke_boolean_bm25
    ON search_smoke_boolean_documents USING bm25 (content) WITH (text_config = 'english');
ANALYZE search_smoke_boolean_documents;

CREATE FUNCTION assert_search_smoke_boolean() RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    terms text;
    statement text;
    expected_ids integer[];
    actual_ids integer[];
BEGIN
    PERFORM set_config('default_text_search_config', 'english', true);
    PERFORM set_config('enable_seqscan', 'off', true);
    FOREACH terms IN ARRAY ARRAY['!dragon', 'alpha | !dragon'] LOOP
        SELECT array_agg(id ORDER BY id) INTO expected_ids
        FROM search_smoke_boolean_documents
        WHERE to_tsvector('english', content) @@ to_tsquery('english', terms);
        IF NOT (ARRAY[2, 3] <@ expected_ids) THEN
            RAISE EXCEPTION 'Negative Boolean reference must include empty and stopword-only rows';
        END IF;
        statement := format($query$
            SELECT id FROM search_smoke_boolean_documents
            WHERE content @@ to_tsquery('english', %L)
        $query$, terms);
        PERFORM assert_search_smoke_plan(statement, 'search_smoke_boolean_bm25', false);
        EXECUTE 'SELECT array_agg(id ORDER BY id) FROM (' || statement || ') matches' INTO actual_ids;
        IF actual_ids IS DISTINCT FROM expected_ids THEN
            RAISE EXCEPTION 'Negative Boolean query % returned %, expected %', terms, actual_ids, expected_ids;
        END IF;
    END LOOP;
END $$;
