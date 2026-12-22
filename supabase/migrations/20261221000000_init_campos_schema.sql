-- =============================================================================
-- CampOS V2 初期データベーススキーマ（時刻・計算コア仕様対応版）
-- =============================================================================
-- 確定した設計判断:
--   1. courses 削除時の参照整合性:
--      - assignments.course_id は ON DELETE SET NULL（課題は未分類として保護）
--      - timetable_slots.course_id / timetable_overrides.course_id は ON DELETE CASCADE（時間割枠・例外を連動削除）
--   2. サーバー専用テーブル（oauth_tokens / sync_logs / api_audit_logs / api_rate_limits）は
--      RLS有効化＋ポリシーなし（クライアント暗黙全拒否）＋権限REVOKEを前提とし、
--      Edge Functions（service_role）経由でのみ操作する。
--   3. WebClass 連携 Chrome 拡張は V1 と共用せず、V2 専用 Edge Function に集約する。
--   4. 時刻・計算コア仕様として、timetable_slots の4段階＋カスタム内職効率、
--      assignments の課題タイプ上書き、schedule_entries の予定種別・バッファ/疲労上書き、
--      user_settings（個人計算プリセット JSONB）、daily_overrides（日別通学ルート等上書き）を備える。
--
-- 前提:
--   - Supabase 標準の PostgreSQL 15+（gen_random_uuid() および ON DELETE SET NULL (col) 利用可能）
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. 共通トリガー関数（updated_at 自動更新）
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 1. ユーザーデータ系テーブル
-- -----------------------------------------------------------------------------

-- 1-1. terms（学期マスタ）
--   ※ 現行学期の管理は user_settings.active_term_id に一本化
CREATE TABLE IF NOT EXISTS public.terms (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name          text NOT NULL,
  academic_year smallint,
  start_date    date,
  end_date      date,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_terms_id_user UNIQUE (id, user_id),
  CONSTRAINT chk_terms_date_range CHECK (
    start_date IS NULL OR end_date IS NULL OR start_date <= end_date
  )
);

CREATE INDEX IF NOT EXISTS idx_terms_user_id
  ON public.terms (user_id);

CREATE TRIGGER trg_terms_set_updated_at
  BEFORE UPDATE ON public.terms
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-2. courses（科目マスタ）
--   任意列: credits（単位数）, category（科目区分）, grade_score（成績素点）, grade_letter（評語）
CREATE TABLE IF NOT EXISTS public.courses (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id         uuid,
  code            text,
  name            text NOT NULL,
  instructor      text,
  room            text,
  color           text,
  credits         numeric(3, 1),
  category        text,
  grade_score     numeric(5, 2),
  grade_letter    text,
  external_source text,
  external_id     text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_courses_id_user UNIQUE (id, user_id),
  CONSTRAINT uq_courses_user_external UNIQUE (user_id, external_source, external_id),
  CONSTRAINT fk_courses_term_user FOREIGN KEY (term_id, user_id)
    REFERENCES public.terms(id, user_id) ON DELETE SET NULL (term_id),
  CONSTRAINT chk_courses_credits_non_negative CHECK (
    credits IS NULL OR credits >= 0
  ),
  CONSTRAINT chk_courses_grade_score_range CHECK (
    grade_score IS NULL OR (grade_score >= 0 AND grade_score <= 100)
  )
);

CREATE INDEX IF NOT EXISTS idx_courses_user_term
  ON public.courses (user_id, term_id);

CREATE INDEX IF NOT EXISTS idx_courses_term_id
  ON public.courses (term_id);

