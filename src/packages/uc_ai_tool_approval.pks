create or replace package uc_ai_tool_approval
  authid definer
as
  /**
  * UC AI
  * PL/SQL SDK to integrate AI capabilities into Oracle databases.
  *
  * Licensed under the GNU Lesser General Public License v3.0
  * Copyright (c) 2025-present United Codes
  * https://www.united-codes.com
  */

  /*
   * Tool approval: a tool call that needs the approval of the user does not run.
   * The call is stored frozen in uc_ai_tool_approvals, and the model gets a
   * placeholder result (status "approval_pending"). The turn then ends normally.
   * An approval starts a new turn that runs the frozen call.
   *
   * The package has no package state. The policy of a tool (approval_mode,
   * approval_condition on uc_ai_tools) is read and applied by the gate in
   * uc_ai_tools_api.execute_agent_tool. This package stores the request.
   *
   * Policy first_use_per_session: a call needs no approval when a call of the same
   * user in the same session already ran (see has_prior_use), but ONLY for a tool
   * without a condition and in a run that has an approver. A tool with a condition
   * is decided by the condition alone each time: false runs the call, anything else
   * (true, null, an error) needs approval, whatever ran before.
   *
   * TRUST BOUNDARY
   * The grants are the security of this feature. EXECUTE on uc_ai_tool_approval, on
   * uc_ai_agents_api.execute_agent (the parameters p_acting_user and p_approver) and
   * on uc_ai.set_exec_context lets the caller approve and run the call of anybody:
   * decide does not check the approver column, and an execution context can name any
   * user and any approver. No application code, and no code that a tool or a model can
   * reach, may hold these grants. Only the code that asks the user (for the chat: the
   * plug-in backend) may call them.
   *
   * KNOWN LIMITATIONS
   *  - The run context is not frozen. The resume uses the run context (_ctx) of the
   *    resume turn, not the one of the request.
   *  - The check "the tool changed after the request" compares uc_ai_tools.updated_at.
   *    A change of uc_ai_tool_parameters does not change that column, so such a change
   *    is not found.
   *  - first_use_per_session is scoped to the session, the tool and the user. It does
   *    not look at the arguments of the earlier call.
   *  - A tool handler that commits inside a turn that fails later leaves its changes
   *    and a request that is "running" or still "pending" behind. The rows fail closed:
   *    close_unresumed and apply_decisions turn a "running" row of an ended execution
   *    into "failed", and a pending row expires.
   */

  -- Minutes a request waits for a decision. After that time the row is expired.
  c_ttl_minutes constant pls_integer := 60;

  /*
   * Stores a call that waits for approval and returns the placeholder result for
   * the model: {"status":"approval_pending","approval_id":<id>,"message":"..."}.
   *
   * The call is stored as the model sent it (p_arguments, never with the run
   * context). The session, the execution, the acting user and the approver come
   * from p_settings (ctx_session_id, ctx_exec_id, ctx_acting_user, ctx_approver).
   * The session id is the one of the agent run: for the chat plug-in it is the
   * chat session. A call with the same session, tool, acting user and arguments
   * that waits for a decision and is not expired is not stored a second time: the
   * placeholder carries the id of the first one.
   *
   * No commit: the row belongs to the transaction of the turn. When the turn is
   * rolled back, the request is gone with it.
   *
   * Raises when p_settings lacks the session, the execution, the acting user or
   * the approver. The gate in uc_ai_tools_api checks that first and never calls
   * this function without them.
   *
   * @param p_tool_code        Code of the tool
   * @param p_arguments        Arguments of the call as the model sent them (JSON)
   * @param p_settings         Settings of the run
   * @param p_tool_updated_at  uc_ai_tools.updated_at of the tool at this time
   * @return                   Placeholder result for the model (JSON)
   */
  function request(
    p_tool_code       in uc_ai_tools.code%type
  , p_arguments       in clob
  , p_settings        in uc_ai_settings.t_settings
  , p_tool_updated_at in timestamp
  ) return clob;

  /*
   * Result for a call that needs approval when the run has nobody who can approve
   * it (a nested agent, a job, A2A, a plain PL/SQL call). The tool did not run.
   *
   * @return {"status":"refused","message":"..."}
   */
  function refusal return clob;

  /*
   * True when a call of the tool by the user already ran in the session (a row
   * with status "executed"). Used by the policy first_use_per_session.
   *
   * @param p_session_id   Chat session
   * @param p_tool_code    Code of the tool
   * @param p_acting_user  User on whose behalf the call runs
   */
  function has_prior_use(
    p_session_id  in varchar2
  , p_tool_code   in varchar2
  , p_acting_user in varchar2
  ) return boolean;

  /*
   * Records the decision of the user on a request. One statement does the work and
   * it commits on its own (autonomous transaction): the decision stays when the
   * calling transaction is rolled back, and the job that starts the resume turn
   * sees it.
   *
   * The decision is accepted for a row of THIS session and THIS user (acting_user)
   * that is pending and not expired. It sets the status "approved" or "denied" and
   * decided_by and decided_at. The first decision wins: a second one changes nothing.
   * An approval also sets a new expires_at (now plus c_ttl_minutes), the time that
   * the resume has to claim the call: a slow job queue does not expire a decision.
   * A denial keeps the old expires_at.
   *
   * A row that is not found for the session and the user is "not_found", also when
   * the row belongs to somebody else: the answer never shows the rows of other users.
   * A null p_approve is a denial.
   *
   * @param p_approval_id  Id of the request (uc_ai_tool_approvals.id)
   * @param p_session_id   Chat session of the user
   * @param p_user         The user who decides (must be the acting user of the request)
   * @param p_approve      true approves the call, false denies it
   * @return               null: decision stored | "not_found" | "already_decided" | "expired"
   */
  function decide(
    p_approval_id in number
  , p_session_id  in varchar2
  , p_user        in varchar2
  , p_approve     in boolean
  ) return varchar2;

  /*
   * True when the run is the resume of this call: the row exists, its status is
   * "running" (apply_decisions claimed it for this run), the tool is the same (case
   * is ignored), the row was claimed by the execution p_exec_id, the session of the
   * row is the session of that execution, and the arguments are the arguments that
   * were approved (JSON equal: the order of keys does not matter).
   * uc_ai_tools_api.execute_agent_tool asks this before it skips the approval gate
   * for a call with an approval id.
   *
   * @param p_approval_id  Id of the request
   * @param p_tool_code    Tool that is called
   * @param p_exec_id      Execution of the run (ctx_exec_id of the settings)
   * @param p_arguments    Arguments of the call as the model sent them, without the
   *                       run context (null is the empty object)
   */
  function is_resuming(
    p_approval_id in number
  , p_tool_code   in varchar2
  , p_exec_id     in number
  , p_arguments   in clob
  ) return boolean;

  /*
   * Applies the decisions to a conversation before a provider gets it. Called by
   * uc_ai.dispatch_generate_text. It scans the messages with role "tool" for a
   * tool result that is the placeholder of a request ({"status":"approval_pending",
   * "approval_id":N}) and replaces the "result" of that item IN PLACE (the JSON DOM
   * items are references: the caller's array, the provider and the stored history
   * all see the change). Messages that hold no placeholder are only read.
   *
   * A placeholder is matched by the approval id, the session of the run
   * (ctx_session_id), the acting user (ctx_acting_user) and the tool name. A run
   * without a session or an acting user changes nothing. By status of the request:
   *  - pending, not expired: the placeholder stays.
   *  - pending, expired: the row becomes "expired", the result says so.
   *  - denied or expired: the result says that the call did not run.
   *  - approved: the frozen call runs exactly once, in a run that has the approver
   *    of the request (ctx_approver = approver; else the placeholder stays).
   *    apply_decisions claims the row with one autonomous update (approved to
   *    running, with resume_execution_id and tool_call_id), checks that the tool did
   *    not change after the request and that the run offers it now, calls the
   *    before_tool_call hook and calls execute_agent_tool with the approval id, so
   *    the gates of the tool (scheme, condition, client turn) apply. The final
   *    update of the row (status and result) is NOT autonomous: it belongs to the
   *    transaction of the turn and commits or rolls back with what the tool wrote.
   *    When the turn is rolled back the row stays "running", and the next
   *    apply_decisions or close_unresumed fails it when the claiming execution is
   *    over ("The approved call did not complete. It may not have run. Ask for it
   *    again."): the user can ask again, which makes a new request. The result
   *    replaces the placeholder. The status is "executed" only when the tool ran
   *    and did not fail. A result with an "error" member, or with the status
   *    rejected, unavailable, refused or approval_pending, makes the row "failed"
   *    (the model still gets that result). A veto of the hook (the tool did not run)
   *    and a closed gate make the row "failed" on their own transaction, with
   *    {"status":"failed","message":...}; a tool error also gives "failed" with a
   *    fixed message. The error text of a tool is logged and never given to the
   *    model. A veto stops this call only: the run goes on.
   *  - an approved row is not run after expires_at: it becomes "expired".
   *  - executed or failed: the stored result replaces the placeholder. The call
   *    never runs a second time.
   *  - running: when the execution that claimed the row is over, the row becomes
   *    "failed" (the text above); else the placeholder stays.
   *  - no row for the id, the session, the user and the tool: {"status":"not_available"}.
   *
   * Items are processed in message order. The procedure never raises: an
   * unexpected error is logged and the placeholder stays as it was.
   *
   * @param p_messages  Conversation (provider independent message objects)
   * @param p_settings  Settings of the run
   */
  procedure apply_decisions(
    p_messages in json_array_t
  , p_settings in uc_ai_settings.t_settings
  );

  /*
   * Closes a request that was approved but that apply_decisions never ran, for
   * example because the placeholder is not in the history of the resume turn (it
   * was trimmed or the agent type does not use a history). Autonomous transaction.
   * A row that is "approved", or "running" under p_execution_id (the run ended
   * without a result), becomes "failed" with a result text. Any other row stays.
   * A row that the calling transaction changed and did not commit is locked and is
   * skipped (SKIP LOCKED): the autonomous transaction must not wait for its caller.
   * The chat job calls this after the run of the resume turn.
   *
   * @param p_approval_id   Id of the request
   * @param p_execution_id  Execution of the resume turn
   */
  procedure close_unresumed(
    p_approval_id  in number
  , p_execution_id in number
  );

  /*
   * The calls that ran as the resume of an approval in an execution, in the shape
   * of uc_ai_chat_widgets.turn_tool_calls: [{"name","toolCallId","args","output"}].
   * "toolCallId" is left out when it is not known. Only rows with status
   * "executed" and resume_execution_id = p_execution_id. Lets the chat builder see
   * a client tool call that ran in a resume turn.
   *
   * @param p_execution_id  Execution of the resume turn
   */
  function executed_calls(
    p_execution_id in number
  ) return json_array_t;

end uc_ai_tool_approval;
/
