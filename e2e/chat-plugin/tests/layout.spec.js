import { turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";

test.describe("display modes", () => {
	test("dialog mode shows a launcher that opens and closes the chat", async ({ alice }) => {
		const t = token("dlg");
		await alice.open(3);
		const chat = alice.chat("chat_dialog");
		const launcher = alice.page.getByRole("button", { name: "Open chat" });

		await expect(launcher).toBeVisible();
		await expect(chat.root.locator(".uc-ai-chat-pane")).toHaveCount(0);

		await launcher.click();
		const dialog = chat.root.locator("dialog.uc-chat-dialog");
		await expect(dialog).toBeVisible();
		await expect(chat.title).toHaveText("E2E Dialog");
		await chat.ask(`in a dialog ${t}`, `Mock answer to: in a dialog ${t}`);

		await chat.root.getByRole("button", { name: "Close" }).click();
		await expect(dialog).toBeHidden();
		await expect(launcher).toBeFocused();
	});

	test("Escape closes the dialog", async ({ alice }) => {
		await alice.open(3);
		const chat = alice.chat("chat_dialog");
		await alice.page.getByRole("button", { name: "Open chat" }).click();
		const dialog = chat.root.locator("dialog.uc-chat-dialog");
		await expect(dialog).toBeVisible();
		await alice.page.keyboard.press("Escape");
		await expect(dialog).toBeHidden();
	});
});

test.describe("two regions on one page", () => {
	test("each region keeps its own conversation", async ({ alice }) => {
		const t = token("two");
		await alice.open(11);
		const left = alice.chat("chat_left");
		const right = alice.chat("chat_right");
		await left.waitReady();
		await right.waitReady();
		await expect(left.title).toHaveText("Left chat");
		await expect(right.title).toHaveText("Right chat");

		await left.ask(`left side ${t}`, `Mock answer to: left side ${t}`);
		await expect(right.welcome).toContainText("Right welcome");
		await expect(right.userBubbles).toHaveCount(0);

		await right.ask(`right side ${t}`, `Mock answer to: right side ${t}`);
		await expect(left.userBubbles).toHaveCount(1);
		await expect(left.root.getByText(`right side ${t}`)).toHaveCount(0);
		await expect(right.root.getByText(`left side ${t}`)).toHaveCount(0);

		const l = turnRow(`left side ${t}`)[0];
		const r = turnRow(`right side ${t}`)[0];
		expect(l.session_id).not.toBe(r.session_id);

		// each session item brings back its own conversation
		await alice.page.reload();
		await expect(left.answer(`Mock answer to: left side ${t}`)).toBeVisible();
		await expect(right.answer(`Mock answer to: right side ${t}`)).toBeVisible();
		await expect(left.root.getByText(`right side ${t}`)).toHaveCount(0);
	});

	test("New chat in one region leaves the other alone", async ({ alice }) => {
		const t = token("two");
		await alice.open(11);
		const left = alice.chat("chat_left");
		const right = alice.chat("chat_right");
		await left.ask(`left ${t}`, `Mock answer to: left ${t}`);
		await right.ask(`right ${t}`, `Mock answer to: right ${t}`);

		await right.startNewChat();
		await expect(right.welcome).toBeVisible();
		await expect(left.answer(`Mock answer to: left ${t}`)).toBeVisible();
	});
});
