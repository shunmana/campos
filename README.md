# CampOS

大学生活・課題・スケジュールを統合管理する個人向けPWA（Phase 3 Step 1: リポジトリ＆PWA基盤）。

- **公開予定URL**: https://shunmana.github.io/campos/
- **構成**: Vite + TypeScript + React + Tailwind CSS（PC/スマホ単一コードベース・ダークモード対応）

## セットアップ手順

Node.js（v20以上 / 推奨v22）が導入された環境で実行します。

```bash
# 1. 依存パッケージをインストール
npm install

# 2. public/icon.svg から PWA用PNGアイコンを生成
npm run generate:icons

# 3. 開発サーバー起動（http://localhost:5173/campos/）
npm run dev
```

## PWA用アイコン生成

`public/icon.svg`（Core Frame）を元画像として、`npm run generate:icons`（`scripts/generate-icons.mjs`）により以下3ファイルを出力します。

- `public/icons/icon-192.png`（192×192）
- `public/icons/icon-512.png`（512×512）
- `public/apple-touch-icon.png`（180×180）

## ビルド・プレビュー確認

```bash
npm run build
npm run preview
```

## GitHub Pages デプロイ設定

1. GitHubリポジトリ `shunmana/campos` を作成し、`main` ブランチへ push します。
2. リポジトリの **Settings → Pages → Build and deployment → Source** を **GitHub Actions** に設定します。
3. `main` ブランチへの push または Actions タブからの手動実行（`workflow_dispatch`）で `.github/workflows/deploy.yml` が実行され、公開されます。

## BrowserRouter 用 404 フォールバック設定と検証手順

CampOS は `BrowserRouter`（`basename="/campos"` 想定）を採用します。GitHub Pages では `/campos/tasks` のようなサブパスへ直接アクセス・リロードすると該当する静的ファイルが存在しないため `404.html` が返却されます。

そのため、`vite.config.ts` のビルド時プラグインにより `dist/index.html` と同一内容の `dist/404.html` を自動生成しています。

### 1. ローカルビルド検証（`dist/404.html` 生成確認）

```bash
npm run build
```

ビルド後、以下を確認します。

- `dist/index.html` と `dist/404.html` の両方が生成され、内容が一致していること
- `dist/404.html` 内の JS / CSS / manifest 参照パスが `/campos/...`（ルート相対パス）で解決されていること

### 2. GitHub Pages 公開後の検証手順

1. ブラウザでトップページ `https://shunmana.github.io/campos/` を開き、正常に表示されることを確認します。
2. 任意のサブパス（例: `https://shunmana.github.io/campos/tasks` や `https://shunmana.github.io/campos/timetable`）へアドレスバーから直接アクセスし、リロード（F5）を行います。
3. GitHub Pages の既定 404 画面ではなく CampOS のアプリ（`dist/404.html`）が読み込まれ、JS / CSS / アイコンの 404 エラーがコンソールに出ていないことを確認します。
4. （将来的に OAuth 連携を追加する際）コールバック URL は 404 ステータスにならないルートパス `https://shunmana.github.io/campos/` 側で受ける構成とします。

## Supabase / Chrome拡張 骨組み（Phase 3 Step 2）

- `supabase/migrations/20261221000000_init_campos_schema.sql`: 初期テーブル・RLS（サーバー専用テーブルのクライアント全拒否含む）・RPC 骨組み
- `supabase/functions/webclass-ingest/README.md`: V2 専用 WebClass 受信 Edge Function 骨組み
- `chrome-extension/`: V1 と非共用の V2 専用 Chrome 拡張骨組み（`manifest.json` / 分離方針メモ）
