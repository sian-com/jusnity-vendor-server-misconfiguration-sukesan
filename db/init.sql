-- 教材用の架空データ（実在の人物・企業・システムとは無関係）
-- 委託先が運用する「人事データ保管サーバー」を模した最小構成

-- 設定不備（構成・権限層）：アプリ接続ロールがスーパーユーザーのまま
CREATE ROLE lab_console_app WITH LOGIN SUPERUSER PASSWORD 'lab_console_demo_pass';

-- データ領域の利用者（委託先の運用担当）
-- 設定不備（認証層）：導入時の初期共有アカウントが有効なまま。パスワードは平文で保存
CREATE TABLE console_operators (
    operator_id   SERIAL PRIMARY KEY,
    login_id      TEXT NOT NULL UNIQUE,
    display_name  TEXT NOT NULL,
    password      TEXT NOT NULL,
    is_shared     BOOLEAN NOT NULL DEFAULT FALSE,
    is_active     BOOLEAN NOT NULL DEFAULT TRUE
);

INSERT INTO console_operators (login_id, display_name, password, is_shared, is_active) VALUES
    ('lab_vendor_shared', '導入時の初期共有アカウント（架空）', 'lab-initial-0000', TRUE, TRUE),
    ('lab_ops_a', '委託先運用担当A（架空）', 'demo-ops-a-pass-2026', FALSE, TRUE),
    ('lab_ops_b', '委託先運用担当B（架空）', 'demo-ops-b-pass-2026', FALSE, TRUE);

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

-- アクセス記録の表（main では用意だけされ、アプリは何も書かない）
CREATE TABLE console_access_logs (
    log_id          BIGSERIAL PRIMARY KEY,
    occurred_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_login_id  TEXT,
    endpoint_kind   TEXT NOT NULL,
    decision        TEXT NOT NULL,
    returned_count  INTEGER NOT NULL DEFAULT 0,
    client_addr     TEXT
);
