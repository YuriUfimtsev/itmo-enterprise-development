-- Run against member_db, supplying the earliest k6 setup id with -v since=...
-- k6-<epoch_ms>-new-<iteration>@load.test excludes setup and teardown members.
WITH registrations AS (
    SELECT id, split_part(email, '-', 2)::bigint AS setup_ms
    FROM members
    WHERE email ~ '^k6-[0-9]{13}-new-[0-9]+@load\.test$'
), results AS (
    SELECT r.setup_ms, r.id,
           EXISTS (SELECT 1 FROM subscriptions s WHERE s.member_id = r.id) AS assigned,
           count(a.id) AS visits,
           count(a.id) FILTER (WHERE NOT a.allowed) AS denied
    FROM registrations r
    LEFT JOIN attendances a ON a.member_id = r.id
    WHERE r.setup_ms >= :since
    GROUP BY r.setup_ms, r.id
)
SELECT setup_ms, count(*) AS created,
       count(*) FILTER (WHERE NOT assigned) AS no_plan,
       count(*) FILTER (WHERE assigned AND visits = 0) AS plan_without_visit,
       count(*) FILTER (WHERE visits > 1) AS multiple_visits,
       sum(denied) AS denied
FROM results
GROUP BY setup_ms
ORDER BY setup_ms;
