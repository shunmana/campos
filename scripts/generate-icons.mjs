import { mkdir, readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..');
const sourceSvgPath = path.join(rootDir, 'public', 'icon.svg');

// 生成対象のPWAアイコン一覧
const targets = [
  { output: path.join(rootDir, 'public', 'icons', 'icon-192.png'), size: 192 },
  { output: path.join(rootDir, 'public', 'icons', 'icon-512.png'), size: 512 },
  { output: path.join(rootDir, 'public', 'apple-touch-icon.png'), size: 180 },
];

async function main() {
  let sharp;
  try {
    ({ default: sharp } = await import('sharp'));
  } catch {
    console.error('sharp が見つかりません。先に `npm install` を実行してください。');
    process.exit(1);
  }

  const svgBuffer = await readFile(sourceSvgPath);

  for (const { output, size } of targets) {
    await mkdir(path.dirname(output), { recursive: true });
    await sharp(svgBuffer, { density: 384 })
      .resize(size, size)
      .png({ compressionLevel: 9 })
      .toFile(output);

    const relativeOut = path.relative(rootDir, output);
    console.log(`Generated: ${relativeOut} (${size}x${size})`);
  }
}

main().catch((err) => {
  console.error('アイコン生成に失敗しました:', err);
  process.exit(1);
});