CREATE TRIGGER trg_courses_set_updated_at
  BEFORE UPDATE ON public.courses
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-3. timetable_slots（通常時間割枠）
--   設計判断: courses 削除時は ON DELETE CASCADE で時間割枠を連動削除する
--   計算仕様: 計算時は multitask_efficiency を正とする（multitask_preset は UI 選択・表示補助）
CREATE TABLE IF NOT EXISTS public.timetable_slots (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                 uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id                 uuid NOT NULL,
  course_id               uuid NOT NULL,
  day_of_week             smallint NOT NULL CHECK (day_of_week BETWEEN 1 AND 7), -- 1=月 .. 7=日
  period                  smallint NOT NULL CHECK (period BETWEEN 1 AND 10),
  start_time              time,
  end_time                time,
  room                    text,
  multitask_preset        text NOT NULL DEFAULT 'none' CHECK (
    multitask_preset IN ('none', 'light', 'standard', 'free', 'custom')
  ),
  -- 計算時は本列（multitask_efficiency）を正とする
  multitask_efficiency    smallint NOT NULL DEFAULT 0 CHECK (
    multitask_efficiency BETWEEN 0 AND 100
  ),
  multitask_max_task_type text NOT NULL DEFAULT 'none' CHECK (
    multitask_max_task_type IN ('none', 'light', 'medium', 'heavy')
  ),
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_timetable_slots_id_user UNIQUE (id, user_id),
  -- 履修 Excel 再取り込みの冪等化用
  CONSTRAINT uq_timetable_slots_term_day_period_course UNIQUE (term_id, day_of_week, period, course_id),
  CONSTRAINT fk_timetable_slots_term_user FOREIGN KEY (term_id, user_id)
    REFERENCES public.terms(id, user_id) ON DELETE CASCADE,
  CONSTRAINT fk_timetable_slots_course_user FOREIGN KEY (course_id, user_id)
    REFERENCES public.courses(id, user_id) ON DELETE CASCADE,
  CONSTRAINT chk_timetable_slots_time_range CHECK (
    start_time IS NULL OR end_time IS NULL OR start_time < end_time
  )
);

CREATE INDEX IF NOT EXISTS idx_timetable_slots_user_term
  ON public.timetable_slots (user_id, term_id, day_of_week, period);

CREATE INDEX IF NOT EXISTS idx_timetable_slots_course_id
  ON public.timetable_slots (course_id);

