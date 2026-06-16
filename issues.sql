CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SHOW config_file;

-- slowest queries
select
    query,
    calls,
    round(total_exec_time::numeric, 2)  as total_ms,
    round(mean_exec_time::numeric, 2)   as mean_ms,
    rows
from pg_stat_statements
order by total_exec_time desc
limit 10;

-- blocked sessions
select
    blocked.pid             as blocked_pid,
    blocked.query           as blocked_query,
    blocking.pid            as blocking_pid,
    blocking.query          as blocking_query,
    blocked.wait_event
from pg_stat_activity blocked
join pg_stat_activity blocking
    on blocking.pid = any(pg_blocking_pids(blocked.pid))
order by blocked.pid;

-- long-running transactions
select
    pid,
    state,
    now() - xact_start      as duration,
    query
from pg_stat_activity
where xact_start is not null
order by xact_start;

-- lock-waiters
select
    pid,
    wait_event_type,
    wait_event,
    now() - query_start     as waiting_for,
    query
from pg_stat_activity
where wait_event_type = 'lock';

-- dead locks
select
    pid,
    query,
    state
from pg_stat_activity
where query like '%deadlock%'
   or query like '%update customers%';

-- missing indexes
select
    schemaname,
    tablename,
    attname                 as column,
    n_distinct,
    correlation
from pg_stats
where tablename in ('customers', 'orders', 'order_items', 'customer_events_wide')
  and attname in ('email', 'status', 'delivery_city', 'event_type', 'customer_id')
order by tablename, attname;

-- table sizes
select
    relname                                         as table,
    pg_size_pretty(pg_total_relation_size(relid))   as total_size,
    pg_size_pretty(pg_relation_size(relid))         as table_size
from pg_catalog.pg_statio_user_tables
order by pg_total_relation_size(relid) desc;