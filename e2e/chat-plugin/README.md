# UC AI Chat plug-in: end-to-end tests

Playwright tests for the UC AI Chat region plug-in. The tests run against a real
APEX instance. A scripted mock LLM gives the answers, so no test calls a real
model.

## Prerequisites

- An Oracle database with APEX 24.2, ORDS and UC AI installed. The default
  connection is the SQLcl saved connection `local-apex242-uc_ai` (schema
  `UC_AI`, workspace `UC_AI`).
- Two APEX users in workspace `UC_AI`: `E2E_ALICE` and `E2E_BOB`, password
  `E2e_Welcome_1`. Use throwaway users on a local instance only.
- SQLcl (`sql`) and Node.js 20 or later on the host.
- The database must reach the host on port 11999. From a Docker container the
  address is `http://host.docker.internal:11999/api`.

## Install

```sh
bun install                      # or: npm install
npx playwright install chromium
./install.sh
```

`install.sh` is re-runnable. It:

1. builds `app/f2641.sql` from `app/build-app.mjs` and `app/parts/`,
2. creates the tools, the custom widget type `e2e_files` and the agents
   (`sql/setup_agents.sql`),
3. imports app 2641 "UC AI Chat E2E" (alias `UC-AI-CHAT-E2E`),
4. imports the plug-in from `region_type_plugin_com_united_codes_uc_ai_chat.sql`
   at the repository root into app 2641,
5. deletes the chat data of the E2E users (`sql/reset_chat_data.sql`).

Environment variables: `SQLCL_CONN` (default `-name local-apex242-uc_ai`),
`MOCK_BASE_URL` (the mock as the database sees it) and `PLUGIN_EXPORT` (another
plug-in export). The script stops when the plug-in export does not declare the
`resume_latest` attribute.

## Run

```sh
npx playwright test               # all tests
npx playwright test tests/widgets.spec.js
npx playwright show-report        # HTML report of the last run
```

Before the first test, the global setup deletes the chat data of the E2E users.
When app 2641 or its plug-in is missing, or when `E2E_INSTALL=1` is set, it runs
`install.sh` first. Playwright starts the mock LLM, or uses one that already runs
on port 11999.

The suite uses one worker. All tests share the mock and the scheduler of one
database. A turn takes about three seconds, and a full run takes about ten
minutes. Every test logs in again, so session state never leaks from one test
into the next.

`APEX_BASE_URL` changes the ORDS address (default `https://localhost:8543/ords/`).

## The test app

`app/build-app.mjs` defines the pages. Each page has chat regions with a
different attribute configuration:

| Page | Alias | What it configures |
| --- | --- | --- |
| 1 | BASICS | All debug flags, feedback, session item, suggested prompts, all widgets, custom widget `e2e_files` |
| 2 | PLAIN | Debug off, agent version pinned to 1, widget `stat_card` only, braille animation |
| 3 | DIALOG | Display mode dialog |
| 4 | RESUME | Resume latest conversation (agent `E2E_RESUME_AGENT`) |
| 5, 6, 7 | CTX-ERROR, CTX-NEW, CTX-IGNORE | Run context `{"record_id": "&Pn_RECORD."}` with each drift policy |
| 8 | PER-RECORD | Run context plus resume latest: one chat per record |
| 9 | MAPPING | Input mapping with `&APP_USER.` and a page item; Session Init Code with `:ITEM` references |
| 10 | RESOURCES | Three regions: `data_only`, `same_origin`, `allow_list` |
| 11 | TWO | Two regions on one page; `P11_RIGHT` is not protected on purpose |
| 12 | BAD-CTX | An Agent Run Context that is not valid JSON |
| 13 | CLIENT | Client tools and tool approval: the policy allows `apex_show_message` and `apex_set_item` on `P13_TARGET` for this page only |

The debug configuration of every region is a static `return '...'`, so the
flags do not depend on session state. To change a page, edit
`app/build-app.mjs` and run `./install.sh` (or `node app/build-app.mjs` and
`sql/import_app.sql` plus `sql/import_plugin.sql`). Do not edit `app/f2641.sql`.

## The mock LLM

`mock-llm/server.mjs` stands in for the Ollama `/api/chat` endpoint. The agents
use the Ollama provider with `g_base_url` set to the mock. Tags in the newest
user message select the answer:

| Tag | Answer |
| --- | --- |
| (none) | `Mock answer to: <text without tags>` |
| `#tool` | Calls tool `E2E_CALC`, then `The calculator returned ...` |
| `#ctx` | Calls tool `E2E_CTX`, which returns the run context, then `Context: <json>` |
| `#init` | Calls tool `E2E_INIT`, which returns what Session Init Code stored, then `Init: <json>` |
| `#table`, `#chart` | Calls tool `E2E_ROWS`, then a table or chart widget bound to `tool:E2E_ROWS` |
| `#think` | Adds reasoning |
| `#slow:N` | Waits N seconds before each answer |
| `#error` | HTTP 500 |
| `#widget`, `#widgetbad`, `#widgetxss` | A valid stat card, one without `label`, one with HTML in it |
| `#status`, `#files` | A status widget, a custom `e2e_files` widget |
| `#markdown`, `#xss`, `#image` | Markdown, XSS payloads, images from three origins |
| `#manytools` | 30 calls of `E2E_CALC` in one round |
| `#approve` | Calls `E2E_SEND`, which needs approval. The resume turn answers `After the decision the tool returned ...` |
| `#clientmsg`, `#clientitem` | Calls the client tool `apex_show_message`, or `apex_set_item` on `P13_TARGET` |

Control endpoints: `GET /__requests` returns every request body (add
`?contains=<text>` to filter), `POST /__reset` clears them, `GET /__health`.

Tests put a unique token (`token()` in `tests/support/fixtures.js`) into each
message. They use it to find the model requests of that turn in the mock and the
rows of that turn in the database.

### Add a scenario

1. Add a branch for a new tag in `answer()` in `mock-llm/server.mjs`. For a tool
   call, add an entry to `TOOL_SCENARIOS` and a branch for the second round
   (`last.role === "tool"`).
2. If the scenario needs a new tool, add it to `sql/setup_agents.sql` with the
   tag `e2e`, and run `./install.sh`.
3. Restart the mock (Playwright reuses a running one).
4. Document the tag in the table above and in the header of `server.mjs`.

## Helpers

- `tests/support/fixtures.js`: the `alice` and `bob` fixtures (one logged-in
  browser context each), `Chat` for one region (send, wait for an answer, start
  a new chat, crafted Ajax calls with `rawCall`).
- `tests/support/db.js`: queries through SQLcl. Each call takes a few seconds.
  `refusalReason()` reads the real ORA error of a refused Ajax call from the
  APEX debug log, because APEX sends only a generic error to the browser.
  `exec()` runs one PL/SQL block, for example to create a state that the page
  cannot create.
- `tests/support/mock.js`: the requests the mock recorded.

## Known product bugs

Tests marked with `test.fail` document a product bug. The reason in the test
names the bug. When the bug is fixed, the test reports "expected to fail" and
the `test.fail` line must go. At the moment no test has this mark.
