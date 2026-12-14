import { query, refusalReason, turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";
import { requestsWith } from "./support/mock.js";

// Client tools (browser actions) and tool approval, against the real backend.
// Page 13 has a policy for apex_show_message and apex_set_item on P13_TARGET.
// E2E_SEND needs approval (mode always) and records each real run in e2e_sent.

/** Number of real runs of E2E_SEND. */
function sentCount() {
	return Number(query("select count(*) as n from e2e_sent")[0].n);
}

/** The approval row of the turn whose text holds the token. */
function approvalOf(t) {
	const sessionId = turnRow(t)[0].session_id;
	return query(
		`select id, status, tool_code, acting_user, approver
		   from uc_ai_tool_approvals where session_id = :s order by id`,
		{ s: sessionId },
	);
}

function card(chat) {
	return chat.root.locator(".uc-ai-approval");
}

test.describe("tool approval", () => {
	test("a call that needs approval shows a card and does not run", async ({ alice }) => {
		const t = token("appr");
		const before = sentCount();
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`send it #approve ${t}`);

		await expect(card(chat)).toBeVisible({ timeout: 30_000 });
		await expect(card(chat)).toContainText("E2E_SEND");
		await expect(card(chat).locator(".uc-ai-approval-args")).toContainText('"bob"');
		await chat.waitIdle();
		expect(sentCount()).toBe(before);

		const [row] = approvalOf(t);
		expect(row.status).toBe("pending");
		expect(row.acting_user).toBe("E2E_ALICE");
		expect(row.approver).toBe("uc_ai_chat");
	});

	test("approve runs the call once and the resume turn answers", async ({ alice }) => {
		const t = token("appr");
		const before = sentCount();
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`send it #approve ${t}`);
		await expect(card(chat)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		await card(chat).getByRole("button", { name: "Approve E2E_SEND" }).click();
		await expect(chat.answer('"sent_to": "bob"')).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		await expect(card(chat)).toHaveCount(0);

		expect(sentCount()).toBe(before + 1);
		expect(approvalOf(t)[0].status).toBe("executed");
	});

	test("deny does not run the call", async ({ alice }) => {
		const t = token("appr");
		const before = sentCount();
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`send it #approve ${t}`);
		await expect(card(chat)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		await card(chat).getByRole("button", { name: "Deny E2E_SEND" }).click();
		await expect.poll(() => approvalOf(t)[0].status, { timeout: 30_000 }).toBe("denied");
		// the resume turn tells the model, and the model answers with the result it got
		await expect(chat.answer("After the decision the tool returned")).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		await expect(card(chat)).toHaveCount(0, { timeout: 30_000 });
		expect(sentCount()).toBe(before);
	});

	test("a request that waits shows again after a reload and can be approved", async ({ alice }) => {
		const t = token("appr");
		const before = sentCount();
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`send it #approve ${t}`);
		await expect(card(chat)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		await alice.page.reload();
		await chat.waitReady();
		await expect(card(chat)).toBeVisible();
		await card(chat).getByRole("button", { name: "Approve E2E_SEND" }).click();
		await expect(chat.answer('"sent_to": "bob"')).toBeVisible({ timeout: 30_000 });
		expect(sentCount()).toBe(before + 1);
	});

	test("another user cannot decide the request", async ({ alice, bob }) => {
		const t = token("appr");
		const before = sentCount();
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`send it #approve ${t}`);
		await expect(card(chat)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		const [row] = approvalOf(t);
		const sessionId = turnRow(t)[0].session_id;

		await bob.open(13);
		const res = await bob.chat("chat_client").rawCall({ x01: "AI_APPROVE", x02: sessionId, x03: String(row.id) });
		expect(res.data?.decided).toBe(false);
		expect(res.data?.reason).toBe("forbidden");
		expect(approvalOf(t)[0].status).toBe("pending");
		expect(sentCount()).toBe(before);
	});
});

