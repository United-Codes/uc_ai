---
name: uc-ai-tools
description: Use when giving an AI/LLM access to database data or actions (tools / function calling) from Oracle PL/SQL with UC AI — registering tools with uc_ai_tools_api.create_tool_from_schema or merge_tool_from_schema, describing parameters with a JSON schema, enabling tools via uc_ai.g_enable_tools, restricting them with uc_ai.g_tool_tags, limiting p_max_tool_calls, testing with execute_tool, writing robust CLOB-in/CLOB-out tool functions, enabling code mode (programmatic tool calling) with uc_ai.g_enable_programmatic_tools, adding provider server-side tools with uc_ai.g_provider_tools, reading a caller-bound value from the reserved run-context argument _ctx, letting the model start a fixed browser action in an APEX Chat region with a client tool (p_execution_target => 'client', uc_ai_chat_client.allow_tool), or making a tool wait for the approval of the user before it runs (p_approval_mode, p_approval_condition, set_tool_approval), or deciding and continuing approvals from PL/SQL (p_approver, uc_ai_tool_approval_api, uc_ai_v_tool_approvals).
---

# UC AI Tools — Let the AI Call Your PL/SQL

Tools (function calling) let the model interact with your data. You register a PL/SQL function with a description and a JSON schema of its parameters; during `uc_ai.generate_text` the model decides when to call it, UC AI executes the function and feeds the result back to the model. See `examples.sql` in this skill for a complete multi-tool timetracking example.

## The tool contract

A tool is a PL/SQL function with these attributes:

