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

  --%test(Default (no mode set): one autonomous row that survives a rollback of the caller)
  procedure default_writes_autonomous_row;

  --%test(Default through the globals path writes a row as well)
  procedure default_with_globals_writes_row;

  --%test(Mode off in a p_config or in the global writes no row)
  procedure mode_off_writes_nothing;

  --%test(Mode transaction writes one row with provider, model, tokens and finish reason)
  procedure transaction_row_has_metadata;

  --%test(The row holds no prompt, system prompt or answer text)
  procedure row_holds_no_content;

  --%test(The global uc_ai.g_usage_log sets the mode and reset_globals resets it to null)
  procedure global_switch;

  --%test(A g_usage_log key of a p_config picks the mode)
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

  --%test(embed logs input_tokens and total_tokens)
  procedure embed_logs_input_tokens;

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

  --%test(A call inside an agent run carries the execution id, the session id and agent_code)
  procedure agent_run_carries_execution_id;

  --%test(A decision agent run logs a decide row with the execution id and agent_code)
  procedure decision_agent_carries_execution_id;

  -- ---- p_run_context on every call type ---------------------------------------

  --%test(embed with p_config stores p_run_context and drops the reserved key)
  procedure embed_run_context;

  --%test(Positional 4-argument calls of generate_embeddings and embed with a p_config stay unambiguous)
  procedure positional_config_calls;

  --%test(An empty json_object_t() p_config gives the defaults, ignores the globals and carries p_run_context)
  procedure empty_config_is_defaults;

  --%test(generate_embeddings stores p_run_context)
  procedure generate_embeddings_run_context;

  --%test(ocr of a blob stores p_run_context)
  procedure ocr_run_context;

  --%test(ocr of a URL stores p_run_context)
  procedure ocr_url_run_context;

  --%test(ocr_text stores p_run_context)
  procedure ocr_text_run_context;

  --%test(decide stores p_run_context)
  procedure decide_run_context;

  -- ---- merged run context ------------------------------------------------------

  --%test(Inside an agent run the row merges caller and run keys: caller key added, run key wins, reserved key absent)
  procedure merge_inside_agent_run;

  --%test(The same merge for the p_config overload of generate_text)
  procedure merge_inside_agent_run_config;

  --%test(The merge changes only the log: the context tools see stays the run's own)
  procedure merge_leaves_tool_context_alone;

  --%test(The daily view groups by agent_code)
  procedure usage_view_has_agent_code;

  -- ---- housekeeping ----------------------------------------------------------

  --%test(purge deletes only the rows created before the given time)
  procedure purge_deletes_only_older_rows;

  --%test(The daily view sums the calls of a day)
  procedure daily_view_sums_calls;

end test_uc_ai_usage_log;
/
