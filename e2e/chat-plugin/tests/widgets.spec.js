import { expect, test, token } from "./support/fixtures.js";
import { requestsWith } from "./support/mock.js";

test.describe("widgets", () => {
	test("a stat card renders as a widget", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`summary #widget ${token("w")}`, "Here is the summary.");

		const bubble = chat.assistantBubbles.last();
		const card = bubble.locator(".ucai-w-slot");
		await expect(card).toHaveCount(1);
		await expect(card).toContainText("Open tickets");
		await expect(card).toContainText("42");
		// the fenced JSON block is not shown as text
		await expect(bubble.locator("pre")).toHaveCount(0);
		await expect(bubble).not.toContainText('"type"');
	});

	test("the widget protocol reaches the model on the first turn only", async ({ alice }) => {
		const t = token("w");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`first ${t}`, `Mock answer to: first ${t}`);
		await chat.ask(`second ${t}`, `Mock answer to: second ${t}`);

		const system = (req) => req.messages.filter((m) => m.role === "system").map((m) => m.content).join("\n");
		const [first] = await requestsWith(`first ${t}`).then((r) => r.filter((x) => !JSON.stringify(x).includes(`second ${t}`)));
		expect(system(first)).toContain("WIDGET PROTOCOL");
		expect(system(first)).toContain("stat_card");
		expect(system(first)).toContain("e2e_files");
		// the follow-up reuses the stored system prompt (it still holds the block)
		const [second] = await requestsWith(`second ${t}`);
		expect(system(second).match(/WIDGET PROTOCOL/g) || []).toHaveLength(1);
	});

	test("an invalid widget degrades to text and, with show_errors, says why", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`broken #widgetbad ${token("w")}`, "Broken widget below.");

		const bubble = chat.assistantBubbles.last();
		await expect(bubble.locator(".ucai-w-slot")).toHaveCount(0);
		await expect(bubble.locator(".ucai-part-rejected")).toContainText("Widget not shown:");
		await expect(bubble.locator(".ucai-part-rejected")).toContainText("label");
		await expect(bubble).toContainText('"value":7');
	});

	test("without show_errors an invalid widget is text without a reason", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`broken #widgetbad ${token("w")}`, "Broken widget below.");

		const bubble = chat.assistantBubbles.last();
		await expect(bubble.locator(".ucai-w-slot")).toHaveCount(0);
		await expect(bubble.locator(".ucai-part-rejected")).toHaveCount(0);
		await expect(bubble).toContainText('"value":7');
	});

	test("a widget type the region did not enable stays text", async ({ alice }) => {
		// the plain region enables stat_card only
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`state #status ${token("w")}`, "Status below.");
		const bubble = chat.assistantBubbles.last();
		await expect(bubble.locator(".ucai-w-slot")).toHaveCount(0);
		await expect(bubble).toContainText("Disk almost full");
	});

	test("the same status widget renders where it is enabled", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`state #status ${token("w")}`, "Status below.");
		const slot = chat.assistantBubbles.last().locator(".ucai-w-slot");
		await expect(slot).toHaveCount(1);
		await expect(slot).toContainText("Disk almost full");
	});

	test("a table widget takes its rows from the tool of the turn", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`rows #table ${token("w")}`, "Here are the rows.");

		const table = chat.assistantBubbles.last().locator("table.ucai-w-table-el");
		await expect(table).toBeVisible();
		await expect(table.locator("tbody tr")).toHaveCount(2);
		await expect(table.locator("tbody tr").first()).toContainText("apple");
		await expect(table.locator("tbody tr").last()).toContainText("5");
	});

	test("a chart widget takes its points from the tool of the turn", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`plot #chart ${token("w")}`, "Here is the chart.");

		const chart = chat.assistantBubbles.last().locator("figure.ucai-w-chart");
		await expect(chart).toBeVisible();
		await expect(chart.locator("figcaption")).toHaveText("Fruit chart");
		await expect(chart.locator("rect.ucai-w-chart-bar")).toHaveCount(2);
	});

	test("a custom widget type renders through its provider package", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`my files #files ${token("w")}`, "Your files.");

		const list = chat.assistantBubbles.last().locator(".ucai-w-il");
		await expect(list).toBeVisible();
		await expect(list.locator(".ucai-w-il-title")).toHaveText(["File 1", "File 2"]);
	});

	test("widgets render after a reload from the stored snapshot", async ({ alice }) => {
		const t = token("w");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`summary #widget ${t}`, "Here is the summary.");
		await alice.page.reload();
		await expect(chat.assistantBubbles.last().locator(".ucai-w-slot")).toContainText("Open tickets");
	});
});