CREATE TRIGGER trg_timetable_slots_set_updated_at
  BEFORE UPDATE ON public.timetable_slots
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-4. timetable_overrides（休講・補講・教室変更・振替授業の日別上書き）
--   設計判断: courses 削除時は ON DELETE CASCADE で対象科目の例外行を連動削除する
CREATE TABLE IF NOT EXISTS public.timetable_overrides (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id           uuid,
  target_date       date NOT NULL,
  timetable_slot_id uuid,
  course_id         uuid,
  override_type     text NOT NULL CHECK (
    override_type IN ('cancel', 'makeup', 'room_change', 'reschedule', 'other')
  ),
  period            smallint CHECK (period IS NULL OR period BETWEEN 1 AND 10),
  room              text,
  note              text,
  source            text NOT NULL DEFAULT 'manual' CHECK (
    source IN ('manual', 'webclass', 'classroom', 'calendar', 'google_calendar', 'other')
  ),
  external_id       text,
  notified_at       timestamptz,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_timetable_overrides_user_external UNIQUE (user_id, source, external_id),
  CONSTRAINT fk_timetable_overrides_term_user FOREIGN KEY (term_id, user_id)
    REFERENCES public.terms(id, user_id) ON DELETE SET NULL (term_id),
  CONSTRAINT fk_timetable_overrides_slot_user FOREIGN KEY (timetable_slot_id, user_id)
    REFERENCES public.timetable_slots(id, user_id) ON DELETE SET NULL (timetable_slot_id),
  CONSTRAINT fk_timetable_overrides_course_user FOREIGN KEY (course_id, user_id)
    REFERENCES public.courses(id, user_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_timetable_overrides_user_date
  ON public.timetable_overrides (user_id, target_date);

CREATE INDEX IF NOT EXISTS idx_timetable_overrides_term_id
  ON public.timetable_overrides (term_id);

CREATE INDEX IF NOT EXISTS idx_timetable_overrides_timetable_slot_id
  ON public.timetable_overrides (timetable_slot_id);

CREATE INDEX IF NOT EXISTS idx_timetable_overrides_course_id
  ON public.timetable_overrides (course_id);

CREATE TRIGGER trg_timetable_overrides_set_updated_at
  BEFORE UPDATE ON public.timetable_overrides
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-5. assignments（課題・レポート・小テスト）
--   設計判断: courses 削除時は ON DELETE SET NULL により未分類（course_id IS NULL）として保持する
CREATE TABLE IF NOT EXISTS public.assignments (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  course_id         uuid,
  title             text NOT NULL,
  description       text,
  assignment_type   text NOT NULL DEFAULT 'assignment' CHECK (
    assignment_type IN ('assignment', 'report', 'quiz', 'exam', 'other')
  ),
  status            text NOT NULL DEFAULT 'todo' CHECK (
    status IN ('todo', 'in_progress', 'submitted', 'done', 'archived')
  ),
  priority          smallint NOT NULL DEFAULT 2 CHECK (priority BETWEEN 1 AND 3),
  due_at            timestamptz,
  submitted_at      timestamptz,
  estimated_minutes  integer CHECK (estimated_minutes IS NULL OR estimated_minutes >= 0),
  -- NULL 時は目安時間から自動判定（〜30分=light / 31〜60分=medium / 61分〜=heavy）
  task_type_override text CHECK (
    task_type_override IS NULL OR task_type_override IN ('light', 'medium', 'heavy')
  ),
  source             text NOT NULL DEFAULT 'manual', -- 例: 'manual', 'webclass'
  external_id        text,
  external_url       text,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_assignments_id_user UNIQUE (id, user_id),
  CONSTRAINT uq_assignments_user_external UNIQUE (user_id, source, external_id),
  CONSTRAINT fk_assignments_course_user FOREIGN KEY (course_id, user_id)
    REFERENCES public.courses(id, user_id) ON DELETE SET NULL (course_id)
);

CREATE INDEX IF NOT EXISTS idx_assignments_user_due
  ON public.assignments (user_id, due_at);

CREATE INDEX IF NOT EXISTS idx_assignments_user_course
  ON public.assignments (user_id, course_id);

CREATE TRIGGER trg_assignments_set_updated_at
  BEFORE UPDATE ON public.assignments
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-6. schedule_entries（日別予定・作業枠・Today タスク並び替え対象）
CREATE TABLE IF NOT EXISTS public.schedule_entries (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id              uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  entry_date           date NOT NULL,
  entry_type           text NOT NULL DEFAULT 'other' CHECK (
    entry_type IN ('part_time', 'outing', 'online', 'study', 'other')
  ),
  title                text NOT NULL,
  course_id            uuid,
  assignment_id        uuid,
  start_at             timestamptz,
  end_at               timestamptz,
  is_all_day           boolean NOT NULL DEFAULT false, -- 終日予定（-180分控除）判定用
  -- 個別上書き列（NULL 時は user_settings.calc_settings の種別プリセットを適用）
  buffer_before_min    smallint CHECK (
    buffer_before_min IS NULL OR buffer_before_min BETWEEN 0 AND 360
  ),
  buffer_after_min     smallint CHECK (
    buffer_after_min IS NULL OR buffer_after_min BETWEEN 0 AND 360
  ),
  fatigue_duration_min smallint CHECK (
    fatigue_duration_min IS NULL OR fatigue_duration_min BETWEEN 0 AND 480
  ),
  fatigue_efficiency   smallint CHECK (
    fatigue_efficiency IS NULL OR fatigue_efficiency BETWEEN 0 AND 100
  ),
  sort_order           integer NOT NULL DEFAULT 0,
  is_completed         boolean NOT NULL DEFAULT false,
  completed_at         timestamptz,
  source               text NOT NULL DEFAULT 'manual', -- 例: 'manual', 'google_calendar'
  external_id          text,
  note                 text,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_schedule_entries_user_external UNIQUE (user_id, source, external_id),
  CONSTRAINT fk_schedule_entries_course_user FOREIGN KEY (course_id, user_id)
    REFERENCES public.courses(id, user_id) ON DELETE SET NULL (course_id),
  CONSTRAINT fk_schedule_entries_assignment_user FOREIGN KEY (assignment_id, user_id)
    REFERENCES public.assignments(id, user_id) ON DELETE SET NULL (assignment_id),
  CONSTRAINT chk_schedule_entries_time_range CHECK (
    start_at IS NULL OR end_at IS NULL OR start_at <= end_at
  )
);

CREATE INDEX IF NOT EXISTS idx_schedule_entries_user_date_order
  ON public.schedule_entries (user_id, entry_date, sort_order);

CREATE INDEX IF NOT EXISTS idx_schedule_entries_course_id
  ON public.schedule_entries (course_id);

CREATE INDEX IF NOT EXISTS idx_schedule_entries_assignment_id
  ON public.schedule_entries (assignment_id);

CREATE TRIGGER trg_schedule_entries_set_updated_at
  BEFORE UPDATE ON public.schedule_entries
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-7. user_settings（ユーザー個人設定・1ユーザー1行）
--   calc_settings.sleep のキー "1".."7" は timetable_slots.day_of_week と同じく 1=月 .. 7=日
--   calc_settings.heatmap_thresholds.daily_workload_min は「1日の合計課題時間（多いほど高負荷）」の閾値（分）
--   読込仕様: calc_settings はアプリ読込時にデフォルト設定とディープマージする前提（将来のキー追加に対応）
CREATE TABLE IF NOT EXISTS public.user_settings (
  user_id        uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  active_term_id uuid,
  theme          text NOT NULL DEFAULT 'system' CHECK (
    theme IN ('light', 'dark', 'system')
  ),
  timezone       text NOT NULL DEFAULT 'Asia/Tokyo',
  -- アプリ読込時にデフォルト設定とディープマージする
  calc_settings  jsonb NOT NULL DEFAULT '{
    "sleep": {
      "1": { "start_min": 0, "end_min": 510 },
      "2": { "start_min": 0, "end_min": 510 },
      "3": { "start_min": 0, "end_min": 510 },
      "4": { "start_min": 0, "end_min": 510 },
      "5": { "start_min": 0, "end_min": 510 },
      "6": { "start_min": 0, "end_min": 510 },
      "7": { "start_min": 0, "end_min": 510 }
    },
    "lunch_break": {
      "start_min": 740,
      "end_min": 790,
      "efficiency": 50,
      "max_task_type": "medium"
    },
    "inter_period_break": {
      "efficiency": 0
    },
    "all_day_deduction_min": 180,
    "commute_routes": [
      {
        "id": "home",
        "name": "自宅から",
        "one_way_min": 70,
        "efficiency": 30,
        "max_task_type": "light"
      },
      {
        "id": "friend",
        "name": "友人宅から",
        "one_way_min": 15,
        "efficiency": 30,
        "max_task_type": "light"
      }
    ],
    "default_commute_to": "home",
    "default_commute_from": "home",
    "entry_presets": {
      "part_time": {
        "label": "バイト",
        "buffer_before_min": 30,
        "buffer_after_min": 30,
        "fatigue_duration_min": 90,
        "fatigue_efficiency": 50
      },
      "outing": {
        "label": "外出",
        "buffer_before_min": 40,
        "buffer_after_min": 40,
        "fatigue_duration_min": 60,
        "fatigue_efficiency": 60
      },
      "online": {
        "label": "オンライン・自宅",
        "buffer_before_min": 10,
        "buffer_after_min": 10,
        "fatigue_duration_min": 0,
        "fatigue_efficiency": 100
      },
      "study": {
        "label": "勉強・作業",
        "buffer_before_min": 0,
        "buffer_after_min": 0,
        "fatigue_duration_min": 0,
        "fatigue_efficiency": 100
      },
      "other": {
        "label": "その他",
        "buffer_before_min": 0,
        "buffer_after_min": 0,
        "fatigue_duration_min": 0,
        "fatigue_efficiency": 100
      }
    },
    "task_types": {
      "auto_classify": {
        "light_max_min": 30,
        "medium_max_min": 60
      },
      "min_continuous_free_min": {
        "light": 10,
        "medium": 25,
        "heavy": 60
      },
      "start_alert_lead_hours": {
        "heavy": 48,
        "medium": 24,
        "light": 24
      }
    },
    "grouping_mode": "exact_datetime",
    "heatmap_thresholds": {
      "load_ratio_pct": {
        "yellow": 50,
        "red": 85
      },
      "daily_workload_min": {
        "yellow": 180,
        "red": 240
      }
    }
  }'::jsonb,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT fk_user_settings_active_term_user FOREIGN KEY (active_term_id, user_id)
    REFERENCES public.terms(id, user_id) ON DELETE SET NULL (active_term_id),
  CONSTRAINT chk_user_settings_calc_settings_object CHECK (
    jsonb_typeof(calc_settings) = 'object'
  )
);

CREATE INDEX IF NOT EXISTS idx_user_settings_active_term
  ON public.user_settings (active_term_id)
  WHERE active_term_id IS NOT NULL;

CREATE TRIGGER trg_user_settings_set_updated_at
  BEFORE UPDATE ON public.user_settings
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-8. daily_overrides（日別の例外上書き：片道ずつの通学ルート切替等）
CREATE TABLE IF NOT EXISTS public.daily_overrides (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id               uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  override_date         date NOT NULL,
  -- NULL 時は user_settings のデフォルト通学ルートを使用（例: 'home', 'friend', 'none' 等）
  commute_to_route_id   text,
  commute_from_route_id text,
  note                  text,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  -- UNIQUE 制約により (user_id, override_date) の B-tree 一意インデックスが自動生成される
  CONSTRAINT uq_daily_overrides_user_date UNIQUE (user_id, override_date)
);

CREATE TRIGGER trg_daily_overrides_set_updated_at
  BEFORE UPDATE ON public.daily_overrides
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- -----------------------------------------------------------------------------
-- 2. サーバー専用テーブル（クライアント RLS 全拒否前提）
-- -----------------------------------------------------------------------------
-- 注意:
--   以下の 4 テーブルはフロントエンド（anon / authenticated）からの直接読み書きを
--   一切許可しない。Supabase Edge Functions（service_role）からのみ操作する。

-- 2-1. oauth_tokens（外部連携 OAuth トークン保管: 暗号化保存前提）
CREATE TABLE IF NOT EXISTS public.oauth_tokens (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                 uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  provider                text NOT NULL, -- 例: 'google_calendar'
  encrypted_access_token  text NOT NULL, -- TODO: Edge Function 側で暗号化（または Vault 連携）して保存
  encrypted_refresh_token text,
  token_type              text,
  scope                   text,
  expires_at              timestamptz,
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_oauth_tokens_user_provider UNIQUE (user_id, provider)
);

CREATE TRIGGER trg_oauth_tokens_set_updated_at
  BEFORE UPDATE ON public.oauth_tokens
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 2-2. sync_logs（WebClass / 外部カレンダー等の同期ログ）
CREATE TABLE IF NOT EXISTS public.sync_logs (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         uuid REFERENCES auth.users(id) ON DELETE CASCADE,
  source          text NOT NULL, -- 例: 'webclass_ingest', 'google_calendar'
  status          text NOT NULL CHECK (status IN ('started', 'success', 'partial', 'error')),
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  items_processed integer NOT NULL DEFAULT 0 CHECK (items_processed >= 0),
  error_message   text,
  metadata        jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_sync_logs_user_started
  ON public.sync_logs (user_id, started_at DESC);

-- 2-3. api_audit_logs（Edge Function / API 呼び出し監査ログ）
CREATE TABLE IF NOT EXISTS public.api_audit_logs (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  endpoint     text NOT NULL,
  action       text NOT NULL,
  status_code  integer,
  ip_hash      text, -- 生 IP ではなくソルト付きハッシュを保存する前提
  user_agent   text,
  request_meta jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_api_audit_logs_created_at
  ON public.api_audit_logs (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_api_audit_logs_user_created
  ON public.api_audit_logs (user_id, created_at DESC);

-- 2-4. api_rate_limits（固定ウィンドウ方式レート制限カウンタ）
CREATE TABLE IF NOT EXISTS public.api_rate_limits (
  rate_key      text NOT NULL, -- 例: 'webclass-ingest:<user_id>'
  window_start  timestamptz NOT NULL,
  request_count integer NOT NULL DEFAULT 0 CHECK (request_count >= 0),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (rate_key, window_start)
);

CREATE INDEX IF NOT EXISTS idx_api_rate_limits_window_start
  ON public.api_rate_limits (window_start);

-- -----------------------------------------------------------------------------
-- 3. RLS（Row Level Security）および明示的権限設定
-- -----------------------------------------------------------------------------

-- 3-0. スキーマ使用権限（Grant API access to new tables automatically = OFF 環境対応）
GRANT USAGE ON SCHEMA public TO authenticated, service_role;

-- 3-1. ユーザーデータ系テーブル: 本人（(select auth.uid()) = user_id）のみ CRUD 許可＋anon 全権限剥奪
ALTER TABLE public.terms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.courses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.timetable_slots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.timetable_overrides ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.schedule_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.daily_overrides ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.terms FROM anon;
REVOKE ALL ON TABLE public.courses FROM anon;
REVOKE ALL ON TABLE public.timetable_slots FROM anon;
REVOKE ALL ON TABLE public.timetable_overrides FROM anon;
REVOKE ALL ON TABLE public.assignments FROM anon;
REVOKE ALL ON TABLE public.schedule_entries FROM anon;
REVOKE ALL ON TABLE public.user_settings FROM anon;
REVOKE ALL ON TABLE public.daily_overrides FROM anon;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.terms TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.courses TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.timetable_slots TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.timetable_overrides TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.assignments TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.schedule_entries TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.user_settings TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.daily_overrides TO authenticated;

GRANT ALL ON TABLE public.terms TO service_role;
GRANT ALL ON TABLE public.courses TO service_role;
GRANT ALL ON TABLE public.timetable_slots TO service_role;
GRANT ALL ON TABLE public.timetable_overrides TO service_role;
GRANT ALL ON TABLE public.assignments TO service_role;
GRANT ALL ON TABLE public.schedule_entries TO service_role;
GRANT ALL ON TABLE public.user_settings TO service_role;
GRANT ALL ON TABLE public.daily_overrides TO service_role;

-- terms
CREATE POLICY "terms_own_all"
  ON public.terms
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- courses
CREATE POLICY "courses_own_all"
  ON public.courses
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- timetable_slots
CREATE POLICY "timetable_slots_own_all"
  ON public.timetable_slots
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- timetable_overrides
CREATE POLICY "timetable_overrides_own_all"
  ON public.timetable_overrides
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- assignments
CREATE POLICY "assignments_own_all"
  ON public.assignments
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- schedule_entries
CREATE POLICY "schedule_entries_own_all"
  ON public.schedule_entries
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- user_settings
CREATE POLICY "user_settings_own_all"
  ON public.user_settings
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- daily_overrides
CREATE POLICY "daily_overrides_own_all"
  ON public.daily_overrides
  FOR ALL
  TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

-- 3-2. サーバー専用テーブル: RLS 有効化 ＋ ポリシーなし（暗黙全拒否） ＋ 権限 REVOKE
--   ※ Supabase の service_role は RLS をバイパスするため、Edge Functions からは操作可能
ALTER TABLE public.oauth_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_rate_limits ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.oauth_tokens FROM anon, authenticated;
REVOKE ALL ON TABLE public.sync_logs FROM anon, authenticated;
REVOKE ALL ON TABLE public.api_audit_logs FROM anon, authenticated;
REVOKE ALL ON TABLE public.api_rate_limits FROM anon, authenticated;

GRANT ALL ON TABLE public.oauth_tokens TO service_role;
GRANT ALL ON TABLE public.sync_logs TO service_role;
GRANT ALL ON TABLE public.api_audit_logs TO service_role;
GRANT ALL ON TABLE public.api_rate_limits TO service_role;

-- -----------------------------------------------------------------------------
-- 4. RPC 骨組み
-- -----------------------------------------------------------------------------

-- 4-1. reorder_today_tasks(p_date date, p_entry_ids uuid[])
--   認証ユーザー自身の指定日（p_date）の schedule_entries について、
--   渡された UUID 配列の順序で sort_order（0始まり）を一括更新する。
--   SECURITY INVOKER のため schedule_entries の RLS がそのまま適用される。
CREATE OR REPLACE FUNCTION public.reorder_today_tasks(
  p_date date,
  p_entry_ids uuid[]
)
RETURNS integer
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid;
  v_updated_count integer := 0;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '28000';
  END IF;

  IF p_date IS NULL THEN
    RAISE EXCEPTION 'p_date must not be null' USING ERRCODE = '22004';
  END IF;

  IF p_entry_ids IS NULL OR pg_catalog.cardinality(p_entry_ids) = 0 THEN
    RETURN 0;
  END IF;

  -- NULL 要素の混入を防止
  IF pg_catalog.array_position(p_entry_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION 'p_entry_ids must not contain NULL elements' USING ERRCODE = '22004';
  END IF;

  -- 重複 UUID の混入を防止
  IF (SELECT pg_catalog.count(DISTINCT id) FROM pg_catalog.unnest(p_entry_ids) AS id) <> pg_catalog.cardinality(p_entry_ids) THEN
    RAISE EXCEPTION 'p_entry_ids must not contain duplicate IDs' USING ERRCODE = '22023';
  END IF;

  WITH ordered_ids AS (
    SELECT
      entry_id,
      (ord - 1)::integer AS new_sort_order
    FROM pg_catalog.unnest(p_entry_ids) WITH ORDINALITY AS t(entry_id, ord)
  )
  UPDATE public.schedule_entries AS se
  SET
    sort_order = o.new_sort_order,
    updated_at = pg_catalog.now()
  FROM ordered_ids AS o
  WHERE se.id = o.entry_id
    AND se.user_id = v_user_id
    AND se.entry_date = p_date;

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  -- 他ユーザーID・別日ID・存在しないIDが混在していた場合はロールバック
  IF v_updated_count <> pg_catalog.cardinality(p_entry_ids) THEN
    RAISE EXCEPTION 'Some entry IDs were not found for the current user and date' USING ERRCODE = '22023';
  END IF;

  RETURN v_updated_count;
END;
$$;

REVOKE ALL ON FUNCTION public.reorder_today_tasks(date, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reorder_today_tasks(date, uuid[]) TO authenticated, service_role;

-- 4-2. check_api_rate_limit(p_rate_key text, p_limit integer, p_window_seconds integer)
--   Edge Function（service_role）から呼び出し、固定ウィンドウ単位でリクエスト数を
--   原子的に加算・判定する骨組み。クライアントからの直接実行は禁止する。
CREATE OR REPLACE FUNCTION public.check_api_rate_limit(
  p_rate_key text,
  p_limit integer DEFAULT 60,
  p_window_seconds integer DEFAULT 60
)
RETURNS TABLE (
  allowed boolean,
  current_count integer,
  remaining integer,
  reset_at timestamptz
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_now timestamptz := pg_catalog.now();
  v_window_start timestamptz;
  v_count integer;
BEGIN
  IF p_rate_key IS NULL OR pg_catalog.btrim(p_rate_key) = '' THEN
    RAISE EXCEPTION 'p_rate_key must not be empty' USING ERRCODE = '22023';
  END IF;

  IF p_limit IS NULL OR p_limit <= 0 THEN
    RAISE EXCEPTION 'p_limit must be greater than 0' USING ERRCODE = '22023';
  END IF;

  IF p_window_seconds IS NULL OR p_window_seconds <= 0 THEN
    RAISE EXCEPTION 'p_window_seconds must be greater than 0' USING ERRCODE = '22023';
  END IF;

  v_window_start := pg_catalog.to_timestamp(
    pg_catalog.floor(extract(epoch FROM v_now) / p_window_seconds) * p_window_seconds
  );

  INSERT INTO public.api_rate_limits (rate_key, window_start, request_count, updated_at)
  VALUES (p_rate_key, v_window_start, 1, v_now)
  ON CONFLICT (rate_key, window_start)
  DO UPDATE SET
    request_count = public.api_rate_limits.request_count + 1,
    updated_at = v_now
  RETURNING public.api_rate_limits.request_count INTO v_count;

  -- TODO: 古いウィンドウレコードの定期クリーンアップ（pg_cron または Edge Function 側）を別途設計

  RETURN QUERY
  SELECT
    (v_count <= p_limit) AS allowed,
    v_count AS current_count,
    GREATEST(p_limit - v_count, 0) AS remaining,
    (v_window_start + pg_catalog.make_interval(secs => p_window_seconds)) AS reset_at;
END;
$$;

REVOKE ALL ON FUNCTION public.check_api_rate_limit(text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_api_rate_limit(text, integer, integer) TO service_role;
