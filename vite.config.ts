import { defineConfig, type Plugin } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';

/**
 * GitHub Pages（/campos/ サブパス）で BrowserRouter を利用するための
 * 404 フォールバック（dist/404.html）をビルド時に自動生成するプラグイン。
 */
function spaFallback404Plugin(): Plugin {
  return {
    name: 'campos-spa-fallback-404',
    apply: 'build',
    enforce: 'post',
    generateBundle: {
      order: 'post',
      handler(_options, bundle) {
        const indexAsset = bundle['index.html'];
        if (indexAsset && indexAsset.type === 'asset') {
          this.emitFile({
            type: 'asset',
            fileName: '404.html',
            source: indexAsset.source,
          });
        }
      },
    },
  };
}

// GitHub Pages (https://shunmana.github.io/campos/) 配信用の設定
export default defineConfig({
  base: '/campos/',
  plugins: [react(), tailwindcss(), spaFallback404Plugin()],
});
