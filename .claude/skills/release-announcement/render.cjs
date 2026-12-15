// Renders template.html (or the HTML file given as the first argument) to a
// 2400x1350 PNG (1200x675 CSS pixels at 2x, the 16:9 format of X/LinkedIn).
//
//   node .claude/skills/release-announcement/render.cjs [in.html] [out.png]
//
// Playwright comes from the apex-chat checkout next to this repo. Set
// PLAYWRIGHT_MODULE to another path if it is not there.
const path = require("node:path");
const pw = require(
	process.env.PLAYWRIGHT_MODULE ||
		path.resolve(__dirname, "../../../../apex-chat/node_modules/@playwright/test"),
);
const input = path.resolve(process.argv[2] || path.join(__dirname, "template.html"));
const output = path.resolve(process.argv[3] || "release-announcement.png");
(async () => {
	const browser = await pw.chromium.launch();
	const page = await browser.newPage({ viewport: { width: 1200, height: 675 }, deviceScaleFactor: 2 });
	await page.goto(`file://${input}`, { waitUntil: "networkidle" });
	await page.evaluate(() => document.fonts.ready);
	if (!(await page.evaluate(() => document.fonts.check("800 52px Mulish")))) {
		console.error("Mulish did not load (no network?). The image would use a fallback font.");
		process.exit(1);
	}
	await page.screenshot({ path: output });
	await browser.close();
	console.log(output);
})().catch((e) => {
	console.error(e);
	process.exit(1);
});
