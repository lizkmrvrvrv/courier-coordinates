-- На резерве выполнять только после изоляции прежнего писателя и отключения подписок.
GRANT INSERT, UPDATE (point_id) ON position_history TO ingest;
GRANT INSERT, UPDATE (ts, lat, lon) ON current_positions TO ingest;
