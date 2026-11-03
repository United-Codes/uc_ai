create or replace package uc_ai_tool_approval_api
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
   * Decide and continue the tool approval requests of a channel that is not the chat.
   *
   * A run that is started with execute_agent(p_approver => 'invoice_queue') freezes
   * the calls that need approval (see uc_ai_tool_approval). This package is the door
   * for the application: it records the decision on such a request (decide) and runs
   * the next turn of the session, which runs the approved call once (resume).
   *
   * WHO MAY CALL IT
   * EXECUTE on this package lets the caller decide and continue every request of a
   * non-chat channel. This package does not check who the caller is. The application
   * authorizes the person: for example an APEX page behind an authorization scheme.
   * In an installation where UC AI and the application share one schema, a tool body
   * can call this package too.
   *
   * CHANNELS
   * A request belongs to the channel that is named in its column approver. The caller
   * names the channel in every call (p_approver). A request of another channel is
   * "not_found". The labels uc_ai_chat and uc_ai_a2a are reserved for the UC AI
   * components: the chat decides its own requests, and the A2A channel is not
   * available yet. Every p_approver that starts with uc_ai_, or that is not 2 to 30
   * lower case letters, digits or underscores with a letter first, raises
   * c_err_invalid_config.
   *
   * TRANSACTIONS
   * decide commits on its own (autonomous transaction). resume COMMITS the turn it
   * runs: it is the end of a turn, as the chat job is. Do not call it in a
   * transaction that you want to keep open. When the run raises, resume rolls back
   * to a savepoint, closes the request and raises the error again. A request can be
   * resumed once: the second call answers "already_resumed".
   *
   * RUN CONTEXT
   * The resume turn runs with the run context of the execution that froze the call,
   * the agent version of that execution, and the acting user and the approver of the
   * request. The session of the resume turn is the session of the request.
   */

  /*
   * Records the decision on a request of the channel p_approver. One autonomous
   * transaction, committed. The first decision wins. An approval gives the call a
   * new time to start (see uc_ai_tool_approval.decide). Does not run anything:
   * call resume afterwards, or use decide_and_resume.
   *
   * @param p_approval_id  Id of the request (uc_ai_tool_approvals.id)
   * @param p_approver     Channel of the request
   * @param p_decided_by   Who decides (stored in decided_by); must not be null
   * @param p_approve      true approves the call, false denies it
   * @return               null: stored | "not_found" | "already_decided" | "expired"
   */
  function decide(
    p_approval_id in number
  , p_approver    in varchar2
  , p_decided_by  in varchar2
  , p_approve     in boolean
  ) return varchar2;

  /*
   * Runs one new turn of the session of a decided request, now and in this database
   * session. The turn uses the text of uc_ai_tool_approval.resume_message, and
   * after it the text p_note (a line of its own). Every decided request whose
   * placeholder is in the history of the session is applied in this turn, not only
   * the one of p_approval_id. The turn is committed. After the commit, the request
   * is closed when no run claimed it.
   *
   * Result:
   *   {"resumed":true,"approvalId":17,"approvalStatus":"executed","result":{...}}
   *     approvalStatus is the status of the request after the turn: executed, denied,
   *     expired or failed. "result" is the result of uc_ai_agents_api.execute_agent.
   *   {"resumed":false,"reason":"not_found"}        no request of this channel with this id
   *   {"resumed":false,"reason":"not_decided"}      the request still waits, or it expired
   *                                                 without a decision
   *   {"resumed":false,"reason":"already_resumed"}  a turn covered it, or it is closed
   *   {"resumed":false,"reason":"turn_running"}     a turn of the session is running
   *
   * Raises the error of a run that failed, after it has rolled back the turn and
   * closed the request. A run that failed before it had an execution leaves the
   * decision in place: the request can be resumed again.
   *
   * @param p_approval_id          Id of the request
   * @param p_approver             Channel of the request
   * @param p_note                 Text for the model, for example the reason of a denial.
   *                               It goes into the follow-up message only, not into
   *                               the table.
   * @param p_approval_ttl_minutes Minutes that new requests of the resume turn wait
   *                               (see execute_agent)
   */
  function resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t;

  /*
   * decide, then resume when the decision was stored. The result is the result of
   * resume with the member "decision" ("approved" or "denied"). When the decision is
   * not stored, the result is {"resumed":false,"reason":<result of decide>,
   * "decision":...}: not_found, already_decided or expired.
   */
  function decide_and_resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_decided_by           in varchar2
  , p_approve              in boolean
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t;

  /*
   * Same as resume, but in the background. Makes the checks of resume (not_found,
   * not_decided, already_resumed, turn_running) and returns the reason when one
   * fails. Else it creates a one-off scheduler job UC_AI_RESUME_<id> that calls
   * run_resume_job and returns null. A job of that name that still exists answers
   * "turn_running". The job is created in an autonomous transaction: the
   * transaction of the caller is neither committed nor rolled back.
   *
   * The note is written into the text of the job action, which holds at most 4000
   * bytes. A p_note that does not fit (about 3500 characters, fewer with quotes or
   * non-ASCII characters) raises c_err_invalid_config.
   *
   * @param p_start_job  false makes the checks but creates no job (tests)
   * @return             null: the job is created | the reason of resume
   */
  function submit_resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  , p_start_job            in boolean default true
  ) return varchar2;

  /*
   * The body of the job of submit_resume. Calls resume. Never raises: a result that
   * is not "resumed" and every error is written to the log (uc_ai_logger).
   */
  procedure run_resume_job(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in varchar2 default null
  , p_approval_ttl_minutes in number   default null
  );

end uc_ai_tool_approval_api;
/