- Takes **at most one parameter**: a `clob` containing a JSON object with all arguments (the model "speaks JSON", so multiple logical arguments travel in one object).
- Returns a `clob` — the text the model gets to read.
- Receives one argument it did not declare: UC AI adds the run context of the call under the reserved key `_ctx` (see [The run context](#the-run-context)). A handler that reads named keys is unaffected. A handler that walks all keys must skip it, and no tool can declare a parameter named `_ctx`.
- The registered `p_function_call` snippet is a function body like `return my_pkg.get_weather(:parameters);`. It may contain **exactly one bind variable** (conventionally `:parameters`), which receives the arguments JSON as a CLOB. More than one bind is rejected for security.
- Parameterless tools: pass `p_json_schema => null` and use no bind at all, e.g. `return my_pkg.get_all_users_json();`.

## Registering a tool

The real signature (from `uc_ai_tools_api`):

```sql
function create_tool_from_schema(
  p_tool_code             in uc_ai_tools.code%type,
  p_description           in uc_ai_tools.description%type,
  p_function_call         in uc_ai_tools.function_call%type,
  p_json_schema           in json_object_t,
  p_active                in uc_ai_tools.active%type default 1,
  p_version               in uc_ai_tools.version%type default '1.0',
  p_authorization_schema  in uc_ai_tools.authorization_schema%type default null,
  p_created_by            in uc_ai_tools.created_by%type default coalesce(sys_context('APEX$SESSION','app_user'), sys_context('userenv', 'session_user')),
  p_tags                  in apex_t_varchar2 default apex_t_varchar2(),
  p_code_mode_access      in uc_ai_tools.code_mode_access%type default 'both',
  p_server_condition      in uc_ai_tools.server_condition%type default null,
  p_execution_target      in uc_ai_tools.execution_target%type default 'server',
  p_approval_mode         in varchar2 default 'never',
  p_approval_condition    in clob default null
) return uc_ai_tools.id%type;
```

Complete example — the function, its schema, and the registration:

```sql
-- 1) the tool function: one CLOB in (JSON object), CLOB out
create or replace function get_weather (
  p_parameters in clob
) return clob
as
  l_json json_object_t := json_object_t(p_parameters);
  l_city varchar2(255 char) := l_json.get_string('city');
  l_unit varchar2(20 char)  := coalesce(l_json.get_string('unit'), 'celsius');
begin
  if l_city is null then
    return 'Error: city is required';
  end if;
  -- look up / call weather API here ...
  return 'Weather in ' || l_city || ': 21 degrees ' || l_unit || ', sunny';
end get_weather;
/

-- 2) register it with a JSON schema describing the parameters
declare
  l_schema  json_object_t;
  l_tool_id uc_ai_tools.id%type;
begin
  l_schema := json_object_t('{
    "$schema": "http://json-schema.org/draft-07/schema#",
    "type": "object",
    "title": "get weather parameters",
    "properties": {
      "city": {
        "type": "string",
        "description": "Name of the city to get weather information for"
      },
      "unit": {
        "type": "string",
        "description": "Temperature unit. Defaults to celsius",
        "enum": ["celsius", "fahrenheit", "kelvin"]
      }
    },
    "required": ["city"]
  }');

  l_tool_id := uc_ai_tools_api.create_tool_from_schema(
    p_tool_code     => 'GET_WEATHER'
  , p_description   => 'Get the current weather for a given city'
  , p_function_call => 'return get_weather(:parameters);'
  , p_json_schema   => l_schema
  , p_tags          => apex_t_varchar2('weather')
  );
  commit;
end;
/
```

`create_tool_from_schema` is **create-only** — it raises an error if a tool with the same `p_tool_code` already exists.

### Idempotent deployments: merge_tool_from_schema

`uc_ai_tools_api.merge_tool_from_schema` takes the exact same parameters and upserts: it creates the tool if missing, otherwise updates it — the tool's parameters and tags are fully replaced from the new schema/tags. Use it in deployment/install scripts:

```sql
l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
  p_tool_code     => 'GET_WEATHER'
, p_description   => 'Get the current weather for a given city'
, p_function_call => 'return get_weather(:parameters);'
, p_json_schema   => l_schema
, p_tags          => apex_t_varchar2('weather')
);
```

To test a tool without an AI call, execute it directly:

```sql
function execute_tool(
  p_tool_code in uc_ai_tools.code%type
, p_arguments in json_object_t
) return clob;
```

`execute_tool` checks no gate, no tag, no `active` flag and no approval mode — only a call that a model requests goes through those checks.

### Gates: offer a tool only when a condition is true (UC AI 26.6+)

A tool can have two gates. UC AI offers it only when each gate that is set lets it through; the authorization scheme is checked first.

- `p_server_condition` — body of a PL/SQL function that returns `BOOLEAN`. The only bind variable is `:CTX`, the run context as JSON text (`{}` without a context). Registration checks the syntax and rejects other binds with `ORA-20503`. `null`, `false`, or an error hide the tool (the error goes to the log).
- `p_authorization_schema` — an APEX authorization scheme, checked with `apex_authorization.is_authorized`. It never grants access without an APEX session or in the technical session `UC_AI_AGENT_EXEC` of a background run (chat plug-in, A2A, scheduler). There, gate on the run context instead.

```sql
l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
  p_tool_code        => 'ACME_PRICE_LIST'
, p_description      => 'Get the price list of ACME'
, p_function_call    => 'return my_pkg.price_list(:parameters);'
, p_json_schema      => l_schema
, p_server_condition => q'[return json_value(:ctx, '$.tenant_id') = 'ACME';]'
);
```

A call for a tool that the run did not offer (inactive, outside the tags, hidden by a gate, unknown name) does not raise: the model gets `{"error": "The tool NAME is not available anymore. Do not call it again."}` and the run goes on. The `before_tool_call` hook does not fire for such a call. A merge that omits `p_server_condition` removes the stored condition.

## Enabling tools in a call

Tools are off by default. Enable them per session via globals (globals are session-scoped — call `uc_ai.reset_globals;` before configuring):

```sql
declare
  l_result json_object_t;
begin
  -- API key: uc_ai_get_key function or uc_ai_openai.g_apex_web_credential := 'OPENAI';
  uc_ai.reset_globals;
  uc_ai.g_enable_tools := true;
  -- optionally expose only tools carrying certain tags
  uc_ai.g_tool_tags := apex_t_varchar2('weather');

  l_result := uc_ai.generate_text(
    p_user_prompt    => 'How is the weather in Paris?'
  , p_provider       => uc_ai.c_provider_openai
  , p_model          => uc_ai_openai.c_model_gpt_5_6_luna
  , p_max_tool_calls => 6  -- default 10
  );

  dbms_output.put_line(l_result.get_clob('final_message'));
end;
/
```

Model constants change with releases — check the installed `uc_ai_openai` spec (or the respective `uc_ai_<provider>` spec) for the current list.

`p_max_tool_calls` caps how many tool executions one `generate_text` call may perform (default 10). If the budget runs out, `finish_reason` is `max_tool_calls_exceeded`.

For reusable/library code prefer the `p_config` overload of `generate_text` — it neither reads nor mutates globals:

```sql
l_result := uc_ai.generate_text(
  p_user_prompt => 'How is the weather in Paris?'
, p_provider    => uc_ai.c_provider_openai
, p_model       => uc_ai_openai.c_model_gpt_5_6_luna
, p_config      => json_object_t('{
    "g_enable_tools": true,
    "g_tool_tags": ["weather"]
  }')
);
```

## The run context

Some values must not come from the model. In a "talk to this document" agent the
tool must read document 7 because the run is bound to document 7, not because the
model asked for document 42.

The caller binds such values with `p_run_context`, on `uc_ai.generate_text` and on
`uc_ai_agents_api.execute_agent`:

```sql
l_result := uc_ai.generate_text(
  p_user_prompt => 'What are the payment terms?'
, p_provider    => uc_ai.c_provider_openai
, p_model       => uc_ai_openai.c_model_gpt_6_1_sol
, p_run_context => json_object_t('{"document_id": "7", "tenant_id": "ACME"}')
);
```

UC AI adds the bag to the arguments of every tool in that run, under the reserved
key `_ctx` (`uc_ai.c_run_context_key`). No model sees the key and no model can set
it. The handler receives:

```json
{ "query": "invoice terms", "_ctx": { "document_id": "7", "tenant_id": "ACME" } }
```

**Leave the bound value out of the tool schema.** Declare only what the model may
choose. The value then has one source:

```sql
create or replace function doc_search (
  p_parameters in clob
) return clob
as
  l_args json_object_t := json_object_t(p_parameters);
  l_ctx  json_object_t := l_args.get_object(uc_ai.c_run_context_key);
  l_doc  varchar2(255 char) := case when l_ctx is not null then l_ctx.get_string('document_id') end;
begin
  if l_doc is null then
    return 'Error: no document is bound to this run';
  end if;
  return doc_pkg.search_chunks(to_number(l_doc), l_args.get_string('query'));
end doc_search;
/
```

Rules that matter for a handler:

- `_ctx` is always present. It holds an empty object when the run carries no context.
- Return error text when a needed key is missing, as with any other bad input. A raise aborts the whole call.
- The run context also fills `{placeholder}` names in a prompt profile. An input parameter of the same name wins.
- A nested run inherits the context: a workflow step, an orchestrator delegate, and a handoff target all run under the same binding, and none of them can drop it. A `p_run_context` passed to a `generate_text` call inside an agent run is ignored.
- A session binds the context on its first turn. A later turn can add a key but cannot change one. A change raises `ORA-20507`.
- `uc_ai.run_context_value(p_run_context, p_key)` reads one key out of a serialized bag. It is pure — pass the bag, there is no ambient getter.

## Code mode (programmatic tool calling)

Instead of one LLM round-trip per tool call, the model can write **one** JavaScript program that calls many tools in-database and returns only the final result. Big token savings on loops and large intermediate data.

```sql
uc_ai.reset_globals;
uc_ai.g_enable_tools := true;
uc_ai.g_enable_programmatic_tools := true;   -- opt in
```

Config style: `{"g_enable_programmatic_tools": true}`. Prompt profiles and agents accept the same key.

Requirements and behavior:

- Needs **Oracle 23ai** (MLE JavaScript with `PURE` execution contexts). The rest of UC AI runs on 12.2+.
- A DBA installs the sandbox once per UC AI schema: `@scripts/install_ptc_sandbox.sql` (or `install_ptc_sandbox_complete.sql` from a release download). Without it, enabling code mode raises an error naming the script.
- The model's JavaScript has **no SQL access at all** — it cannot read data, and it cannot `COMMIT` or `ROLLBACK`. It reaches tools only through one gateway that enforces a per-run allow-list and a call budget.
- Your **tools** still run with full UC AI privileges and in the caller's transaction. The sandbox constrains the generated code, not your tools. Give a code-mode run read-oriented tools only — use `p_tool_tags` to keep write and destructive tools out.
- Works with every provider. Both options stay available: the model can still call a tool directly.

Per-tool availability is set at registration with `p_code_mode_access`:

| Value | Meaning |
|-------|---------|
| `direct` | Normal tool only. Not callable from a program. |
| `code` | Callable only from a code-mode program. |
| `both` | Both |

Defaults differ per procedure: `create_tool_from_schema` defaults to `'both'`;
`merge_tool_from_schema` defaults to **null**, which keeps whatever an existing tool
already has and uses `both` for a new one — so re-running a merge script never
widens a tool you deliberately narrowed.

## Client tools (APEX Chat)

A client tool lets the model start a fixed action in the browser of an APEX Chat user. The model never writes JavaScript. Needs UC AI 26.6 or later. Register it with `p_execution_target => 'client'` (`'server'` is the default; `merge_tool_from_schema` keeps the stored target when you pass null).

- **The body is a validator.** It returns `null` when the call is valid and a reason text when it is not. The model gets `{"status":"queued",...}` or `{"status":"rejected","reason":"..."}`, never a raised error and never a result of the action (fire-and-forget). A validator that raises rejects the call.
- **Code mode never gets a client tool.** `p_code_mode_access` `both` becomes `direct`. `code` raises `ORA-20503`.
- **Offer gate.** UC AI offers a client tool only in a chat turn of the APEX Chat plug-in whose policy enables it. A nested execution (workflow step, delegate, handoff) and two parallel turns of one session never get it. The gate is checked again for each call: when it has closed (the user sent a second message), the model gets the generic not-offered result `{"error":"The tool NAME is not available anymore. Do not call it again."}`, the validator and the `before_tool_call` hook do not run, and the run goes on.
- **Policy.** `uc_ai_chat_client.allow_tool(p_app_id, p_tool_code, p_value, p_page_id)` and `revoke_tool` (same arguments) write `uc_ai_chat_client_policy`. A null page means every page. Neither procedure commits. A wrong tool or value raises `ORA-20910`. The plug-in copies the policy rows of the current app and page when the user sends a message.
- **Five built-in tools** (tag `apex_client`, hidden until a policy row enables them): `apex_refresh_region` (value: region static id, case-sensitive), `apex_navigate` (value: page id or alias, never a URL), `apex_set_item` (value: item name), `apex_show_message` (no value), `ask_user` (no value; 1-4 questions with 2-6 options each, shown as a card in the chat, answers come back as the next user message).
- **Custom tool values** are the codes of the tools that its `data_source` (`tool:<tool_name>`) can read. Without a value, the tool cannot use a `data_source`.
- **Browser handler for a custom tool.** The plug-in runs the four built-in tools. For a custom tool, register a handler in a Page Load dynamic action: `uc.aiChat.registerClientTool(name, (action, context) => {...}, { canRun })` and `uc.aiChat.unregisterClientTool(name)`. `action` is `{actionId, seq, name, args, data?}`, `context` is `{regionId, sessionId, userMessageId}`. The handler can return a short text (or a promise) that the chat shows as a note. A handler that runs for more than 15 seconds counts as not finished. The name matches exactly, ignoring case, and a custom handler replaces a built-in one. An action without a handler is not claimed.
- **The browser claims each action once.** The server sends only the canonical keys of the action. Nothing filters values nested in an `object` or `array` parameter.

```sql
begin
  uc_ai_chat_client.allow_tool(107, 'apex_navigate', 'ORDERS');
  uc_ai_chat_client.allow_tool(107, 'apex_show_message');
  uc_ai_chat_client.allow_tool(p_app_id => 107, p_tool_code => 'apex_set_item',
                               p_value => 'P10_CUSTOMER', p_page_id => 10);
  commit;
end;
/
```

Name the allowed values in the agent prompt. A generic browser handler that reads an item name from the action lets the model write to every item. Full guide: https://www.united-codes.com/products/uc-ai/docs/guides/chat-client-tools/

## Tool approval

A tool can wait for the approval of a person before it runs. Needs UC AI 26.6 or later. The APEX Chat plug-in asks the user in the chat, and your PL/SQL code can ask through an approver label of its own (see "Approve from PL/SQL" below).

```sql
l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
  p_tool_code     => 'SEND_INVOICE',
  p_description   => 'Sends the invoice of an order by mail',
  p_function_call => 'return invoice_pkg.send_invoice(:parameters);',
  p_json_schema   => l_schema,
  p_approval_mode => 'always'
);
uc_ai_tools_api.set_tool_approval('SEND_INVOICE', 'first_use_per_session');  -- change an existing tool, no commit
```

- **Flow.** The model calls the tool. UC AI does not run it. It stores the call frozen in `uc_ai_tool_approvals` and gives the model `{"status":"approval_pending","approval_id":N,...}`. The turn ends. The chat shows a card (tool code, tool description, arguments as plain text, **Approve** and **Deny**). An approval starts a new turn that runs the stored call, and the real result replaces the placeholder in the history. A denial gives `{"status":"denied",...}`. A call runs at most once.
- **Modes.** `never` (default), `always`, `first_use_per_session`. Any other value raises `ORA-20503`. `merge_tool_from_schema` with a null mode keeps the stored mode and condition.
- **Condition.** `p_approval_condition` is the body of a PL/SQL function that returns `BOOLEAN`. Binds: `:ARGS` (arguments without `_ctx`), `:USER` (acting user), `:CTX` (run context). `TRUE`, `NULL` and an error all need approval. Only `FALSE` lets the call run. With a condition, the condition alone decides each time. It runs with the privileges of the UC AI schema, so a package of another schema needs an `EXECUTE` grant to it. Use `:USER` for a role bypass. The condition does not run again when the approved call runs.
- **first_use_per_session** skips the approval only for a tool without a condition, in a run that has an approver, after a call of the same user in the same session ran after an approval. It ignores the arguments.
- **Runs that cannot ask** (`uc_ai.generate_text` from PL/SQL, `execute_agent` without `p_approver`, the A2A server (not supported yet), every nested run) get `{"status":"refused",...}`. The tool does not run, nothing is stored, and nothing is raised. A condition that returns `FALSE` still runs the call there.
- **Code mode never gets the tool.** `p_code_mode_access` `both` becomes `direct`. `code` raises `ORA-20503`. A client tool can have an approval mode.
- **Expiry.** A request expires after 60 minutes (`uc_ai_tool_approval.c_ttl_minutes`). `execute_agent` has `p_approval_ttl_minutes` (1 to 43200) for the new requests of one top-level run. An approval sets a new 60 minutes for the run of the call, for every run.
- **Failures.** A changed tool (`uc_ai_tools.updated_at` newer than at the request, also after `merge_tool_from_schema`), a tool that the resume turn does not offer, a hook veto, and a tool error give a `failed` result. A turn that fails after the call ran rolls back the writes of the tool and the request ends `failed` ("did not complete").
- **Hooks.** `before_tool_call` fires when the model calls the tool, also when the call only freezes, and again in the resume turn. A veto in the resume turn blocks only that call.
- **Trust boundary.** `EXECUTE` on `uc_ai_tool_approval`, on `uc_ai.set_exec_context`, and the parameters `p_acting_user` and `p_approver` of `uc_ai_agents_api.execute_agent` let a caller approve and run the call of any user. Do not give them to code that a tool or a model can reach, and never pass `p_approver` from input that a user or a model controls. `EXECUTE` on `uc_ai_tool_approval_api` lets a caller decide and continue every request that is not of the chat. It does not check who the caller is: the application authorizes the decider (for example an APEX authorization scheme). In an installation where UC AI and the application share one schema, a tool body can call these packages too.

### Approve from PL/SQL

```sql
-- 1. Start a run with an approver label of your own, then commit
l_result := uc_ai_agents_api.execute_agent(
  p_agent_code           => 'invoice_assistant',
  p_acting_user          => 'JSMITH',
  p_approver             => 'invoice_queue',   -- 2 to 30 chars: a-z, 0-9, _; not uc_ai_*
  p_approval_ttl_minutes => 1440               -- 1 to 43200, default 60
);
commit;  -- the requests belong to your transaction
-- l_result has pending_approvals: [{"approvalId","toolCode","expiresAt"}] when a call waits

-- 2. List the requests: view uc_ai_v_tool_approvals (full arguments, never the result)
--    where approver = 'invoice_queue' and effective_status = 'pending'

-- 3. Decide and continue (synchronous, commits)
l_out := uc_ai_tool_approval_api.decide_and_resume(
  p_approval_id => :P20_APPROVAL_ID, p_approver => 'invoice_queue',
  p_decided_by => :APP_USER, p_approve => true, p_note => null);
-- {"resumed":true,"approvalId":17,"approvalStatus":"executed","decision":"approved","result":{...}}
-- or {"resumed":false,"reason":"not_found|already_decided|expired|not_decided|already_resumed|turn_running"}

-- Background: decide(...) returns null when stored, then submit_resume(id, approver) starts a scheduler job
-- (returns null or the reason; a p_note of about 3500 characters or more raises ORA-20503)
```

- `decide` stores the decision (commits, runs nothing). `resume` runs one new turn of the session and commits. `resume` uses the agent version, acting user, approver, and the run context of the run that asked. The chat does not freeze the run context.
- The request of the chat (`uc_ai_chat`) cannot be decided here. The labels `uc_ai_chat` and `uc_ai_a2a` raise `ORA-20503`.
- The turn runs in the session of the caller: `created_by`, hooks, quotas, and authorization schemes see the decider. Tools must read the run context, not `APP_USER`.

Full guide: https://www.united-codes.com/products/uc-ai/docs/guides/tool-approval/

## Provider (server-side) tools

Some providers run their own tools server-side (web search, for example). Append their raw, provider-native definitions — UC AI sends them verbatim and does not execute them:

```sql
uc_ai.g_provider_tools := json_array_t('[{"type":"web_search_preview"}]');   -- OpenAI Responses
uc_ai.g_provider_tools := json_array_t('[{"type":"web_search_20250305","name":"web_search"}]');  -- Anthropic
```

Config style: `{"g_provider_tools": [{"type": "web_search_preview"}]}`. These are sent even when `g_enable_tools` is false, and they combine with your local tools.

## Writing robust tool functions

The model reads whatever your function returns — use that channel:

- Parse with `json_object_t(p_parameters)` and `get_string`/`get_number`.
- **Validate required fields** and constraints yourself; the schema guides the model but does not guarantee valid input.
- **Return error text instead of raising.** `return 'Error: project "' || l_name || '" not found';` lets the model self-correct — it can fix a typo, call a lookup tool, or ask the user. A raised exception aborts the whole `generate_text` call.
- **Return explicit success confirmations** ("User X clocked in successfully on project Y") so the model knows the action happened and can report it.

```sql
create or replace function clock_in_json (
  p_parameters in clob
) return clob
as
  l_json json_object_t := json_object_t(p_parameters);
  l_user_email varchar2(255 char) := l_json.get_string('user_email');
begin
  if l_user_email is null then
    return 'Error: user_email is required';
  end if;
  -- do the work ...
  return 'User ' || l_user_email || ' clocked in successfully';
exception
  when others then
    return 'Error: ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace;
end clock_in_json;
/
```

## Read-only tools: returning query results

Serialize rows into one CLOB with SQL/JSON:

```sql
create or replace function get_all_users_json
return clob
as
  l_json clob;
begin
  select json_arrayagg(
           json_object(
             'user_id'    value user_id,
             'first_name' value first_name,
             'last_name'  value last_name,
             'email'      value email
           )
           order by last_name
           returning clob
         )
    into l_json
    from tt_users;

  return coalesce(l_json, '[]');
end get_all_users_json;
/
```

For larger result sets, TOON encoding cuts token usage substantially compared to JSON — see the `uc-ai-structured-output` skill or https://www.united-codes.com/products/uc-ai/docs/guides/toon/.

## Best practices

- **Describe tools thoroughly**, including example parameter values in `p_description` (e.g. `Example parameters: {"user_email": "user@example.com", "project_name": "TV Marketing"}`). Good descriptions drastically improve tool selection.
- **Restrict via tags** (`uc_ai.g_tool_tags` / config `"g_tool_tags"`). Many registered tools means bloated context and worse tool choices — expose only what the current use case needs.
- **Enable reasoning** for multi-step tool workflows; it helps the model plan which tools to call in what order — see the `uc-ai-reasoning` skill or https://www.united-codes.com/products/uc-ai/docs/guides/reasoning/.
- **Provider quality varies a lot** for tool calling. Test your workflow per provider/model; Anthropic models are notably strong here.

## Pitfalls

- **Tools are opt-in per call.** Registering a tool is not enough — without `uc_ai.g_enable_tools := true;` (or `"g_enable_tools": true` in `p_config`) the model never sees it.
- **Globals are session-scoped.** Call `uc_ai.reset_globals;` before configuring, or a `g_tool_tags` filter from earlier code silently hides tools. For library code use the `p_config` overloads.
- **Only one bind variable** is allowed in `p_function_call`. Pack all arguments into the single JSON object; the bind name is arbitrary (convention: `:parameters`).
- **Don't raise from tool functions** — return the error text so the model can recover. Raising aborts the entire `generate_text` call.
- **Commit after registering.** `create_tool_from_schema`/`merge_tool_from_schema` do not commit.
- **`create_tool_from_schema` fails on re-run** (duplicate code). Use `merge_tool_from_schema` in scripts that run more than once.
- **`_ctx` is reserved.** A tool cannot declare a parameter with that name, and a handler that iterates over all argument keys sees it.

## Full documentation

- Tools guide: https://www.united-codes.com/products/uc-ai/docs/guides/tools/
- The run context: https://www.united-codes.com/products/uc-ai/docs/guides/tools/#the-run-context
- Client tools in the APEX Chat plug-in: https://www.united-codes.com/products/uc-ai/docs/guides/chat-client-tools/
- Tool approval: https://www.united-codes.com/products/uc-ai/docs/guides/tool-approval/
- Programmatic tool calling (code mode): https://www.united-codes.com/products/uc-ai/docs/guides/programmatic-tool-calling/
- Interactive JSON schema builder: https://www.united-codes.com/products/uc-ai/docs/other/json-schema/
- Reasoning (better tool planning): https://www.united-codes.com/products/uc-ai/docs/guides/reasoning/
