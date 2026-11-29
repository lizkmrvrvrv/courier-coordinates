CREATE TABLE position_history (
    courier_id uuid NOT NULL,
    point_id uuid NOT NULL,
    ts timestamptz NOT NULL,
    lat double precision NOT NULL CHECK (lat BETWEEN -90 AND 90),
    lon double precision NOT NULL CHECK (lon BETWEEN -180 AND 180),
    speed_mps double precision NOT NULL CHECK (speed_mps >= 0),
    accuracy_m double precision NOT NULL CHECK (accuracy_m >= 0),
    PRIMARY KEY (courier_id, point_id)
);

CREATE INDEX position_history_courier_ts
    ON position_history (courier_id, ts DESC);

CREATE INDEX position_history_ts ON position_history (ts);

CREATE TABLE current_positions (
    courier_id uuid PRIMARY KEY,
    ts timestamptz NOT NULL,
    lat double precision NOT NULL CHECK (lat BETWEEN -90 AND 90),
    lon double precision NOT NULL CHECK (lon BETWEEN -180 AND 180)
);

INSERT INTO position_history (courier_id, point_id, ts, lat, lon, speed_mps, accuracy_m)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (courier_id, point_id) DO UPDATE
SET point_id = EXCLUDED.point_id
RETURNING point_id, ts, lat, lon;

INSERT INTO current_positions (courier_id, ts, lat, lon)
VALUES ($1, $2, $3, $4)
ON CONFLICT (courier_id) DO UPDATE
SET ts = EXCLUDED.ts, lat = EXCLUDED.lat, lon = EXCLUDED.lon
WHERE EXCLUDED.ts > current_positions.ts;

SELECT ts, lat, lon FROM current_positions WHERE courier_id = $1;

SELECT courier_id, ts, lat, lon
FROM current_positions
WHERE lat BETWEEN $1 AND $2 AND lon BETWEEN $3 AND $4
ORDER BY courier_id
LIMIT 500;

SELECT ts, lat, lon FROM position_history
WHERE courier_id = $1 AND ts >= now() - interval '30 minutes' AND ts <= now()
ORDER BY ts, point_id;

SELECT ts, lat, lon FROM position_history
WHERE courier_id = $1 AND ts >= $2 AND ts < $3
ORDER BY ts, point_id;

SELECT count(*) AS point_count, count(DISTINCT courier_id) AS courier_count
FROM position_history
WHERE ts >= $1 AND ts < $2 AND lat BETWEEN $3 AND $4 AND lon BETWEEN $5 AND $6;
