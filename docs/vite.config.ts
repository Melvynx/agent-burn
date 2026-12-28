import { fumadocsMdx } from 'fumadocs-mdx/vite';
import { tanstackStart } from '@tanstack/react-start/plugin/vite';
import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { createRequire } from 'node:module';
import { nitro } from 'nitro/vite';
import { defineConfig } from 'vite';

const tslibPath = createRequire(import.meta.url).resolve('tslib/tslib.es6.js');

// Same rules as the former vercel.json: the analytics script and its events stay on this domain.
const analyticsUrl = 'https://analytics.melvynx.dev';
const securityHeaders = {
	'X-Content-Type-Options': 'nosniff',
	'X-Frame-Options': 'DENY',
	'Referrer-Policy': 'strict-origin-when-cross-origin',
	'Permissions-Policy': 'camera=(), microphone=(), geolocation=(), payment=(), usb=()',
};

const isCloudflare = process.env.NITRO_PRESET === 'cloudflare_module';

export default defineConfig({
	server: {
		port: Number(process.env.PORT) || 3000,
		watch: { ignored: ['**/.output/**'] },
	},
	preview: {
		port: Number(process.env.PORT) || 4173,
	},
	plugins: [
		fumadocsMdx(),
		tailwindcss(),
		tanstackStart({
			prerender: {
				enabled: true,
				filter: (page) => !['/download', '/appcast.xml'].includes(page.path),
				crawlLinks: true,
				autoSubfolderIndex: true,
			},
			pages: [{ path: '/api/search' }],
		}),
		react(),
		nitro({
			preset: process.env.VERCEL ? 'vercel' : (process.env.NITRO_PRESET ?? 'node-server'),
			routeRules: {
				'/**': { headers: securityHeaders },
				'/stats/script.js': { proxy: `${analyticsUrl}/script.js` },
				'/stats/api/send': { proxy: `${analyticsUrl}/api/send` },
			},
			// Used by `NITRO_PRESET=cloudflare_module` (see .github/workflows/deploy-website.yml).
			// Prerendering must not watch the folder it writes to: wrangler reloads and drops requests.
			commands: isCloudflare
				? { preview: 'npx --yes wrangler@4 --cwd ./ dev --assets public' }
				: undefined,
			cloudflare: {
				deployConfig: true,
				nodeCompat: true,
				wrangler: {
					name: 'agent-burn',
					observability: { enabled: true },
					// Prerendered pages keep their address without a trailing slash.
					assets: { html_handling: 'drop-trailing-slash' },
					workers_dev: false,
					preview_urls: false,
					routes: [{ pattern: 'agent-burn.melvynx.dev', custom_domain: true }],
				},
			},
		}),
	],
	resolve: {
		tsconfigPaths: true,
		alias: {
			tslib: tslibPath,
		},
	},
});
