create or replace package test_uc_ai_tool_approval_view as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Tool Approval View Tests)
  --%suitepath(uc_ai.agents)

  -- ==========================================================================
  -- The view uc_ai_v_tool_approvals. No model call. Every test inserts its own
  -- rows and the automatic rollback of utPLSQL removes them.
  -- ==========================================================================

  --%test(A pending or approved request past expires_at shows as expired)
  procedure test_view_effective_status_expired;

  --%test(tool_changed is Y for a changed tool and for a deleted tool)
  procedure test_view_tool_changed_flag;

  --%test(The view has no result column and shows result_status of a placeholder result)
  procedure test_view_hides_result_shows_status;

  --%test(The view joins agent, session and the resume execution)
  procedure test_view_joins_agent_and_session;

  --%test(A pending request without a session row still shows)
  procedure test_view_pending_without_session_row;

end test_uc_ai_tool_approval_view;
/
