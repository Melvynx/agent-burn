// Lays the Nitro build out the way `cf deploy --prebuilt` reads it (.cloudflare/output).
// Every setting comes from the `cloudflare.wrangler` block of vite.config.ts.
import { cpSync, readFileSync, rmSync, writeFileSync } from 'node:fs';

const config = JSON.parse(readFileSync('.output/server/wrangler.json', 'utf8'));
const output = '.cloudflare/output/v1';
const worker = `${output}/workers/default`;

rmSync('.cloudflare/output', { recursive: true, force: true });
cpSync('.output/public', `${worker}/assets`, { recursive: true });
cpSync('.output/server', `${worker}/bundle`, {
	recursive: true,
	filter: (file) => !file.endsWith('wrangler.json'),
});

const write = (file, value) => writeFileSync(file, JSON.stringify(value));
write(`${output}/config.json`, {
	producer: { name: 'nitro', version: '3' },
	buildContext: { isPreview: false },
});
write(`${worker}/worker.config.json`, {
	name: config.name,
	compatibilityDate: config.compatibility_date,
	compatibilityFlags: config.compatibility_flags,
	observability: config.observability,
	domains: config.routes.map((route) => route.pattern),
	workersDev: config.workers_dev,
	previewUrls: config.preview_urls,
	assets: { htmlHandling: config.assets.html_handling },
	env: {
		[config.assets.binding]: { type: 'assets' },
		...Object.fromEntries(
			Object.entries(config.vars ?? {}).map(([name, value]) => [name, { type: 'text', value }]),
		),
	},
	manifest: { type: 'partial', mainModule: config.main, modules: {} },
});
