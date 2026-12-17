# UC AI

Oracle PL/SQL framework for integrating AI models (OpenAI, Anthropic, Google, OCI, Ollama, xAI, OpenRouter) into Oracle databases. Provides a unified SDK with function calling, prompt profiles, multi-agent workflows, and structured output validation.

License: LGPL v3.0 | Docs: https://www.united-codes.com/products/uc-ai/docs/

## Tech Stack

- **Source code**: PL/SQL (Oracle database packages)
- **Database**: Oracle (tables, triggers, re-runnable upgrade steps)
- **Test framework**: utPLSQL (`ut.run()`)
- **Documentation site**: Astro + Starlight (in `docs/`), built with Bun
- **CI/CD**: GitLab CI (`.gitlab-ci.yml`)
- **Dependency**: OraOpenSource Logger v3.1.1 (`src/dependencies/`)

## Project Structure

```
src/
  packages/         PL/SQL package specs (.pks) and bodies (.pkb)
  tables/           Table DDL (install.sql)
  triggers/         Database triggers
  views/            Reporting views (views.sql; recreated by upgrade_uc_ai.sql)
  upgrade/          upgrade_schema.sql (guarded, re-runnable DDL steps) and verify_schema.sql; README.md explains both
  post-scripts/     Post-install verification and built-in tool registration
  dependencies/     External deps (Logger framework)
test/
  test_uc_ai_*.pks/.pkb   utPLSQL test packages
  uc_ai_test_utils.*       Shared test helpers
  samples/                 JSON request/response fixtures
  testdata/                Test data files
docs/
  src/content/docs/  MDX documentation (Astro/Starlight)
  package.json       Docs site config
scripts/
  generate_install_script.sh         Generate install_uc_ai.sql
  generate_upgrade_script.sh         Generate upgrade_uc_ai.sql
  test_upgrade.sh                    Upgrade old release tags and compare with a fresh install (make test-upgrade)
  generate_uninstall_script.sh       Generate uninstall.sql
  generate_install_script_complete.sh  Install with Logger bundled
  package_utils.sh                   Shared build utilities
```

## Key Packages

| Package | Purpose |
|---------|---------|
| `uc_ai` | Main entry point: `generate_text()`, `generate_embeddings()`, provider/model constants |
| `uc_ai_anthropic`, `uc_ai_google`, `uc_ai_openai`, `uc_ai_oci`, `uc_ai_ollama`, `uc_ai_xai`, `uc_ai_openrouter`, `uc_ai_typesafe` | Provider implementations (`uc_ai_typesafe` holds constants and the credential only: TypeSafe jev supports `uc_ai.decide`, not chat) |
| `uc_ai_agents_api` | Agent CRUD, validation, versioning (agent type `decision` runs `uc_ai.decide` as an agent) |
| `uc_ai_agent_exec_api` | Agent execution engine (sequential, conditional, parallel, loop workflows) |
| `uc_ai_agent_workflow_api` | Workflow helpers: input mapping, condition evaluation, step execution |
| `uc_ai_tools_api` | Tool/function-calling registration and execution |
| `uc_ai_prompt_profiles_api` | Versioned prompt templates with `{var}` substitution |
| `uc_ai_memory` | Agent memory: virtual filesystem behind the `MEMORY` tool, store scoping, MEMORY PROTOCOL prompt block |
| `uc_ai_ocr` | OCR dispatcher and adapters behind `uc_ai.ocr` / `uc_ai.ocr_text` (Mistral, OCI Document Understanding, Ollama) |
| `uc_ai_decisions` | Typed decisions dispatcher and adapters behind `uc_ai.decide` and the `decision` agent type (OpenAI Decisions, TypeSafe jev, OpenRouter, Google Gemini Decisions); experimental |
| `uc_ai_chat`, `uc_ai_chat_widgets`, `uc_ai_chat_hook` | Backend of the UC AI Chat APEX plug-in. Source of truth is this repo (packages and the chat tables in `src/tables/install.sql`). Only the export file `region_type_plugin_com_united_codes_uc_ai_chat.sql` is copied from `apex-chat` with `scripts/sync_chat_plugin_export.sh` |
| `uc_ai_message_api` | Message construction and conversation history |
| `uc_ai_structured_output` | JSON schema-based output validation |
| `uc_ai_logger` | Logging wrapper around OraOpenSource Logger |
| `uc_ai_toon` | Token-Oriented Object Notation package |
| `uc_ai_responses_api` | OpenAI Responses API support |

## Build & Install

Generate install/upgrade scripts (run from repo root):

```bash
# Generate fresh install script
bash scripts/generate_install_script.sh

# Generate the upgrade script (schema steps, triggers, packages, views; re-runnable, from v25.7 on)
bash scripts/generate_upgrade_script.sh

# Generate complete install with Logger dependency
bash scripts/generate_install_script_complete.sh
```

You can use SQLcl with `sql -name local-23ai-uc_ai` to connect to the dev database to run queries, compile packages, and execute tests.

**A DDL change needs two edits.** Change `src/tables/install.sql`, and add a guarded step to
`src/upgrade/upgrade_schema.sql` (the header of that file lists the rules). The upgrade script is
re-runnable: every step checks the data dictionary first, and a one-time data change runs only when
its structural change ran in the same run. `make test-upgrade` upgrades old release tags and compares
the result with a fresh install. It fails when the two edits disagree. The last phase of
`upgrade_uc_ai.sql` checks every object of `install.sql` and fails when one is missing, so the
customer run catches a forgotten step too. ADM calls `upgrade_uc_ai.sql` from its own upgrade:
keep it free of `exit` and of other file calls (see `src/upgrade/README.md`).

