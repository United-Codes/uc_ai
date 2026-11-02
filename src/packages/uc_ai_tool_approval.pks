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

end uc_ai_tool_approval;
/
