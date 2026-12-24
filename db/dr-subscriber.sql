-- На резерве до создания подписки. Данные и метки приходят одним потоком.
CREATE TABLE dr_checkpoints (
    sampled_at timestamptz PRIMARY KEY,
    wal_position pg_lsn NOT NULL
);
GRANT USAGE ON SCHEMA public TO analytics;
GRANT SELECT ON position_history, current_positions, dr_checkpoints TO analytics;
