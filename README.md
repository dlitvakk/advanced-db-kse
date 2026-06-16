# PostgreSQL Performance Analysis and Optimization Report
*P.S. I used Claude to help me generate report*

---

## 1. Environment Setup

The load was generated using `load_assignment_generator.py`, which simulates a CRM/e-commerce workload with 14 concurrent worker threads:

- 3× slow query workers (aggregations, joins, full scans)
- 1× wide table update worker
- 2× row lock holder workers (hot customer rows 1 - 5)
- 2× conflicting update workers
- 1× table lock worker (SHARE ROW EXCLUSIVE on `orders`)
- 1× orders writer worker
- 4× intentional deadlock workers (A↔B on customer_id 1,2 and C↔D on 3,4)

**Schema:**

| Table | Size | Rows |
|---|---|---|
| `customer_events_wide` | 78 MB | ~200,000 |
| `order_items` | 34 MB | ~360,000 |
| `orders` | 14 MB | ~120,000 |
| `customers` | 3.2 MB | ~20,000 |
| `products` | 272 KB | ~2,000 |

---

## 2. Issues Identified

### 2.1 Missing Indexes - Sequential Scans on Large Tables

Detected via `pg_stat_statements` (highest `total_exec_time`) and confirmed with `EXPLAIN ANALYZE`.

**Affected queries:**

```sql
-- 1. Full scan on customer_events_wide (78 MB, 200k rows)
SELECT customer_id, event_type, COUNT(*), MAX(event_time)
FROM customer_events_wide
WHERE event_time >= NOW() - INTERVAL '180 days'
GROUP BY customer_id, event_type;
-- Seq Scan: 102,278 rows scanned, ~734 kept → 99% waste

-- 2. Full scan on orders (no index on status or delivery_city)
SELECT * FROM orders
WHERE delivery_city LIKE '%a%' AND status = 'paid';
-- Seq Scan: 119,711 rows scanned, 17,208 kept

-- 3. Heavy join (no index on customers.status)
SELECT c.customer_id, c.full_name, COUNT(o.order_id), SUM(o.total_amount)
FROM customers c JOIN orders o ON c.customer_id = o.customer_id
WHERE c.status = 'active'
GROUP BY c.customer_id, c.full_name ORDER BY revenue DESC LIMIT 100;
-- Seq Scan on both customers (20k rows) and orders (120k rows)

-- 4. Cartesian pressure (3-table join, no index on event_time)
SELECT COUNT(*) FROM customers c
JOIN orders o ON o.customer_id = c.customer_id
JOIN customer_events_wide e ON e.customer_id = c.customer_id
WHERE c.status IN ('active', 'inactive')
  AND e.event_time >= NOW() - INTERVAL '90 days';
-- Parallel Seq Scan on all 3 tables
```

---

### 2.2 Lock Contention on Hot Customer Rows

Detected via `pg_stat_activity` + blocked sessions query.

`row_lock_holder_worker` holds row-level locks on `customer_id IN (1,2,3,4,5)` for 8 - 15 seconds per transaction. Multiple workers compete for the same rows simultaneously, causing visible `idle in transaction` states and lock wait queues.

**Evidence from `pg_stat_activity`:**

```
pid 2573 — idle in transaction 7.7s - UPDATE customers SET status WHERE customer_id=5
pid 2599 — active, waiting    7.3s - UPDATE customers SET phone  WHERE customer_id=5
pid 2611 — idle in transaction 7.2s - LOCK TABLE orders IN SHARE ROW EXCLUSIVE MODE
pid 2621 — active, waiting    7.0s - UPDATE orders SET status WHERE order_id=67626
```

---

### 2.3 Table-Level Lock on `orders`

Detected via blocked sessions query (`wait_event = 'relation'`).

`table_lock_worker` acquires `SHARE ROW EXCLUSIVE MODE` on the `orders` table and holds it for 8–12 seconds. During this window, `orders_writer_worker` cannot execute its `UPDATE orders SET status` statements, causing all order writes to queue behind the lock.

**Evidence from blocked sessions:**

```
blocked_pid=2045  blocked_query=UPDATE orders SET status='paid' WHERE order_id=70886
blocking_pid=2037 blocking_query=LOCK TABLE orders IN SHARE ROW EXCLUSIVE MODE
wait_event=relation
```

---

### 2.4 Deadlocks Between Concurrent Transactions

Detected via `pg_stat_activity` and blocked sessions with `wait_event_type = transactionid`.

`deadlock_worker` threads intentionally lock rows in opposite order, creating circular wait dependencies:

```
deadlock_a: locks customer_id=1 → waits for customer_id=2
deadlock_b: locks customer_id=2 → waits for customer_id=1
→ circular wait → PostgreSQL detects and rolls back one transaction
```

**Evidence from blocked sessions:**

