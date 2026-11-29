-- Demo data for trying the kit locally.
CREATE TABLE users (
  id         serial PRIMARY KEY,
  name       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE orders (
  id         serial PRIMARY KEY,
  user_id    integer NOT NULL REFERENCES users (id),
  amount     numeric(10, 2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO users (name)
SELECT 'user ' || g FROM generate_series(1, 200) AS g;

INSERT INTO orders (user_id, amount)
SELECT (random() * 199)::int + 1, round((random() * 100)::numeric, 2)
FROM generate_series(1, 1000);
