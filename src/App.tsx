import { useEffect, useState } from 'react';

const SETUP_ITEMS = [
  { label: 'Vite base path', detail: '/campos/' },
  { label: 'App icon (Core Frame)', detail: 'public/icon.svg + PNG generator' },
  { label: 'PWA manifest', detail: 'public/manifest.webmanifest' },
  { label: 'GitHub Pages CI', detail: '.github/workflows/deploy.yml' },
] as const;

export default function App() {
  const [isDark, setIsDark] = useState(true);

  useEffect(() => {
    document.documentElement.classList.toggle('dark', isDark);
  }, [isDark]);

  return (
    <div className="min-h-dvh bg-slate-50 text-slate-900 transition-colors dark:bg-[#0A0B0F] dark:text-slate-100">
      <main className="mx-auto flex min-h-dvh max-w-2xl flex-col justify-center px-5 py-10">
        <div className="rounded-3xl border border-slate-200/80 bg-white/90 p-6 shadow-sm backdrop-blur sm:p-8 dark:border-white/10 dark:bg-[#12131C]/90">
          <div className="flex items-center justify-between gap-4">
            <div className="flex items-center gap-4">
              <img
                src={`${import.meta.env.BASE_URL}icon.svg`}
                alt="CampOS Core Frame icon"
                className="h-14 w-14 rounded-2xl shadow-md ring-1 ring-white/10"
              />
              <div>
                <p className="text-xs font-medium tracking-widest text-purple-600 uppercase dark:text-purple-400">
                  Phase 3 / Step 1
                </p>
                <h1 className="text-2xl font-bold tracking-tight sm:text-3xl">CampOS</h1>
              </div>
            </div>

            <button
              type="button"
              onClick={() => setIsDark((prev) => !prev)}
              className="rounded-xl border border-slate-300 px-3 py-1.5 text-xs font-medium text-slate-700 transition hover:bg-slate-100 dark:border-white/15 dark:text-slate-200 dark:hover:bg-white/10"
              aria-label="カラーテーマを切り替え"
            >
              {isDark ? 'Light' : 'Dark'}
            </button>
          </div>

          <p className="mt-5 text-sm leading-relaxed text-slate-600 dark:text-slate-300">
            リポジトリおよびPWA基盤の初期セットアップが完了しています。PC / モバイル単一コードベースとダークモード対応の土台として構成されています。
          </p>

          <dl className="mt-6 grid grid-cols-1 gap-3 sm:grid-cols-2">
            {SETUP_ITEMS.map((item) => (
              <div
                key={item.label}
                className="rounded-2xl border border-slate-200/80 bg-slate-50/80 px-4 py-3 dark:border-white/10 dark:bg-white/[0.03]"
              >
                <dt className="text-xs font-medium text-slate-500 dark:text-slate-400">
                  {item.label}
                </dt>
                <dd className="mt-1 font-mono text-xs text-slate-800 dark:text-slate-200">
                  {item.detail}
                </dd>
              </div>
            ))}
          </dl>
        </div>
      </main>
    </div>
  );
}
