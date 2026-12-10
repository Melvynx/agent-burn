import { siteUrl } from '@/lib/shared.ts';
import { source } from '@/lib/source.ts';
import { createFileRoute } from '@tanstack/react-router';

// Every public page: the landing plus each docs page from content/docs.
export const Route = createFileRoute('/sitemap.xml')({
	server: {
		handlers: {
			GET() {
				const paths = ['/', ...source.getPages().map((page) => page.url)];
				const urls = [...new Set(paths)]
					.map((path) => `\t<url><loc>${siteUrl}${path}</loc></url>`)
					.join('\n');

				return new Response(
					`<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls}\n</urlset>\n`,
					{
						headers: {
							'Content-Type': 'application/xml; charset=utf-8',
							'Cache-Control': 'public, max-age=3600',
						},
					},
				);
			},
		},
	},
});
