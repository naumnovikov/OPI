\getenv app_password APP_DB_PASSWORD

BEGIN;

CREATE ROLE lab_owner NOLOGIN;
CREATE ROLE lab_app LOGIN PASSWORD :'app_password';
ALTER DATABASE bookmaker OWNER TO lab_owner;
REVOKE ALL ON DATABASE bookmaker FROM PUBLIC;
GRANT CONNECT ON DATABASE bookmaker TO lab_app;
SET LOCAL ROLE lab_owner;

CREATE SCHEMA clients;
CREATE SCHEMA line;
CREATE SCHEMA bets;
CREATE SCHEMA wallet;

CREATE TABLE clients.clients (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ident_status text NOT NULL CHECK (ident_status IN ('verified', 'pending')),
    max_stake numeric(12, 2) NOT NULL CHECK (max_stake > 0)
);

CREATE TABLE line.events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sport text NOT NULL,
    competition text NOT NULL,
    home_team text NOT NULL,
    away_team text NOT NULL,
    starts_at timestamptz NOT NULL
);

CREATE TABLE line.markets (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id bigint NOT NULL UNIQUE REFERENCES line.events(id),
    status text NOT NULL CHECK (status IN ('open', 'suspended'))
);

CREATE TABLE line.outcomes (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    market_id bigint NOT NULL REFERENCES line.markets(id),
    position smallint NOT NULL CHECK (position > 0),
    label text NOT NULL,
    odds numeric(5, 2) NOT NULL CHECK (odds >= 1.01),
    UNIQUE (market_id, position)
);

CREATE TABLE wallet.accounts (
    client_id bigint PRIMARY KEY REFERENCES clients.clients(id),
    balance numeric(12, 2) NOT NULL CHECK (balance >= 0)
);

CREATE TABLE bets.bets (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    client_id bigint NOT NULL REFERENCES clients.clients(id),
    outcome_id bigint NOT NULL REFERENCES line.outcomes(id),
    amount numeric(12, 2) NOT NULL CHECK (amount > 0),
    odds numeric(5, 2) NOT NULL CHECK (odds >= 1.01),
    request_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    UNIQUE (client_id, request_id)
);

CREATE INDEX bets_client_history ON bets.bets(client_id, id DESC);

CREATE TABLE wallet.debits (
    bet_id bigint PRIMARY KEY REFERENCES bets.bets(id),
    amount numeric(12, 2) NOT NULL CHECK (amount > 0),
    created_at timestamptz NOT NULL DEFAULT statement_timestamp()
);

CREATE FUNCTION wallet.debit(p_client_id bigint, p_bet_id bigint, p_amount numeric)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE wallet.accounts
    SET balance = balance - p_amount
    WHERE client_id = p_client_id AND balance >= p_amount;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P1001', MESSAGE = 'insufficient balance';
    END IF;

    INSERT INTO wallet.debits (bet_id, amount) VALUES (p_bet_id, p_amount);
END;
$$;