test.describe("client tools", () => {
	test("apex_show_message shows the text as an APEX success message", async ({ alice }) => {
		const t = token("cmsg");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`greet me #clientmsg ${t}`);
		await expect(alice.page.locator("#APEX_SUCCESS_MESSAGE")).toContainText("Hello from the agent", {
			timeout: 30_000,
		});
		await expect(chat.root.locator(".uc-ai-action-note")).toBeVisible();
		await chat.waitIdle();
	});

	test("apex_set_item sets the allowed item", async ({ alice }) => {
		const t = token("citem");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`fill it #clientitem ${t}`);
		await expect(alice.page.locator("#P13_TARGET")).toHaveValue("set by the agent", { timeout: 30_000 });
		await chat.waitIdle();
	});

	test("an action runs once: a reload does not run it again", async ({ alice }) => {
		const t = token("cmsg");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`greet me #clientmsg ${t}`);
		await expect(alice.page.locator("#APEX_SUCCESS_MESSAGE")).toContainText("Hello from the agent", {
			timeout: 30_000,
		});
		await chat.waitIdle();

		await alice.page.reload();
		await chat.waitReady();
		await expect(chat.userBubbles.filter({ hasText: t })).toBeVisible();
		// give a late action the time of two polls
		await alice.page.waitForTimeout(4_000);
		await expect(alice.page.locator("#APEX_SUCCESS_MESSAGE")).not.toContainText("Hello from the agent");
	});

	test("ask_user shows a question card that survives a reload, and the answers go back as one message", async ({
		alice,
	}) => {
		const t = token("cask");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`plan it #askuser ${t}`);
		const card = chat.root.locator("form.uc-ai-questions");
		await expect(card).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		// The model got the full schema: an array of question objects
		const [first] = await requestsWith(t);
		const tool = first.tools.find((x) => x.function?.name === "ask_user");
		const items = tool.function.parameters.properties.questions.items;
		expect(items.type).toBe("object");
		expect(Object.keys(items.properties).sort()).toEqual(["allow_other", "options", "question"]);
		expect(items.required.sort()).toEqual(["options", "question"]);

		await alice.page.reload();
		await chat.waitReady();
		await expect(card).toBeVisible({ timeout: 10_000 });
		await card.getByRole("group", { name: "Which region?" }).getByRole("radio", { name: "Other" }).check();
		await card.getByRole("textbox", { name: "Your answer to: Which region?" }).fill("LATAM");
		await card.getByRole("group", { name: "Which year?" }).getByRole("radio", { name: "2026" }).check();
		await card.getByRole("button", { name: "Send answers" }).click();

		await expect(card).toHaveCount(0);
		await expect(chat.answer(/Mock answer to: Which region\?\s*LATAM\s*Which year\?\s*2026/)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		// the question is no action: nothing was claimed
		expect(
			query("select count(*) as n from uc_ai_chat_client_actions where user_msg_id = :id and claimed_at is not null", {
				id: turnRow(t)[0].id,
			})[0].n,
		).toBe(0);
	});

	test("ask_user with allow_other false shows only the options and sends the one answer", async ({ alice }) => {
		const t = token("caskonly");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`pick a quarter #askonly ${t}`);
		const card = chat.root.locator("form.uc-ai-questions");
		await expect(card).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		const group = card.getByRole("group", { name: "Which quarter?" });
		await expect(card.getByRole("group")).toHaveCount(1);
		await expect(group.getByRole("radio")).toHaveCount(3);
		await expect(group.getByRole("radio", { name: "Other" })).toHaveCount(0);
		await expect(card.getByRole("textbox")).toHaveCount(0);

		const submit = card.getByRole("button", { name: "Send answers" });
		await expect(submit).toHaveAttribute("aria-disabled", "true");
		await group.getByRole("radio", { name: "Q2" }).check();
		await expect(submit).toHaveAttribute("aria-disabled", "false");
		await submit.click();

		await expect(card).toHaveCount(0);
		// one question: the answer alone is the message
		await expect(chat.answer("Mock answer to: Q2")).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
	});

	test("a rejected ask_user call gives no card, the valid call after it does", async ({ alice }) => {
		const t = token("caskbad");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`pick a team #askbad ${t}`);
		const card = chat.root.locator("form.uc-ai-questions");
		await expect(card).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		// The model got the reason of the rejection as the tool result
		const requests = await requestsWith(t);
		const toolMessages = requests[1].messages.filter((m) => m.role === "tool");
		expect(toolMessages).toHaveLength(1);
		expect(toolMessages[0].content).toContain("rejected");
		expect(toolMessages[0].content).toContain("Question 1 needs 2 to 6 options.");

		// Only the valid call is a question
		const group = card.getByRole("group", { name: "Which team?" });
		await expect(card.getByRole("group")).toHaveCount(1);
		await expect(group.getByRole("radio", { name: "Only one" })).toHaveCount(0);
		await expect(group.getByRole("radio", { name: "Red" })).toBeVisible();
		expect(
			query("select count(*) as n from uc_ai_chat_client_actions where user_msg_id = :id and tool_code = 'ask_user'", {
				id: turnRow(t)[0].id,
			})[0].n,
		).toBe(1);

		await group.getByRole("radio", { name: "Blue" }).check();
		await card.getByRole("button", { name: "Send answers" }).click();
		await expect(card).toHaveCount(0);
		await expect(chat.answer("Mock answer to: Blue")).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
	});

	test("an ask_user row cannot be claimed, and a region of another agent cannot claim at all", async ({ alice }) => {
		const t = token("caskclaim");
		await alice.open(13);
		const chat = alice.chat("chat_client");
		await chat.send(`pick a quarter #askonly ${t}`);
		await expect(chat.root.locator("form.uc-ai-questions")).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();

		const row = turnRow(t)[0];
		const [action] = query(
			"select id from uc_ai_chat_client_actions where user_msg_id = :id and tool_code = 'ask_user'",
			{ id: row.id },
		);
		const res = await chat.rawCall({ x01: "AI_CLAIM_ACTION", x02: row.session_id, x03: String(action.id) });
		expect(res.ok).toBe(true);
		expect(res.data).toEqual({ claimed: false, reason: "not_found" });

		// Page 9 runs E2E_MAP_AGENT; the conversation belongs to E2E_AGENT
		await alice.open(9);
		const other = alice.chat("chat_mapping");
		await other.waitReady();
		const refused = await other.rawCall({ x01: "AI_CLAIM_ACTION", x02: row.session_id, x03: String(action.id) });
		expect(refused.ok).toBe(false);
		expect(refusalReason(refused.text)).toContain("ORA-20002");

		expect(
			query("select count(*) as n from uc_ai_chat_client_actions where user_msg_id = :id and claimed_at is not null", {
				id: row.id,
			})[0].n,
		).toBe(0);
	});

	test("a page without a policy does not offer the client tools", async ({ alice }) => {
		const t = token("cnone");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.send(`greet me #clientmsg ${t}`);
		await expect(chat.answer("not available")).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		await expect(alice.page.locator("#APEX_SUCCESS_MESSAGE")).not.toContainText("Hello from the agent");
		expect(query("select count(*) as n from uc_ai_chat_client_actions where user_msg_id = :id", { id: turnRow(t)[0].id })[0].n).toBe(0);
	});
});
