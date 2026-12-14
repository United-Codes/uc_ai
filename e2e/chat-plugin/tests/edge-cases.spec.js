import { query, turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";

/** Collects the bodies of every AI_FETCH_MESSAGES response of the page. */
function recordFetches(page) {
	const bodies = [];
	page.on("response", async (res) => {
		const post = res.request().postData() || "";
		if (res.url().includes("wwv_flow.ajax") && post.includes("x01=AI_FETCH_MESSAGES")) {
			bodies.push(await res.text().catch(() => ""));
		}
	});
	return bodies;
}

test.describe("edge cases", () => {
	test("HTML inside a widget spec renders as text", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`hostile #widgetxss ${token("wx")}`, "Hostile widget below.");
		await alice.page.waitForLoadState("networkidle");

		const slot = chat.assistantBubbles.last().locator(".ucai-w-slot");
		await expect(slot).toHaveCount(1);
		await expect(slot.locator("img, b")).toHaveCount(0);
		await expect(slot).toContainText('<img src="x"');
		expect(await alice.page.evaluate(() => window.__xss)).toBeUndefined();
	});

	test("without show_errors no error detail or widget reason reaches the browser", async ({ alice }) => {
		const t = token("gate");
		await alice.open(2);
		const bodies = recordFetches(alice.page);
		const chat = alice.chat("chat_plain");
		await chat.send(`fail #error ${t}`);
		await expect(chat.root.locator(".uc-ai-msg-bubble-error")).toBeVisible();
		await chat.waitIdle();
		await chat.ask(`broken #widgetbad ${t}`, "Broken widget below.");

		const detail = turnRow(`fail #error ${t}`)[0].error_detail;
		expect(detail).toBeTruthy();
		const all = bodies.join("\n");
		expect(all).not.toContain("errorDetail");
		expect(all).not.toContain("rejected");
		expect(all).not.toContain(String(detail).split("\n")[0].slice(0, 30));
	});

	test("an error answer carries no feedback control", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.send(`fail #error ${token("fb")}`);
		await expect(chat.root.locator(".uc-ai-msg-bubble-error")).toBeVisible();
		await chat.waitIdle();
		await expect(chat.root.getByRole("button", { name: /^Good response/ })).toHaveCount(0);
	});

	test("a stored conversation title replaces the header and is written once", async ({ alice }) => {
		const t = token("title");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`name me ${t}`, `Mock answer to: name me ${t}`);
		const sid = turnRow(t)[0].session_id;

		// auto_title needs Chrome's on-device model; set the title the way the
		// component does after it generated one
		const first = await chat.rawCall({ x01: "AI_SET_TITLE", x02: sid, x03: `Title ${t}` });
		expect(first.data.sessionTitle).toBe(`Title ${t}`);
		const second = await chat.rawCall({ x01: "AI_SET_TITLE", x02: sid, x03: "Another title" });
		expect(second.data.sessionTitle).toBe(`Title ${t}`);

		await alice.page.reload();
		await expect(chat.title).toHaveText(`Title ${t}`);
		const [row] = query("select title from uc_ai_agent_sessions where session_id = :sid", { sid });
		expect(row.title).toBe(`Title ${t}`);

		// New chat drops back to the configured header
		await chat.startNewChat();
		await expect(chat.title).toHaveText("E2E Basics");
	});

	test("another user's conversation id in an unprotected session item is not rendered", async ({ alice, bob }) => {
		const t = token("item");
		await alice.open(11);
		await alice.chat("chat_right").ask(`alice right ${t}`, `Mock answer to: alice right ${t}`);
		const aliceSid = turnRow(t)[0].session_id;

		await bob.open(11, { P11_RIGHT: aliceSid });
		const chat = bob.chat("chat_right");
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
		await expect(chat.root.getByText(t)).toHaveCount(0);

		// the item was cleared, so Bob's turn opens a conversation of his own
		const t2 = token("item");
		await chat.ask(`bob right ${t2}`, `Mock answer to: bob right ${t2}`);
		const bobRow = turnRow(t2)[0];
		expect(bobRow.session_id).not.toBe(aliceSid);
		expect(bobRow.created_by).toBe("E2E_BOB");
	});

	test("a message sent right after New chat is answered", async ({ alice }) => {
		const t = token("race");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`before ${t}`, `Mock answer to: before ${t}`);

		// Hold AI_NEW_SESSION for a moment so the send lands inside the switch
		// every time, then confirm New chat and send at once.
		await alice.page.route("**/wwv_flow.ajax*", async (route) => {
			if ((route.request().postData() || "").includes("x01=AI_NEW_SESSION")) {
				await new Promise((r) => setTimeout(r, 1500));
			}
			await route.continue();
		});
		await chat.newChatButton.click();
		await alice.page.locator(".ui-dialog").getByRole("button", { name: "OK" }).click();
		await chat.input.fill(`right after ${t}`);
		await chat.input.press("Enter");

		await expect(chat.answer(`Mock answer to: right after ${t}`)).toBeVisible({ timeout: 15_000 });
	});

	test("region DOM ids are unique on the page", async ({ alice }) => {
		await alice.open(11);
		await alice.chat("chat_left").waitReady();
		const dupes = await alice.page.evaluate(() => {
			const seen = new Map();
			for (const el of document.querySelectorAll("[id]")) seen.set(el.id, (seen.get(el.id) || 0) + 1);
			return [...seen].filter(([, n]) => n > 1).map(([id]) => id);
		});
		expect(dupes).toEqual([]);
	});
});
