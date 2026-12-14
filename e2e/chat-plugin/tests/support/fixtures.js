// Test fixtures: a logged-in APEX session per user and helpers for one chat
// region. Every test logs in afresh, so session state (session items, page
// items) never leaks from one test into the next.
import { test as base, expect } from "@playwright/test";

export const APP_ID = 2641;
export const PASSWORD = "E2e_Welcome_1";

let counter = 0;
/** A token unique to this run; put it into a message to find its turn later. */
export function token(prefix = "t") {
	counter += 1;
	return `${prefix}${Date.now().toString(36)}${counter}`;
}

/** One UC AI Chat region, addressed by its static id. */
export class Chat {
	constructor(page, staticId) {
		this.page = page;
		this.staticId = staticId;
		// The component's own div carries the static id of its region in
		// data-region-id (the APEX region div holds the id itself).
		this.root = page.locator(`[data-region-id="${staticId}"].uc-chat`);
		this.input = this.root.getByPlaceholder("Ask the AI...");
		this.sendButton = this.root.getByRole("button", { name: "Send message" });
		this.stopButton = this.root.getByRole("button", { name: "Stop response" });
		this.newChatButton = this.root.getByRole("button", { name: "New chat" });
		this.title = this.root.locator(".uc-ai-chat-title");
		this.welcome = this.root.locator(".uc-ai-welcome");
		this.userBubbles = this.root.locator(".uc-ai-msg-bubble-user");
		this.assistantBubbles = this.root.locator(".uc-ai-msg-bubble-assistant");
		this.typing = this.root.locator(".uc-ai-typing");
		this.chips = this.root.locator(".uc-ai-prompt-chip");
		this.banner = this.root.locator(".uc-ai-guardrail");
	}

	async waitReady() {
		await expect(this.root.locator(".uc-ai-chat-pane")).toBeVisible();
	}

	/** Types a message and sends it with Enter. Does not wait for the answer. */
	async send(text) {
		await expect(this.sendButton).toBeVisible();
		await this.input.fill(text);
		await this.input.press("Enter");
		await expect(this.userBubbles.filter({ hasText: text.trim() }).last()).toBeVisible();
	}

	/** New chat, confirmed when it asks, until the empty chat shows. */
	async startNewChat() {
		await this.newChatButton.click();
		const dialog = this.page.locator(".ui-dialog").filter({ hasText: "Start a new conversation?" });
		if (await this.userBubbles.count()) {
			await dialog.getByRole("button", { name: "OK" }).click();
		}
		await expect(this.welcome).toBeVisible();
		await expect(this.userBubbles).toHaveCount(0);
	}

	/** The assistant bubble that contains the text. */
	answer(text) {
		return this.assistantBubbles.filter({ hasText: text });
	}

	/** Waits until the turn is over: no indicator, the Send button is back. */
	async waitIdle() {
		await expect(this.typing).toHaveCount(0);
		await expect(this.sendButton).toBeVisible();
	}

	/** Sends a message and waits for an answer that contains `expected`. */
	async ask(text, expected) {
		await this.send(text);
		await expect(this.answer(expected).last()).toBeVisible();
		await this.waitIdle();
	}

	/** The ajax identifier of this region's plug-in. */
	ajaxId() {
		return this.root.evaluate((el) => el.closest("uc-apex-chat")?.ajaxId);
	}

	/**
	 * A raw call of the plug-in's Ajax callback, as a crafted request would make
	 * it. Resolves to {ok, data} or {ok:false, status, text}; never throws.
	 */
	async rawCall(params) {
		const ajaxId = await this.ajaxId();
		return this.page.evaluate(
			([id, x]) =>
				new Promise((resolve) => {
					window.apex.server.plugin(id, x, {
						dataType: "json",
						success: (data) => resolve({ ok: !data?.error, data, text: JSON.stringify(data) }),
						error: (jq) => resolve({ ok: false, status: jq.status, text: jq.responseText }),
					});
				}),
			[ajaxId, params],
		);
	}
}

/** A browser context logged in to the E2E app as one user. */
export class AppSession {
	constructor(context, page, user) {
		this.context = context;
		this.page = page;
		this.user = user;
		this.sessionId = null;
	}

	static async login(browser, user) {
		const context = await browser.newContext();
		const page = await context.newPage();
		const s = new AppSession(context, page, user);
		await page.goto(`r/uc_ai/uc-ai-chat-e2e/login`);
		await page.locator("#P9999_USERNAME").fill(user);
		await page.locator("#P9999_PASSWORD").fill(PASSWORD);
		await page.locator("#P9999_PASSWORD").press("Enter");
		await page.waitForURL(/\/basics\?session=/);
		s.sessionId = await page.evaluate(() => window.apex.env.APP_SESSION);
		return s;
	}

	/**
	 * Opens an app page, optionally setting page items through the URL, and
	 * waits until every chat region on it has rendered.
	 */
	async open(pageId, items = {}) {
		const names = Object.keys(items).join(",");
		const values = Object.values(items).join(",");
		const url = `f?p=${APP_ID}:${pageId}:${this.sessionId}::NO::${names}:${values}`;
		await this.page.goto(url);
		await expect(this.page.locator(".uc-chat").first()).toBeVisible();
		await expect(this.page.locator(".uc-chat p", { hasText: "Initializing" })).toHaveCount(0);
	}

	chat(staticId) {
		return new Chat(this.page, staticId);
	}

	async close() {
		await this.context.close();
	}
}

export const test = base.extend({
	/** Logged in as E2E_ALICE. */
	alice: async ({ browser }, use) => {
		const s = await AppSession.login(browser, "E2E_ALICE");
		await use(s);
		await s.close();
	},
	/** Logged in as E2E_BOB, in a separate browser context. */
	bob: async ({ browser }, use) => {
		const s = await AppSession.login(browser, "E2E_BOB");
		await use(s);
		await s.close();
	},
});

export { expect };
