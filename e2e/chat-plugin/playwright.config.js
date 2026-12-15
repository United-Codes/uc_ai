import { defineConfig, devices } from "@playwright/test";

// The suite runs against a real APEX instance with app 2641 "UC AI Chat E2E"
// (install.sh) and a scripted mock LLM (mock-llm/server.mjs). One worker: the
// mock records every model request in one list, and every turn is a
// dbms_scheduler job in the one database, so parallel tests only add noise.
export default defineConfig({
	testDir: "./tests",
	fullyParallel: false,
	workers: 1,
	retries: 0,
	timeout: 120_000,
	expect: { timeout: 30_000 },
	reporter: [["list"], ["html", { open: "never" }]],
	globalSetup: "./tests/global-setup.js",
	use: {
		...devices["Desktop Chrome"],
		baseURL: process.env.APEX_BASE_URL || "https://localhost:8543/ords/",
		ignoreHTTPSErrors: true,
		trace: "retain-on-failure",
		screenshot: "only-on-failure",
	},
	webServer: {
		command: "node mock-llm/server.mjs",
		url: "http://localhost:11999/__health",
		reuseExistingServer: true,
		timeout: 10_000,
	},
});
