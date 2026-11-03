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
   * The grants are the security of this feature. EXECUTE on uc_ai_tool_approval and
   * on uc_ai.set_exec_context lets the caller approve and run the call of anybody:
   * decide does not check the approver column, and an execution context can name any
   * user and any approver. No application code, and no code that a tool or a model can
   * reach, may hold these grants. Only the code that asks the user (for the chat: the
   * plug-in backend) may call them. Application code normally holds EXECUTE on
   * uc_ai_agents_api.execute_agent. It must never take the parameters p_acting_user
   * and p_approver from input that a user or a model controls: they name the user
   * and the approver of the run.
   *
   * The package uc_ai_tool_approval_api is the door for the application. EXECUTE on it
   * lets the caller decide and continue every request whose approver is not
   * uc_ai_chat, as any person (p_decided_by is free text). It does not check who the
   * caller is: the application authorizes the person who decides, for example with an
   * APEX authorization scheme. In an installation where UC AI and the application
   * share one schema, a tool body is in the same schema and can call uc_ai_tool_approval_api
   * and uc_ai_tool_approval too: the grants separate nothing there.
   *
   * The subprograms that take a user as a parameter and act for that user or read
   * the data of that user are limited with ACCESSIBLE BY, so that an EXECUTE grant
   * alone does not open them: uc_ai_chat.resume_after_decision and
   * uc_ai_chat.read_resume_source (the plug-in package and the tests),
   * uc_ai_chat_client.write_approvals, uc_ai_tool_approval.pending_approvals and
   * uc_ai_tool_approval.cancel_approval. decide, close_unresumed and the other
   * public subprograms of this package have no such limit: the first rule above
   * applies to them.
   *
   * BROWSER CONTRACT (chat plug-in; the full text is in uc_ai_chat_client)
   * The browser gets the requests that wait (pending_approvals) in the top level
   * member "approvals" of AI_FETCH_MESSAGES, on the initial load and on the polls
   * for newer rows. It sends the decision with AI_APPROVE or AI_DENY (x02 = session
   * id, x03 = approval id) and gets {"decided":true,"decision":"approved"|"denied",
   * "userMessageId":n,"turnStatus":"pending"} or {"decided":false,"reason":
   * "not_found"|"already_decided"|"expired"|"turn_running"}. The ajax method calls
   * decide, which commits, and only then starts the resume turn: a user row with a
   * fixed text and approval_id, run by uc_ai_chat.execute_agent_job with the acting
   * user and the approver "uc_ai_chat". Rules for the browser: show toolCode,
   * toolDescription and the RAW arguments text, never text of the model; send only
   * the two ids; disable the buttons while a turn runs.
   *
   * REQUESTS OF A RUN
   * execute_agent adds the member pending_approvals to its result when the run froze
   * calls that wait: [{"approvalId","toolCode","expiresAt"}] (the status stays
   * "completed"; no member when nothing waits). request does not commit: the rows
   * belong to the transaction of the caller. Commit after execute_agent, or a
   * rollback deletes the requests. execute_agent takes p_approval_ttl_minutes (1 to
   * c_max_ttl_minutes) for the time that the requests of that run wait.
   *
   * KNOWN LIMITATIONS
   *  - The chat does not freeze the run context. Its resume uses the run context (_ctx)
   *    of the resume turn, not the one of the request. The resume of
   *    uc_ai_tool_approval_api uses the run context of the run that asked.
   *  - The check "the tool changed after the request" compares uc_ai_tools.updated_at.
   *    A change of uc_ai_tool_parameters does not change that column, so such a change
   *    is not found.
   *  - The chat starts the resume turn with the agent, run context, session init code
   *    and widget types of the newest user row of the session. The session init code
   *    holds the page item values of that turn, not the values of the moment of the
   *    decision. The client tools are the policy of the page that sends the decision.
   *  - The check "no turn runs" and the start of the resume turn are not one atomic
   *    step. Two decisions that arrive at the same moment can start two turns of one
   *    session (AI_SEND_MESSAGE has the same gap). Both requests are decided and
   *    each call runs at most once; client tools are hidden while two turns run.
   *  - Two tabs that decide different requests at the same moment start two resume
   *    turns of one session (see above). The client tool gate allows a client tool
   *    only while exactly one turn of the session is processing, so it hides the
   *    client tools in both turns, and a client call that was approved then fails
   *    (the row is "failed", the result says the tool is not available). The
   *    apply_decisions of one turn can run the approved call of the other turn: it
   *    matches by the id, the session and the user, not by the turn.
   *  - A resume job that is killed (a database restart, a stopped job) leaves its
   *    execution and its request "running". No sweeper ends them. The model keeps
   *    seeing the placeholder (approval_pending) until the request expires. The
   *    execution of the killed job stays "running", so no later run treats the
   *    row as unfinished.
   *  - first_use_per_session is scoped to the session, the tool and the user. It does
   *    not look at the arguments of the earlier call.
   *  - A tool handler that commits inside a turn that fails later leaves its changes
   *    and a request that is "running" or still "pending" behind. The rows fail closed:
   *    close_unresumed and apply_decisions turn a "running" row of an ended execution
   *    into "failed", and a pending row expires.
   */

  -- Minutes a request waits for a decision. After that time the row is expired.
  -- A run can set its own time (execute_agent p_approval_ttl_minutes, 1 to
  -- c_max_ttl_minutes). The time that an approved call has to start stays this value.
  c_ttl_minutes     constant pls_integer := 60;
  c_max_ttl_minutes constant pls_integer := 43200; -- 30 days

  -- The labels of the UC AI components. Other approver labels must not start with uc_ai_.
  c_approver_chat constant varchar2(30 char) := 'uc_ai_chat';
  c_approver_a2a  constant varchar2(30 char) := 'uc_ai_a2a';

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
   * The execution p_execution_id must exist and must not be running (an execution
   * with the status running may still claim the call). Without an execution id, or
   * with an unknown or running execution, nothing changes: a run that raised before
   * it had an execution never looked at the request, so a decided request stays
   * decided and the next turn applies the decision.
   * A row that is "approved", or "running" under p_execution_id (the run ended
   * without a result), becomes "failed" with a result text. Any other row stays.
   * A row that the calling transaction changed and did not commit is locked and is
   * skipped (SKIP LOCKED): the autonomous transaction must not wait for its caller.
   * The chat job calls this after the run of the resume turn.
   *
   * @param p_approval_id   Id of the request
   * @param p_execution_id  Execution of the resume turn (null: nothing is closed)
   */
  procedure close_unresumed(
    p_approval_id  in number
  , p_execution_id in number
  );

  /*
   * Ends a request whose resume turn did not start: the user cancelled the turn, or
   * its job never ran. Autonomous transaction, never raises. A row that is still
   * "approved" (no run claimed it) becomes "failed" with the result {"status":
   * "failed","message":"The turn was cancelled. The call did not run. Ask for it
   * again."}. A row in any other status, and a row that another transaction holds
   * locked, stays as it is: a call that is running or ran is not touched. Without
   * this, a decided request would stay "approved" and the apply_decisions of a later,
   * unrelated turn would run the call without the user asking again.
   * Called by the chat: the job when it could not claim the turn, AI_CANCEL, and the
   * sweep of orphaned turns.
   *
   * @param p_approval_id  Id of the request (null: nothing happens)
   */
  procedure cancel_approval(
    p_approval_id in number
  )
  accessible by (package uc_ai_chat, package test_uc_ai_tool_approval, package test_uc_ai_chat_client);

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

  /*
   * The requests that wait for the decision of a user, for the browser (the chat
   * plug-in shows them as cards). Read only. A row is returned when ALL hold: its
   * status is "pending", it is not expired, its session is p_session_id, its
   * acting user is p_user, and (when p_approver is not null) its approver is
   * p_approver. Rows of other users, of other sessions, of other approvers and rows
   * that are decided or expired are never returned. Oldest request first.
   *
   * Element (members in this order; the member toolDescription is left out when the
   * tool has no description or does not exist any more):
   *   {"approvalId":17,
   *    "toolCode":"send_invoice",
   *    "toolDescription":"<uc_ai_tools.description at the time of the read>",
   *    "arguments":"{\"invoice_id\":42}",
   *    "createdAt":"2026-11-02T10:15:00+00:00",
   *    "expiresAt":"2026-11-02T11:15:00+00:00"}
   * "arguments" is the frozen text exactly as stored (a string, not an object). The
   * two times are ISO 8601 with the UTC offset of the database host, as the member
   * messageDate of the message list: the stored timestamps carry no zone.
   *
   * Returns an empty array when nothing waits. Never raises: an error is logged and
   * gives an empty array (no card is the safe answer).
   *
   * @param p_session_id  Chat session
   * @param p_user        The acting user (APP_USER of the request)
   * @param p_approver    Only rows of this approver; null for every approver
   *
   * ACCESSIBLE BY: it reads the requests of the user it is given, so only the chat
   * package (uc_ai_chat_client.write_approvals) and the tests may call it.
   */
  function pending_approvals(
    p_session_id in varchar2
  , p_user       in varchar2
  , p_approver   in varchar2 default null
  ) return json_array_t
  accessible by (package uc_ai_chat_client, package test_uc_ai_tool_approval, package test_uc_ai_chat_client);

  /*
   * Records the decision of an approver on a request of its channel. Same rules and
   * the same single autonomous statement as decide, but the row is found by the
   * approver (uc_ai_tool_approvals.approver = p_approver) and not by the session and
   * the acting user. decided_by is the person or the system that decided. There is
   * no check of who calls: the application that calls this must authenticate and
   * authorize the person who decides.
   *
   * @param p_approval_id  Id of the request
   * @param p_approver     Approver of the request (the channel)
   * @param p_decided_by   Who decides (stored in decided_by)
   * @param p_approve      true approves the call, false denies it (null is a denial)
   * @return               null: decision stored | "not_found" | "already_decided" | "expired"
   */
  function decide_for_approver(
    p_approval_id in number
  , p_approver    in varchar2
  , p_decided_by  in varchar2
  , p_approve     in boolean
  ) return varchar2
  accessible by (package uc_ai_tool_approval_api, package test_uc_ai_tool_approval);

  /*
   * The fixed text of the user message of a resume turn. Nothing of the model or
   * the browser is in it: only the id (a number) and the code of the tool of the
   * request.
   *
   * @param p_approve      true: the call was approved; false or null: it was declined
   * @param p_approval_id  Id of the request
   * @param p_tool_code    Tool of the request
   */
  function resume_message(
    p_approve     in boolean
  , p_approval_id in number
  , p_tool_code   in varchar2
  ) return varchar2;

  /*
   * Records that a resume turn covered a request that was denied or expired: sets
   * resume_execution_id on that row, only where it is still null. A row in any other
   * status stays as it is (an approved row gets the id when the call is claimed).
   * Autonomous transaction. A row that another transaction holds locked is skipped.
   *
   * @param p_approval_id   Id of the request
   * @param p_execution_id  Execution of the resume turn
   */
  procedure mark_resumed(
    p_approval_id  in number
  , p_execution_id in number
  )
  accessible by (package uc_ai_tool_approval_api, package test_uc_ai_tool_approval);

  /*
   * The requests of an execution that wait for a decision: status "pending" and not
   * expired. Shape: [{"approvalId":17,"toolCode":"send_invoice","expiresAt":
   * "2026-11-02T11:15:00+00:00"}], oldest first, with the time format of
   * pending_approvals. An empty array when nothing waits. Read only. Used by
   * uc_ai_agents_api.execute_agent for the member pending_approvals.
   *
   * @param p_execution_id  Execution that froze the requests
   */
  function pending_for_execution(
    p_execution_id in number
  ) return json_array_t
  accessible by (package uc_ai_agents_api, package uc_ai_tool_approval_api, package test_uc_ai_tool_approval);

end uc_ai_tool_approval;
/
