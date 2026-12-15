// Before the suite: install the app when it is missing (or when E2E_INSTALL=1),
// then delete the chat data of the E2E users so every run starts empty.
import { execFileSync } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { query, runScript } from "./support/db.js";
import { resetMock } from "./support/mock.js";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");

export default async function globalSetup() {
	const installed =
		query(
			"select count(*) as cnt from apex_appl_plugins where application_id = 2641 and name = 'COM.UNITED_CODES.UC_AI_CHAT'",
		)[0]?.cnt > 0;

	if (process.env.E2E_INSTALL === "1" || !installed) {
		execFileSync("bash", [join(root, "install.sh")], { stdio: "inherit", cwd: root });
	} else {
		runScript(join(root, "sql/reset_chat_data.sql"));
	}
	await resetMock();
}
