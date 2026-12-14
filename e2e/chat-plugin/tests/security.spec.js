import { query, refusalReason, sessionFeedback, turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";
import { requestsWith } from "./support/mock.js";

// APEX does not pass the text of an error raised in a plug-in's Ajax callback
// to the browser: every refusal arrives as this generic error. The tests
// therefore read the real ORA error from the APEX debug log of that request
// (refusalReason) and check the effect (no rows, no model call, nothing leaked).
const REFUSED = "Error in PLSQL code raised during plug-in processing.";
const NOT_OWNER = "ORA-20002";
const WRONG_AGENT = "ORA-20005";
const TURN_RUNNING = "ORA-20006";

/** Asserts a refused call and the ORA error behind it. */
function expectRefused(res, ora, label) {
	expect(res.ok, label).toBe(false);
	expect(res.text, label).toContain(REFUSED);
	expect(refusalReason(res.text), label).toContain(ora);
}

/** Alice has one finished conversation on page 1; returns its ids. */
async function aliceConversation(alice, t) {
	await alice.open(1);
	await alice.chat("chat_basic").ask(`secret of alice ${t}`, `Mock answer to: secret of alice ${t}`);
	const row = turnRow(t)[0];
	return { sessionId: row.session_id, userMessageId: row.id };
}

test.describe("session ownership", () => {
	test("Bob cannot read Alice's conversation", async ({ alice, bob }) => {
		const t = token("sec");
		const { sessionId } = await aliceConversation(alice, t);

		await bob.open(1);
		const chat = bob.chat("chat_basic");
		await chat.waitReady();
		const res = await chat.rawCall({ x01: "AI_FETCH_MESSAGES", x02: sessionId });
		expectRefused(res, NOT_OWNER);
		expect(res.text).not.toContain(t);
	});

	test("Bob cannot post into Alice's conversation", async ({ alice, bob }) => {
		const t = token("sec");
		const { sessionId } = await aliceConversation(alice, t);
		const t2 = token("sec");

		await bob.open(1);
		const chat = bob.chat("chat_basic");
		await chat.waitReady();
		const res = await chat.rawCall({
			x01: "AI_SEND_MESSAGE",
			x02: sessionId,
			x03: `bob was here ${t2}`,
			x04: "E2E_AGENT",
		});
		expectRefused(res, NOT_OWNER);
		expect(turnRow(t2)).toHaveLength(0);
		expect(await requestsWith(t2)).toHaveLength(0);
	});

	test("Bob cannot rate, cancel or inspect Alice's conversation", async ({ alice, bob }) => {
		const t = token("sec");
		const { sessionId, userMessageId } = await aliceConversation(alice, t);

		await bob.open(1);
		const chat = bob.chat("chat_basic");
		await chat.waitReady();
		for (const params of [
			{ x01: "AI_SET_FEEDBACK", x02: sessionId, x03: "down", x04: "bob" },
			{ x01: "AI_CANCEL", x02: sessionId, x03: String(userMessageId) },
			{ x01: "AI_EXEC_DETAILS", x02: sessionId },
			{ x01: "AI_SET_TITLE", x02: sessionId, x03: "hijacked" },
		]) {
			const res = await chat.rawCall(params);
			expectRefused(res, NOT_OWNER, params.x01);
		}
		const fb = sessionFeedback(sessionId);
		expect(fb?.feedback_rating ?? null).toBeNull();
		const [title] = query("select title from uc_ai_agent_sessions where session_id = :sid", { sid: sessionId });
		expect(title?.title ?? null).not.toBe("hijacked");
	});

	test("a page with Bob's own session item never shows Alice's conversation", async ({ alice, bob }) => {
		// Bob sets nothing; the region renders his own (empty) state, and
		// resume_latest on page 4 never returns another user's conversation.
		const t = token("sec");
		await aliceConversation(alice, t);
		await bob.open(1);
		const chat = bob.chat("chat_basic");
		await chat.waitReady();
		await expect(chat.root.getByText(t)).toHaveCount(0);
	});
});

test.describe("agent binding", () => {
	test("AI_SEND_MESSAGE that names another agent code is refused", async ({ alice }) => {
		const t = token("bind");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();
		const session = await chat.rawCall({ x01: "AI_NEW_SESSION", x02: "E2E_AGENT" });
		expect(session.ok).toBe(true);

		const res = await chat.rawCall({
			x01: "AI_SEND_MESSAGE",
			x02: session.data.sessionId,
			x03: `run the other agent ${t}`,
			x04: "MATH_AGENT",
		});
		expectRefused(res, WRONG_AGENT);
		expect(turnRow(t)).toHaveLength(0);
		expect(await requestsWith(t)).toHaveLength(0);
	});

	test("the agent code is compared exactly, not case-folded", async ({ alice }) => {
		const t = token("bind");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();
		const session = await chat.rawCall({ x01: "AI_NEW_SESSION", x02: "E2E_AGENT" });
		const res = await chat.rawCall({
			x01: "AI_SEND_MESSAGE",
			x02: session.data.sessionId,
			x03: `lower case ${t}`,
			x04: "e2e_agent",
		});
		expectRefused(res, WRONG_AGENT);
		expect(turnRow(t)).toHaveLength(0);
	});

	test("a version the region does not pin is refused", async ({ alice }) => {
		const t = token("bind");
		// page 1 pins no version: naming one is a mismatch
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();
		const s1 = await chat.rawCall({ x01: "AI_NEW_SESSION", x02: "E2E_AGENT" });
		const r1 = await chat.rawCall({
			x01: "AI_SEND_MESSAGE",
			x02: s1.data.sessionId,
			x03: `pinned one ${t}`,
			x04: "E2E_AGENT",
			x05: "1",
		});
		expectRefused(r1, WRONG_AGENT);

		// page 2 pins version 1: version 2 and no version are mismatches
		await alice.open(2);
		const plain = alice.chat("chat_plain");
		await plain.waitReady();
		const s2 = await plain.rawCall({ x01: "AI_NEW_SESSION", x02: "E2E_AGENT", x03: "1" });
		for (const version of ["2", ""]) {
			const r = await plain.rawCall({
				x01: "AI_SEND_MESSAGE",
				x02: s2.data.sessionId,
				x03: `version ${version} ${t}`,
				x04: "E2E_AGENT",
				x05: version,
			});
			expectRefused(r, WRONG_AGENT, `version "${version}"`);
		}
		expect(turnRow(t)).toHaveLength(0);
		expect(await requestsWith(t)).toHaveLength(0);

		// the pinned version itself is accepted
		const ok = await plain.rawCall({
			x01: "AI_SEND_MESSAGE",
			x02: s2.data.sessionId,
			x03: `version ok ${t}`,
			x04: "E2E_AGENT",
			x05: "1",
		});
		expect(ok.ok).toBe(true);
		expect(ok.data.turnStatus).toBe("pending");
	});

	test("an unknown Ajax method is refused", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();
		const res = await chat.rawCall({ x01: "AI_DROP_EVERYTHING" });
		expectRefused(res, "ORA-20001");
	});
});

