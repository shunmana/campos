-- =============================================================================
-- CampOS V2 初期データベーススキーマ骨組み（Phase 3 Step 2）
-- =============================================================================
-- 確定した設計判断:
--   1. assignments.course_id は ON DELETE SET NULL とし、科目削除時は未分類として保持する
--      （課題の削除は明示操作時のみ行う）。
--   2. サーバー専用テーブル（oauth_tokens / sync_logs / api_audit_logs / api_rate_limits）は
--      RLS有効化＋クライアント（anon / authenticated）全拒否を前提とし、
--      Edge Functions（service_role）経由でのみ操作する。
--   3. WebClass 連携 Chrome 拡張は V1 と共用せず、V2 専用 Edge Function に集約する。
--
-- 前提:
--   - Supabase 標準の PostgreSQL 15+（gen_random_uuid() 利用可能）
--   - 本ファイルは骨組みであり、本番適用前にカラム型・CHECK制約・インデックスを再確認すること
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. 共通トリガー関数（updated_at 自動更新）
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 1. ユーザーデータ系テーブル
-- -----------------------------------------------------------------------------

-- 1-1. terms（学期マスタ）
CREATE TABLE IF NOT EXISTS public.terms (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  name          text NOT NULL,
  academic_year smallint,
  start_date    date,
  end_date      date,
  is_current    boolean NOT NULL DEFAULT false,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_terms_date_range CHECK (
    start_date IS NULL OR end_date IS NULL OR start_date <= end_date
  )
);

CREATE INDEX IF NOT EXISTS idx_terms_user_id
  ON public.terms (user_id);

-- 現行学期はユーザーごとに最大1件まで
CREATE UNIQUE INDEX IF NOT EXISTS uidx_terms_user_current
  ON public.terms (user_id)
  WHERE is_current = true;

CREATE TRIGGER trg_terms_set_updated_at
  BEFORE UPDATE ON public.terms
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-2. courses（科目マスタ）
--   任意列: credits（単位数）, category（科目区分）, grade_score（成績素点）, grade_letter（評語）
CREATE TABLE IF NOT EXISTS public.courses (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id         uuid REFERENCES public.terms(id) ON DELETE SET NULL,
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
  CONSTRAINT chk_courses_credits_non_negative CHECK (
    credits IS NULL OR credits >= 0
  ),
  CONSTRAINT chk_courses_grade_score_range CHECK (
    grade_score IS NULL OR (grade_score >= 0 AND grade_score <= 100)
  )
);

CREATE INDEX IF NOT EXISTS idx_courses_user_term
  ON public.courses (user_id, term_id);

CREATE UNIQUE INDEX IF NOT EXISTS uidx_courses_user_external
  ON public.courses (user_id, external_source, external_id)
  WHERE external_source IS NOT NULL AND external_id IS NOT NULL;

CREATE TRIGGER trg_courses_set_updated_at
  BEFORE UPDATE ON public.courses
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-3. timetable_slots（通常時間割枠）
CREATE TABLE IF NOT EXISTS public.timetable_slots (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id     uuid NOT NULL REFERENCES public.terms(id) ON DELETE CASCADE,
  course_id   uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  day_of_week smallint NOT NULL CHECK (day_of_week BETWEEN 1 AND 7), -- 1=月 .. 7=日
  period      smallint NOT NULL CHECK (period BETWEEN 1 AND 10),
  start_time  time,
  end_time    time,
  room        text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_timetable_slots_time_range CHECK (
    start_time IS NULL OR end_time IS NULL OR start_time < end_time
  )
);

CREATE INDEX IF NOT EXISTS idx_timetable_slots_user_term
  ON public.timetable_slots (user_id, term_id, day_of_week, period);

