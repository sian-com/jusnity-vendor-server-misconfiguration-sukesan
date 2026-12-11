-- 教材用の架空データ（実在の人物・企業・システムとは無関係）
-- 委託先が運用する「人事データ保管サーバー」を模した最小構成（solution：多層修正済み）

-- パスワードを bcrypt で保存するため pgcrypto を使う（拡張の作成は postgres が行う）
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 権限層：アプリ接続ロールは非スーパーユーザー。必要な権限だけを後で個別に与える
CREATE ROLE lab_console_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD 'lab_console_demo_pass';

REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE lab_hr_store FROM PUBLIC;
GRANT CONNECT ON DATABASE lab_hr_store TO lab_console_app;
GRANT USAGE ON SCHEMA public TO lab_console_app;

-- 認証層：初期共有アカウントは無効化し、パスワードは平文で持たない
CREATE TABLE console_operators (
    operator_id    SERIAL PRIMARY KEY,
    login_id       TEXT NOT NULL UNIQUE,
    display_name   TEXT NOT NULL,
    password_hash  TEXT NOT NULL,
    is_shared      BOOLEAN NOT NULL DEFAULT FALSE,
    is_active      BOOLEAN NOT NULL DEFAULT TRUE,
    failed_count   INTEGER NOT NULL DEFAULT 0,
    locked_until   TIMESTAMPTZ,
    last_login_at  TIMESTAMPTZ,
    CONSTRAINT shared_account_must_be_inactive CHECK (NOT (is_shared AND is_active))
);

INSERT INTO console_operators (login_id, display_name, password_hash, is_shared, is_active) VALUES
    ('lab_vendor_shared', '導入時の初期共有アカウント（架空・無効化済み）', crypt('lab-initial-0000', gen_salt('bf', 8)), TRUE, FALSE),
    ('lab_ops_a', '委託先運用担当A（架空）', crypt('demo-ops-a-pass-2026', gen_salt('bf', 8)), FALSE, TRUE),
    ('lab_ops_b', '委託先運用担当B（架空）', crypt('demo-ops-b-pass-2026', gen_salt('bf', 8)), FALSE, TRUE);

-- 人事データ（公表された9項目を架空の値で再現。※の項目は一部の人だけに入る）
CREATE TABLE hr_records (
    employee_code             TEXT PRIMARY KEY,
    full_name                 TEXT NOT NULL,
    birth_date                DATE NOT NULL,
    gender                    TEXT NOT NULL,
    phone                     TEXT NOT NULL,
    hire_date                 DATE,
    leave_date                DATE,
    wage_history              JSONB NOT NULL,
    attendance_summary        TEXT NOT NULL,
    leave_reason_code         SMALLINT,
    social_insurance_history  TEXT
);

INSERT INTO hr_records VALUES
    ('E-1001', '山田 太郎', '1990-04-12', '男性', '090-0000-0011', '2019-04-01', NULL,
     '[{"from": "2019-04", "hourly_yen": 1100}, {"from": "2024-04", "hourly_yen": 1250}]',
     '2026-09: 出勤20日 計152時間', NULL, '2019-04 健康保険・厚生年金 加入'),
    ('E-1002', '佐藤 花子', '1995-08-03', '女性', '090-0000-0012', '2021-11-01', '2025-03-31',
     '[{"from": "2021-11", "hourly_yen": 1080}]',
     '2025-03: 出勤12日 計80時間', 2, '2021-11 加入 / 2025-03 喪失'),
    ('E-1003', '鈴木 一郎', '1988-01-20', '男性', '090-0000-0013', NULL, NULL,
     '[{"from": "2022-01", "hourly_yen": 1150}]',
     '2026-09: 出勤8日 計40時間', NULL, NULL),
    ('E-1004', '高橋 美咲', '2001-06-15', '女性', '090-0000-0014', '2023-04-01', '2024-08-31',
     '[{"from": "2023-04", "hourly_yen": 1100}]',
     '2024-08: 出勤10日 計55時間', 1, NULL),
    ('E-1005', '田中 健太', '1999-12-01', '男性', '090-0000-0015', '2022-07-01', NULL,
     '[{"from": "2022-07", "hourly_yen": 1120}, {"from": "2025-04", "hourly_yen": 1200}]',
     '2026-09: 出勤18日 計130時間', NULL, '2022-07 健康保険・厚生年金 加入'),
    ('E-1006', '伊藤 彩', '1993-03-09', '女性', '090-0000-0016', '2020-05-01', '2026-06-30',
     '[{"from": "2020-05", "hourly_yen": 1050}, {"from": "2023-04", "hourly_yen": 1180}]',
     '2026-06: 出勤15日 計98時間', 3, '2020-05 加入 / 2026-06 喪失');

-- 記録層：データ領域へのアクセス記録（氏名・電話番号・パスワードは入れない）
CREATE TABLE console_access_logs (
    log_id          BIGSERIAL PRIMARY KEY,
    occurred_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_login_id  TEXT,
    endpoint_kind   TEXT NOT NULL,
    decision        TEXT NOT NULL,
    returned_count  INTEGER NOT NULL DEFAULT 0,
    client_addr     TEXT
);

-- 権限層：列と操作の単位で最小限だけ与える
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

GRANT SELECT ON hr_records TO lab_console_app;
GRANT SELECT (login_id, password_hash, is_active, failed_count, locked_until) ON console_operators TO lab_console_app;
GRANT UPDATE (failed_count, locked_until, last_login_at) ON console_operators TO lab_console_app;
GRANT INSERT (actor_login_id, endpoint_kind, decision, returned_count, client_addr) ON console_access_logs TO lab_console_app;
GRANT USAGE ON SEQUENCE console_access_logs_log_id_seq TO lab_console_app;
