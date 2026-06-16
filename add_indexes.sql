-- events: time range (biggest win - 78MB table, full seq scan)
create index idx_events_event_time
    on customer_events_wide(event_time);

-- events: composite for aggregation query
create index idx_events_customer_type_time
    on customer_events_wide(customer_id, event_type, event_time);

-- orders: status filter
create index idx_orders_status
    on orders(status);

-- orders: composite for city+status query
create index idx_orders_status_city
    on orders(status, delivery_city);

-- customers: status (partial index - only active customers)
create index idx_customers_status_active
    on customers(status)
    where status = 'active';

-- customers: composite for heavy join
create index idx_orders_customer_status
    on orders(customer_id, status);