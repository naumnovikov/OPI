BEGIN;

SET LOCAL ROLE lab_owner;

ALTER TABLE bets.bets
    ADD COLUMN IF NOT EXISTS event_name text,
    ADD COLUMN IF NOT EXISTS outcome_label text;

-- Existing bets have only a reference to the line. Save the current values once.
UPDATE bets.bets AS b
SET event_name = COALESCE(b.event_name, e.home_team || ' — ' || e.away_team),
    outcome_label = COALESCE(b.outcome_label, o.label)
FROM line.outcomes AS o
JOIN line.markets AS m ON m.id = o.market_id
JOIN line.events AS e ON e.id = m.event_id
WHERE b.outcome_id = o.id AND (b.event_name IS NULL OR b.outcome_label IS NULL);

ALTER TABLE bets.bets
    ALTER COLUMN event_name SET NOT NULL,
    ALTER COLUMN outcome_label SET NOT NULL;

CREATE OR REPLACE FUNCTION bets.place_single(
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
    accepted_event_name text;
    accepted_outcome_label text;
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

    SELECT m.status, e.starts_at, o.odds, e.home_team || ' — ' || e.away_team, o.label
    INTO market_status, event_start, current_odds, accepted_event_name, accepted_outcome_label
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

    INSERT INTO bets.bets (client_id, outcome_id, amount, odds, request_id, event_name, outcome_label)
    VALUES (p_client_id, p_outcome_id, p_amount, current_odds, p_request_id, accepted_event_name, accepted_outcome_label)
    RETURNING id INTO new_bet_id;

    PERFORM wallet.debit(p_client_id, new_bet_id, p_amount);

    RETURN QUERY SELECT new_bet_id, true;
END;
$$;

REVOKE ALL ON FUNCTION bets.place_single(bigint, bigint, numeric, numeric, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION bets.place_single(bigint, bigint, numeric, numeric, uuid) TO lab_app;

COMMIT;
