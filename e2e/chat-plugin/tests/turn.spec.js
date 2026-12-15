import { turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";
import { lastUserText, requestsWith } from "./support/mock.js";

test.describe("turns", () => {
	test("a message is answered and the composer is usable again", async ({ alice }) => {
		const t = token("echo");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.waitReady();

		await chat.send(`hello ${t}`);
		await expect(chat.answer(`Mock answer to: hello ${t}`)).toBeVisible();
		await chat.waitIdle();
		await expect(chat.welcome).toHaveCount(0);
		await expect(chat.input).toHaveValue("");
		// the visually hidden live region announces the finished turn
		await expect(chat.root.locator("[aria-live='polite']")).toContainText(`Mock answer to: hello ${t}`);
	});

	test("an empty message is not sent", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.waitReady();
		await chat.input.fill("   ");
		await chat.sendButton.click();
		await expect(chat.userBubbles).toHaveCount(0);
		await expect(chat.welcome).toBeVisible();
	});

	test("markdown in an answer renders as HTML", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`render #markdown ${token("md")}`, "first item");

		const bubble = chat.assistantBubbles.last();
		await expect(bubble.locator("h2")).toHaveText("Result");
		await expect(bubble.locator("ul > li")).toHaveText(["first item", "second item"]);
		await expect(bubble.locator("table td").first()).toHaveText("alpha");
		await expect(bubble.locator("pre code")).toContainText("select 1 from dual;");
	});

	test("Copy puts the raw markdown of an answer on the clipboard", async ({ alice, baseURL }) => {
		await alice.context.grantPermissions(["clipboard-read", "clipboard-write"], {
			origin: new URL(baseURL).origin,
		});
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`copy #markdown ${token("cp")}`, "first item");

		const message = chat.root.locator(".uc-ai-msg-assistant").last();
		await message.getByRole("button", { name: "Copy message" }).click();
		await expect(message.getByRole("button", { name: "Copied" })).toBeVisible();
		const text = await alice.page.evaluate(() => navigator.clipboard.readText());
		expect(text).toContain("## Result");
		expect(text).toContain("| alpha | 1 |");
	});

	test("a follow-up turn sends the earlier messages to the model", async ({ alice }) => {
		const t = token("fu");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`first question ${t}`, `Mock answer to: first question ${t}`);
		await chat.ask(`second question ${t}`, `Mock answer to: second question ${t}`);

		const reqs = await requestsWith(`second question ${t}`);
		expect(reqs).toHaveLength(1);
		const roles = reqs[0].messages.map((m) => m.role);
		const texts = reqs[0].messages.map((m) => String(m.content));
		expect(lastUserText(reqs[0])).toContain(`second question ${t}`);
		expect(texts.some((x) => x.includes(`first question ${t}`))).toBe(true);
		expect(texts.some((x) => x.includes(`Mock answer to: first question ${t}`))).toBe(true);
		expect(roles.filter((r) => r === "user")).toHaveLength(2);
		await expect(chat.userBubbles).toHaveCount(2);
		await expect(chat.assistantBubbles).toHaveCount(2);
	});

	test("the thinking indicator shows while the turn runs", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.send(`take time #slow:4 ${token("slow")}`);

		await expect(chat.typing).toBeVisible();
		// thinking_animation braille, thinking_detail status: art and elapsed time
		await expect(chat.typing.locator(".uc-ai-ascii")).toBeVisible();
		await expect(chat.typing.locator(".uc-ai-typing-elapsed")).toContainText(/\d+s/);
		await expect(chat.stopButton).toBeVisible();
		await expect(chat.answer("Mock answer to: take time")).toBeVisible();
		await chat.waitIdle();
	});

	test("with thinking_detail tools the indicator tells a tool run apart", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.send(`slow tool #tool #slow:3 ${token("tl")}`);

		const phase = chat.typing.locator(".uc-ai-typing-phase");
		await expect(phase).toContainText("Thinking");
		// the progress hook shows the running tool as a placeholder step
		await expect(chat.root.locator(".uc-ai-tool-step.is-running")).toBeVisible();
		await expect(phase).toContainText("Running a tool");
		await expect(phase).not.toContainText("E2E_CALC");
		await expect(chat.answer("The calculator returned")).toBeVisible();
		await chat.waitIdle();
		await expect(chat.root.locator(".uc-ai-tool-step.is-running")).toHaveCount(0);
		await expect(chat.root.locator(".uc-ai-tool-step")).toHaveCount(1);
	});

	test("Stop ends the turn as cancelled", async ({ alice }) => {
		const t = token("stop");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.send(`stop me #slow:8 ${t}`);
		await expect(chat.stopButton).toBeVisible();

		await chat.stopButton.click();
		await expect(chat.answer("Response stopped.")).toBeVisible();
		await chat.waitIdle();
		await expect(chat.answer(`Mock answer to: stop me`)).toHaveCount(0);

		await expect.poll(() => turnRow(t)[0]?.turn_status, { timeout: 30_000 }).toBe("cancelled");
	});

	test("Stop while the send is still in flight cancels the queued turn", async ({ alice }) => {
		const t = token("stop");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		// hold the AI_SEND_MESSAGE request, so Stop comes before the server answers
		await alice.page.route("**/wwv_flow.ajax*", async (route) => {
			if ((route.request().postData() || "").includes("x01=AI_SEND_MESSAGE")) {
				await new Promise((r) => setTimeout(r, 1500));
			}
			await route.continue();
		});
		await chat.send(`stop early ${t}`);
		await chat.stopButton.click();
		await expect(chat.answer("Response stopped.")).toBeVisible();

		await expect.poll(() => turnRow(t)[0]?.turn_status, { timeout: 30_000 }).toBe("cancelled");
		await chat.waitIdle();
		await expect(chat.answer(`Mock answer to: stop early ${t}`)).toHaveCount(0);
	});

	test("a reload during a running turn picks the turn up again", async ({ alice }) => {
		const t = token("reload");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.send(`survive reload #slow:4 ${t}`);
		await expect(chat.typing).toBeVisible();
		await alice.page.reload();

		await expect(chat.userBubbles.filter({ hasText: t })).toBeVisible();
		await expect(chat.answer(`Mock answer to: survive reload ${t}`)).toBeVisible();
		await chat.waitIdle();
	});

	test("a provider error ends in an error bubble with the generic text", async ({ alice }) => {
		const t = token("err");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.send(`fail please #error ${t}`);

		const alert = chat.root.locator(".uc-ai-msg-bubble-error");
		await expect(alert).toBeVisible();
		await expect(alert).toHaveText("An error occurred while processing your request. Please try again.");
		await expect(alert).toHaveAttribute("role", "alert");
		await chat.waitIdle();
		expect(turnRow(t)[0]?.turn_status).toBe("error");
	});

	test("with show_errors the error bubble carries the real error text", async ({ alice }) => {
		const t = token("err");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.send(`fail please #error ${t}`);

		const alert = chat.root.locator(".uc-ai-msg-bubble-error");
		await expect(alert).toBeVisible();
		await chat.waitIdle();
		const row = turnRow(t)[0];
		expect(row.turn_status).toBe("error");
		expect(row.error_detail).toBeTruthy();
		await expect(alert).not.toHaveText("An error occurred while processing your request. Please try again.");
		const firstLine = String(row.error_detail).split("\n")[0].trim();
		await expect(alert).toContainText(firstLine.slice(0, 40));
	});

	test("tokens show next to the answer when show_metadata is on", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`count tokens ${token("tok")}`, "Mock answer to: count tokens");
		await expect(chat.root.locator(".uc-ai-msg-tokens").last()).toContainText("11 in / 7 out");
	});

	test("no tokens when show_metadata is off", async ({ alice }) => {
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`count tokens ${token("tok")}`, "Mock answer to: count tokens");
		await expect(chat.root.locator(".uc-ai-msg-tokens")).toHaveCount(0);
	});
});

test("a turn with more tool rows than a history page shows its answer", async ({ alice }) => {
	const t = token("many");
	await alice.open(1);
	const chat = alice.chat("chat_basic");
	// 30 calls and 30 results: 60 rows before the answer. The poll read 50.
	await chat.send(`count ${t} #manytools`);
	await expect(chat.answer("The calculator returned").last()).toBeVisible({ timeout: 60_000 });
	await chat.waitIdle();
});

