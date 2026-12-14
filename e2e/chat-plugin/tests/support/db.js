// Small SQLcl helper for assertions on database rows. Every call starts SQLcl
// (a few seconds), so use it for the facts the page cannot show.
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const CONN = (process.env.SQLCL_CONN || "-name local-apex242-uc_ai").split(" ");

/** Runs a SQL script file with SQLcl and returns stdout. */
export function runScript(file, args = []) {
	return execFileSync("sql", ["-S", ...CONN, `@${file}`, ...args], {
		input: "",
		encoding: "utf8",
		timeout: 180_000,
	});
}

/** Runs one query and returns its rows as objects with lower-case keys. */
export function query(sqlText, binds = {}) {
	let text = sqlText;
	for (const [k, v] of Object.entries(binds)) {
		text = text.replaceAll(`:${k}`, `'${String(v).replaceAll("'", "''")}'`);
	}
	const dir = mkdtempSync(join(tmpdir(), "uc-ai-e2e-"));
	const file = join(dir, "q.sql");
	writeFileSync(
		file,
		`set sqlformat json\nset feedback off\nwhenever sqlerror exit failure\n${text.trim().replace(/;$/, "")};\nexit\n`,
	);
	try {
		const out = runScript(file);
		const start = out.indexOf("{");
		if (start < 0) return [];
		const json = JSON.parse(out.slice(start));
		const result = json.results?.[0] || {};
		// SQLcl leaves NULL columns out of an item; put them back as null.
		const columns = (result.columns || []).map((c) => c.name.toLowerCase());
		return (result.items || []).map((row) => {
			const out = Object.fromEntries(columns.map((c) => [c, null]));
			for (const [k, v] of Object.entries(row)) out[k.toLowerCase()] = v;
			return out;
		});
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

/** Runs one anonymous PL/SQL block (without the closing slash). */
export function exec(plsql) {
	const dir = mkdtempSync(join(tmpdir(), "uc-ai-e2e-"));
	const file = join(dir, "b.sql");
	writeFileSync(file, `set define off\nwhenever sqlerror exit failure\n${plsql.trim()}\n/\nexit\n`);
	try {
		return runScript(file);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

/** The user row (one turn) whose text contains the token. */
export function turnRow(token) {
	return query(
		`select id, session_id, turn_status, run_context, agent_request_params, created_by, error_detail
		   from uc_ai_chat_messages
		  where role = 'user' and content like '%' || :token || '%'
		  order by id`,
		{ token },
	);
}

/** Feedback stored on the core session header of the conversation. */
export function sessionFeedback(sessionId) {
	return query(
		`select feedback_rating, feedback_comment
		   from uc_ai_agent_sessions
		  where session_id = :sid`,
		{ sid: sessionId },
	)[0];
}

/**
 * APEX answers a refused plug-in Ajax call with a generic error and a debug id.
 * Returns the error-level debug messages of that request (one string), which
 * hold the real ORA error the plug-in raised.
 */
export function refusalReason(responseText) {
	const id = String(responseText).match(/debug id \\?"(\d+)\\?"/)?.[1];
	if (!id) return "";
	return query(
		`select message from apex_debug_messages
		  where page_view_id = :id and message_level = 1
		  order by id`,
		{ id },
	)
		.map((r) => r.message)
		.join("\n");
}
