import { expect, test, token } from "./support/fixtures.js";
import { requestsWith } from "./support/mock.js";

test.describe("rendering", () => {
	test("header, welcome message and avatar come from the region attributes", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();

		await expect(chat.title).toHaveText("E2E Basics");
		await expect(chat.welcome).toContainText("Hello from the E2E basics page");
		await expect(chat.welcome.locator(".uc-ai-avatar .fa-flask")).toHaveCount(1);
		await expect(chat.newChatButton).toBeVisible();
		await expect(chat.input).toBeVisible();
		// show_debug is on for this region
		await expect(chat.root.getByRole("button", { name: "Debug info" })).toBeVisible();
	});

	test("a region with default appearance and debug off", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.waitReady();

		await expect(chat.title).toHaveText("E2E Plain");
		await expect(chat.welcome).toContainText("Plain welcome");
		await expect(chat.welcome.locator(".uc-ai-avatar .fa-robot")).toHaveCount(1);
		await expect(chat.root.getByRole("button", { name: "Debug info" })).toHaveCount(0);
		await expect(chat.chips).toHaveCount(0);
	});

	test("suggested prompts show on an empty chat, send on click and disappear", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();

		await expect(chat.root.locator(".uc-ai-chat-footer .uc-ai-prompt-suggestions")).toBeVisible();
		await expect(chat.chips).toHaveText(["What is APEX?", "Show me markdown #markdown"]);

		await chat.chips.filter({ hasText: "What is APEX?" }).click();
		await expect(chat.userBubbles.filter({ hasText: "What is APEX?" })).toBeVisible();
		await expect(chat.chips).toHaveCount(0);
		await expect(chat.answer("Mock answer to: What is APEX?")).toBeVisible();
		await chat.waitIdle();
		await expect(chat.chips).toHaveCount(0);
	});

	test("the debug dialog shows the execution of the last turn", async ({ alice }) => {
		const t = token("dbg");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`debug panel ${t}`, `Mock answer to: debug panel ${t}`);

		await chat.root.getByRole("button", { name: "Debug info" }).click();
		const dialog = alice.page.locator("dialog[open]");
		await expect(dialog).toBeVisible();
		await expect(dialog).toContainText("E2E_AGENT");
		expect((await requestsWith(t)).length).toBe(1);
	});
});
