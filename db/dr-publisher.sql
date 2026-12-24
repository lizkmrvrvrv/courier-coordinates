-- Только на источнике prod, от владельца БД. Метки формируются локально.
CREATE TABLE dr_checkpoints (
    sampled_at timestamptz PRIMARY KEY,
    wal_position pg_lsn NOT NULL
);
GRANT USAGE ON SCHEMA public TO dr_repl;
GRANT SELECT ON position_history, current_positions, dr_checkpoints TO dr_repl;
CREATE PUBLICATION courier_dr FOR TABLE position_history, current_positions, dr_checkpoints;

-- Локальная защита от записи при остановке подписки или самого опроса.
CREATE TABLE dr_lease (
    singleton boolean PRIMARY KEY CHECK (singleton),
    valid_until timestamptz
);
INSERT INTO dr_lease VALUES (true, NULL);
GRANT SELECT ON dr_lease TO ingest;

-- PostgreSQL передаёт прогресс штатным обратным потоком подписки.
-- Только активный слот этого шарда, без обращения к резерву из приложения.
CREATE VIEW dr_progress AS
SELECT confirmed_flush_lsn
FROM pg_catalog.pg_replication_slots
WHERE slot_name = 'courier_dr' AND database = current_database()
  AND plugin = 'pgoutput' AND active;
GRANT SELECT ON dr_progress TO ingest;

-- Отдельная локальная транзакция раз в 5 с, даже при отсутствии S1.
-- Время берём до чтения LSN. Подтверждение старого LSN не продлевает срок.
CREATE FUNCTION dr_tick() RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    sampled timestamptz := clock_timestamp();
    deadline timestamptz;
BEGIN
    INSERT INTO public.dr_checkpoints VALUES (sampled, pg_current_wal_insert_lsn());
    DELETE FROM public.dr_checkpoints WHERE sampled_at < sampled - interval '1 minute';
    SELECT max(c.sampled_at) + interval '45 seconds' INTO deadline
    FROM public.dr_checkpoints c JOIN public.dr_progress s
      ON c.wal_position <= s.confirmed_flush_lsn
    WHERE c.sampled_at BETWEEN sampled - interval '45 seconds' AND sampled;
    UPDATE public.dr_lease SET valid_until = deadline;
    RETURN deadline;
END;
$$;
REVOKE ALL ON FUNCTION dr_tick() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dr_tick() TO ingest;

CREATE FUNCTION require_dr() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM public.dr_lease WHERE valid_until > clock_timestamp()) THEN
        RAISE EXCEPTION 'No recent DR confirmation' USING ERRCODE = '55000';
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER require_dr BEFORE INSERT OR UPDATE ON position_history
    FOR EACH STATEMENT EXECUTE FUNCTION require_dr();
CREATE TRIGGER require_dr BEFORE INSERT OR UPDATE ON current_positions
    FOR EACH STATEMENT EXECUTE FUNCTION require_dr();

-- Отдельный локальный вызов ПОСЛЕ успешного COMMIT. Одна проверка
-- может покрывать несколько уже завершённых транзакций этого шарда.
CREATE FUNCTION dr_ack_ready() RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    barrier pg_lsn := pg_current_wal_insert_lsn();
    deadline timestamptz := clock_timestamp() + interval '70 milliseconds';
    confirmed pg_lsn;
BEGIN
    LOOP
        SELECT confirmed_flush_lsn INTO confirmed FROM public.dr_progress;
        IF confirmed IS NULL OR clock_timestamp() >= deadline THEN
            RETURN false;
        END IF;
        IF confirmed >= barrier THEN
            RETURN EXISTS (SELECT FROM public.dr_lease WHERE valid_until > clock_timestamp());
        END IF;
        PERFORM pg_sleep(0.003);
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION dr_ack_ready() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dr_ack_ready() TO ingest;
