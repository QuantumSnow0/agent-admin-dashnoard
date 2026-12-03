SELECT type, count(*) AS n
FROM public.notifications
GROUP BY type
ORDER BY n DESC;