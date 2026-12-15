// Scripted stand-in for the Ollama /api/chat endpoint.
//
// The chat plug-in runs each turn in a dbms_scheduler job inside the database
// container. The agents of the E2E app use the Ollama provider with
// g_base_url = http://host.docker.internal:<port>/api, so every model call of a
// turn arrives here. The answer depends on scenario tags in the newest user
// message, for example "#tool" or "#slow:5". Without a tag the server echoes
// the message. Nothing here calls a real model.
//
// Scenario tags (combine freely, e.g. "#tool #think"):
//   #tool        call tool E2E_CALC, then "The calculator returned <result>."
//   #ctx         call tool E2E_CTX (echoes the run context), then "Context: <json>"
//   #init        call tool E2E_INIT (what Session Init Code stored), then "Init: <json>"
//   #table       call tool E2E_ROWS, then a table widget bound to tool:E2E_ROWS
//   #chart       call tool E2E_ROWS, then a bar chart widget bound to tool:E2E_ROWS
//   #approve     calls E2E_SEND (approval mode always)
//   #clientmsg   calls the client tool apex_show_message
//   #clientitem  calls the client tool apex_set_item on P13_TARGET
//   #askuser     calls the client tool ask_user with two questions
//   #askonly     calls ask_user with one question that allows no own answer
//   #askbad      calls ask_user with one option (rejected), then again with a valid call
//   #manytools   30 parallel E2E_CALC calls in one round, then the calculator answer
//   #think       add thinking (reasoning) to the answer
//   #slow:N      wait N seconds before the answer (every round)
//   #error       HTTP 500
//   #widget      a valid stat_card widget
//   #widgetbad   a stat_card widget without its required "label"
//   #widgetxss   a stat_card widget with HTML in its label and value
//   #status      a status widget (enable it on the region to see it render)
//   #files       a custom e2e_files widget (provider package e2e_widget_provider)
//   #markdown    heading, list, table, code block
//   #xss         script, onerror and javascript: payloads
//   #image       external, same-origin and data: images
//   (none)       "Mock answer to: <text without tags>"
//
// Control endpoints for the tests:
//   GET  /__requests[?contains=x]  every /api/chat request body received, oldest
//                                  first; with contains, only requests whose
//                                  messages mention x
//   POST /__reset                  forget the recorded requests
//   GET  /__health                 200 when the server is up

import http from "node:http";

const PORT = Number(process.env.MOCK_LLM_PORT || 11999);
/** @type {any[]} */
let requests = [];

/** Text of the newest message with the given role. */
function lastOf(messages, role) {
	for (let i = messages.length - 1; i >= 0; i--) {
		if (messages[i].role === role) return String(messages[i].content ?? "");
	}
	return "";
}

/** Tags that make the first round call a tool. */
const TOOL_SCENARIOS = {
	tool: { name: "E2E_CALC", arguments: { expression: "6*7" } },
	ctx: { name: "E2E_CTX", arguments: {} },
	table: { name: "E2E_ROWS", arguments: {} },
	chart: { name: "E2E_ROWS", arguments: {} },
	init: { name: "E2E_INIT", arguments: {} },
	approve: { name: "E2E_SEND", arguments: { to: "bob" } },
	clientmsg: {
		name: "apex_show_message",
		arguments: { text: "Hello from the agent", type: "success" },
	},
	clientitem: {
		name: "apex_set_item",
		arguments: { item: "P13_TARGET", value: "set by the agent" },
	},
	askuser: {
		name: "ask_user",
		arguments: {
			questions: [
				{ question: "Which region?", options: ["EMEA", "APAC"] },
				{ question: "Which year?", options: ["2025", "2026"], allow_other: false },
			],
		},
	},
	askonly: {
		name: "ask_user",
		arguments: {
			questions: [{ question: "Which quarter?", options: ["Q1", "Q2", "Q3"], allow_other: false }],
		},
	},
	askbad: {
		name: "ask_user",
		arguments: { questions: [{ question: "Which team?", options: ["Only one"] }] },
	},
};

/** The second call of #askbad, after the first one was rejected. */
const ASKBAD_RETRY = {
	name: "ask_user",
	arguments: { questions: [{ question: "Which team?", options: ["Red", "Blue"] }] },
};

function widget(spec) {
	return ["```ucai-widget", JSON.stringify(spec), "```"].join("\n");
}

