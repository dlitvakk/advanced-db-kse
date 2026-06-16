-- events aggregation (worst seq scan)
explain analyze
select customer_id, event_type, count(*), max(event_time)
from customer_events_wide
where event_time >= now() - interval '180 days'
group by customer_id, event_type
order by count(*) desc
limit 200;

-- orders city + status filter
explain analyze
select * from orders
where delivery_city like '%a%'
  and status = 'paid';

-- heavy join
explain analyze
select c.customer_id, c.full_name,
       count(o.order_id) as orders_count,
       sum(o.total_amount) as revenue
from customers c
join orders o on c.customer_id = o.customer_id
where c.status = 'active'
group by c.customer_id, c.full_name
order by revenue desc
limit 100;

-- cartesian pressure
explain analyze
select count(*)
from customers c
join orders o on o.customer_id = c.customer_id
join customer_events_wide e on e.customer_id = c.customer_id
where c.status in ('active', 'inactive')
  and e.event_time >= now() - interval '90 days';