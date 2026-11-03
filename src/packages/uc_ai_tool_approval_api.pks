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
   *
   * NOT INSIDE A RUN
   * resume and decide_and_resume answer "inside_run" when the caller is inside an agent
   * run (a tool, a workflow step). A run that is started there has no approver, ignores
   * the acting user, would give the run context of another session to the call and
   * commits the turn of the caller. This is a functional rule, not a check of who the
   * caller is. decide has no such rule. submit_resume has none: a job is top-level.
   *
   * THE BACKGROUND JOB
   * submit_resume makes a one-off scheduler job of the type STORED_PROCEDURE. The values
   * (id, approver, note, time) are arguments of the job, not text of a block, so no
   * value can change the code. An argument holds at most 4000 bytes: a longer note
   * raises c_err_invalid_config. The job has no APEX session. When the execution that
   * froze the call ran in an APEX application, the job makes a session for that
   * application (the workspace of the application, the page of the run or page 0, the
   * acting user of the request as APP_USER) before the turn runs. When that fails, the
   * failure is logged and the turn runs without a session. The turn runs with the
   * application of the freezing run, not with the application of the page that decided.
   *
   * KNOWN LIMITATIONS
   *  - The history forks when a session moved to a newer agent version. The resume turn
   *    runs the agent version of the freezing execution. The next turn of the session
   *    uses the version that the caller names, and it reads the history of the newest
   *    execution, in which the placeholder is patched in memory only. The decision is
   *    applied again from the table in every turn, so the model sees it, but the two
   *    versions do not share one history.
   *  - A killed execution leaves its session in the state "turn_running", and so does a
   *    job that never starts (the job exists, so submit_resume answers "turn_running"
   *    too). This package has no function to clear it. An administrator ends the
   *    execution (status failed) or drops the job.
   *  - After a run that raised, the execution of the turn is found as the newest top-level
   *    execution of the session that is newer than the newest one before the turn. A turn
   *    of another database session that starts in the same moment can be taken for it.
   *    The lock that resume takes (see below) makes this unlikely, it does not rule it out.
   *  - Two resumes in one session at the same moment: the second one tries to lock the
   *    newest execution of the session (NOWAIT) and answers "turn_running" when it fails.
   *    The lock covers the time between the first check and the start of the turn, and the
   *    turn itself. It does not cover a turn that another component starts without this
   *    package (the chat, a direct call of execute_agent).
   *  - "expiresAt" in pending_approvals (and in the result of execute_agent) has the
   *    time zone offset of the database host at the time of the call. The stored
   *    timestamps have no time zone.
   *  - An approval that nobody ran in time is answered with "expired" and pays for no
   *    turn. The row keeps its status "approved" until a later turn of the session reads
   *    it. The view shows it as expired (effective_status).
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
   *   {"resumed":false,"reason":"turn_running"}     a turn of the session is running, or
   *                                                 another resume holds the session
   *   {"resumed":false,"reason":"expired"}          the approval was not run in time (the
   *                                                 time of the decision, see decide); no turn
   *   {"resumed":false,"reason":"inside_run"}       the caller is inside an agent run; no turn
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
   * not_decided, already_resumed, expired, turn_running) and returns the reason when one
   * fails. Else it creates a one-off scheduler job UC_AI_RESUME_<id> that calls
   * run_resume_job and returns null. A job of that name that still exists answers
   * "turn_running". The job is created in an autonomous transaction: the
   * transaction of the caller is neither committed nor rolled back. It may be
   * called inside an agent run: the job is top-level.
   *
   * The note is an argument of the job. An argument holds at most 4000 bytes: a longer
   * p_note (bytes, not characters) raises c_err_invalid_config. A p_approval_ttl_minutes
   * outside 1 to uc_ai_tool_approval.c_max_ttl_minutes raises c_err_invalid_config too.
   *
   * @param p_start_job  false creates the job but does not enable it (tests): the caller
   *                     enables it with dbms_scheduler.enable or drops it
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