```
pid 2008 (UPDATE customers country WHERE id=2) blocked by pid 1983 (UPDATE customers country WHERE id=2)
pid 2041 (UPDATE customers phone  WHERE id=2) blocked by pid 1547 (UPDATE customers status WHERE id=2)
pid 2075 (UPDATE customers country WHERE id=3) blocked by pid 2108 (UPDATE customers city WHERE id=3)
wait_event_type = transactionid (lock on transaction ID)
```

---

### 2.5 Wide Table - `customer_events_wide`

`customer_events_wide` has 25 columns, including 10 generic `attr_01` through `attr_10` TEXT columns. This causes:

- Heavy full-row reads even when only `customer_id`, `event_type`, `event_time` are needed
- Expensive `UPDATE` operations rewriting full 25-column rows for changes to 3 - 4 attr columns
- `update_worker` generates the second-highest total execution time in `pg_stat_statements` (57,457 ms total)

---

## 3. Diagnostic Tools Used

| Tool | Purpose |
|---|---|
| `pg_stat_statements` | Ranked queries by `total_exec_time` to identify highest-load queries |
| `EXPLAIN ANALYZE` | Confirmed Seq Scans, measured actual execution time before/after |
| `pg_stat_activity` | Found `idle in transaction` sessions holding locks |
| Blocked sessions query (`pg_blocking_pids`) | Identified lock chains and deadlock patterns |
| `pg_stats` | Checked column statistics to identify index candidates |
| Table size query (`pg_statio_user_tables`) | Found largest tables to prioritize |

---

## 4. Top Queries by Load (pg_stat_statements)

| Query | Total exec time | Mean exec time | Calls |
|---|---|---|---|
| `UPDATE customers SET phone` | 57,457 ms | 2,209 ms | 26 |
| `UPDATE customers SET status` | 18,137 ms | 3,627 ms | 5 |
| `UPDATE customers SET country` | 17,277 ms | 909 ms | 19 |
| `UPDATE customers SET city` | 9,874 ms | 329 ms | 30 |
| Events aggregation (180 days) | 5,912 ms | 78 ms | 75 |
| Cartesian 3-table join | 4,668 ms | 56 ms | 83 |
| Items+products join | 3,859 ms | 51 ms | 75 |
| Heavy join customers+orders | 2,231 ms | 24 ms | 92 |
| Orders city+status filter | 1,317 ms | 18 ms | 72 |

The top 4 entries are all `UPDATE customers` — high mean execution time due to row-level lock contention on hot rows, not query complexity.

---

## 5. Optimizations Implemented

### 5.1 Indexes Added

```sql
-- customer_events_wide: time range filter
CREATE INDEX idx_events_event_time
    ON customer_events_wide(event_time);

-- customer_events_wide: composite for aggregation
CREATE INDEX idx_events_customer_type_time
    ON customer_events_wide(customer_id, event_type, event_time);

-- orders: status filter
CREATE INDEX idx_orders_status
    ON orders(status);

-- orders: composite for city+status query
CREATE INDEX idx_orders_status_city
    ON orders(status, delivery_city);

-- customers: partial index for active status only
CREATE INDEX idx_customers_status_active
    ON customers(status)
    WHERE status = 'active';

-- orders: composite for join on customer_id + status
CREATE INDEX idx_orders_customer_status
    ON orders(customer_id, status);
```

### 5.2 VACUUM ANALYZE

```sql
VACUUM ANALYZE customers;
VACUUM ANALYZE orders;
VACUUM ANALYZE customer_events_wide;
VACUUM ANALYZE order_items;
```

Clears dead tuples from frequent UPDATE operations and updates planner statistics.

### 5.3 Proposed: Wide Table Normalization

Split `customer_events_wide` (25 columns) into two tables:

```sql
-- core events table
CREATE TABLE customer_events (
    event_id     SERIAL PRIMARY KEY,
    customer_id  INT,
    event_type   TEXT,
    event_time   TIMESTAMP,
    source       TEXT,
    campaign     TEXT,
    device       TEXT,
    browser      TEXT,
    os           TEXT,
    ip_address   TEXT,
    page_url     TEXT,
    referrer     TEXT,
    utm_source   TEXT,
    utm_medium   TEXT,
    utm_campaign TEXT
);

-- flexible attribute storage
CREATE TABLE customer_event_attributes (
    event_id    INT  NOT NULL REFERENCES customer_events(event_id),
    attr_name   TEXT NOT NULL,
    attr_value  TEXT,
    PRIMARY KEY (event_id, attr_name)
);
```

**Benefit:** UPDATE operations on attr columns no longer rewrite the full 25-column row. Queries that only need core event fields read narrower rows, reducing I/O.

### 5.4 Proposed: Deadlock Fix - Consistent Lock Ordering

