import { exec, query, turnRow } from "./support/db.js";
import { AppSession, expect, test, token } from "./support/fixtures.js";

/** The APEX confirm dialog that New chat opens. */
function confirmDialog(page) {
	return page.locator(".ui-dialog").filter({ hasText: "Start a new conversation?" });
}

test.describe("conversation lifecycle", () => {
	test("New chat asks first; Cancel keeps the conversation", async ({ alice }) => {
		const t = token("nc");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`keep me ${t}`, `Mock answer to: keep me ${t}`);

		await chat.newChatButton.click();
		const dialog = confirmDialog(alice.page);
		await expect(dialog).toBeVisible();
		await dialog.getByRole("button", { name: "Cancel" }).click();
		await expect(dialog).toBeHidden();
		await expect(chat.answer(`Mock answer to: keep me ${t}`)).toBeVisible();
	});

	test("New chat with OK empties the chat and brings back the prompts", async ({ alice }) => {
		const t = token("nc");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`drop me ${t}`, `Mock answer to: drop me ${t}`);
		await expect(chat.chips).toHaveCount(0);

		await chat.newChatButton.click();
		const dialog = confirmDialog(alice.page);
		await dialog.getByRole("button", { name: "OK" }).click();
		await expect(chat.welcome).toBeVisible();
		await expect(chat.userBubbles).toHaveCount(0);
		await expect(chat.chips).toHaveCount(2);

		// the new, empty conversation is what the session item now holds
		await alice.page.reload();
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
		await expect(chat.answer(`Mock answer to: drop me ${t}`)).toHaveCount(0);
	});

	test("New chat on an empty conversation does not ask", async ({ alice }) => {
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.waitReady();
		await chat.newChatButton.click();
		await expect(confirmDialog(alice.page)).toHaveCount(0);
		await expect(chat.welcome).toBeVisible();
	});

	test("a reload keeps the conversation through the session item", async ({ alice }) => {
		const t = token("rl");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`remember me ${t}`, `Mock answer to: remember me ${t}`);

		await alice.page.reload();
		await chat.waitReady();
		await expect(chat.userBubbles.filter({ hasText: `remember me ${t}` })).toBeVisible();
		await expect(chat.answer(`Mock answer to: remember me ${t}`)).toBeVisible();

		// and the next turn continues the same conversation
		await chat.ask(`again ${t}`, `Mock answer to: again ${t}`);
		await expect(chat.userBubbles).toHaveCount(2);
	});

	test("without a session item a reload starts empty", async ({ alice }) => {
		const t = token("rl");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`forget me ${t}`, `Mock answer to: forget me ${t}`);
		await alice.page.reload();
		await chat.waitReady();
		await expect(chat.welcome).toBeVisible();
		await expect(chat.userBubbles).toHaveCount(0);
	});

	test("resume_latest opens the newest conversation in a new APEX session", async ({ alice, browser }) => {
		const t = token("rs");
		await alice.open(4);
		const chat = alice.chat("chat_resume");
		await chat.ask(`older ${t}`, `Mock answer to: older ${t}`);
		await chat.startNewChat();
		await chat.ask(`newer ${t}`, `Mock answer to: newer ${t}`);

		const again = await AppSession.login(browser, "E2E_ALICE");
		try {
			expect(again.sessionId).not.toBe(alice.sessionId);
			await again.open(4);
			const resumed = again.chat("chat_resume");
			await expect(resumed.answer(`Mock answer to: newer ${t}`)).toBeVisible();
			await expect(resumed.answer(`Mock answer to: older ${t}`)).toHaveCount(0);
		} finally {
			await again.close();
		}
	});

	test("resume_latest never opens another user's conversation", async ({ alice, bob }) => {
		const t = token("rs");
		await alice.open(4);
		await alice.chat("chat_resume").ask(`alice only ${t}`, `Mock answer to: alice only ${t}`);

		await bob.open(4);
		const chat = bob.chat("chat_resume");
		await chat.waitReady();
		await expect(chat.root.getByText(`alice only ${t}`)).toHaveCount(0);
	});
});

test.describe("a turn whose job never starts", () => {
	test("is marked as an error after the grace period, and the next send works", async ({ alice }) => {
		const t = token("nostart");
		const t2 = token("nostart");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`before ${t}`, `Mock answer to: before ${t}`);
		const { session_id: sessionId } = turnRow(t)[0];

		// A queued turn of 11 minutes ago whose job exists but is disabled, the
		// same as a job that the scheduler never runs
		exec(`
declare
  l_id number;
begin
  insert into uc_ai_chat_messages (session_id, role, content, agent_code, turn_status, created_by, created_at)
  values ('${sessionId}', 'user', 'stuck ${t2}', 'E2E_AGENT', 'pending', 'E2E_ALICE',
          cast(systimestamp as timestamp) - interval '11' minute)
  returning id into l_id;
  sys.dbms_scheduler.create_job(
    job_name   => 'UC_AI_EXEC_' || l_id,
    job_type   => 'PLSQL_BLOCK',
    job_action => 'begin null; end;',
    enabled    => false
  );
  commit;
end;`);
		const stuck = turnRow(t2)[0];

		await alice.page.reload();
		await chat.waitReady();
		await expect.poll(() => turnRow(t2)[0].turn_status, { timeout: 20_000 }).toBe("error");
		expect(turnRow(t2)[0].error_detail).toContain("did not start");
		expect(query("select job_name from user_scheduler_jobs where job_name = :j", { j: `UC_AI_EXEC_${stuck.id}` })).toHaveLength(0);

		// The conversation is not blocked by the job any more
		await chat.ask(`after ${t2}`, `Mock answer to: after ${t2}`);
	});
});
