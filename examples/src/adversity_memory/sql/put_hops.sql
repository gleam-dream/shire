INSERT INTO adv_memory.chains (id, hops) VALUES ($1, $2)
ON CONFLICT (id) DO UPDATE SET hops = excluded.hops