CREATE FUNCTION bets.place_single(
    p_client_id bigint, p_outcome_id bigint, p_amount numeric, p_odds numeric, p_request_id uuid
)
RETURNS TABLE (bet_id bigint, created boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    client_record clients.clients%ROWTYPE;
    prior_bet bets.bets%ROWTYPE;
    market_status text;
    event_start timestamptz;
    current_odds numeric(5, 2);
    new_bet_id bigint;
BEGIN
    IF p_client_id IS DISTINCT FROM 1
       OR p_outcome_id IS NULL OR p_outcome_id <= 0
       OR p_amount IS NULL OR p_amount <= 0 OR p_amount > 9999999999.99
       OR scale(p_amount) > 2
       OR p_odds IS NULL OR p_odds < 1.01 OR p_odds > 999.99 OR scale(p_odds) > 2
       OR p_request_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid bet parameters';
    END IF;

    -- Serializes balance changes and duplicate requests for this account.
    PERFORM 1 FROM wallet.accounts WHERE client_id = p_client_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P1005', MESSAGE = 'account unavailable';
    END IF;

    SELECT b.* INTO prior_bet
    FROM bets.bets AS b
    WHERE b.client_id = p_client_id AND b.request_id = p_request_id;

    IF FOUND THEN
        IF (prior_bet.outcome_id, prior_bet.amount, prior_bet.odds)
           IS DISTINCT FROM (p_outcome_id, p_amount, p_odds) THEN
            RAISE EXCEPTION USING ERRCODE = 'P1007', MESSAGE = 'request id already used';
        END IF;
        RETURN QUERY SELECT prior_bet.id, false;
        RETURN;
    END IF;

    SELECT c.* INTO client_record FROM clients.clients AS c WHERE c.id = p_client_id FOR SHARE;
    IF client_record.ident_status IS DISTINCT FROM 'verified' THEN
        RAISE EXCEPTION USING ERRCODE = 'P1005', MESSAGE = 'account unavailable';
    END IF;
    IF p_amount > client_record.max_stake THEN
        RAISE EXCEPTION USING ERRCODE = 'P1006', MESSAGE = 'stake exceeds account limit';
    END IF;

    SELECT m.status, e.starts_at, o.odds INTO market_status, event_start, current_odds
    FROM line.outcomes AS o
    JOIN line.markets AS m ON m.id = o.market_id
    JOIN line.events AS e ON e.id = m.event_id
    WHERE o.id = p_outcome_id
    FOR SHARE OF o, m, e;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P1004', MESSAGE = 'outcome not found';
    END IF;
    IF market_status <> 'open' OR event_start <= clock_timestamp() THEN
        RAISE EXCEPTION USING ERRCODE = 'P1002', MESSAGE = 'market closed';
    END IF;
    IF current_odds <> p_odds THEN
        RAISE EXCEPTION USING ERRCODE = 'P1003', MESSAGE = 'odds changed';
    END IF;

    INSERT INTO bets.bets (client_id, outcome_id, amount, odds, request_id)
    VALUES (p_client_id, p_outcome_id, p_amount, current_odds, p_request_id)
    RETURNING id INTO new_bet_id;

    PERFORM wallet.debit(p_client_id, new_bet_id, p_amount);

    RETURN QUERY SELECT new_bet_id, true;
END;
$$;

REVOKE ALL ON FUNCTION wallet.debit(bigint, bigint, numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION bets.place_single(bigint, bigint, numeric, numeric, uuid) FROM PUBLIC;
GRANT USAGE ON SCHEMA clients, line, bets, wallet TO lab_app;
GRANT SELECT ON clients.clients, line.events, line.markets, line.outcomes, wallet.accounts, bets.bets TO lab_app;
GRANT EXECUTE ON FUNCTION bets.place_single(bigint, bigint, numeric, numeric, uuid) TO lab_app;

INSERT INTO clients.clients (ident_status, max_stake) VALUES ('verified', 1500.00);
INSERT INTO wallet.accounts (client_id, balance) VALUES (1, 2500.00);

INSERT INTO line.events (sport, competition, home_team, away_team, starts_at) VALUES
    ('Футбол', 'Кубок Северной лиги', 'Атлас', 'Север', date_trunc('day', now(), 'Europe/Moscow') + interval '2 days 19 hours'),
    ('Хоккей', 'Зимняя серия', 'Волна', 'Полюс', date_trunc('day', now(), 'Europe/Moscow') + interval '3 days 18 hours 30 minutes'),
    ('Баскетбол', 'Городская лига', 'Импульс', 'Вектор', date_trunc('day', now(), 'Europe/Moscow') + interval '4 days 20 hours'),
    ('Футбол', 'Кубок Северной лиги', 'Рубеж', 'Горизонт', date_trunc('day', now(), 'Europe/Moscow') + interval '5 days 17 hours');

INSERT INTO line.markets (event_id, status) VALUES
    (1, 'open'), (2, 'open'), (3, 'open'), (4, 'suspended');

INSERT INTO line.outcomes (market_id, position, label, odds) VALUES
    (1, 1, 'П1', 1.84), (1, 2, 'Ничья', 3.55), (1, 3, 'П2', 4.10),
    (2, 1, 'П1', 2.10), (2, 2, 'Ничья', 3.90), (2, 3, 'П2', 2.75),
    (3, 1, 'П1', 1.72), (3, 2, 'П2', 2.28),
    (4, 1, 'П1', 2.40), (4, 2, 'Ничья', 3.00), (4, 3, 'П2', 3.25);

COMMIT;
