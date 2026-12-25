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
