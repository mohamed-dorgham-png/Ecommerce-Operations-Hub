--
-- PostgreSQL database dump
--

\restrict vxHogVXMi2wcRmN1clIip8f8my1EhlksXBdxss9gpDf3sK0FQ4mJHrOe3SFknCK

-- Dumped from database version 16.15 (Debian 16.15-1.pgdg12+2)
-- Dumped by pg_dump version 16.15 (Debian 16.15-1.pgdg12+2)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: fn_po_close_items(); Type: FUNCTION; Schema: public; Owner: n8n_admin
--

CREATE FUNCTION public.fn_po_close_items() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.status IN ('REJECTED','CANCELLED') AND OLD.status IS DISTINCT FROM NEW.status THEN
    UPDATE po_items SET is_active = false WHERE po_id = NEW.id;
  END IF;
  RETURN NEW;
END $$;


ALTER FUNCTION public.fn_po_close_items() OWNER TO n8n_admin;

--
-- Name: fn_process_order(jsonb); Type: FUNCTION; Schema: public; Owner: n8n_admin
--

CREATE FUNCTION public.fn_process_order(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql
    AS $_$
DECLARE
  v_key          text := p->>'idempotency_key';
  v_phone        text := p->'customer'->>'phone';
  v_existing     bigint;
  v_customer_id  bigint;
  v_order_id     bigint;
  v_total        numeric(12,2) := 0;
  v_reasons      jsonb := '[]'::jsonb;
  v_low          jsonb;
  v_skus         text[];
  r              record;
  v_prod         products%ROWTYPE;
BEGIN
  IF v_key IS NULL OR btrim(v_key) = '' THEN
    RAISE EXCEPTION 'idempotency_key is required';
  END IF;

  -- Serialize concurrent requests carrying the same key
  PERFORM pg_advisory_xact_lock(hashtextextended(v_key, 0));

  SELECT id INTO v_existing FROM orders WHERE idempotency_key = v_key;
  IF FOUND THEN
    RETURN jsonb_build_object('status','DUPLICATE','order_id',v_existing,'stock_low','[]'::jsonb);
  END IF;

  -- Defensive structural checks (WF1 already validated; DB is the last line of defence)
  IF v_phone IS NULL OR v_phone !~ '^\+201[0125][0-9]{8}$' THEN
    v_reasons := v_reasons || jsonb_build_object('code','INVALID_PHONE','sku',null,'message','رقم الهاتف غير صالح');
  END IF;
  IF coalesce(btrim(p->>'address'),'') = '' THEN
    v_reasons := v_reasons || jsonb_build_object('code','MISSING_ADDRESS','sku',null,'message','العنوان مطلوب');
  END IF;
  IF jsonb_typeof(p->'items') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'items') = 0 THEN
    v_reasons := v_reasons || jsonb_build_object('code','NO_ITEMS','sku',null,'message','لا توجد بنود في الطلب');
  END IF;
  IF jsonb_array_length(v_reasons) > 0 THEN
    RETURN jsonb_build_object('status','REJECTED','reasons',v_reasons);
  END IF;

  -- Pass 1: lock products in a fixed order (no deadlocks) and check everything
  FOR r IN
    SELECT upper(btrim(i->>'sku')) AS sku, sum((i->>'quantity')::int) AS qty
    FROM jsonb_array_elements(p->'items') i
    GROUP BY 1 ORDER BY 1
  LOOP
    SELECT * INTO v_prod FROM products WHERE sku = r.sku FOR UPDATE;
    IF NOT FOUND THEN
      v_reasons := v_reasons || jsonb_build_object('code','UNKNOWN_SKU','sku',r.sku,'message','المنتج غير موجود: '||r.sku);
    ELSIF NOT v_prod.is_active THEN
      v_reasons := v_reasons || jsonb_build_object('code','INACTIVE_PRODUCT','sku',r.sku,'message','المنتج غير متاح: '||r.sku);
    ELSIF r.qty <= 0 THEN
      v_reasons := v_reasons || jsonb_build_object('code','INVALID_QUANTITY','sku',r.sku,'message','كمية غير صالحة: '||r.sku);
    ELSIF v_prod.stock_qty < r.qty THEN
      v_reasons := v_reasons || jsonb_build_object('code','INSUFFICIENT_STOCK','sku',r.sku,
                    'message','المخزون غير كافٍ: '||r.sku||' (المتاح '||v_prod.stock_qty||')');
    END IF;
  END LOOP;

  IF jsonb_array_length(v_reasons) > 0 THEN
    RETURN jsonb_build_object('status','REJECTED','reasons',v_reasons);
  END IF;

  -- Customer upsert by phone
  INSERT INTO customers (name, phone, email)
  VALUES (nullif(btrim(p->'customer'->>'name'),''), v_phone, nullif(btrim(p->'customer'->>'email'),''))
  ON CONFLICT (phone) DO UPDATE
     SET name  = coalesce(EXCLUDED.name,  customers.name),
         email = coalesce(EXCLUDED.email, customers.email)
  RETURNING id INTO v_customer_id;

  INSERT INTO orders (customer_id, idempotency_key, external_order_id, source, address)
  VALUES (v_customer_id, v_key, nullif(p->>'external_order_id',''),
          coalesce(nullif(p->>'source',''),'unknown'), btrim(p->>'address'))
  RETURNING id INTO v_order_id;

  -- Pass 2: apply (rows are already locked by this transaction)
  FOR r IN
    SELECT upper(btrim(i->>'sku')) AS sku, sum((i->>'quantity')::int) AS qty
    FROM jsonb_array_elements(p->'items') i
    GROUP BY 1 ORDER BY 1
  LOOP
    SELECT * INTO v_prod FROM products WHERE sku = r.sku;

    UPDATE products SET stock_qty = stock_qty - r.qty WHERE id = v_prod.id;

    INSERT INTO order_items (order_id, product_id, sku, quantity, unit_price)
    VALUES (v_order_id, v_prod.id, r.sku, r.qty, v_prod.price);

    INSERT INTO inventory_movements (product_id, order_id, qty_change, reason)
    VALUES (v_prod.id, v_order_id, -r.qty, 'SALE');

    v_total := v_total + v_prod.price * r.qty;
    v_skus  := array_append(v_skus, r.sku);
  END LOOP;

  UPDATE orders SET total_amount = v_total WHERE id = v_order_id;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'product_id', pr.id, 'sku', pr.sku, 'name', pr.name,
           'stock_qty', pr.stock_qty, 'reorder_level', pr.reorder_level)), '[]'::jsonb)
    INTO v_low
    FROM products pr
   WHERE pr.sku = ANY (v_skus) AND pr.stock_qty <= pr.reorder_level;

  RETURN jsonb_build_object('status','CREATED','order_id',v_order_id,
                            'total_amount',v_total,'stock_low',v_low);
