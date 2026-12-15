import { refusalReason, turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";
import { lastUserText, requestsWith } from "./support/mock.js";

const CONFLICT =
	"This conversation is tied to different data than the page is showing now. Start a new chat to continue here.";

/**
 * Changes the record item the way a user would and waits until the dynamic
 * action has put the value into session state (no page reload).
 */
async function setRecord(page, item, value) {
	const saved = page.waitForResponse(
		(r) => r.url().includes("wwv_flow.ajax") && (r.request().postData() || "").includes(item),
	);
	await page.locator(`#${item}`).fill(value);
	await page.locator(`#${item}`).blur();
	await saved;
}

test.describe("input mapping", () => {
	test("the first turn gets the mapped page values, a follow-up only the text", async ({ alice }) => {
		const t = token("map");
		await alice.open(9);
		const chat = alice.chat("chat_mapping");
		await chat.ask(`first ${t}`, `first ${t}`);

		const [first] = await requestsWith(`first ${t}`);
		expect(lastUserText(first)).toBe(`first ${t} | user=E2E_ALICE | country=Atlantis`);
		await expect(chat.answer(`Mock answer to: first ${t} | user=E2E_ALICE | country=Atlantis`)).toBeVisible();

		await chat.ask(`second ${t}`, `Mock answer to: second ${t}`);
		const [second] = await requestsWith(`second ${t}`);
		expect(lastUserText(second)).toBe(`second ${t}`);
	});
});

test.describe("session init code", () => {
	test("runs in the job with the page values of the request", async ({ alice }) => {
		await alice.open(9);
		const chat = alice.chat("chat_mapping");
		await chat.ask(`init #init ${token("init")}`, "Init:");
		await expect(chat.assistantBubbles.last()).toContainText('"marker":"E2E_ALICE/Atlantis"');
	});
});

test.describe("run context", () => {
	test("the tools of the turn receive the run context", async ({ alice }) => {
		const t = token("ctx");
		await alice.open(5, { P5_RECORD: "A" });
		const chat = alice.chat("chat_ctx_error");
		await chat.ask(`which record #ctx ${t}`, "Context:");

		await expect(chat.assistantBubbles.last()).toContainText('{"record_id":"A"}');
		// the model never sees the context: it is not in the tool arguments it wrote
		const reqs = await requestsWith(t);
		expect(JSON.stringify(reqs[0].messages)).not.toContain("record_id");
		expect(JSON.parse(turnRow(t)[0].run_context)).toEqual({ record_id: "A" });
	});

	test("drift policy error refuses the turn and shows a banner", async ({ alice }) => {
		const t1 = token("drift");
		const t2 = token("drift");
		await alice.open(5, { P5_RECORD: "A" });
		const chat = alice.chat("chat_ctx_error");
		await chat.ask(`bind A #ctx ${t1}`, '{"record_id":"A"}');

		await setRecord(alice.page, "P5_RECORD", "B");
		await chat.send(`now B ${t2}`);
		await expect(chat.banner).toContainText(CONFLICT);
		await chat.waitIdle();
		// the optimistic bubble stays, no answer, nothing queued
		await expect(chat.userBubbles.filter({ hasText: t2 })).toBeVisible();
		await expect(chat.answer(`Mock answer to: now B ${t2}`)).toHaveCount(0);
		expect(turnRow(t2)).toHaveLength(0);
		expect(await requestsWith(t2)).toHaveLength(0);

		// New chat resolves the conflict and binds the new record
		await chat.startNewChat();
		await expect(chat.banner).toHaveCount(0);
		await chat.ask(`fresh #ctx ${t2}`, '{"record_id":"B"}');
	});

	test("a reload on another record does not resume the bound conversation", async ({ alice }) => {
		const t = token("drift");
		await alice.open(5, { P5_RECORD: "A" });
		const chat = alice.chat("chat_ctx_error");
		await chat.ask(`bound to A ${t}`, `Mock answer to: bound to A ${t}`);

		await alice.open(5, { P5_RECORD: "B" });
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
		await expect(chat.root.getByText(`bound to A ${t}`)).toHaveCount(0);

		await alice.open(5, { P5_RECORD: "A" });
		// the item was cleared on the B render, so A opens empty as well
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
	});

	test("drift policy new_session starts a new conversation bound to the new values", async ({ alice }) => {
		const t1 = token("drift");
		const t2 = token("drift");
		await alice.open(6, { P6_RECORD: "A" });
		const chat = alice.chat("chat_ctx_new_session");
		await chat.ask(`bind A #ctx ${t1}`, '{"record_id":"A"}');

		await setRecord(alice.page, "P6_RECORD", "B");
		await chat.send(`now B #ctx ${t2}`);
		await expect(chat.answer('{"record_id":"B"}')).toBeVisible();
		await chat.waitIdle();
		await expect(chat.banner).toHaveCount(0);
		// the old transcript belongs to the old conversation
		await expect(chat.userBubbles).toHaveCount(1);
		await expect(chat.root.getByText(`bind A #ctx ${t1}`)).toHaveCount(0);

		const a = turnRow(t1)[0];
		const b = turnRow(t2)[0];
		expect(b.session_id).not.toBe(a.session_id);
		expect(JSON.parse(b.run_context)).toEqual({ record_id: "B" });

		// the session item follows the new conversation (P6_RECORD stays B in
		// session state; a reload would set A again through the URL)
		await alice.open(6);
		await expect(alice.page.locator("#P6_RECORD")).toHaveValue("B");
		await expect(chat.root.getByText(`now B #ctx ${t2}`)).toBeVisible();
	});

	test("drift policy ignore keeps the original binding", async ({ alice }) => {
		const t1 = token("drift");
		const t2 = token("drift");
		await alice.open(7, { P7_RECORD: "A" });
		const chat = alice.chat("chat_ctx_ignore");
		await chat.ask(`bind A #ctx ${t1}`, '{"record_id":"A"}');

		await setRecord(alice.page, "P7_RECORD", "B");
		await chat.send(`now B #ctx ${t2}`);
		await expect(chat.assistantBubbles.filter({ hasText: "Context:" })).toHaveCount(2);
		await chat.waitIdle();
		await expect(chat.assistantBubbles.last()).toContainText('{"record_id":"A"}');
		await expect(chat.banner).toHaveCount(0);
		expect(turnRow(t2)[0].session_id).toBe(turnRow(t1)[0].session_id);
	});

	test("resume_latest with a run context gives one chat per record", async ({ alice }) => {
		const ta = token("rec");
		const tb = token("rec");
		const chat = alice.chat("chat_record");

		await alice.open(8, { P8_RECORD: "A" });
		await chat.ask(`about A ${ta}`, `Mock answer to: about A ${ta}`);

		await alice.open(8, { P8_RECORD: "B" });
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
		await chat.ask(`about B ${tb}`, `Mock answer to: about B ${tb}`);

		await alice.open(8, { P8_RECORD: "A" });
		await expect(chat.answer(`Mock answer to: about A ${ta}`)).toBeVisible();
		await expect(chat.root.getByText(`about B ${tb}`)).toHaveCount(0);

		await alice.open(8, { P8_RECORD: "B" });
		await expect(chat.answer(`Mock answer to: about B ${tb}`)).toBeVisible();
		await expect(chat.root.getByText(`about A ${ta}`)).toHaveCount(0);
	});
});

test.describe("run context page items", () => {
	test("a record changed in the browser but not submitted counts at the next send", async ({ alice }) => {
		const t1 = token("unsub");
		const t2 = token("unsub");
		await alice.open(8, { P8_RECORD: "A" });
		const chat = alice.chat("chat_record");
		await chat.ask(`bind A #ctx ${t1}`, '{"record_id":"A"}');

		// No submit, no dynamic action: only the browser has the new value
		await alice.page.evaluate(() => window.apex.item("P8_RECORD").setValue("B", null, true));
		await chat.send(`now B #ctx ${t2}`);
		await expect(chat.banner).toContainText(CONFLICT);
		await chat.waitIdle();
		expect(turnRow(t2)).toHaveLength(0);
		expect(await requestsWith(t2)).toHaveLength(0);
	});

	test("a run context template that is not valid JSON refuses the send", async ({ alice }) => {
		const t = token("badctx");
		await alice.open(12);
		const chat = alice.chat("chat_bad_ctx");
		const res = await chat.rawCall({ x01: "AI_SEND_MESSAGE", x02: "", x03: `unbound ${t}`, x04: "E2E_AGENT" });
		expect(res.ok).toBe(false);
		expect(refusalReason(res.text)).toContain("ORA-20007");
		expect(turnRow(t)).toHaveLength(0);
		expect(await requestsWith(t)).toHaveLength(0);
	});
});
