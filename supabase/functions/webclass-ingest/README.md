# Supabase Edge Function: `webclass-ingest`（V2専用受け口骨組み）

WebClass 連携 Chrome 拡張（V2専用）からのデータ送信を受信し、検証・レート制限・監査ログ記録・DB 反映を行うサーバー側集約エンドポイント用のディレクトリです。

## 設計方針（V1 との分離）
- V1 の送信経路・Webhook・DB とは一切共用しません。
- Chrome 拡張から Supabase の各テーブルへ直接書き込まず、必ず本 Edge Function を経由してサーバー側で集約処理を行います。
- `service_role` キーは Supabase Edge Function のシークレット環境変数でのみ保持し、Chrome 拡張やフロントエンドには配布しません。

## 想定する処理フロー（次ステップ実装予定）
1. **認証・認可**: 呼び出し元のユーザー JWT（または V2 専用連携トークン）を検証し、対象 `user_id` を確定する。
2. **レート制限**: `check_api_rate_limit` RPC（`service_role` 実行限定）を呼び出し、超過時は `429 Too Many Requests` を返す。
3. **ペイロード検証**: 受信した科目・課題データのスキーマ検証とサニタイズを行う。
4. **冪等 upsert**: `courses` / `assignments` へ `(user_id, source/external_source, external_id)` をキーに安全に反映する（既存の手動編集内容や未分類課題を上書き破壊しない方針を別途確定）。
5. **ログ記録**: `sync_logs` および `api_audit_logs` へ実行結果・監査情報を記録する。
