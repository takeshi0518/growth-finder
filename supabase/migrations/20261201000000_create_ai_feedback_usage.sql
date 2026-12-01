-- AIフィードバック(src/agents/feedback/actions.ts)は有料のAnthropic APIを呼び出す。
-- 公開デモは誰でも管理者としてログインできるため、呼び出し回数に上限が無いと
-- 高額な請求につながる。組織ごとに1日(日本時間)の呼び出し回数を制限する。
--
-- 呼び出し履歴はこのテーブルに1回につき1行記録し、上限の確認と記録は
-- consume_ai_feedback_quota() の中でまとめて行う(同時リクエストで上限を超えないようにするため)。
CREATE TABLE public.ai_feedback_usage (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX ai_feedback_usage_org_created_at_idx
  ON public.ai_feedback_usage (organization_id, created_at);

-- 直接の読み書きは許可しない。記録は consume_ai_feedback_quota() 経由のみ。
-- (20260624053110 の DEFAULT PRIVILEGES で authenticated に付与される DML 権限も取り消す)
ALTER TABLE public.ai_feedback_usage ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ai_feedback_usage FROM anon, authenticated;

-- 上限内なら呼び出しを1回分記録して TRUE、上限に達していれば記録せず FALSE を返す。
-- 上限値をSQL側に固定しているのは、クライアントから直接RPCを呼ばれても
-- 上限を引数で書き換えられないようにするため。
CREATE OR REPLACE FUNCTION public.consume_ai_feedback_quota()
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_daily_limit CONSTANT INTEGER := 10;
  v_org_id UUID;
  v_role TEXT;
  v_count INTEGER;
  -- 日本時間の今日0時
  v_day_start TIMESTAMPTZ :=
    date_trunc('day', now() AT TIME ZONE 'Asia/Tokyo') AT TIME ZONE 'Asia/Tokyo';
BEGIN
  SELECT organization_id, role
    INTO v_org_id, v_role
    FROM public.profiles
   WHERE id = auth.uid();

  IF v_org_id IS NULL OR v_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'この操作を行う権限がありません';
  END IF;

  -- 同じ組織の同時リクエストを直列化し、「数える→記録する」の間の割り込みを防ぐ
  PERFORM pg_advisory_xact_lock(
    hashtext('ai_feedback_usage'),
    hashtext(v_org_id::TEXT)
  );

  SELECT count(*)
    INTO v_count
    FROM public.ai_feedback_usage
   WHERE organization_id = v_org_id
     AND created_at >= v_day_start;

  IF v_count >= v_daily_limit THEN
    RETURN FALSE;
  END IF;

  INSERT INTO public.ai_feedback_usage (organization_id, user_id)
  VALUES (v_org_id, auth.uid());

  RETURN TRUE;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.consume_ai_feedback_quota() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consume_ai_feedback_quota() TO authenticated;