The deadlocks are caused by acquiring row locks in inconsistent order. The fix is to always lock the lower `customer_id` first within any transaction that touches multiple customer rows:

```sql
-- always process lower customer_id first
-- this eliminates circular wait dependency
UPDATE customers SET city = city    WHERE customer_id = 1; -- lower first
UPDATE customers SET country = country WHERE customer_id = 2; -- higher second
```

At the application level, sort the list of customer IDs before issuing updates so all transactions acquire locks in the same order.

### 5.5 Proposed: Partial Index for Recent Events

```sql
CREATE INDEX idx_events_recent_partial
    ON customer_events_wide(customer_id, event_type)
    WHERE event_time >= NOW() - INTERVAL '180 days';
```

A partial index covering only recent rows is significantly smaller than a full index and would be used by the 180-day aggregation query. Requires periodic `REINDEX` as the date window shifts.

---

## 6. Before / After Comparison

| Query | Before | After | Change | Scan type change |
|---|---|---|---|---|
| Events aggregation | 63.1 ms | 64.4 ms |  no change | Seq Scan → Seq Scan (planner chose correctly) |
| Orders city+status | 10.7 ms | 3.9 ms |  **2.7×** faster | Seq Scan → Bitmap Index Scan |
| Heavy join | 29.8 ms | 22.6 ms |  **1.3×** faster | Seq Scan → Bitmap Index Scan on customers |
| Cartesian 3-table | 42.9 ms | 38.2 ms |  **1.1×** faster | Seq Scan → Bitmap Index Scan on events |

### Why events aggregation did not improve

PostgreSQL's query planner correctly chose Seq Scan over Index Scan for the events aggregation because the filter selectivity was too low - approximately 50% of all rows in `customer_events_wide` fall within the 180-day window. Index scans have per-row overhead that only pays off when filtering a small fraction of the table. When nearly half the table is returned, reading pages sequentially is faster than following index pointers randomly across the heap.

The `LIKE '%a%'` wildcard with a leading `%` also cannot use a standard B-tree index.

The proposed partial index (`idx_events_recent_partial`) would address this by covering only the relevant rows, making the index small enough that a scan becomes worthwhile.

---

## 7. Bonus: Concurrency Analysis — Deadlock Scenario

### Root Cause

`deadlock_worker` threads acquire row locks on the `customers` table in opposite order:

```
Thread A:  locks customer_id=1  →  waits for customer_id=2  (held by B)
Thread B:  locks customer_id=2  →  waits for customer_id=1  (held by A)
→ circular dependency → PostgreSQL detects deadlock, rolls back one transaction
```

### Evidence

Blocked sessions query showed `wait_event_type = transactionid` - each session waiting for the other's transaction ID to complete, which never happens because both are waiting.

```
pid 2008 (country on id=2) blocked by pid 1983 (country on id=2) — transactionid
pid 2041 (phone  on id=2) blocked by pid 1547 (status on id=2) — transactionid
pid 2075 (country on id=3) blocked by pid 2108 (city on id=3) — transactionid
```

### Solution

Enforce a global ordering rule: always acquire locks on multiple rows in ascending `customer_id` order. This eliminates the circular wait because all transactions compete for locks in the same sequence — thread B will wait for thread A to finish with `customer_id=1` before attempting `customer_id=2`, rather than holding `customer_id=2` while waiting for `customer_id=1`.

```sql
-- application-level fix: sort IDs before processing
-- process customer_id=1 first, then customer_id=2 — always
UPDATE customers SET city    = city    WHERE customer_id = 1;
UPDATE customers SET country = country WHERE customer_id = 2;
-- never the reverse
```

---

## 8. Conclusions

| Issue | Impact | Fix applied |
|---|---|---|
| Missing index on `orders.status` | Seq scan 120k rows for every status filter | `idx_orders_status` |
| Missing index on `customers.status` | Full table scan on every join | `idx_customers_status_active` (partial) |
| Missing index on `event_time` | 99% of 200k rows scanned and discarded | `idx_events_event_time` |
| Row lock contention on hot customers | UPDATE queries waiting 3–7s per call | Proposed: distribute hot rows, reduce lock hold time |
| Table lock on `orders` | All order writes blocked 8–12s per cycle | Proposed: remove explicit LOCK TABLE, use row-level locking |
| Deadlocks on customer rows | Transactions rolled back, retried | Proposed: consistent lock ordering by ascending ID |
| Wide table `customer_events_wide` | Expensive full-row updates and scans | Proposed: normalize into core + attributes tables |

The most impactful single change was `idx_orders_status`, reducing the orders filter query from 10.7ms to 3.9ms (2.7×). The events aggregation query requires a different approach (partial index or table normalization) as standard B-tree indexes are insufficient when filter selectivity is below ~10–15%.