-- Complete development installation: schema and optional fictional demo records.
-- Execute once in a NEW PostgreSQL database, using DBeaver Execute SQL Script.
-- Delivery Company module | PostgreSQL 15+ | v2.0
-- Run once in an empty delivery schema, as the database/schema owner.
-- No DROP or changes to Marketplace, Shop or Payment schemas.
BEGIN;
CREATE SCHEMA delivery;

CREATE TABLE delivery.delivery_company (
    company_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_code varchar(30) NOT NULL UNIQUE CHECK (company_code ~ '^[A-Z][A-Z0-9_-]{1,29}$'),
    name varchar(150) NOT NULL CHECK (btrim(name) <> ''),
    phone varchar(30),
    email varchar(254),
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE delivery.delivery_service (
    service_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_id bigint NOT NULL REFERENCES delivery.delivery_company(company_id) ON DELETE RESTRICT,
    service_name varchar(100) NOT NULL CHECK (btrim(service_name) <> ''),
    price numeric(12,3) NOT NULL CHECK (price >= 0 AND price <> 'NaN'::numeric),
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (company_id, service_name)
);

CREATE TABLE delivery.shipment (
    shipment_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    service_id bigint NOT NULL REFERENCES delivery.delivery_service(service_id) ON DELETE RESTRICT,
    shipment_type varchar(25) NOT NULL CHECK (shipment_type IN ('customer_delivery','supplier_delivery')),
    order_reference varchar(100),
    purchase_order_reference varchar(100),
    tracking_number varchar(100) NOT NULL UNIQUE CHECK (tracking_number = btrim(tracking_number) AND tracking_number <> ''),
    pickup_address text NOT NULL CHECK (btrim(pickup_address) <> ''),
    delivery_address text NOT NULL CHECK (btrim(delivery_address) <> ''),
    delivery_fee numeric(12,3) NOT NULL CHECK (delivery_fee >= 0 AND delivery_fee <> 'NaN'::numeric),
    status varchar(25) NOT NULL DEFAULT 'pending' CHECK (status IN (
        'pending','picked_up','in_transit','out_for_delivery','delivered','failed','cancelled','returned')),
    status_note text,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    estimated_delivery_at timestamptz,
    picked_up_at timestamptz,
    delivered_at timestamptz,
    CONSTRAINT shipment_reference_type_check CHECK (
        (shipment_type = 'customer_delivery' AND order_reference IS NOT NULL
         AND order_reference = btrim(order_reference) AND order_reference <> '' AND purchase_order_reference IS NULL)
        OR (shipment_type = 'supplier_delivery' AND purchase_order_reference IS NOT NULL
         AND purchase_order_reference = btrim(purchase_order_reference) AND purchase_order_reference <> '' AND order_reference IS NULL)
    ),
    CONSTRAINT shipment_exception_note_check CHECK (
        status NOT IN ('failed','cancelled','returned') OR (status_note IS NOT NULL AND btrim(status_note) <> '')
    ),
    CONSTRAINT shipment_time_check CHECK (
        updated_at >= created_at
        AND (estimated_delivery_at IS NULL OR estimated_delivery_at >= created_at)
        AND (picked_up_at IS NULL OR picked_up_at >= created_at)
        AND (delivered_at IS NULL OR (picked_up_at IS NOT NULL AND delivered_at >= picked_up_at))
        AND (status <> 'delivered' OR delivered_at IS NOT NULL)
    )
);

CREATE TABLE delivery.shipment_history (
    history_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    shipment_id bigint NOT NULL REFERENCES delivery.shipment(shipment_id) ON DELETE RESTRICT,
    previous_status varchar(25) CHECK (previous_status IN (
        'pending','picked_up','in_transit','out_for_delivery','delivered','failed','cancelled','returned')),
    status varchar(25) NOT NULL CHECK (status IN (
        'pending','picked_up','in_transit','out_for_delivery','delivered','failed','cancelled','returned')),
    date timestamptz NOT NULL DEFAULT clock_timestamp(),
    note text,
    CHECK ((previous_status IS NULL AND status = 'pending') OR
           (previous_status IS NOT NULL AND previous_status <> status))
);

-- Foreign-key and typical search/report indexes. Unique constraints already index codes/tracking.
CREATE INDEX shipment_service_idx ON delivery.shipment(service_id);
CREATE INDEX shipment_order_idx ON delivery.shipment(order_reference) WHERE order_reference IS NOT NULL;
CREATE INDEX shipment_purchase_order_idx ON delivery.shipment(purchase_order_reference) WHERE purchase_order_reference IS NOT NULL;
CREATE INDEX shipment_status_created_idx ON delivery.shipment(status, created_at DESC);
CREATE INDEX shipment_history_lookup_idx ON delivery.shipment_history(shipment_id, date, history_id);

COMMENT ON COLUMN delivery.shipment.order_reference IS 'External Marketplace order identifier; Django validates existence and authorization.';
COMMENT ON COLUMN delivery.shipment.purchase_order_reference IS 'External Shop purchase order identifier; permits multiple partial shipments per purchase order.';
COMMENT ON COLUMN delivery.shipment.tracking_number IS 'Unique platform tracking identifier, not necessarily carrier tracking code.';
COMMENT ON COLUMN delivery.shipment.delivery_fee IS 'Immutable agreed logistics fee in JOD; defaults to current service price on insertion.';
COMMENT ON COLUMN delivery.shipment.delivered_at IS 'First successful delivery timestamp; retained on a later return.';
COMMENT ON COLUMN delivery.shipment_history.date IS 'Time at which the local database recorded the transition.';

-- Prevent reassignment of services to other companies: existing shipment ownership must not drift.
CREATE FUNCTION delivery.guard_service_company() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
        RAISE EXCEPTION 'Service company cannot be changed; create a new service' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER service_company_guard BEFORE UPDATE ON delivery.delivery_service
FOR EACH ROW EXECUTE FUNCTION delivery.guard_service_company();

-- One authoritative workflow shared by SQL clients and Django.
CREATE FUNCTION delivery.is_valid_transition(p_old text, p_new text)
RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE p_old
      WHEN 'pending' THEN p_new IN ('picked_up','cancelled')
      WHEN 'picked_up' THEN p_new IN ('in_transit','failed','returned')
      WHEN 'in_transit' THEN p_new IN ('out_for_delivery','failed','returned')
      WHEN 'out_for_delivery' THEN p_new IN ('delivered','failed','returned')
      WHEN 'failed' THEN p_new IN ('in_transit','out_for_delivery','returned')
      WHEN 'delivered' THEN p_new = 'returned'
      ELSE false END;
$$;

CREATE FUNCTION delivery.guard_shipment() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_price numeric(12,3);
    v_now timestamptz := clock_timestamp();
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status IS DISTINCT FROM 'pending' THEN
            RAISE EXCEPTION 'New shipments must start pending' USING ERRCODE = '23514';
        END IF;
        -- Share locks prevent simultaneous price or activation edits during booking.
        SELECT s.price INTO v_price
        FROM delivery.delivery_service s
        JOIN delivery.delivery_company c ON c.company_id = s.company_id
        WHERE s.service_id = NEW.service_id AND s.is_active AND c.is_active
        FOR SHARE OF s, c;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Delivery service or company missing/inactive' USING ERRCODE = '23514';
        END IF;
        NEW.delivery_fee := COALESCE(NEW.delivery_fee, v_price);
        NEW.created_at := v_now;
        NEW.updated_at := v_now;
        NEW.picked_up_at := NULL;
        NEW.delivered_at := NULL;
        RETURN NEW;
    END IF;

    IF ROW(NEW.shipment_id, NEW.service_id, NEW.shipment_type, NEW.order_reference,
           NEW.purchase_order_reference, NEW.tracking_number, NEW.pickup_address,
           NEW.delivery_address, NEW.delivery_fee, NEW.created_at)
       IS DISTINCT FROM
       ROW(OLD.shipment_id, OLD.service_id, OLD.shipment_type, OLD.order_reference,
           OLD.purchase_order_reference, OLD.tracking_number, OLD.pickup_address,
           OLD.delivery_address, OLD.delivery_fee, OLD.created_at) THEN
        RAISE EXCEPTION 'Booking fields are immutable; cancel pending shipment and rebook if needed' USING ERRCODE = '23514';
    END IF;
    NEW.picked_up_at := OLD.picked_up_at;
    NEW.delivered_at := OLD.delivered_at;
    NEW.updated_at := GREATEST(v_now, OLD.updated_at);
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT COALESCE(delivery.is_valid_transition(OLD.status, NEW.status), false) THEN
            RAISE EXCEPTION 'Invalid shipment status transition: % -> %', OLD.status, NEW.status USING ERRCODE = '23514';
        END IF;
        -- New status must not accidentally inherit the previous event note.
        -- The public update function sets status_note explicitly (NULL for no note).
        IF NEW.status = 'picked_up' THEN NEW.picked_up_at := NEW.updated_at; END IF;
        IF NEW.status = 'delivered' THEN NEW.delivered_at := NEW.updated_at; END IF;
    ELSIF NEW.status_note IS DISTINCT FROM OLD.status_note THEN
        RAISE EXCEPTION 'Status note can only change with status' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER shipment_guard BEFORE INSERT OR UPDATE ON delivery.shipment
FOR EACH ROW EXECUTE FUNCTION delivery.guard_shipment();

CREATE FUNCTION delivery.record_shipment_status() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO delivery.shipment_history(shipment_id, previous_status, status, date, note)
        VALUES (NEW.shipment_id, NULL, NEW.status, NEW.updated_at, NEW.status_note);
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO delivery.shipment_history(shipment_id, previous_status, status, date, note)
        VALUES (NEW.shipment_id, OLD.status, NEW.status, NEW.updated_at, NEW.status_note);
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER shipment_status_history AFTER INSERT OR UPDATE ON delivery.shipment
FOR EACH ROW EXECUTE FUNCTION delivery.record_shipment_status();

-- Audit history is append-only in ordinary DML; no direct manual INSERT through the normal API.
-- Administrative owners can still disable triggers, so this is not a tamper-proof audit store.
CREATE FUNCTION delivery.guard_history() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' AND pg_trigger_depth() = 2 THEN RETURN NEW; END IF;
    RAISE EXCEPTION 'Shipment history is managed automatically' USING ERRCODE = '23514';
END;
$$;
CREATE TRIGGER shipment_history_guard BEFORE INSERT OR UPDATE OR DELETE ON delivery.shipment_history
FOR EACH ROW EXECUTE FUNCTION delivery.guard_history();
CREATE FUNCTION delivery.block_history_truncate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Shipment history cannot be truncated' USING ERRCODE = '23514';
END;
$$;
CREATE TRIGGER shipment_history_no_truncate BEFORE TRUNCATE ON delivery.shipment_history
FOR EACH STATEMENT EXECUTE FUNCTION delivery.block_history_truncate();

-- Optimistic status check: concurrent/stale requests must refresh rather than overwrite.
-- Use parameterized calls from Django; authorization stays in the backend.
CREATE FUNCTION delivery.change_shipment_status(
    p_shipment_id bigint, p_expected_status text, p_new_status text, p_note text DEFAULT NULL
) RETURNS delivery.shipment LANGUAGE plpgsql AS $$
DECLARE v_row delivery.shipment%ROWTYPE;
BEGIN
    IF p_expected_status IS NULL OR p_new_status IS NULL OR p_expected_status = p_new_status THEN
        RAISE EXCEPTION 'A distinct expected and new status are required' USING ERRCODE = '22023';
    END IF;
    UPDATE delivery.shipment SET status = p_new_status, status_note = NULLIF(btrim(p_note), '')
    WHERE shipment_id = p_shipment_id AND status = p_expected_status RETURNING * INTO v_row;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Shipment missing or status changed; refresh and retry' USING ERRCODE = 'P0001';
    END IF;
    RETURN v_row;
END;
$$;

-- Default SELECT view intentionally omits addresses and notes; still authorization required.
CREATE VIEW delivery.shipment_details AS
SELECT sh.shipment_id, sh.tracking_number, sh.shipment_type, sh.order_reference,
       sh.purchase_order_reference, c.company_id, c.company_code, c.name AS company_name,
       s.service_id, s.service_name, sh.delivery_fee, sh.status, sh.created_at,
       sh.updated_at, sh.estimated_delivery_at, sh.picked_up_at, sh.delivered_at
FROM delivery.shipment sh
JOIN delivery.delivery_service s ON s.service_id = sh.service_id
JOIN delivery.delivery_company c ON c.company_id = s.company_id;

CREATE VIEW delivery.active_services AS
SELECT s.service_id, c.company_id, c.company_code, c.name AS company_name, s.service_name, s.price
FROM delivery.delivery_service s JOIN delivery.delivery_company c USING (company_id)
WHERE s.is_active AND c.is_active;

CREATE VIEW delivery.company_summary AS
SELECT c.company_id, c.name AS company_name,
       count(sh.shipment_id) AS total_shipments,
       count(sh.shipment_id) FILTER (WHERE sh.status = 'delivered') AS delivered_shipments,
       count(sh.shipment_id) FILTER (WHERE sh.status IN ('pending','picked_up','in_transit','out_for_delivery','failed')) AS open_shipments,
       count(sh.shipment_id) FILTER (WHERE sh.status IN ('cancelled','returned')) AS closed_exceptions,
       COALESCE(sum(sh.delivery_fee) FILTER (WHERE sh.status = 'delivered'), 0)::numeric AS delivered_fee_total_jod
FROM delivery.delivery_company c
LEFT JOIN delivery.delivery_service s ON s.company_id = c.company_id
LEFT JOIN delivery.shipment sh ON sh.service_id = s.service_id
GROUP BY c.company_id, c.name;
COMMENT ON VIEW delivery.company_summary IS 'Operational fee totals only, not collected payments or recognized revenue.';
COMMIT;

-- Optional fictional data, on a development database only. Run once after 01_schema.sql.
-- No real company, customer, address, phone, price or live carrier integration is implied.
BEGIN;
INSERT INTO delivery.delivery_company(company_code,name,email) VALUES
 ('DEMO_AMMAN','Demo Amman Express','amman@example.invalid'),
 ('DEMO_SUPPLY','Demo Supply Logistics','supply@example.invalid'),
 ('DEMO_REGIONAL','Demo Regional Courier','regional@example.invalid');
INSERT INTO delivery.delivery_service(company_id,service_name,price)
SELECT c.company_id, x.service_name, x.price FROM (VALUES
 ('DEMO_AMMAN','Standard',2.500),('DEMO_AMMAN','Express',4.000),
 ('DEMO_SUPPLY','Bulk Freight',12.000),('DEMO_REGIONAL','Intercity',5.000)
) AS x(company_code,service_name,price) JOIN delivery.delivery_company c USING(company_code);

INSERT INTO delivery.shipment(service_id,shipment_type,order_reference,tracking_number,pickup_address,delivery_address)
SELECT service_id,'customer_delivery','ORD-DEMO-1001','DEMO-TRK-1001','Demo shop, Amman','Demo customer, Amman'
FROM delivery.active_services WHERE company_code='DEMO_AMMAN' AND service_name='Standard';
INSERT INTO delivery.shipment(service_id,shipment_type,order_reference,tracking_number,pickup_address,delivery_address)
SELECT service_id,'customer_delivery','ORD-DEMO-1002','DEMO-TRK-1002','Demo shop, Amman','Demo customer, Amman'
FROM delivery.active_services WHERE company_code='DEMO_AMMAN' AND service_name='Express';
INSERT INTO delivery.shipment(service_id,shipment_type,purchase_order_reference,tracking_number,pickup_address,delivery_address,delivery_fee)
SELECT service_id,'supplier_delivery','PO-DEMO-2001','DEMO-TRK-2001','Demo supplier, Zarqa','Demo supermarket, Amman',14.250
FROM delivery.active_services WHERE company_code='DEMO_SUPPLY' AND service_name='Bulk Freight';
INSERT INTO delivery.shipment(service_id,shipment_type,purchase_order_reference,tracking_number,pickup_address,delivery_address)
SELECT service_id,'supplier_delivery','PO-DEMO-2001','DEMO-TRK-2002','Demo supplier, Zarqa','Demo supermarket, Amman'
FROM delivery.active_services WHERE company_code='DEMO_SUPPLY' AND service_name='Bulk Freight';
INSERT INTO delivery.shipment(service_id,shipment_type,order_reference,tracking_number,pickup_address,delivery_address)
SELECT service_id,'customer_delivery','ORD-DEMO-1003','DEMO-TRK-1003','Demo shop, Irbid','Demo customer, Amman'
FROM delivery.active_services WHERE company_code='DEMO_REGIONAL' AND service_name='Intercity';

-- Each step records history automatically; the supplier order is split over two shipments.
DO $$
DECLARE a bigint; b bigint; c bigint; d bigint;
BEGIN
 SELECT shipment_id INTO STRICT a FROM delivery.shipment WHERE tracking_number='DEMO-TRK-1001';
 SELECT shipment_id INTO STRICT b FROM delivery.shipment WHERE tracking_number='DEMO-TRK-1002';
 SELECT shipment_id INTO STRICT c FROM delivery.shipment WHERE tracking_number='DEMO-TRK-2001';
 SELECT shipment_id INTO STRICT d FROM delivery.shipment WHERE tracking_number='DEMO-TRK-1003';
 PERFORM delivery.change_shipment_status(a,'pending','picked_up');
 PERFORM delivery.change_shipment_status(a,'picked_up','in_transit');
 PERFORM delivery.change_shipment_status(a,'in_transit','out_for_delivery');
 PERFORM delivery.change_shipment_status(a,'out_for_delivery','delivered','Demo delivery completed');
 PERFORM delivery.change_shipment_status(b,'pending','cancelled','Demo customer cancellation');
 PERFORM delivery.change_shipment_status(c,'pending','picked_up');
 PERFORM delivery.change_shipment_status(c,'picked_up','in_transit');
 PERFORM delivery.change_shipment_status(d,'pending','picked_up');
 PERFORM delivery.change_shipment_status(d,'picked_up','in_transit');
 PERFORM delivery.change_shipment_status(d,'in_transit','out_for_delivery');
 PERFORM delivery.change_shipment_status(d,'out_for_delivery','failed','Demo recipient unavailable');
END; $$;
COMMIT;
SELECT * FROM delivery.shipment_details ORDER BY shipment_id;
