create or replace package uc_ai_agent_workflow_api 
  authid definer
as
  /*
   * UC AI Agent Workflow API
   * 
   * Internal helper package for agent workflow operations.
   * Contains utility functions for input/output mapping,
   * condition evaluation, and conversation history management.
   *
   * Copyright 2024 United Codes GmbH
   * SPDX-License-Identifier: MIT
   */


  -- ============================================================================
  -- History Management Strategies
  -- ============================================================================

  c_history_full           constant varchar2(20 char) := 'full';
  c_history_sliding_window constant varchar2(20 char) := 'sliding_window';
  c_history_summarize      constant varchar2(20 char) := 'summarize';

  -- A summary message is a system message with this text in front of the summary.
  -- manage_history also sets the marker key below on it, so a later run finds the
  -- earlier summary and folds it into the new one (see manage_history).
  c_summary_prefix         constant varchar2(50 char) := 'Previous conversation summary: ';
  -- Message-level key. No provider converter copies it into a request: each one
  -- builds its own message objects from role and content.
  c_summary_marker_key     constant varchar2(30 char) := 'ucAiSummary';

  -- Text added to a shortened tool result. The number is the count of removed characters.
  c_truncated_marker_start constant varchar2(30 char) := '...[truncated, ';
  c_truncated_marker_end   constant varchar2(30 char) := ' characters omitted]';


  -- ============================================================================
  -- Workflow Helper Functions
  -- ============================================================================

  function evaluate_final_message(
    p_final_message in json_element_t,
    p_workflow_state in json_object_t
  ) return clob;

  /*
   * Evaluates a condition expression against workflow state
   *
   * @param p_condition      JSON object with condition configuration
   * @param p_workflow_state Current workflow state for evaluation
   * @return Boolean result of condition evaluation
   */
  function evaluate_condition(
    p_condition      in varchar2,
    p_workflow_state in json_object_t
  ) return boolean;


  /*
   * Maps input parameters based on input_mapping configuration
   *
   * Use cases:
   * - Loop workflows where feedback from previous iteration may not exist in first iteration
   * - Conditional workflows where certain inputs may not always be available
   * - Workflows with progressive enhancement of data
   *
   * @param p_input_mapping  JSON object defining input mappings
   * @param p_workflow_state Current workflow state
   * @param p_original_input Original input parameters
   * @return Mapped input parameters
   */
  function map_inputs(
    p_input_mapping  in json_object_t,
    p_workflow_state in json_object_t
  ) return json_object_t;


  /*
   * Merges step output into workflow state based on output_mapping
   *
   * @param p_step             JSON object defining the current step
   * @param p_step_output      Output from the current step
   * @param pio_workflow_state Workflow state to merge into (in/out)
   */
  procedure add_result_to_workflow_state(
    p_step             in json_object_t,
    p_step_output      in json_object_t,
    pio_workflow_state in out nocopy json_object_t
  );


  /*
   * Returns true when the message is a summary that manage_history made:
   * the marker key is true, or (history stored before the marker existed)
   * the message is a system message that starts with c_summary_prefix.
   */
  function is_summary_message(
    p_message in json_object_t
  ) return boolean;


  /*
   * Returns the first index at or after p_start_idx at which a window of
   * history can start without cutting a tool exchange. An exchange is an
   * assistant message with tool calls and the tool messages that follow it.
   * A window must never start with a tool message: its tool call would be
   * missing and the provider rejects the request.
   *
   * The start moves toward the end of the history, so the window stays within
   * its limit. If only tool messages are left, the start moves toward the
   * beginning instead, to the assistant message that made the calls.
   *
   * @param p_history    Conversation history
   * @param p_start_idx  Wanted start index (0-based)
   * @param p_floor_idx  Lowest index the start may move back to (0-based)
   * @return Start index (0-based)
   */
  function exchange_start_index(
    p_history   in json_array_t,
    p_start_idx in pls_integer,
    p_floor_idx in pls_integer default 0
  ) return pls_integer;


  /*
   * Shortens old tool results. Only the newest p_keep_recent tool exchanges
   * keep their full result. In every older tool_result part whose result is
   * longer than p_max_chars, the result becomes its first p_max_chars
   * characters followed by '...[truncated, N characters omitted]'.
   * Structure, toolCallId and every other key stay as they are.
   *
   * p_history is not changed. A message that needs a change is copied first.
   * The result array holds copies, as every json_array_t.append does.
   * Without a change the function returns p_history itself.
   *
   * @param p_history      Conversation history
   * @param p_max_chars    Characters to keep; null or 0 or less turns trimming off
   * @param p_keep_recent  Newest tool exchanges that stay untouched (default 2)
   */
  function trim_tool_results(
    p_history     in json_array_t,
    p_max_chars   in number,
    p_keep_recent in number default 2
  ) return json_array_t;


  /*
   * Manages conversation history based on strategy
   *
   * Keys of p_history_management:
   *   strategy               full | sliding_window | summarize
   *   max_messages           sliding_window: messages to keep (default 20)
   *   summarize_after        summarize: recent messages to keep (default 10)
   *   summarizer_agent_code  summarize: agent that writes the summary
   *   tool_result_max_chars  every strategy, optional: see trim_tool_results.
   *                          The trimming runs before the strategy.
   *   keep_recent_tool_exchanges  newest tool exchanges that keep their full
   *                          result (default 2)
   *
   * Leading system messages stay in front of the window. A window never starts
   * with a tool message (see exchange_start_index). The limit counts messages
   * after the leading system messages.
   *
   * summarize calls the summarizer agent with the input keys
   *   conversation_history  messages without leading system messages. Its first
   *                         summarize_count messages are the ones to summarize.
   *   summarize_count       number of messages that leave the history
   *   previous_summary      only if an earlier summary exists: its text, without
   *                         c_summary_prefix. The earlier summary is not part
   *                         of conversation_history.
   * The result has exactly one summary message, after the original system
   * messages and before the recent messages. It carries c_summary_marker_key.
   *
   * @param p_history            Current conversation history
   * @param p_history_management JSON object with history management config
   * @param p_session_id         Session ID for context
   * @return Managed history array
   */
  function manage_history(
    p_history            in json_array_t,
    p_history_management in json_object_t,
    p_session_id         in varchar2
  ) return json_array_t;

end uc_ai_agent_workflow_api;
/
