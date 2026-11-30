SELECT e.entity_id, e.procode, e.entity_type, e.name,
       sr.series_id, sr.source, sr.field, sr.status, sr.default_start_date,
       MIN(fp.date) AS first_px, MAX(fp.date) AS last_px, COUNT(fp.date) AS n
FROM dim_entity e
JOIN series_registry sr ON sr.entity_id = e.entity_id AND sr.domain = 'prices'
LEFT JOIN fact_prices fp ON fp.series_id = sr.series_id
WHERE e.entity_id IN (
    SELECT entity_id FROM dim_entity_identifiers
    WHERE id_value ILIKE '%<ISIN or codigo_sbs or ticker>%'
    UNION
    SELECT entity_id FROM dim_entity WHERE name ILIKE '%<fund name>%' OR procode ILIKE '%<fund name>%'
)
GROUP BY 1,2,3,4,5,6,7,8,9
ORDER BY e.entity_id, sr.source, sr.field;
