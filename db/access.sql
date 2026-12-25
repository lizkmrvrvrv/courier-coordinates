-- На обеих площадках. Право записи выдаётся отдельно только активной стороне.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO ingest, reader;
GRANT SELECT ON position_history, current_positions TO reader;
GRANT SELECT ON position_history, current_positions TO ingest;
