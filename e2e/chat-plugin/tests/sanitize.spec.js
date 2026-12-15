import { expect, test, token } from "./support/fixtures.js";

// 1x1 transparent PNG, served for the external image so no test reaches the
// internet.
const PNG = Buffer.from(
	"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==",
	"base64",
);

test.describe("sanitizing", () => {
	test("script, event handlers and javascript: links are removed", async ({ alice }) => {
		const dialogs = [];
		alice.page.on("dialog", (d) => {
			dialogs.push(d.message());
			d.dismiss();
		});
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`attack #xss ${token("xss")}`, "Safe text.");
		// give an onerror / onload handler the chance to run
		await alice.page.waitForLoadState("networkidle");

		const bubble = chat.assistantBubbles.last();
		expect(await alice.page.evaluate(() => window.__xss)).toBeUndefined();
		await expect(bubble.locator("script")).toHaveCount(0);
		await expect(bubble.locator("[onerror], [onload]")).toHaveCount(0);
		await expect(bubble.locator("svg")).toHaveCount(0);
		const hrefs = await bubble.locator("a").evaluateAll((as) => as.map((a) => a.getAttribute("href") || ""));
		for (const h of hrefs) expect(h.toLowerCase()).not.toContain("javascript:");
		expect(dialogs).toEqual([]);
	});
});

test.describe("resource policy", () => {
	test.beforeEach(async ({ alice }) => {
		await alice.page.route("https://example.com/**", (route) =>
			route.fulfill({ status: 200, contentType: "image/png", body: PNG }),
		);
		await alice.open(10);
	});

	/** Sends #image in one region and returns that region's newest answer. */
	async function images(alice, staticId) {
		const chat = alice.chat(staticId);
		await chat.ask(`pictures #image ${token("img")}`, "Images:");
		return chat.assistantBubbles.last();
	}

	test("data_only keeps data: images and blocks every address", async ({ alice }) => {
		const bubble = await images(alice, "res_data");
		await expect(bubble.locator('img[src^="data:image/png"]')).toHaveCount(1);
		await expect(bubble.locator('img[src*="example.com"]')).toHaveCount(0);
		await expect(bubble.locator('img[src*="apex-logo"]')).toHaveCount(0);
		await expect(bubble.locator("a.uc-ai-blocked-image")).toHaveCount(2);
		await expect(bubble.locator("a.uc-ai-blocked-image").first()).toContainText("example.com");
	});

	test("same_origin also loads from the page's origin", async ({ alice }) => {
		const bubble = await images(alice, "res_same");
		await expect(bubble.locator('img[src^="data:image/png"]')).toHaveCount(1);
		await expect(bubble.locator('img[src*="apex-logo"]')).toHaveCount(1);
		await expect(bubble.locator('img[src*="example.com"]')).toHaveCount(0);
		await expect(bubble.locator("a.uc-ai-blocked-image")).toHaveCount(1);
		await expect(bubble.locator("a.uc-ai-blocked-image")).toContainText("example.com");
	});

	test("allow_list also loads from the listed origin", async ({ alice }) => {
		const bubble = await images(alice, "res_allow");
		await expect(bubble.locator('img[src^="https://example.com/tracker.png"]')).toHaveCount(1);
		await expect(bubble.locator('img[src^="data:image/png"]')).toHaveCount(1);
		await expect(bubble.locator('img[src*="apex-logo"]')).toHaveCount(1);
		await expect(bubble.locator("a.uc-ai-blocked-image")).toHaveCount(0);
	});
});
