import { sessionFeedback, turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";

const up = (chat) => chat.root.getByRole("button", { name: /^Good response/ });
const down = (chat) => chat.root.getByRole("button", { name: /^Bad response/ });

test.describe("feedback", () => {
	test("only the newest answer offers the control", async ({ alice }) => {
		const t = token("fb");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`one ${t}`, `Mock answer to: one ${t}`);
		await chat.ask(`two ${t}`, `Mock answer to: two ${t}`);

		await expect(up(chat)).toHaveCount(1);
		await expect(chat.root.getByText("Was this helpful?")).toHaveCount(1);
		await expect(chat.root.locator(".uc-ai-msg-assistant").last().getByRole("button", { name: /^Good response/ })).toBeVisible();
	});

	test("thumbs up is stored on the conversation and survives a reload", async ({ alice }) => {
		const t = token("fb");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`rate me ${t}`, `Mock answer to: rate me ${t}`);

		await up(chat).click();
		await expect(chat.root.getByText("Thanks for the feedback.")).toBeVisible();
		await expect(chat.root.getByRole("button", { name: "Good response — click to undo" })).toBeVisible();

		const sid = turnRow(t)[0].session_id;
		expect(sessionFeedback(sid)).toMatchObject({ feedback_rating: "up" });

		// P1_SESSION brings the conversation back, and with it the vote
		await alice.page.reload();
		await expect(chat.answer(`Mock answer to: rate me ${t}`)).toBeVisible();
		await expect(chat.root.getByRole("button", { name: "Good response — click to undo" })).toBeVisible();
	});

	test("thumbs down with a comment, then withdraw", async ({ alice }) => {
		const t = token("fb");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`rate me down ${t}`, `Mock answer to: rate me down ${t}`);

		await down(chat).click();
		const input = chat.root.locator(".uc-ai-feedback-input");
		await expect(input).toBeVisible();
		await input.fill(`too vague ${t}`);
		await chat.root.getByRole("button", { name: "Send", exact: true }).click();
		await expect(chat.root.getByText("Thanks for the feedback.")).toBeVisible();
		await expect(input).toHaveCount(0);

		const sid = turnRow(t)[0].session_id;
		await expect
			.poll(() => sessionFeedback(sid))
			.toMatchObject({ feedback_rating: "down", feedback_comment: `too vague ${t}` });

		// clicking the lit thumb withdraws the vote and the comment
		await chat.root.getByRole("button", { name: "Bad response — click to undo" }).click();
		await expect(chat.root.getByText("Was this helpful?")).toBeVisible();
		await expect
			.poll(() => sessionFeedback(sid))
			.toMatchObject({ feedback_rating: null, feedback_comment: null });
	});

	test("switching thumbs replaces the vote", async ({ alice }) => {
		const t = token("fb");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`switch ${t}`, `Mock answer to: switch ${t}`);

		await down(chat).click();
		await chat.root.getByRole("button", { name: "Skip" }).click();
		await up(chat).click();
		await expect(chat.root.getByRole("button", { name: "Good response — click to undo" })).toBeVisible();
		const sid = turnRow(t)[0].session_id;
		await expect.poll(() => sessionFeedback(sid)).toMatchObject({ feedback_rating: "up" });
	});

	test("no control when collect_feedback is off", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`no rating ${token("fb")}`, "Mock answer to: no rating");
		await expect(up(chat)).toHaveCount(0);
		await expect(down(chat)).toHaveCount(0);
	});
});
