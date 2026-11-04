create or replace package test_uc_ai_usage_log as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Usage log (LLM-free))
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- Every test runs a provider call end to end against uc_ai_test_http_mock, so no
  -- provider is reached and no key is read: each call names a web credential that
  -- nothing resolves. The suite asserts on the rows of uc_ai_usage_log.
  --
  -- It sits under uc_ai.agents because its agent tests create the synthetic APEX
  -- session. test_uc_ai_tools_wire sets apex_application.g_instance by hand, and a
  -- session created before it breaks the sessions created after it.
  --
  -- The suite commits (agent fixtures, autonomous rows), so it cleans up by hand:
  -- every row created since the suite started is deleted after each test.

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_state;

  --%aftereach
  procedure clean_rows;

  -- ---- mode ------------------------------------------------------------------

  --%test(Off by default: a generate_text call writes no row)
  procedure off_by_default_writes_nothing;

  --%test(Mode off in a p_config writes no row)
  procedure mode_off_writes_nothing;

  --%test(Mode transaction writes one row with provider, model, tokens and finish reason)
  procedure transaction_row_has_metadata;

  --%test(The row holds no prompt, system prompt or answer text)
  procedure row_holds_no_content;

  --%test(The global uc_ai.g_usage_log switches the log on and reset_globals switches it off)
  procedure global_switch;

  --%test(A g_usage_log key of a p_config switches the log on)
  procedure config_key_switches_on;

  --%test(An unknown g_usage_log value in a p_config raises the invalid config error)
  procedure config_key_rejects_unknown_value;

  --%test(Mode autonomous keeps the row when the caller rolls back)
  procedure autonomous_survives_rollback;

  --%test(Mode transaction loses the row when the caller rolls back)
  procedure transaction_follows_rollback;

  -- ---- call types ------------------------------------------------------------

  --%test(A tool loop with three round trips logs one row with the summed usage)
  procedure tool_loop_logs_one_row;

  --%test(embed logs prompt_tokens and total_tokens)
  procedure embed_logs_prompt_tokens;

  --%test(generate_embeddings logs exactly one row)
  procedure generate_embeddings_logs_once;

  --%test(ocr logs the pages and the model the provider reports)
  procedure ocr_logs_pages;

  --%test(ocr_text logs exactly one row)
  procedure ocr_text_logs_once;

  --%test(decide logs the token usage)
  procedure decide_logs_usage;

  -- ---- errors ----------------------------------------------------------------

  --%test(A provider error writes an error row with the code and no tokens, and the error is raised unchanged)
  procedure error_row_and_reraise;

  --%test(The error row holds no error message text)
  procedure error_row_holds_no_message;

  --%test(A failing log write does not break the call)
  procedure broken_write_does_not_break_call;

  -- ---- attribution -----------------------------------------------------------

  --%test(The run context is stored without the reserved _ctx entry)
  procedure run_context_without_reserved_key;

  --%test(A call without a run context stores a null run_context)
  procedure no_run_context_is_null;

  --%test(A call inside an agent run carries the execution id and the session id)
  procedure agent_run_carries_execution_id;

  --%test(A decision agent run logs a decide row with the execution id)
  procedure decision_agent_carries_execution_id;

  -- ---- housekeeping ----------------------------------------------------------

  --%test(purge deletes only the rows created before the given time)
  procedure purge_deletes_only_older_rows;

  --%test(The daily view sums the calls of a day)
  procedure daily_view_sums_calls;

end test_uc_ai_usage_log;
/
