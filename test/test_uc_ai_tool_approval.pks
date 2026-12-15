create or replace package test_uc_ai_tool_approval as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Tool Approval Tests)
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- ==========================================================================
  -- Tool approval: the acting user and the approver of a run.
  --
  -- Every agent here is a PL/SQL-only workflow, so the suite runs without a
  -- model call. A workflow step calls probe, which copies the execution context
  -- and the provider settings record the step runs under into a package
  -- variable. The test reads that copy after the run.
  -- ==========================================================================

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_probe;

  --%aftereach
  procedure rollback_each;

  -- Fixture: called from workflow steps. Records what the step can see under
  -- the given label and returns the label.
  function probe(p_label in varchar2) return varchar2;

  -- Fixtures: the body of an approval test tool. ran counts the runs of a tool
  -- and returns a JSON result; ran_validator does the same for the validator of a
  -- client tool and returns null (a valid call).
  function ran(p_label in varchar2) return varchar2;
  function ran_validator(p_label in varchar2) return varchar2;
  -- Fixture: the body of a tool that fails with an error that holds a secret
  function boom(p_label in varchar2) return varchar2;
  -- Fixtures: a tool that writes a row (the write belongs to the transaction of the
  -- caller), tools that record the approver they see, a tool that returns an error
  -- result, one that returns a status of no success, and a validator that rejects
  function ran_write(p_label in varchar2) return varchar2;
  function spy(p_label in varchar2) return varchar2;
  function spy_boom(p_label in varchar2) return varchar2;
  function spy_validator(p_label in varchar2) return varchar2;
  function ran_error(p_label in varchar2) return varchar2;
  function ran_refused(p_label in varchar2) return varchar2;
  function reject_validator(p_label in varchar2) return varchar2;
  -- Fixture: called from a workflow step. Calls the test tool with the given suffix
  -- the way a model would, in the run of the step, and returns the status of the result.
  function freeze_in_run(p_suffix in varchar2) return varchar2;

  --%test(A top-level run without p_acting_user acts as the creator of the run)
  procedure test_acting_user_defaults_to_created_by;

  --%test(A top-level run takes the acting user and the approver from its parameters)
  procedure test_acting_user_from_param;

  --%test(A nested run inherits the acting user, never the approver, and ignores its own parameters)
  procedure test_nested_run_has_no_approver;

  --%test(The settings record carries the execution id, the acting user and the approver)
  procedure test_settings_carry_exec_id_and_approver;

  --%test(A run by agent id passes the acting user and the approver on)
  procedure test_by_id_passes_acting_user;

  --%test(The execution context holds no acting user or approver after a run)
  procedure test_context_cleared_after_run;

  -- ---- S2-3: policy, registration, gate --------------------------------------------

  --%test(A tool with the mode never runs and stores no request)
  procedure test_never_runs_directly;

  --%test(A tool with the mode always does not run: the call is frozen and the model gets the placeholder)
  procedure test_always_freezes_returns_placeholder;

  --%test(A run without an approver gets the refusal, no request and no error)
  procedure test_no_approver_refuses_no_raise;

  --%test(A condition that returns false lets the call run)
  procedure test_condition_false_runs;

  --%test(A condition that fails or returns null requires approval and is logged, never raised)
  procedure test_condition_error_requires_approval;

  --%test(A condition with another bind variable or a syntax error is rejected at registration)
  procedure test_condition_rejects_unknown_bind;

  --%test(A condition reads :ARGS, :USER and :CTX)
  procedure test_condition_binds_args_user;

  --%test(first_use_per_session needs approval until a call of the same user ran in the same session)
  procedure test_first_use_skips_after_executed;

  --%test(The same call while it waits reuses the approval id)
  procedure test_duplicate_call_reuses_id;

  --%test(A request that is expired is not reused)
  procedure test_expired_row_not_reused;

  --%test(A tool with an approval mode is registered with the code mode access direct)
  procedure test_approval_tool_forced_direct;

  --%test(A tool with an approval mode and the code mode access code is rejected)
  procedure test_approval_code_access_rejected;

  --%test(A code mode program cannot call a tool with an approval mode, and the catalog does not list it)
  procedure test_ptc_refuses_approval_tool;

  --%test(A merge without an approval mode keeps the stored mode and condition)
  procedure test_merge_keeps_approval_mode;

  --%test(The frozen arguments never hold the run context)
  procedure test_args_frozen_without_ctx;

  --%test(Only the three exact values are an approval mode; never with a condition raises)
  procedure test_approval_values_strict;

  --%test(set_tool_approval changes the policy of a tool and raises for an unknown tool)
  procedure test_set_tool_approval;

  --%test(A call without run settings gets the refusal and stores nothing)
  procedure test_call_outside_run_refuses;

  --%test(A call that cannot be stored is refused, never raised)
  procedure test_gate_fails_closed;

  --%test(A tool that was not offered gets the unavailable result, not the approval placeholder)
  procedure test_unoffered_tool_wins_over_gate;

  --%test(A client tool that needs approval returns the placeholder and the validator does not run)
  procedure test_client_tool_returns_placeholder;

  --%test(request stores the call with the data of the run)
  procedure test_request_direct;

  --%test(has_prior_use sees only executed rows of the same session, tool and user)
  procedure test_has_prior_use;

  -- ---- S2-4: decide and resume ------------------------------------------------------
  -- These tests COMMIT the request, the execution and the tools (decide and the
  -- claim of a call are autonomous transactions and cannot see anything else).
  -- rollback_each removes what they committed: only rows of the sessions and the
  -- tools of this suite.

  --%test(decide takes the first decision only)
  procedure test_decide_once;

  --%test(decide does not show or change the request of another user or session)
  procedure test_decide_other_user_not_found;

  --%test(decide refuses a request that is expired)
  procedure test_decide_expired;

  --%test(decide commits on its own: a rollback of the caller does not undo it)
  procedure test_decide_commits_independently;

  --%test(apply_decisions replaces the placeholder in place and the call ran)
  procedure test_apply_patches_approved_result_in_place;

  --%test(An approved call runs once, a second history gets the stored result)
  procedure test_apply_runs_call_once;

  --%test(A denied request gives the declined result and the tool does not run)
  procedure test_apply_denied_patches_declined;

  --%test(A pending request that is expired becomes expired and is patched)
  procedure test_apply_expires_pending;

  --%test(An approved request that is expired does not run)
  procedure test_apply_expired_approved_not_run;

  --%test(A request of another session or user is not available, the call does not run)
  procedure test_apply_ignores_other_session;

  --%test(A tool that changed after the request fails and does not run)
  procedure test_apply_tool_changed_fails;

  --%test(A client tool whose gate is closed in the resume turn fails, no error is raised)
  procedure test_apply_gate_closed_fails_no_raise;

  --%test(A placeholder without a request, or for another tool, is not available)
  procedure test_apply_unknown_id_not_available;

  --%test(A veto of the before_tool_call hook fails the call and does not raise)
  procedure test_apply_veto_marks_failed;

  --%test(A tool that raises an error fails the call, the model does not see the error text)
  procedure test_apply_tool_error_marks_failed;

  --%test(Placeholders are processed in order, a repeated id gets the same result)
  procedure test_apply_two_approvals_in_order;

  --%test(A placeholder that waits for a decision stays as it is)
  procedure test_apply_pending_untouched;

  --%test(A history without a placeholder, and a run without a session, are not changed)
  procedure test_apply_noop_without_placeholder;

  --%test(A request that is running is failed only when its run is over)
  procedure test_apply_running_stuck;

  --%test(An approval id opens the gate only for a row that this run claimed)
  procedure test_resume_bypass_needs_running_row;

  --%test(close_unresumed fails an approved or an unfinished request and nothing else)
  procedure test_close_unresumed_marks_failed;

  --%test(executed_calls lists the executed calls of an execution)
  procedure test_executed_calls_shape;

  --%test(A client tool approved and run in the resume turn returns queued and executed_calls shows it)
  procedure test_apply_client_tool_queued;

  -- ---- follow-up of the review ------------------------------------------------------

  --%test(A turn that is rolled back leaves the row running, the next apply fails it and the tool does not run again)
  procedure test_turn_rollback_not_executed;

  --%test(A turn that is committed keeps the row executed)
  procedure test_turn_commit_keeps_executed;

  --%test(close_unresumed and decide do not wait for the row that the open turn changed)
  procedure test_open_turn_row_is_not_waited_for;

  --%test(A tool body sees no approver, the acting user stays, the context is back after the body, also after an error)
  procedure test_tool_body_has_no_approver;

  --%test(A resume with other arguments gets the unavailable result, the order of keys and the run context do not matter)
  procedure test_resume_needs_same_arguments;

  --%test(An error result, a refused status and a rejection by a validator make the row failed, not executed)
  procedure test_failure_result_marks_failed;

  --%test(A run without the approver of the request does not run the call)
  procedure test_apply_needs_same_approver;

  --%test(An approval gets a fresh deadline for the claim, a denial keeps the old one)
  procedure test_decide_refreshes_deadline;

  --%test(generate_text applies the decision before the provider gets the history)
  procedure test_dispatch_hook_integration;

  --%test(generate_text without a session in the context does not apply decisions)
  procedure test_dispatch_hook_needs_session;


  --%test(pending_approvals lists only pending, unexpired requests of this user, session and approver, with the contract shape)
  procedure test_pending_approvals_only_owner_unexpired;

  --%test(pending_approvals no longer lists a request after the decision)
  procedure test_pending_approvals_leaves_decided_rows;


  --%test(the chat job runs the agent with the user of the user row and the approver of the chat)
  procedure test_chat_job_passes_user_and_approver;

  --%test(the chat job closes the approved request of a resume turn that nothing ran, and only that one)
  procedure test_chat_job_closes_unresumed_approval;

  --%test(a run that raised before it had an execution leaves a decided request decided and does not close a row that a running execution claimed)
  procedure test_chat_job_error_leaves_decided_request;

  --%test(close_unresumed needs an execution that exists and is over)
  procedure test_close_unresumed_needs_finished_execution;

  --%test(cancel_approval fails an approved request that nothing claimed and leaves every other status, and the call does not run later)
  procedure test_cancel_approval_fails_approved_only;

  --%test(a job that cannot claim its turn cancels the approved request of the resume turn)
  procedure test_chat_job_not_claimed_cancels_approval;

  --%test(cancel_turn_approval reads the approval of the user row of the turn)
  procedure test_cancel_turn_approval_by_user_row;

  --%test(the sweep of orphaned turns cancels the request of a resume turn that never ran)
  procedure test_orphaned_resume_turn_cancels_approval;


  --%test(a chat turn freezes the call, the approval starts a resume turn that runs it once and hands the real result to the model)
  procedure test_chat_resume_runs_approved_call_once;

  --%test(a denied call never runs and the model gets no placeholder)
  procedure test_chat_resume_denied_does_not_run;


  --%test(the decision flow of the chat never decides a request of another user or another approver)
  procedure test_resume_flow_ignores_foreign_requests;

  -- ---- WP1: approval time, approver label, result member, API helpers --------------

  --%test(The time of a run sets the expiry of its requests, the default stays 60 minutes)
  procedure test_ttl_from_run_param;

  --%test(A time outside 1 to 43200 is rejected by execute_agent and by request)
  procedure test_ttl_bounds_rejected;

  --%test(A nested run never inherits the approval time)
  procedure test_ttl_not_inherited_by_nested;

  --%test(An approver label must be well formed, and the prefix uc_ai_ is reserved)
  procedure test_approver_label_validated;

  --%test(The result of a run lists the requests that wait)
  procedure test_result_lists_pending_approvals;

  --%test(The result has no member pending_approvals when nothing waits)
  procedure test_result_no_member_without_requests;

  --%test(decide_for_approver decides a request of the approver and refreshes the deadline of an approval)
  procedure test_decide_for_approver_matches_channel;

  --%test(decide_for_approver does not find a request of another approver)
  procedure test_decide_for_approver_other_channel_not_found;

  --%test(The text of the resume message is fixed)
  procedure test_resume_message_text_unchanged;

  --%test(apply_decisions marks a denied or expired request with the execution of the run, once)
  procedure test_apply_marks_denied_expired_with_run;

  --%test(The request of a call is not reused by a run of another approver)
  procedure test_request_not_reused_across_approvers;

  --%test(pending_for_execution lists the requests of the session, approver and user)
  procedure test_pending_for_execution_by_session;

end test_uc_ai_tool_approval;
/