Installation order is dependency-aware: tables -> triggers -> specs (core first, then API, then providers) -> bodies -> post-scripts. See `install_uc_ai.sql` for exact order.

## Testing

Tests use utPLSQL. Run from SQL*Plus with `set serveroutput on`:

```sql
-- Single test
begin ut.run('test_uc_ai_anthropic.basic_recipe'); end;

-- All tests in a package
begin ut.run('test_uc_ai_anthropic'); end;
```

Test packages follow the naming pattern `test_uc_ai_<feature>`. Shared utilities are in `uc_ai_test_utils`.

## Linting PL/SQL with dbLinter

After writing or changing any SQL or PL/SQL, lint it with dbLinter and fix
every violation before considering the task complete.

Run from the project root. The committed `dblinter.properties` holds the shared
config; never store personal credentials there.

Check everything:

```sh
dblinter check
```

Check only specific paths (faster, prefer this when you know what changed):

```sh
dblinter check src/packages
```

Then read the report at `./.dblinter/check.sarif.sarif`, address each finding,
and re-run until it is clean.

For a genuine false positive or a deliberate exception, suppress the specific
rule inline and always give a reason. Scope is controlled by where you place the comment (line / block / file):

```sql
-- @dblinter ignore(<rule>): <reason>

-- @dblinter ignore(G-9108): p0-p4 intentionally mirror the apex_lang.message parameter names they are passed to
```

Do not disable rules broadly, and do not ignore a finding just to make the
report pass — only suppress with a real, written justification.

## Documentation Site

```bash
cd docs && bun install && bun run dev    # Local dev server
cd docs && bun run build                 # Production build
```

Content lives in `docs/src/content/docs/` as MDX files. Provider setup guides are in `docs/src/content/docs/providers/`.

**Writing style: two skills, both required.** Before you write or edit any page under
`docs/src/content/docs/`, invoke both:

- **`simple-english`** — sentence mechanics. The docs follow ASD-STE100 Simplified
  Technical English: sentence-length limits, one word one meaning, active voice,
  simple tenses.
- **`docs-voice`** — register. The neutral, unexcited voice every page is written in,
  the rule that headings are navigation and not commentary, and the seven sentence
  shapes that mean a draft has slipped into essay voice, each with a grep. Run its
  self-check before you call a page done.

STE tells you how to build a sentence; `docs-voice` tells you which sentences should
not exist. `write-tutorial-guide` owns the structure of a multi-lesson course and
defers to `docs-voice` for how it reads.

Keep the terminology fixed: "make sure that" (never ensure / verify / confirm),
"configuration" (never config / settings / options in prose), "call" for calling a
procedure, "run" for one agent execution, "delete" for data (`drop` for DDL only),
"error" for a raised exception, "failure" for an operation that did not finish. The
landing page (`index.mdx`) and `guides/use-cases.mdx` keep their persuasive voice — fix
only mechanics there.

**Do not change an existing heading until you have grepped its anchor.**
`starlightLinksValidator` fails the build on anchors that other pages link to, and a
guide heading can carry a lot of them — `guides/tools/#the-run-context` is linked from
13 pages. `docs-voice` has the grep and the numbers.
When you rename a published heading, add the old and the new anchor to
`docs/src/anchor-redirects.json` (key: the page id). A script on that page then sends old
external links to the new heading. The server cannot do this, because it never gets the part after `#`.

## Key Reference Files

- Main API spec: `src/packages/uc_ai.pks` (provider constants, type definitions, `generate_text` signatures)
- Provider constants and model lists: each provider `.pks` file
- Agent types and workflow definitions: `src/packages/uc_ai_agents_api.pks:13-37`
- Error codes: `src/packages/uc_ai.pks:60-69` (custom exceptions -20301 to -20305)
- Agent error codes: `src/packages/uc_ai_agents_api.pkb` (-20011 to -20023)
- Table schema: `src/tables/install.sql`
- Input mapping syntax: `docs/input-mapping-guide.md`

## Additional Documentation

Check these files for context on specific topics:

| Topic | File |
|-------|------|
| Architectural patterns & conventions | `.claude/docs/architectural_patterns.md` |
| Docs voice and register (all docs pages) | `.claude/skills/docs-voice.md` |
| Structure of a tutorial course | `.claude/skills/write-tutorial-guide.md` |
| Input mapping syntax for workflows | `docs/input-mapping-guide.md` |
| Provider setup guides | `docs/src/content/docs/providers/*.mdx` |
| API reference (generate_text) | `docs/src/content/docs/api/generate_text.mdx` |
| API reference (decide) | `docs/src/content/docs/api/decide.mdx` |
| Agent memory guide | `docs/src/content/docs/guides/agent-memory.mdx` |
| Tools / function calling guide | `docs/src/content/docs/guides/tools.mdx` |
| Prompt profiles guide | `docs/src/content/docs/guides/prompt-profiles.mdx` |
| Agentic AI guide | `docs/src/content/docs/guides/agentic-ai.mdx` |
| Decision agents guide | `docs/src/content/docs/guides/multi-agent-systems/decision-agents.mdx` |
| Structured output guide | `docs/src/content/docs/guides/structured_output.mdx` |
| Release history | `docs/src/content/docs/other/release-history.mdx` |
