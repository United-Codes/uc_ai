create or replace package test_uc_ai_history_management as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Agent History Management Tests)
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- LLM-free unit tests for uc_ai_agent_workflow_api.manage_history:
  -- window start on an exchange boundary, tool result trimming and summary folding.
  -- The summary tests call a workflow agent with a PL/SQL step instead of a model.

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  -- --------------------------------------------------------------------------
  -- Window start on an exchange boundary
  -- --------------------------------------------------------------------------

  --%test(Window never starts with a tool message and keeps the system message)
  procedure window_skips_cut_tool_message;

  --%test(Window keeps the whole exchange when only tool messages are left)
  procedure window_keeps_exchange_at_end;

  --%test(Parallel tool calls with one tool message: the cut exchange is dropped)
  procedure parallel_calls_one_tool_message;

  --%test(Parallel tool calls with several tool messages: the cut exchange is dropped)
  procedure parallel_calls_several_tool_messages;

  --%test(Parallel tool calls: a window that starts at the assistant message keeps all results)
  procedure parallel_calls_complete_exchange_kept;

  --%test(Window keeps all leading system messages including a summary)
  procedure window_keeps_leading_system_messages;

  --%test(Histories without roles are windowed by count)
  procedure window_without_roles;

  -- --------------------------------------------------------------------------
  -- Tool result trimming
  -- --------------------------------------------------------------------------

  --%test(Old long results are shortened and the newest exchanges stay)
  procedure trim_old_results_only;

  --%test(Short results stay as they are)
  procedure trim_small_results_untouched;

  --%test(The input history is not changed)
  procedure trim_does_not_mutate_input;

  --%test(A result larger than 32k is shortened)
  procedure trim_clob_result;

  --%test(Shortening counts characters, not bytes)
  procedure trim_multibyte;

  --%test(A second run does not shorten a shortened result again)
  procedure trim_is_idempotent;

  --%test(Parallel results in one tool message are one exchange)
  procedure trim_parallel_results_one_exchange;

  --%test(keep_recent_tool_exchanges is 2 by default)
  procedure trim_default_keep_recent;

  --%test(Trimming is off without tool_result_max_chars)
  procedure trim_off_by_default;

  --%test(Trimming runs before the sliding window)
  procedure trim_with_sliding_window;

  -- --------------------------------------------------------------------------
  -- Summarize
  -- --------------------------------------------------------------------------

  --%test(Summarize keeps the original system message and adds one summary after it)
  procedure summarize_keeps_system;

  --%test(Summarize folds an earlier summary into the new one)
  procedure summarize_folds_previous_summary;

  --%test(Summarize finds an earlier summary that has no marker key)
  procedure summarize_folds_legacy_summary;

  --%test(Summarize does not cut a tool exchange)
  procedure summarize_respects_exchange;

  --%test(Summarize without a summarizer keeps the leading system messages)
  procedure summarize_fallback_keeps_system;

  --%test(The marker key is not part of the provider request)
  procedure marker_not_sent_to_provider;

end test_uc_ai_history_management;
/
