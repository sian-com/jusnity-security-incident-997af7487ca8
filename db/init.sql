-- 教材用の架空データ。実在の人物・企業・サービスとは関係ありません。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

-- 遊んでいる利用者（会員とゲスト）。internal_user_id はシステム内で個人を見分けるためのランダムな文字列
CREATE TABLE lab_players (
    player_id        SERIAL PRIMARY KEY,
    display_name     TEXT NOT NULL,
    session_kind     TEXT NOT NULL CHECK (session_kind IN ('member', 'guest')),
    internal_user_id TEXT NOT NULL UNIQUE
        DEFAULT ('iu_' || substr(md5(random()::text || clock_timestamp()::text), 1, 20)),
    player_token     TEXT NOT NULL UNIQUE,
    contact_phone    TEXT,
    contact_email    TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO lab_players (display_name, session_kind, player_token, contact_phone, contact_email) VALUES
    ('山田 太郎', 'member', 'tok_player_yamada', '090-0000-0011', 'taro.yamada@example.invalid'),
    ('佐藤 花子', 'member', 'tok_player_sato',   '090-0000-0022', 'hanako.sato@example.invalid');

-- 計測タグの設定を変える人。platform＝ゲーム配信基盤の運営側、partner＝ゲームの開発・運用を担う側（どちらも架空）
CREATE TABLE lab_operators (
    operator_id    SERIAL PRIMARY KEY,
    display_name   TEXT NOT NULL,
    org            TEXT NOT NULL CHECK (org IN ('platform', 'partner')),
    role           TEXT NOT NULL CHECK (role IN ('tag_editor', 'tag_reviewer')),
    operator_token TEXT NOT NULL UNIQUE
);

INSERT INTO lab_operators (display_name, org, role, operator_token) VALUES
    ('パートナー運用 担当A',   'partner',  'tag_editor',   'tok_partner_editor'),
    ('パートナー運用 責任者B', 'partner',  'tag_reviewer', 'tok_partner_lead'),
    ('配信基盤 審査担当C',     'platform', 'tag_reviewer', 'tok_platform_reviewer');

-- 外部の広告計測ツールへ端末から送る項目の設定変更の履歴。status='applied' のうち最新のものが有効な設定
CREATE TABLE lab_tag_config_changes (
    change_id    SERIAL PRIMARY KEY,
    send_fields  TEXT[] NOT NULL,
    reason       TEXT NOT NULL DEFAULT '',
    submitted_by INTEGER NOT NULL REFERENCES lab_operators (operator_id),
    approved_by  INTEGER REFERENCES lab_operators (operator_id),
    status       TEXT NOT NULL CHECK (status IN ('pending_review', 'applied', 'rejected')),
    submitted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    decided_at   TIMESTAMPTZ
);

INSERT INTO lab_tag_config_changes (send_fields, reason, submitted_by, approved_by, status, submitted_at, decided_at) VALUES
    ('{event,ad_placement,os,session_kind}',
     '初期設定：広告の表示状況の確認に使う項目', 1, 3, 'applied',
     '2021-04-01 10:00:00+09', '2021-04-02 10:00:00+09'),
    ('{event,ad_placement,os,session_kind,internal_user_id}',
     '計測ツールの設定変更：利用者ごとの到達状況も見たい', 1, NULL, 'applied',
     '2024-01-15 18:30:00+09', '2024-01-15 18:30:00+09'),
    -- 是正：本来送る必要のない内部識別子を送信項目から外し、配信基盤側の審査担当が承認した設定を有効にする
    ('{event,ad_placement,os,session_kind}',
     '是正：内部識別子を送信項目から外す', 1, 3, 'applied',
     '2024-02-01 09:00:00+09', '2024-02-01 12:00:00+09');

-- 外部送信の公表に出す送信先と目的（送る項目は有効な計測タグ設定から作るため、item_* 列は使わない）
CREATE TABLE lab_privacy_disclosures (
    disclosure_id SERIAL PRIMARY KEY,
    recipient     TEXT NOT NULL,
    purpose       TEXT NOT NULL,
    item_field    TEXT NOT NULL,
    item_label    TEXT NOT NULL
);

INSERT INTO lab_privacy_disclosures (recipient, purpose, item_field, item_label) VALUES
    ('demo_ad_measure_tool（パートナー企業が利用する外部の広告計測ツール）', '広告の表示状況の確認・分析', 'event',        'ゲーム内のイベント名'),
    ('demo_ad_measure_tool（パートナー企業が利用する外部の広告計測ツール）', '広告の表示状況の確認・分析', 'ad_placement', '広告の表示枠'),
    ('demo_ad_measure_tool（パートナー企業が利用する外部の広告計測ツール）', '広告の表示状況の確認・分析', 'os',           '端末のOSの種類'),
    ('demo_ad_measure_tool（パートナー企業が利用する外部の広告計測ツール）', '広告の表示状況の確認・分析', 'session_kind', 'ログインの種類（会員・ゲスト）');

GRANT SELECT, INSERT ON lab_players TO lab_app;
GRANT SELECT, INSERT, UPDATE ON lab_tag_config_changes TO lab_app;
GRANT SELECT ON lab_operators, lab_privacy_disclosures TO lab_app;
GRANT USAGE, SELECT ON SEQUENCE lab_players_player_id_seq, lab_tag_config_changes_change_id_seq TO lab_app;