test.describe("conversation bound to its agent", () => {
	test("a region of another agent cannot read or continue the conversation", async ({ alice }) => {
		const t = token("agt");
		const { sessionId } = await aliceConversation(alice, t);
		const t2 = token("agt");

		// Page 9 runs E2E_MAP_AGENT; the conversation belongs to E2E_AGENT.
		await alice.open(9);
		const chat = alice.chat("chat_mapping");
		await chat.waitReady();
		expectRefused(await chat.rawCall({ x01: "AI_FETCH_MESSAGES", x02: sessionId }), NOT_OWNER, "fetch");
		expectRefused(
			await chat.rawCall({ x01: "AI_SEND_MESSAGE", x02: sessionId, x03: `other agent ${t2}`, x04: "E2E_MAP_AGENT" }),
			NOT_OWNER,
			"send",
		);
		expect(turnRow(t2)).toHaveLength(0);
	});

	test("a region pinned to a version cannot open a conversation of the unpinned agent", async ({ alice }) => {
		const t = token("agt");
		const { sessionId } = await aliceConversation(alice, t);

		// Page 2 pins E2E_AGENT to version 1; page 1 does not pin it.
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.waitReady();
		expectRefused(await chat.rawCall({ x01: "AI_FETCH_MESSAGES", x02: sessionId }), NOT_OWNER);
	});
});

test.describe("one turn at a time", () => {
	test("a second send while a turn runs is refused, and works after it", async ({ alice }) => {
		const t = token("busy");
		const t2 = token("busy");
		const t3 = token("busy");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.send(`long one ${t} #slow:6`);
		const sessionId = turnRow(t)[0].session_id;

		// What a second tab would send into the same conversation
		const res = await chat.rawCall({ x01: "AI_SEND_MESSAGE", x02: sessionId, x03: `second tab ${t2}`, x04: "E2E_AGENT" });
		expectRefused(res, TURN_RUNNING);
		expect(turnRow(t2)).toHaveLength(0);

		await expect(chat.answer(`Mock answer to: long one ${t}`)).toBeVisible({ timeout: 30_000 });
		await chat.waitIdle();
		await chat.ask(`after ${t3}`, `Mock answer to: after ${t3}`);
	});
});