CREATE TRIGGER trg_timetable_slots_set_updated_at
  BEFORE UPDATE ON public.timetable_slots
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-4. timetable_overrides（休講・補講・教室変更・振替授業の日別上書き）
CREATE TABLE IF NOT EXISTS public.timetable_overrides (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  term_id           uuid REFERENCES public.terms(id) ON DELETE SET NULL,
  target_date       date NOT NULL,
  timetable_slot_id uuid REFERENCES public.timetable_slots(id) ON DELETE SET NULL,
  course_id         uuid REFERENCES public.courses(id) ON DELETE SET NULL,
  override_type     text NOT NULL CHECK (
    override_type IN ('cancel', 'makeup', 'room_change', 'reschedule', 'other')
  ),
  period            smallint CHECK (period IS NULL OR period BETWEEN 1 AND 10),
  room              text,
  note              text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_timetable_overrides_user_date
  ON public.timetable_overrides (user_id, target_date);

CREATE TRIGGER trg_timetable_overrides_set_updated_at
  BEFORE UPDATE ON public.timetable_overrides
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-5. assignments（課題・レポート・小テスト）
--   設計判断: courses 削除時は ON DELETE SET NULL により未分類（course_id IS NULL）として保持する
CREATE TABLE IF NOT EXISTS public.assignments (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  course_id         uuid REFERENCES public.courses(id) ON DELETE SET NULL,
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
  estimated_minutes integer CHECK (estimated_minutes IS NULL OR estimated_minutes >= 0),
  source            text NOT NULL DEFAULT 'manual', -- 例: 'manual', 'webclass'
  external_id       text,
  external_url      text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_assignments_user_due
  ON public.assignments (user_id, due_at);

CREATE INDEX IF NOT EXISTS idx_assignments_user_course
  ON public.assignments (user_id, course_id);

CREATE UNIQUE INDEX IF NOT EXISTS uidx_assignments_user_external
  ON public.assignments (user_id, source, external_id)
  WHERE external_id IS NOT NULL;

CREATE TRIGGER trg_assignments_set_updated_at
  BEFORE UPDATE ON public.assignments
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 1-6. schedule_entries（日別スケジュール・Today タスク並び替え対象）
CREATE TABLE IF NOT EXISTS public.schedule_entries (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  entry_date    date NOT NULL,
  entry_type    text NOT NULL DEFAULT 'task' CHECK (
    entry_type IN ('task', 'event', 'class', 'study_block', 'other')
  ),
  title         text NOT NULL,
  course_id     uuid REFERENCES public.courses(id) ON DELETE SET NULL,
  assignment_id uuid REFERENCES public.assignments(id) ON DELETE SET NULL,
  start_at      timestamptz,
  end_at        timestamptz,
  is_all_day    boolean NOT NULL DEFAULT false,
  sort_order    integer NOT NULL DEFAULT 0,
  is_completed  boolean NOT NULL DEFAULT false,
  completed_at  timestamptz,
  source        text NOT NULL DEFAULT 'manual', -- 例: 'manual', 'google_calendar'
  external_id   text,
  note          text,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_schedule_entries_time_range CHECK (
    start_at IS NULL OR end_at IS NULL OR start_at <= end_at
  )
);

CREATE INDEX IF NOT EXISTS idx_schedule_entries_user_date_order
  ON public.schedule_entries (user_id, entry_date, sort_order);

CREATE UNIQUE INDEX IF NOT EXISTS uidx_schedule_entries_user_external
  ON public.schedule_entries (user_id, source, external_id)
  WHERE external_id IS NOT NULL;

CREATE TRIGGER trg_schedule_entries_set_updated_at
  BEFORE UPDATE ON public.schedule_entries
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
-- 3. RLS（Row Level Security）設定
-- -----------------------------------------------------------------------------

-- 3-1. ユーザーデータ系テーブル: 本人（auth.uid() = user_id）のみ CRUD 許可
ALTER TABLE public.terms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.courses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.timetable_slots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.timetable_overrides ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.schedule_entries ENABLE ROW LEVEL SECURITY;

-- terms
CREATE POLICY "terms_own_all"
  ON public.terms
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- courses
CREATE POLICY "courses_own_all"
  ON public.courses
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- timetable_slots
CREATE POLICY "timetable_slots_own_all"
  ON public.timetable_slots
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- timetable_overrides
CREATE POLICY "timetable_overrides_own_all"
  ON public.timetable_overrides
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- assignments
CREATE POLICY "assignments_own_all"
  ON public.assignments
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- schedule_entries
CREATE POLICY "schedule_entries_own_all"
  ON public.schedule_entries
  FOR ALL
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- 3-2. サーバー専用テーブル: RLS 有効化 ＋ クライアント全拒否（二重防御）
--   ※ Supabase の service_role は RLS をバイパスするため、Edge Functions からは操作可能
ALTER TABLE public.oauth_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.api_rate_limits ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.oauth_tokens FROM anon, authenticated;
REVOKE ALL ON TABLE public.sync_logs FROM anon, authenticated;
REVOKE ALL ON TABLE public.api_audit_logs FROM anon, authenticated;
REVOKE ALL ON TABLE public.api_rate_limits FROM anon, authenticated;

CREATE POLICY "oauth_tokens_deny_client"
  ON public.oauth_tokens
  FOR ALL
  TO anon, authenticated
  USING (false)
  WITH CHECK (false);

CREATE POLICY "sync_logs_deny_client"
  ON public.sync_logs
  FOR ALL
  TO anon, authenticated
  USING (false)
  WITH CHECK (false);

CREATE POLICY "api_audit_logs_deny_client"
  ON public.api_audit_logs
  FOR ALL
  TO anon, authenticated
  USING (false)
  WITH CHECK (false);

CREATE POLICY "api_rate_limits_deny_client"
  ON public.api_rate_limits
  FOR ALL
  TO anon, authenticated
  USING (false)
  WITH CHECK (false);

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
SET search_path = public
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

  IF p_entry_ids IS NULL OR cardinality(p_entry_ids) = 0 THEN
    RETURN 0;
  END IF;

  -- 重複 UUID の混入を防止
  IF (SELECT count(DISTINCT id) FROM unnest(p_entry_ids) AS id) <> cardinality(p_entry_ids) THEN
    RAISE EXCEPTION 'p_entry_ids must not contain duplicate IDs' USING ERRCODE = '22023';
  END IF;

  -- TODO: 必要に応じて p_entry_ids 全件が本人の当日レコードであるかの厳格検証を追加
  WITH ordered_ids AS (
    SELECT
      entry_id,
      (ord - 1)::integer AS new_sort_order
    FROM unnest(p_entry_ids) WITH ORDINALITY AS t(entry_id, ord)
  )
  UPDATE public.schedule_entries AS se
  SET
    sort_order = o.new_sort_order,
    updated_at = now()
  FROM ordered_ids AS o
  WHERE se.id = o.entry_id
    AND se.user_id = v_user_id
    AND se.entry_date = p_date;

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;
  RETURN v_updated_count;
END;
$$;

REVOKE ALL ON FUNCTION public.reorder_today_tasks(date, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reorder_today_tasks(date, uuid[]) TO authenticated;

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
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_window_start timestamptz;
  v_count integer;
BEGIN
  IF p_rate_key IS NULL OR btrim(p_rate_key) = '' THEN
    RAISE EXCEPTION 'p_rate_key must not be empty' USING ERRCODE = '22023';
  END IF;

  IF p_limit IS NULL OR p_limit <= 0 THEN
    RAISE EXCEPTION 'p_limit must be greater than 0' USING ERRCODE = '22023';
  END IF;

  IF p_window_seconds IS NULL OR p_window_seconds <= 0 THEN
    RAISE EXCEPTION 'p_window_seconds must be greater than 0' USING ERRCODE = '22023';
  END IF;

  v_window_start := to_timestamp(
    floor(extract(epoch FROM v_now) / p_window_seconds) * p_window_seconds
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
    (v_window_start + make_interval(secs => p_window_seconds)) AS reset_at;
END;
$$;

REVOKE ALL ON FUNCTION public.check_api_rate_limit(text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_api_rate_limit(text, integer, integer) TO service_role;