function answer(body) {
	const messages = body.messages || [];
	const userText = lastOf(messages, "user");
	const last = messages[messages.length - 1] || {};
	const tag = (name) => new RegExp(`#${name}(?![\\w-])`).test(userText);
	const message = { role: "assistant", content: "" };
	const status = 200;
	let delayMs = 0;

	const slow = userText.match(/#slow:(\d+)/);
	if (slow) delayMs = Number(slow[1]) * 1000;

	if (tag("error")) {
		return { status: 500, delayMs, json: { error: "mock provider failure" } };
	}

	if (last.role !== "tool" && tag("manytools")) {
		// More tool rows than the 50 rows a history page holds (30 calls + 30 results)
		message.tool_calls = Array.from({ length: 30 }, () => ({ function: TOOL_SCENARIOS.tool }));
		return { status, delayMs, json: wrap(body, message) };
	}

	// #askbad: the first call was rejected (1 option); call again with a valid one
	if (last.role === "tool" && tag("askbad") && messages.filter((m) => m.role === "tool").length === 1) {
		message.tool_calls = [{ function: ASKBAD_RETRY }];
		return { status, delayMs, json: wrap(body, message) };
	}

	if (last.role !== "tool") {
		for (const [name, call] of Object.entries(TOOL_SCENARIOS)) {
			if (tag(name)) {
				// First round: ask for the tool. The second round (after the tool
				// result) falls through to the final answer below.
				message.tool_calls = [{ function: call }];
				return { status, delayMs, json: wrap(body, message) };
			}
		}
	}

	if (tag("think")) {
		message.thinking = "The user wants a short answer. I will keep it brief.";
	}

	// The resume turn of a tool approval: UC AI puts the real result into the
	// tool message of the frozen call and adds a user message that says so.
	if (last.role === "user" && /^I (approved|declined) call #\d+/.test(userText)) {
		const toolMsg = [...messages].reverse().find((m) => m.role === "tool");
		message.content = `After the decision the tool returned ${String(toolMsg?.content ?? "").trim()}.`;
		return { status, delayMs, json: wrap(body, message) };
	}

	const toolResult = String(last.content ?? "").trim();
	if (last.role === "tool" && tag("ctx")) {
		message.content = `Context: ${toolResult}`;
	} else if (last.role === "tool" && tag("init")) {
		message.content = `Init: ${toolResult}`;
	} else if (last.role === "tool" && tag("table")) {
		message.content = [
			"Here are the rows.",
			"",
			widget({
				type: "table",
				title: "Fruit rows",
				columns: ["name", "qty"],
				source: "tool:E2E_ROWS",
			}),
		].join("\n");
	} else if (last.role === "tool" && tag("chart")) {
		message.content = [
			"Here is the chart.",
			"",
			widget({
				type: "chart",
				kind: "bar",
				title: "Fruit chart",
				x: "name",
				y: "qty",
				source: "tool:E2E_ROWS",
			}),
		].join("\n");
	} else if (last.role === "tool") {
		message.content = `The calculator returned ${toolResult}.`;
	} else if (tag("widgetxss")) {
		message.content = [
			"Hostile widget below.",
			"",
			widget({
				type: "stat_card",
				label: '<img src="x" onerror="window.__xss = 9">',
				value: "<b>1</b>",
			}),
		].join("\n");
	} else if (tag("widgetbad")) {
		message.content = [
			"Broken widget below.",
			"",
			widget({ type: "stat_card", value: 7 }),
		].join("\n");
	} else if (tag("widget")) {
		message.content = [
			"Here is the summary.",
			"",
			widget({
				type: "stat_card",
				label: "Open tickets",
				value: 42,
				unit: "tickets",
				trend: "up",
			}),
		].join("\n");
	} else if (tag("status")) {
		message.content = [
			"Status below.",
			"",
			widget({ type: "status", level: "warn", title: "Disk almost full" }),
		].join("\n");
	} else if (tag("files")) {
		message.content = [
			"Your files.",
			"",
			widget({ type: "e2e_files", ids: ["1", "2"] }),
		].join("\n");
	} else if (tag("markdown")) {
		message.content = [
			"## Result",
			"",
			"- first item",
			"- second item",
			"",
			"| Name | Value |",
			"| --- | --- |",
			"| alpha | 1 |",
			"",
			"```sql",
			"select 1 from dual;",
			"```",
		].join("\n");
	} else if (tag("xss")) {
		message.content = [
			"Safe text.",
			'<img src="x" onerror="window.__xss = 1">',
			"<script>window.__xss = 2</script>",
			"[click](javascript:window.__xss=3)",
			'<a href="javascript:window.__xss=4">raw link</a>',
			'<svg onload="window.__xss=5"></svg>',
		].join("\n");
	} else if (tag("image")) {
		message.content = [
			"Images:",
			"",
			"![external](https://example.com/tracker.png)",
			"",
			"![same](/i/apex_ui/img/apex-logo.png)",
			"",
			"![inline](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==)",
		].join("\n");
	} else {
		message.content = `Mock answer to: ${userText.replace(/#\S+/g, "").trim()}`;
	}
	return { status, delayMs, json: wrap(body, message) };
}

function wrap(body, message) {
	return {
		model: body.model || "mock",
		created_at: new Date().toISOString(),
		message,
		done: true,
		done_reason: "stop",
		prompt_eval_count: 11,
		eval_count: 7,
	};
}

const server = http.createServer((req, res) => {
	const send = (status, obj) => {
		res.writeHead(status, { "Content-Type": "application/json" });
		res.end(JSON.stringify(obj));
	};
	const url = new URL(req.url || "/", "http://localhost");
	if (req.method === "GET" && url.pathname === "/__health") {
		return send(200, { ok: true });
	}
	if (req.method === "GET" && url.pathname === "/__requests") {
		const contains = url.searchParams.get("contains");
		const list = contains
			? requests.filter((r) => JSON.stringify(r.messages || []).includes(contains))
			: requests;
		return send(200, list);
	}
	if (req.method === "POST" && url.pathname === "/__reset") {
		requests = [];
		return send(200, { ok: true });
	}
	if (req.method === "POST" && url.pathname.startsWith("/api/chat")) {
		let raw = "";
		req.on("data", (c) => {
			raw += c;
		});
		req.on("end", () => {
			let body;
			try {
				body = JSON.parse(raw);
			} catch {
				return send(400, { error: "invalid JSON" });
			}
			requests.push(body);
			const out = answer(body);
			setTimeout(() => send(out.status, out.json), out.delayMs);
		});
		return;
	}
	send(404, { error: `no route ${req.method} ${req.url}` });
});

server.listen(PORT, "0.0.0.0", () => {
	console.log(`mock LLM listening on ${PORT}`);
});
