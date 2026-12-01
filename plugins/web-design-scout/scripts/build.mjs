import { build } from 'esbuild';
import { chmod, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';

const packageJson = JSON.parse(await readFile('package.json', 'utf8'));
await rm('dist', { recursive: true, force: true });
await mkdir('dist', { recursive: true });

const common = {
  bundle: true,
  platform: 'node',
  format: 'esm',
  target: 'node18',
  sourcemap: false,
  legalComments: 'none',
  define: { __PACKAGE_VERSION__: JSON.stringify(packageJson.version) },
  banner: { js: 'import { createRequire } from "node:module"; const require = createRequire(import.meta.url);' }
};

await Promise.all([
  build({ ...common, entryPoints: ['src/mcp-server.ts'], outfile: 'dist/mcp-server.mjs' }),
  build({ ...common, entryPoints: ['src/settings-server.ts'], outfile: 'dist/settings-server.mjs' }),
  build({ ...common, entryPoints: ['src/source-repository.ts'], outfile: 'dist/source-repository.mjs' }),
  build({ ...common, entryPoints: ['src/runtime-context.ts'], outfile: 'dist/runtime-context.mjs' }),
  build({ ...common, entryPoints: ['src/result-repository.ts'], outfile: 'dist/result-repository.mjs' })
]);
await writeFile('dist/version.mjs', `export const version = ${JSON.stringify(packageJson.version)};\n`);
await chmod('bin/chatos-web-design-scout', 0o755);
