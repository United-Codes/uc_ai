// Social preview image (og:image, twitter:image) for every docs page.
// Head.astro links each page to /og/<page id>.png.
import { getCollection } from "astro:content";
import { OGImageRoute } from "astro-og-canvas";

const entries = await getCollection("docs");
const pages = Object.fromEntries(entries.map(({ data, id }) => [id, { data }]));

// Three lines of description fit above the footer of the background.
function shorten(text: string | undefined, max = 140) {
	if (!text || text.length <= max) return text;
	return `${text.slice(0, text.lastIndexOf(" ", max)).replace(/[,.;:]$/, "")}…`;
}

export const { getStaticPaths, GET } = await OGImageRoute({
	pages,
	getImageOptions: (_id, page: (typeof pages)[string]) => ({
		title: page.data.title,
		description: shorten(page.data.description),
		logo: { path: "./src/og/logo-white.png", size: [288] },
		bgImage: { path: "./src/og/background.png", fit: "cover" },
		padding: 72,
		cacheDir: false,
		font: {
			title: {
				families: ["Mulish"],
				weight: "ExtraBold",
				size: 60,
				lineHeight: 1.1,
				color: [255, 255, 255],
			},
			description: {
				families: ["Mulish"],
				weight: "SemiBold",
				size: 28,
				lineHeight: 1.35,
				color: [186, 230, 253],
			},
		},
		fonts: [
			"./src/og/mulish-latin-600-normal.ttf",
			"./src/og/mulish-latin-800-normal.ttf",
		],
	}),
});
