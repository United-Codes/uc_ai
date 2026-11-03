create or replace package test_uc_ai_tool_approval_api as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Tool Approval API Tests)
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- ==========================================================================
  -- uc_ai_tool_approval_api: decide and resume the requests of a channel that is
  -- not the chat. No model is called: a profile agent runs against the mocked
  -- wire of the provider (uc_ai_test_http_mock). Turn 1 asks for the tool and the
  -- gate freezes the call. The tests decide and resume.
  --
  -- resume COMMITS, so the fixture rows are committed. Every test deletes what it
  -- made, by the session ids of this suite (see purge).
  -- ==========================================================================

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_state;

  --%aftereach
  procedure cleanup_each;

  -- Fixture: the body of the approval tool. Counts the run and records the run context.
  function run_tool(p_label in varchar2) return varchar2;

  --%test(decide needs decided_by)
  procedure test_decide_requires_decided_by;

  --%test(decide raises for a reserved or malformed approver)
  procedure test_decide_reserved_approver_raises;

  --%test(A request of the chat is not found, by decide and by resume)
  procedure test_decide_chat_row_not_found;

  --%test(A request of another channel is not found)
  procedure test_decide_other_channel_not_found;

  --%test(decide stores the decision once)
  procedure test_decide_stores_decision;

  --%test(resume runs the approved call once and commits)
  procedure test_resume_runs_call_once;

  --%test(A second resume answers already_resumed)
  procedure test_resume_twice_already_resumed;

  --%test(resume of a request that waits answers not_decided)
  procedure test_resume_pending_not_decided;

  --%test(resume of a denied request patches the history and marks the row)
  procedure test_resume_denied_patches_and_marks;

  --%test(resume answers turn_running while a turn of the session runs)
  procedure test_resume_turn_running;

  --%test(The call runs with the run context of the freezing execution)
  procedure test_resume_uses_frozen_run_context;

  --%test(A failed run closes the request, rolls back and raises)
  procedure test_resume_failed_run_closes_request;

  --%test(The note goes into the follow-up message)
  procedure test_resume_note_in_follow_up;

  --%test(decide_and_resume of a denial)
  procedure test_decide_and_resume_denied;

  --%test(submit_resume makes the checks of resume before it creates a job)
  procedure test_submit_checks_before_job;

  --%test(run_resume_job never raises)
  procedure test_run_resume_job_never_raises;

  --%test(The body of the job resumes a decided request)
  procedure test_job_resumes_decided_row;

  --%test(resume, decide_and_resume refuse inside an agent run)
  procedure test_resume_inside_run_refused;

  --%test(A note reaches the job as an argument, whatever characters it holds)
  procedure test_submit_note_is_job_argument;

  --%test(submit_resume checks the time of new requests before it creates a job)
  procedure test_submit_validates_ttl;

  --%test(A turn that reuses a request that waits reports it, an other approver does not reuse it)
  procedure test_turn_reports_reused_request;

  --%test(A denied request that another turn patched is not resumed again)
  procedure test_resume_after_other_turn_settled;

  --%test(An approved request that is too old answers expired and pays for no turn)
  procedure test_resume_approved_past_deadline;

  --%test(A resume answers turn_running when another resume holds the session)
  procedure test_resume_concurrent_turn_running;

  --%test(The resume job runs with the APEX application of the freezing run)
  procedure test_job_attaches_apex_session;

end test_uc_ai_tool_approval_api;
/
