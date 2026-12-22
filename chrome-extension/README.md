# CampOS V2 WebClass Bridge（Chrome拡張・V2分離骨組み）

CampOS V2 専用の WebClass 連携 Chrome 拡張を配置するディレクトリです。現在は Phase 3 Step 2 の骨組み（`manifest.json` 雛形と分離方針）のみを定義しています。

## V1 との分離方針（確定事項）
1. **V1 拡張と共用しない**
   - V1 用の既存 Chrome 拡張や送信先エンドポイントには一切手を加えず、CampOS V2 専用の独立した拡張機能として開発・インストールします。
2. **送信経路は V2 専用 Edge Function へサーバー側集約**
   - 拡張機能から Supabase のデータベーステーブル（PostgREST）へ直接書き込まず、必ず `supabase/functions/webclass-ingest`（V2 専用 Edge Function）へ送信します。
   - データの正規化、冪等 upsert、レート制限（`check_api_rate_limit`）、同期ログ（`sync_logs`）、監査ログ（`api_audit_logs`）をすべてサーバー側で一元管理します。
3. **最小権限・秘密情報の非保持**
   - `manifest.json` には必要最小限の `permissions` / `host_permissions` のみを設定します（WebClass 側の対象ドメインは実装フェーズで大学の正確なホスト名のみを限定追加します）。
   - Supabase の `service_role` キーや平文パスワードなどの秘密情報は拡張コード内にハードコードしません。

## 今後の実装予定（Phase 3 後半）
- `src/background.js`: Edge Function への認証付き POST 送信・再送制御
- `src/content.js`: WebClass 画面からの課題・科目情報抽出（対象ドメイン限定）
- `src/popup.*`: 送信先 URL / 連携トークン（またはユーザー認証）設定 UI と最終同期ステータス表示