END $_$;


ALTER FUNCTION public.fn_process_order(p jsonb) OWNER TO n8n_admin;

--
-- Name: fn_touch_updated_at(); Type: FUNCTION; Schema: public; Owner: n8n_admin
--

CREATE FUNCTION public.fn_touch_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;


ALTER FUNCTION public.fn_touch_updated_at() OWNER TO n8n_admin;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: approvals; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.approvals (
    id bigint NOT NULL,
    po_id bigint NOT NULL,
    manager_telegram_id bigint NOT NULL,
    decision text NOT NULL,
    reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT approvals_decision_check CHECK ((decision = ANY (ARRAY['APPROVED'::text, 'REJECTED'::text, 'DENIED_NOT_ALLOWED'::text])))
);


ALTER TABLE public.approvals OWNER TO n8n_admin;

--
-- Name: approvals_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.approvals ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.approvals_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: audit_log; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.audit_log (
    id bigint NOT NULL,
    entity_type text NOT NULL,
    entity_id bigint,
    action text NOT NULL,
    actor text,
    details jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.audit_log OWNER TO n8n_admin;

--
-- Name: audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.audit_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: customers; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.customers (
    id bigint NOT NULL,
    name text,
    phone text NOT NULL,
    email text,
    telegram_chat_id bigint,
    telegram_opt_in boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT customers_email_chk CHECK (((email IS NULL) OR (email ~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$'::text))),
    CONSTRAINT customers_phone_chk CHECK ((phone ~ '^\+201[0125][0-9]{8}$'::text))
);


ALTER TABLE public.customers OWNER TO n8n_admin;

--
-- Name: customers_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.customers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.customers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: daily_reports; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.daily_reports (
    id bigint NOT NULL,
    report_date date NOT NULL,
    total_orders integer NOT NULL,
    revenue numeric(14,2) NOT NULL,
    rejected_count integer NOT NULL,
    data jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.daily_reports OWNER TO n8n_admin;

--
-- Name: daily_reports_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.daily_reports ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.daily_reports_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: inventory_alerts; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.inventory_alerts (
    id bigint NOT NULL,
    product_id bigint NOT NULL,
    stock_qty integer NOT NULL,
    reorder_level integer NOT NULL,
    status text DEFAULT 'OPEN'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    resolved_at timestamp with time zone,
    notified_at timestamp with time zone,
    CONSTRAINT inventory_alerts_status_check CHECK ((status = ANY (ARRAY['OPEN'::text, 'RESOLVED'::text])))
);


ALTER TABLE public.inventory_alerts OWNER TO n8n_admin;

--
-- Name: inventory_alerts_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.inventory_alerts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.inventory_alerts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: inventory_movements; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.inventory_movements (
    id bigint NOT NULL,
    product_id bigint NOT NULL,
    order_id bigint,
    qty_change integer NOT NULL,
    reason text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inventory_movements_qty_change_check CHECK ((qty_change <> 0)),
    CONSTRAINT inventory_movements_reason_check CHECK ((reason = ANY (ARRAY['SALE'::text, 'RESTOCK'::text, 'ADJUSTMENT'::text, 'CANCELLATION'::text])))
);


ALTER TABLE public.inventory_movements OWNER TO n8n_admin;

--
-- Name: inventory_movements_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.inventory_movements ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.inventory_movements_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: managers; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.managers (
    telegram_id bigint NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.managers OWNER TO n8n_admin;

--
-- Name: manual_tasks; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.manual_tasks (
    id bigint NOT NULL,
    notification_id bigint NOT NULL,
    order_id bigint NOT NULL,
    event_type text NOT NULL,
    reason text,
    message text,
    status text DEFAULT 'OPEN'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    done_at timestamp with time zone,
    CONSTRAINT manual_tasks_status_check CHECK ((status = ANY (ARRAY['OPEN'::text, 'DONE'::text])))
);


ALTER TABLE public.manual_tasks OWNER TO n8n_admin;

--
-- Name: manual_tasks_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.manual_tasks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.manual_tasks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.notifications (
    id bigint NOT NULL,
    order_id bigint NOT NULL,
    event_type text NOT NULL,
    notification_key text NOT NULL,
    status text DEFAULT 'PENDING'::text NOT NULL,
    channel text,
    message text,
    provider_message_id text,
    error_message text,
    sent_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notifications_channel_check CHECK ((channel = ANY (ARRAY['TELEGRAM'::text, 'GMAIL'::text]))),
    CONSTRAINT notifications_event_type_check CHECK ((event_type = ANY (ARRAY['CONFIRMED'::text, 'SHIPPED'::text, 'DELIVERED'::text]))),
    CONSTRAINT notifications_status_check CHECK ((status = ANY (ARRAY['PENDING'::text, 'SENT'::text, 'FAILED'::text, 'MANUAL'::text])))
);


ALTER TABLE public.notifications OWNER TO n8n_admin;

--
-- Name: notifications_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.notifications ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.notifications_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: order_items; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.order_items (
    id bigint NOT NULL,
    order_id bigint NOT NULL,
    product_id bigint NOT NULL,
    sku text NOT NULL,
    quantity integer NOT NULL,
    unit_price numeric(12,2) NOT NULL,
    CONSTRAINT order_items_quantity_check CHECK (((quantity >= 1) AND (quantity <= 10000))),
    CONSTRAINT order_items_unit_price_check CHECK ((unit_price >= (0)::numeric))
);


ALTER TABLE public.order_items OWNER TO n8n_admin;

--
-- Name: order_items_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.order_items ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.order_items_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: orders; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.orders (
    id bigint NOT NULL,
    customer_id bigint NOT NULL,
    idempotency_key text NOT NULL,
    external_order_id text,
    source text NOT NULL,
    address text NOT NULL,
    status text DEFAULT 'CONFIRMED'::text NOT NULL,
    total_amount numeric(12,2) DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT orders_address_check CHECK ((length(btrim(address)) > 0)),
    CONSTRAINT orders_status_check CHECK ((status = ANY (ARRAY['CONFIRMED'::text, 'SHIPPED'::text, 'DELIVERED'::text, 'CANCELLED'::text]))),
    CONSTRAINT orders_total_amount_check CHECK ((total_amount >= (0)::numeric))
);


ALTER TABLE public.orders OWNER TO n8n_admin;

--
-- Name: orders_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.orders ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.orders_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: po_items; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.po_items (
    id bigint NOT NULL,
    po_id bigint NOT NULL,
    product_id bigint NOT NULL,
    quantity integer NOT NULL,
    unit_cost numeric(12,2),
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT po_items_quantity_check CHECK ((quantity > 0))
);


ALTER TABLE public.po_items OWNER TO n8n_admin;

--
-- Name: po_items_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.po_items ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.po_items_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: products; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.products (
    id bigint NOT NULL,
    sku text NOT NULL,
    name text NOT NULL,
    price numeric(12,2) NOT NULL,
    supplier_id bigint,
    stock_qty integer DEFAULT 0 NOT NULL,
    reorder_level integer DEFAULT 0 NOT NULL,
    reorder_qty integer DEFAULT 1 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    cost numeric(12,2),
    CONSTRAINT products_cost_check CHECK ((cost >= (0)::numeric)),
    CONSTRAINT products_price_check CHECK ((price >= (0)::numeric)),
    CONSTRAINT products_reorder_level_check CHECK ((reorder_level >= 0)),
    CONSTRAINT products_reorder_qty_check CHECK ((reorder_qty > 0)),
    CONSTRAINT products_sku_chk CHECK ((sku ~ '^[A-Z0-9-]{3,20}$'::text)),
    CONSTRAINT products_stock_qty_check CHECK ((stock_qty >= 0))
);


ALTER TABLE public.products OWNER TO n8n_admin;

--
-- Name: products_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.products ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.products_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: purchase_orders; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.purchase_orders (
    id bigint NOT NULL,
    supplier_id bigint NOT NULL,
    status text DEFAULT 'DRAFT'::text NOT NULL,
    email_subject text,
    email_body text,
    summary text,
    used_fallback boolean DEFAULT false NOT NULL,
    telegram_message_id bigint,
    rejection_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    po_html text,
    CONSTRAINT purchase_orders_status_check CHECK ((status = ANY (ARRAY['DRAFT'::text, 'PENDING_APPROVAL'::text, 'APPROVED'::text, 'REJECTED'::text, 'SENT'::text, 'FAILED'::text, 'CANCELLED'::text])))
);


ALTER TABLE public.purchase_orders OWNER TO n8n_admin;

--
-- Name: purchase_orders_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.purchase_orders ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.purchase_orders_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: rejected_orders; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.rejected_orders (
    id bigint NOT NULL,
    idempotency_key text,
    external_order_id text,
    source text,
    stage text NOT NULL,
    reasons jsonb NOT NULL,
    payload jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rejected_orders_stage_check CHECK ((stage = ANY (ARRAY['VALIDATION'::text, 'DATABASE'::text])))
);


ALTER TABLE public.rejected_orders OWNER TO n8n_admin;

--
-- Name: rejected_orders_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.rejected_orders ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.rejected_orders_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: suppliers; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.suppliers (
    id bigint NOT NULL,
    name text NOT NULL,
    email text,
    phone text,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT suppliers_email_chk CHECK (((email IS NULL) OR (email ~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$'::text)))
);


ALTER TABLE public.suppliers OWNER TO n8n_admin;

--
-- Name: suppliers_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.suppliers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.suppliers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: v_low_stock; Type: VIEW; Schema: public; Owner: n8n_admin
--

CREATE VIEW public.v_low_stock AS
 SELECT p.id AS product_id,
    p.sku,
    p.name,
    p.stock_qty,
    p.reorder_level,
    p.reorder_qty,
    p.supplier_id,
    s.name AS supplier_name,
    s.email AS supplier_email,
    (EXISTS ( SELECT 1
           FROM public.inventory_alerts a
          WHERE ((a.product_id = p.id) AND (a.status = 'OPEN'::text)))) AS has_open_alert
   FROM (public.products p
     LEFT JOIN public.suppliers s ON ((s.id = p.supplier_id)))
  WHERE (p.is_active AND (p.stock_qty <= p.reorder_level));


ALTER VIEW public.v_low_stock OWNER TO n8n_admin;

--
-- Name: workflow_errors; Type: TABLE; Schema: public; Owner: n8n_admin
--

CREATE TABLE public.workflow_errors (
    id bigint NOT NULL,
    workflow_name text NOT NULL,
    execution_id text,
    node_name text,
    message text,
    order_id text,
    severity text DEFAULT 'ERROR'::text NOT NULL,
    dedup_key text NOT NULL,
    occurrences integer DEFAULT 1 NOT NULL,
    first_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    notified_at timestamp with time zone,
    window_start timestamp with time zone NOT NULL,
    CONSTRAINT workflow_errors_severity_check CHECK ((severity = ANY (ARRAY['WARNING'::text, 'ERROR'::text, 'CRITICAL'::text])))
);


ALTER TABLE public.workflow_errors OWNER TO n8n_admin;

--
-- Name: workflow_errors_id_seq; Type: SEQUENCE; Schema: public; Owner: n8n_admin
--

ALTER TABLE public.workflow_errors ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.workflow_errors_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Data for Name: approvals; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.approvals (id, po_id, manager_telegram_id, decision, reason, created_at) FROM stdin;
1	1	111	APPROVED	\N	2026-12-06 00:21:11.541305+00
2	1	111	APPROVED	RETRY after FAILED	2026-12-06 00:51:24.700184+00
3	2	999	DENIED_NOT_ALLOWED	action APPROVE	2026-12-06 01:08:28.299671+00
\.


--
-- Data for Name: audit_log; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.audit_log (id, entity_type, entity_id, action, actor, details, created_at) FROM stdin;
1	purchase_order	1	PO_APPROVE	111	{"new_status": "APPROVED"}	2026-12-06 00:21:11.541305+00
2	purchase_order	1	PO_SEND_FAILED	WF3b	{"error": "getaddrinfo ENOTFOUND gotenberg"}	2026-12-06 00:21:20.698874+00
3	purchase_order	1	PO_RETRY	111	{"new_status": "APPROVED"}	2026-12-06 00:51:24.700184+00
4	purchase_order	1	PO_SENT	WF3b	{"to": "supplier1@example.com"}	2026-12-06 00:51:48.793248+00
5	purchase_order	2	PO_DENIED_NOT_ALLOWED	999	{"action": "APPROVE"}	2026-12-06 01:08:28.299671+00
\.


--
-- Data for Name: customers; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.customers (id, name, phone, email, telegram_chat_id, telegram_opt_in, created_at, updated_at) FROM stdin;
1	Ali	+201012345678	\N	\N	f	2026-12-05 19:39:01.117445+00	2026-12-05 19:39:01.117445+00
2	Sara	+201112345678	\N	\N	f	2026-12-05 19:58:57.749023+00	2026-12-05 19:58:57.749023+00
3	Omar Hassan	+201201234567	\N	\N	f	2026-12-05 20:15:21.790373+00	2026-12-05 20:15:21.790373+00
4	Mona Ali	+201551234567	mona@example.com	\N	f	2026-12-05 20:37:14.06315+00	2026-12-05 20:37:14.06315+00
5	Karim	+201012349999	\N	\N	f	2026-12-05 20:38:22.927638+00	2026-12-05 20:38:22.927638+00
\.


--
-- Data for Name: daily_reports; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.daily_reports (id, report_date, total_orders, revenue, rejected_count, data, created_at) FROM stdin;
1	2026-12-05	5	10290.00	2	{"summary": {"revenue": 10290, "total_orders": 5, "rejected_count": 2, "avg_order_value": 2058, "cancelled_orders": 0}, "low_stock": [{"sku": "CHG-002", "name": "شاحن سريع", "stock_qty": 3, "po_pending": true, "reorder_level": 5, "supplier_name": "مورد الملحقات"}, {"sku": "PHN-001", "name": "هاتف ذكي", "stock_qty": 4, "po_pending": true, "reorder_level": 5, "supplier_name": "مورد الإلكترونيات"}], "top_products": [{"qty": 6, "sku": "CSE-003", "name": "جراب حماية", "revenue": 540}, {"qty": 5, "sku": "CHG-002", "name": "شاحن سريع", "revenue": 1250}, {"qty": 1, "sku": "PHN-001", "name": "هاتف ذكي", "revenue": 8500}], "rejection_reasons": [{"count": 1, "reason": "المخزون غير كافٍ"}, {"count": 1, "reason": "رقم الهاتف غير صالح (لازم رقم مصري مثل 01012345678)"}, {"count": 1, "reason": "كود المنتج (SKU) غير صالح"}]}	2026-12-06 20:58:39.644867+00
\.


--
-- Data for Name: inventory_alerts; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.inventory_alerts (id, product_id, stock_qty, reorder_level, status, created_at, resolved_at, notified_at) FROM stdin;
1	2	3	5	OPEN	2026-12-05 20:35:35.715758+00	\N	2026-12-05 20:35:35.755523+00
\.


--
-- Data for Name: inventory_movements; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.inventory_movements (id, product_id, order_id, qty_change, reason, created_at) FROM stdin;
1	2	1	-4	SALE	2026-12-05 19:39:01.117445+00
2	2	2	-1	SALE	2026-12-05 19:58:57.749023+00
3	3	3	-3	SALE	2026-12-05 20:15:21.790373+00
4	3	4	-2	SALE	2026-12-05 20:37:14.06315+00
5	1	4	-1	SALE	2026-12-05 20:37:14.06315+00
6	3	5	-1	SALE	2026-12-05 20:38:22.927638+00
\.


--
-- Data for Name: managers; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.managers (telegram_id, name, is_active, created_at) FROM stdin;
111	Test Manager	t	2026-12-05 23:54:37.715864+00
\.


--
-- Data for Name: manual_tasks; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.manual_tasks (id, notification_id, order_id, event_type, reason, message, status, created_at, done_at) FROM stdin;
1	1	3	CONFIRMED	NO_CHANNEL_AVAILABLE (no telegram opt-in/chat_id and no valid email)	مرحبًا Omar Hassan ❤️\n\nتم تأكيد طلبك رقم #3 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 3 — 270.00 جنيه\n\nإجمالي الطلب: 270.00 جنيه\n\nشكرًا لثقتك فينا!	OPEN	2026-12-05 20:15:22.276096+00	\N
2	2	4	CONFIRMED	GMAIL_FAILED_AFTER_3_ATTEMPTS: The credential "Gmail account" needs to be reconnected. (item 0)	مرحبًا Mona Ali ❤️\n\nتم تأكيد طلبك رقم #4 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 2 — 180.00 جنيه\n• هاتف ذكي × 1 — 8,500.00 جنيه\n\nإجمالي الطلب: 8,680.00 جنيه\n\nشكرًا لثقتك فينا!	OPEN	2026-12-05 20:37:21.26731+00	\N
3	3	5	CONFIRMED	NO_CHANNEL_AVAILABLE (no telegram opt-in/chat_id and no valid email)	مرحبًا Karim ❤️\n\nتم تأكيد طلبك رقم #5 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 1 — 90.00 جنيه\n\nإجمالي الطلب: 90.00 جنيه\n\nشكرًا لثقتك فينا!	OPEN	2026-12-05 20:38:23.200875+00	\N
\.


--
-- Data for Name: notifications; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.notifications (id, order_id, event_type, notification_key, status, channel, message, provider_message_id, error_message, sent_at, created_at, updated_at) FROM stdin;
1	3	CONFIRMED	3:CONFIRMED	MANUAL	\N	مرحبًا Omar Hassan ❤️\n\nتم تأكيد طلبك رقم #3 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 3 — 270.00 جنيه\n\nإجمالي الطلب: 270.00 جنيه\n\nشكرًا لثقتك فينا!	\N	NO_CHANNEL_AVAILABLE (no telegram opt-in/chat_id and no valid email)	\N	2026-12-05 20:15:22.168385+00	2026-12-05 20:15:22.276096+00
2	4	CONFIRMED	4:CONFIRMED	MANUAL	\N	مرحبًا Mona Ali ❤️\n\nتم تأكيد طلبك رقم #4 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 2 — 180.00 جنيه\n• هاتف ذكي × 1 — 8,500.00 جنيه\n\nإجمالي الطلب: 8,680.00 جنيه\n\nشكرًا لثقتك فينا!	\N	GMAIL_FAILED_AFTER_3_ATTEMPTS: The credential "Gmail account" needs to be reconnected. (item 0)	\N	2026-12-05 20:37:14.464238+00	2026-12-05 20:37:21.26731+00
3	5	CONFIRMED	5:CONFIRMED	MANUAL	\N	مرحبًا Karim ❤️\n\nتم تأكيد طلبك رقم #5 بنجاح!\n\nتفاصيل الطلب:\n• جراب حماية × 1 — 90.00 جنيه\n\nإجمالي الطلب: 90.00 جنيه\n\nشكرًا لثقتك فينا!	\N	NO_CHANNEL_AVAILABLE (no telegram opt-in/chat_id and no valid email)	\N	2026-12-05 20:38:23.159775+00	2026-12-05 20:38:23.200875+00
\.


--
-- Data for Name: order_items; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.order_items (id, order_id, product_id, sku, quantity, unit_price) FROM stdin;
1	1	2	CHG-002	4	250.00
2	2	2	CHG-002	1	250.00
3	3	3	CSE-003	3	90.00
4	4	3	CSE-003	2	90.00
5	4	1	PHN-001	1	8500.00
6	5	3	CSE-003	1	90.00
\.


--
-- Data for Name: orders; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.orders (id, customer_id, idempotency_key, external_order_id, source, address, status, total_amount, created_at, updated_at) FROM stdin;
1	1	webhook:T-1	T-1	webhook	Mansoura	CONFIRMED	1000.00	2026-12-05 19:39:01.117445+00	2026-12-05 19:39:01.117445+00
2	2	webhook:T-2	T-2	webhook	Cairo	CONFIRMED	250.00	2026-12-05 19:58:57.749023+00	2026-12-05 19:58:57.749023+00
3	3	webhook:T-5	T-5	webhook	Alexandria, Smouha	CONFIRMED	270.00	2026-12-05 20:15:21.790373+00	2026-12-05 20:15:21.790373+00
4	4	webhook:T-6	T-6	webhook	Mansoura, El Gomhoria St	CONFIRMED	8680.00	2026-12-05 20:37:14.06315+00	2026-12-05 20:37:14.06315+00
5	5	sha256:09eabec62b835481c5faa61c02085c0dd3663dd10e503986ce0c5859f4e0852b	\N	webhook	Tanta	CONFIRMED	90.00	2026-12-05 20:38:22.927638+00	2026-12-05 20:38:22.927638+00
\.


--
-- Data for Name: po_items; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.po_items (id, po_id, product_id, quantity, unit_cost, is_active) FROM stdin;
1	1	1	20	6000.00	t
2	2	2	50	150.00	t
\.


--
-- Data for Name: products; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.products (id, sku, name, price, supplier_id, stock_qty, reorder_level, reorder_qty, is_active, created_at, updated_at, cost) FROM stdin;
3	CSE-003	جراب حماية	90.00	2	34	10	100	t	2026-12-05 19:11:01.835233+00	2026-12-05 20:38:22.927638+00	\N
1	PHN-001	هاتف ذكي	8500.00	1	4	5	20	t	2026-12-05 19:11:01.835233+00	2026-12-05 23:54:37.70604+00	6000.00
2	CHG-002	شاحن سريع	250.00	2	3	5	50	t	2026-12-05 19:11:01.835233+00	2026-12-05 23:54:37.713567+00	150.00
\.


--
-- Data for Name: purchase_orders; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.purchase_orders (id, supplier_id, status, email_subject, email_body, summary, used_fallback, telegram_message_id, rejection_reason, created_at, updated_at, po_html) FROM stdin;
2	2	PENDING_APPROVAL	أمر شراء رقم PO-00002	السادة / مورد الملحقات،\nتحية طيبة وبعد،\n\nنرجو التكرم بتوريد الأصناف التالية وفق أمر الشراء رقم PO-00002:\n- شاحن سريع (CHG-002) — الكمية: 50\n\nمرفق ملف PDF بتفاصيل الأمر. برجاء تأكيد الاستلام وموعد التوريد المتوقع.\n\nوتفضلوا بقبول فائق الاحترام،\nقسم المشتريات	أمر شراء PO-00002 للمورد مورد الملحقات: 1 صنف بإجمالي 7,500.00 جنيه	t	\N	\N	2026-12-06 00:10:57.54169+00	2026-12-06 00:11:09.616482+00	<!doctype html><html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>PO-00002</title><style>\nbody{font-family:'Noto Naskh Arabic','Noto Sans Arabic','DejaVu Sans',Arial,sans-serif;color:#1a1a1a;margin:32px;font-size:14px}\nh1{margin:0 0 4px;font-size:26px} .meta{color:#555;margin-bottom:24px}\ntable{width:100%;border-collapse:collapse;margin-top:12px} th,td{border:1px solid #bbb;padding:8px;text-align:right}\nth{background:#f0f0f0} .total{margin-top:16px;text-align:left;font-size:16px;font-weight:bold}\n.foot{margin-top:40px;color:#666;font-size:12px}</style></head><body>\n<h1>أمر شراء</h1>\n<div class="meta">رقم الأمر: <b>PO-00002</b><br>التاريخ: 06/12/2026<br>المورد: <b>مورد الملحقات</b></div>\n<table><thead><tr><th>#</th><th>الكود</th><th>الصنف</th><th>الكمية</th><th>سعر الوحدة</th><th>الإجمالي</th></tr></thead><tbody><tr><td>1</td><td>CHG-002</td><td>شاحن سريع</td><td>50</td><td>150.00</td><td>7,500.00</td></tr></tbody></table>\n<div class="total">إجمالي الأمر: 7,500.00 جنيه</div>\n<div class="foot">صدر آليًا من نظام المشتريات — يُعتمد بعد موافقة المدير.</div></body></html>
1	1	SENT	أمر شراء رقم PO-00001	السادة / مورد الإلكترونيات،\nتحية طيبة وبعد،\n\nنرجو التكرم بتوريد الأصناف التالية وفق أمر الشراء رقم PO-00001:\n- هاتف ذكي (PHN-001) — الكمية: 20\n\nمرفق ملف PDF بتفاصيل الأمر. برجاء تأكيد الاستلام وموعد التوريد المتوقع.\n\nوتفضلوا بقبول فائق الاحترام،\nقسم المشتريات	أمر شراء PO-00001 للمورد مورد الإلكترونيات: 1 صنف بإجمالي 120,000.00 جنيه	t	\N	\N	2026-12-06 00:10:44.25284+00	2026-12-06 00:51:48.793248+00	<!doctype html><html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>PO-00001</title><style>\nbody{font-family:'Noto Naskh Arabic','Noto Sans Arabic','DejaVu Sans',Arial,sans-serif;color:#1a1a1a;margin:32px;font-size:14px}\nh1{margin:0 0 4px;font-size:26px} .meta{color:#555;margin-bottom:24px}\ntable{width:100%;border-collapse:collapse;margin-top:12px} th,td{border:1px solid #bbb;padding:8px;text-align:right}\nth{background:#f0f0f0} .total{margin-top:16px;text-align:left;font-size:16px;font-weight:bold}\n.foot{margin-top:40px;color:#666;font-size:12px}</style></head><body>\n<h1>أمر شراء</h1>\n<div class="meta">رقم الأمر: <b>PO-00001</b><br>التاريخ: 06/12/2026<br>المورد: <b>مورد الإلكترونيات</b></div>\n<table><thead><tr><th>#</th><th>الكود</th><th>الصنف</th><th>الكمية</th><th>سعر الوحدة</th><th>الإجمالي</th></tr></thead><tbody><tr><td>1</td><td>PHN-001</td><td>هاتف ذكي</td><td>20</td><td>6,000.00</td><td>120,000.00</td></tr></tbody></table>\n<div class="total">إجمالي الأمر: 120,000.00 جنيه</div>\n<div class="foot">صدر آليًا من نظام المشتريات — يُعتمد بعد موافقة المدير.</div></body></html>
\.


--
-- Data for Name: rejected_orders; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.rejected_orders (id, idempotency_key, external_order_id, source, stage, reasons, payload, created_at) FROM stdin;
1	webhook:T-4	T-4	webhook	VALIDATION	["رقم الهاتف غير صالح (لازم رقم مصري مثل 01012345678)", "بند 1: كود المنتج (SKU) غير صالح"]	{"name": "Sara", "items": [{"sku": "x", "quantity": 1}], "phone": "123", "address": "Cairo", "external_order_id": "T-4"}	2026-12-05 19:46:20.647501+00
2	webhook:T-3	T-3	webhook	DATABASE	[{"sku": "CHG-002", "code": "INSUFFICIENT_STOCK", "message": "المخزون غير كافٍ: CHG-002 (المتاح 4)"}]	{"name": "Sara", "items": [{"sku": "chg-002", "quantity": 99}], "phone": "01112345678", "address": "Cairo", "external_order_id": "T-3"}	2026-12-05 19:47:16.821898+00
\.


--
-- Data for Name: suppliers; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.suppliers (id, name, email, phone, is_active, created_at, updated_at) FROM stdin;
1	مورد الإلكترونيات	supplier1@example.com	\N	t	2026-12-05 19:11:01.829981+00	2026-12-05 19:11:01.829981+00
2	مورد الملحقات	supplier2@example.com	\N	t	2026-12-05 19:11:01.829981+00	2026-12-05 19:11:01.829981+00
\.


--
-- Data for Name: workflow_errors; Type: TABLE DATA; Schema: public; Owner: n8n_admin
--

COPY public.workflow_errors (id, workflow_name, execution_id, node_name, message, order_id, severity, dedup_key, occurrences, first_seen_at, last_seen_at, notified_at, window_start) FROM stdin;
1	WF1 - Order Processing	231	Raise Error - DB Unavailable	WF1 CRITICAL DB_UNAVAILABLE key=webhook:T-1	key=webhook:T-1	CRITICAL	58580babe70aa457e9cdd596e7260b75	1	2026-12-07 11:34:09.034418+00	2026-12-07 11:34:09.034418+00	2026-12-07 11:34:09.218127+00	2026-12-07 11:30:00+00
2	WF1 - Order Processing	231	Raise Error - DB Unavailable	WF1 CRITICAL DB_UNAVAILABLE key=webhook:T-1	key=webhook:T-1	CRITICAL	58580babe70aa457e9cdd596e7260b75	2	2026-12-07 12:30:16.326065+00	2026-12-07 12:30:36.754134+00	2026-12-07 12:30:16.731294+00	2026-12-07 12:30:00+00
\.


--
-- Name: approvals_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.approvals_id_seq', 3, true);


--
-- Name: audit_log_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.audit_log_id_seq', 5, true);


--
-- Name: customers_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.customers_id_seq', 5, true);


--
-- Name: daily_reports_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.daily_reports_id_seq', 3, true);


--
-- Name: inventory_alerts_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.inventory_alerts_id_seq', 1, true);


--
-- Name: inventory_movements_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.inventory_movements_id_seq', 6, true);


--
-- Name: manual_tasks_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.manual_tasks_id_seq', 3, true);


--
-- Name: notifications_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.notifications_id_seq', 3, true);


--
-- Name: order_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.order_items_id_seq', 6, true);


--
-- Name: orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.orders_id_seq', 5, true);


--
-- Name: po_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.po_items_id_seq', 2, true);


--
-- Name: products_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.products_id_seq', 3, true);


--
-- Name: purchase_orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.purchase_orders_id_seq', 2, true);


--
-- Name: rejected_orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.rejected_orders_id_seq', 2, true);


--
-- Name: suppliers_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.suppliers_id_seq', 2, true);


--
-- Name: workflow_errors_id_seq; Type: SEQUENCE SET; Schema: public; Owner: n8n_admin
--

SELECT pg_catalog.setval('public.workflow_errors_id_seq', 3, true);


--
-- Name: approvals approvals_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.approvals
    ADD CONSTRAINT approvals_pkey PRIMARY KEY (id);


--
-- Name: audit_log audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.audit_log
    ADD CONSTRAINT audit_log_pkey PRIMARY KEY (id);


--
-- Name: customers customers_phone_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_phone_key UNIQUE (phone);


--
-- Name: customers customers_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (id);


--
-- Name: daily_reports daily_reports_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.daily_reports
    ADD CONSTRAINT daily_reports_pkey PRIMARY KEY (id);


--
-- Name: daily_reports daily_reports_report_date_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.daily_reports
    ADD CONSTRAINT daily_reports_report_date_key UNIQUE (report_date);


--
-- Name: inventory_alerts inventory_alerts_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.inventory_alerts
    ADD CONSTRAINT inventory_alerts_pkey PRIMARY KEY (id);


--
-- Name: inventory_movements inventory_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.inventory_movements
    ADD CONSTRAINT inventory_movements_pkey PRIMARY KEY (id);


--
-- Name: managers managers_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.managers
    ADD CONSTRAINT managers_pkey PRIMARY KEY (telegram_id);


--
-- Name: manual_tasks manual_tasks_notification_id_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.manual_tasks
    ADD CONSTRAINT manual_tasks_notification_id_key UNIQUE (notification_id);


--
-- Name: manual_tasks manual_tasks_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.manual_tasks
    ADD CONSTRAINT manual_tasks_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_notification_key_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_notification_key_key UNIQUE (notification_key);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: order_items order_items_order_id_product_id_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_product_id_key UNIQUE (order_id, product_id);


--
-- Name: order_items order_items_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_pkey PRIMARY KEY (id);


--
-- Name: orders orders_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (id);


--
-- Name: po_items po_items_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.po_items
    ADD CONSTRAINT po_items_pkey PRIMARY KEY (id);


--
-- Name: po_items po_items_po_id_product_id_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.po_items
    ADD CONSTRAINT po_items_po_id_product_id_key UNIQUE (po_id, product_id);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: products products_sku_key; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_sku_key UNIQUE (sku);


--
-- Name: purchase_orders purchase_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_pkey PRIMARY KEY (id);


--
-- Name: rejected_orders rejected_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.rejected_orders
    ADD CONSTRAINT rejected_orders_pkey PRIMARY KEY (id);


--
-- Name: suppliers suppliers_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_pkey PRIMARY KEY (id);


--
-- Name: workflow_errors workflow_errors_pkey; Type: CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.workflow_errors
    ADD CONSTRAINT workflow_errors_pkey PRIMARY KEY (id);


--
-- Name: idx_approvals_po; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_approvals_po ON public.approvals USING btree (po_id);


--
-- Name: idx_audit_entity; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_audit_entity ON public.audit_log USING btree (entity_type, entity_id);


--
-- Name: idx_movements_product; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_movements_product ON public.inventory_movements USING btree (product_id, created_at);


--
-- Name: idx_notifications_pending; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_notifications_pending ON public.notifications USING btree (created_at) WHERE (status = 'PENDING'::text);


--
-- Name: idx_order_items_product; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_order_items_product ON public.order_items USING btree (product_id);


--
-- Name: idx_orders_created_at; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_orders_created_at ON public.orders USING btree (created_at);


--
-- Name: idx_orders_customer; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_orders_customer ON public.orders USING btree (customer_id);


--
-- Name: idx_po_status; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_po_status ON public.purchase_orders USING btree (status);


--
-- Name: idx_products_supplier; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_products_supplier ON public.products USING btree (supplier_id);


--
-- Name: idx_rejected_created_at; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_rejected_created_at ON public.rejected_orders USING btree (created_at);


--
-- Name: idx_wf_errors_dedup; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE INDEX idx_wf_errors_dedup ON public.workflow_errors USING btree (dedup_key, last_seen_at DESC);


--
-- Name: uq_alert_open_per_product; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE UNIQUE INDEX uq_alert_open_per_product ON public.inventory_alerts USING btree (product_id) WHERE (status = 'OPEN'::text);


--
-- Name: uq_po_item_open_per_product; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE UNIQUE INDEX uq_po_item_open_per_product ON public.po_items USING btree (product_id) WHERE is_active;


--
-- Name: uq_wf_errors_dedup_window; Type: INDEX; Schema: public; Owner: n8n_admin
--

CREATE UNIQUE INDEX uq_wf_errors_dedup_window ON public.workflow_errors USING btree (dedup_key, window_start);


--
-- Name: purchase_orders trg_po_close_items; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_po_close_items AFTER UPDATE OF status ON public.purchase_orders FOR EACH ROW EXECUTE FUNCTION public.fn_po_close_items();


--
-- Name: customers trg_touch_customers; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_customers BEFORE UPDATE ON public.customers FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: notifications trg_touch_notifications; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_notifications BEFORE UPDATE ON public.notifications FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: orders trg_touch_orders; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_orders BEFORE UPDATE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: products trg_touch_products; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_products BEFORE UPDATE ON public.products FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: purchase_orders trg_touch_purchase_orders; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_purchase_orders BEFORE UPDATE ON public.purchase_orders FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: suppliers trg_touch_suppliers; Type: TRIGGER; Schema: public; Owner: n8n_admin
--

CREATE TRIGGER trg_touch_suppliers BEFORE UPDATE ON public.suppliers FOR EACH ROW EXECUTE FUNCTION public.fn_touch_updated_at();


--
-- Name: approvals approvals_po_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.approvals
    ADD CONSTRAINT approvals_po_id_fkey FOREIGN KEY (po_id) REFERENCES public.purchase_orders(id);


--
-- Name: inventory_alerts inventory_alerts_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.inventory_alerts
    ADD CONSTRAINT inventory_alerts_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: inventory_movements inventory_movements_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.inventory_movements
    ADD CONSTRAINT inventory_movements_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id);


--
-- Name: inventory_movements inventory_movements_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.inventory_movements
    ADD CONSTRAINT inventory_movements_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: manual_tasks manual_tasks_notification_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.manual_tasks
    ADD CONSTRAINT manual_tasks_notification_id_fkey FOREIGN KEY (notification_id) REFERENCES public.notifications(id);


--
-- Name: manual_tasks manual_tasks_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.manual_tasks
    ADD CONSTRAINT manual_tasks_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id);


--
-- Name: notifications notifications_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id);


--
-- Name: order_items order_items_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id) ON DELETE CASCADE;


--
-- Name: order_items order_items_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: orders orders_customer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);


--
-- Name: po_items po_items_po_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.po_items
    ADD CONSTRAINT po_items_po_id_fkey FOREIGN KEY (po_id) REFERENCES public.purchase_orders(id) ON DELETE CASCADE;


--
-- Name: po_items po_items_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.po_items
    ADD CONSTRAINT po_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: products products_supplier_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id);


--
-- Name: purchase_orders purchase_orders_supplier_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: n8n_admin
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id);


--
-- PostgreSQL database dump complete
--

\unrestrict vxHogVXMi2wcRmN1clIip8f8my1EhlksXBdxss9gpDf3sK0FQ4mJHrOe3SFknCK

