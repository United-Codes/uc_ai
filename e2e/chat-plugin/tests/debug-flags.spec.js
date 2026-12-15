import { turnRow } from "./support/db.js";
import { expect, test, token } from "./support/fixtures.js";
import { requestsWith } from "./support/mock.js";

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

test.describe("debug flags", () => {
	test("tool calls and reasoning show with the flags on", async ({ alice }) => {
		const t = token("dbg");
		await alice.open(1);
		const chat = alice.chat("chat_basic");
		await chat.ask(`calc #tool #think ${t}`, "The calculator returned");

		const step = chat.root.locator(".uc-ai-tool-step").last();
		await expect(step.locator(".uc-ai-tool-step-name")).toHaveText("E2E_CALC");
		await expect(step.locator(".uc-ai-tool-step-status")).toContainText("success");

		const input = step.locator(".uc-ai-tool-row", { hasText: "Input" });
		await input.locator("summary").click();
		await expect(input).toContainText("6*7");
		const output = step.locator(".uc-ai-tool-row", { hasText: "Output" });
		await output.locator("summary").click();
		await expect(output).toContainText("42");

		const reasoning = chat.root.locator(".uc-ai-reasoning").last();
		await expect(reasoning).toContainText("Reasoning");
		await reasoning.locator("summary").click();
		await expect(reasoning.locator(".uc-ai-reasoning-body")).toContainText("keep it brief");

		// the mock was called twice: tool request, then the final answer
		expect(await requestsWith(t)).toHaveLength(2);
	});

	test("with the flags off nothing of the tool or reasoning reaches the browser", async ({ alice }) => {
		const t = token("dbg");
		await alice.open(2);
		const bodies = recordFetches(alice.page);
		const chat = alice.chat("chat_plain");
		await chat.ask(`calc #tool #think ${t}`, "The calculator returned");

		await expect(chat.root.locator(".uc-ai-tool-step")).toHaveCount(0);
		await expect(chat.root.locator(".uc-ai-reasoning")).toHaveCount(0);
		expect(await requestsWith(t)).toHaveLength(2);

		// Server-side gating: the responses do not carry the hidden fields.
		expect(bodies.length).toBeGreaterThan(0);
		const all = bodies.join("\n");
		expect(all).toContain("The calculator returned");
		expect(all).not.toContain("E2E_CALC");
		expect(all).not.toContain("reasoningContent");
		expect(all).not.toContain("toolInput");
		expect(all).not.toContain("inputTokens");
	});

	test("the debug details call is refused without show_debug", async ({ alice }) => {
		const t = token("dbg");
		await alice.open(2);
		const chat = alice.chat("chat_plain");
		await chat.ask(`plain ${t}`, `Mock answer to: plain ${t}`);
		const sid = turnRow(t)[0].session_id;
		// The plain region has no debug button; a crafted call gets enabled:false.
		const res = await chat.rawCall({ x01: "AI_EXEC_DETAILS", x02: sid });
		expect(res.ok).toBe(true);
		expect(res.data.enabled).toBe(false);
	});
});
