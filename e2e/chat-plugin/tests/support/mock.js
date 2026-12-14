// Access to the mock LLM's record of model requests.
const MOCK = process.env.MOCK_LLM_URL || "http://localhost:11999";

/** Model requests whose messages mention the token, oldest first. */
export async function requestsWith(token) {
	const res = await fetch(`${MOCK}/__requests?contains=${encodeURIComponent(token)}`);
	return res.json();
}

export async function resetMock() {
	await fetch(`${MOCK}/__reset`, { method: "POST" });
}

/** Newest user message text of one model request. */
export function lastUserText(request) {
	const msgs = request.messages || [];
	for (let i = msgs.length - 1; i >= 0; i--) {
		if (msgs[i].role === "user") return String(msgs[i].content ?? "");
	}
	return "";
}
