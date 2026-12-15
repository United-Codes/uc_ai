create or replace package body test_uc_ai_tool_approval_view as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages

  gc_agent_code constant varchar2(50 char)  := 'TEST_APPRV_AGENT';
  gc_tool_code  constant varchar2(50 char)  := 'TEST_APPRV_TOOL';
  gc_session    constant varchar2(255 char) := 'TEST_APPRV_SESSION';
  gc_user       constant varchar2(255 char) := 'TEST_USER';
  gc_acting     constant varchar2(255 char) := 'ALICE';
  gc_approver   constant varchar2(30 char)  := 'uc_ai_chat';

  function make_agent return number
  as
    l_id number;
  begin
    insert into uc_ai_agents (code, version, status, description, agent_type, workflow_definition,
                              created_by, created_at, updated_by, updated_at)
    values (gc_agent_code, 7, 'draft', 'approval view fixture', 'workflow', '{}',
            gc_user, systimestamp, gc_user, systimestamp)
    returning id into l_id;
    return l_id;
  end make_agent;

  function make_exec(
    p_agent_id in number
  , p_session  in varchar2
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_agent_executions (agent_id, session_id, status, started_at, created_by, apex_app_id, apex_page_id)
    values (p_agent_id, p_session, 'running', systimestamp, gc_user, 100, 5)
    returning id into l_id;
    return l_id;
  end make_exec;

  procedure make_tool
  as
  begin
    insert into uc_ai_tools (code, description, function_call, approval_mode, code_mode_access, created_by, created_at, updated_by, updated_at)
    values (gc_tool_code, 'Pays an invoice', 'null;', 'always', 'direct', gc_user, systimestamp, gc_user, systimestamp);
  end make_tool;

  procedure make_session(p_agent_id in number)
  as
  begin
    insert into uc_ai_agent_sessions (session_id, root_agent_id, title, status)
    values (gc_session, p_agent_id, 'Pay the invoice', 'running');
  end make_session;

  -- One approval row. The expiry is relative to now, in minutes.
  function make_approval(
    p_exec_id         in number
  , p_status          in varchar2
  , p_expires_min     in number
  , p_tool_updated_at in timestamp default null
  , p_result          in clob      default null
  , p_resume_exec_id  in number    default null
  ) return number
  as
    l_id  number;
    l_now timestamp := cast(systimestamp as timestamp); -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp or a date takes no format model
  begin
    insert into uc_ai_tool_approvals (
      session_id, execution_id, tool_code, tool_updated_at, arguments, acting_user, approver,
      status, expires_at, result, resume_execution_id
    ) values (
      gc_session, p_exec_id, gc_tool_code, coalesce(p_tool_updated_at, l_now), '{"invoice":42}', gc_acting, gc_approver,
      p_status, l_now + numtodsinterval(p_expires_min, 'minute'), p_result, p_resume_exec_id
    )
    returning id into l_id;
    return l_id;
  end make_approval;

  function eff_status(p_id in number) return varchar2
  as
    l_status varchar2(30 char);
  begin
    select v.effective_status into l_status from uc_ai_v_tool_approvals v where v.approval_id = p_id;
    return l_status;
  end eff_status;

  function changed(p_id in number) return varchar2
  as
    l_flag varchar2(1 char);
  begin
    select v.tool_changed into l_flag from uc_ai_v_tool_approvals v where v.approval_id = p_id;
    return l_flag;
  end changed;


  procedure test_view_effective_status_expired
  as
    l_exec     number;
    l_pending  number;
    l_approved number;
    l_live     number;
    l_denied   number;
    l_executed number;
    l_stored   varchar2(20 char);
  begin
    l_exec := make_exec(make_agent, gc_session);
    make_tool;
    l_pending  := make_approval(l_exec, 'pending', -5);
    l_approved := make_approval(l_exec, 'approved', -5);
    l_live     := make_approval(l_exec, 'pending', 30);
    l_denied   := make_approval(l_exec, 'denied', -5);
    l_executed := make_approval(l_exec, 'executed', -5);

    ut.expect(eff_status(l_pending), 'pending past expiry').to_equal('expired');
    ut.expect(eff_status(l_approved), 'approved past expiry').to_equal('expired');
    ut.expect(eff_status(l_live), 'pending in time').to_equal('pending');
    ut.expect(eff_status(l_denied), 'denied stays').to_equal('denied');
    ut.expect(eff_status(l_executed), 'executed stays').to_equal('executed');

    -- the view does not change the stored status
    select a.status into l_stored from uc_ai_tool_approvals a where a.id = l_pending;
    ut.expect(l_stored, 'stored status').to_equal('pending');
  end test_view_effective_status_expired;


  procedure test_view_tool_changed_flag
  as
    l_exec    number;
    l_fresh   number;
    l_old     number;
    l_updated timestamp;
    l_gone    number;
    l_descr   varchar2(4000 char);
  begin
    l_exec := make_exec(make_agent, gc_session);
    make_tool;
    select t.updated_at into l_updated from uc_ai_tools t where t.code = gc_tool_code;

    l_fresh := make_approval(l_exec, 'pending', 30, l_updated);
    ut.expect(changed(l_fresh), 'frozen at the current tool version').to_equal('N');

    -- the tool was updated after the request: the stored tool_updated_at is older
    l_old := make_approval(l_exec, 'pending', 30, l_updated - numtodsinterval(1, 'second'));
    ut.expect(changed(l_old), 'tool updated after the request').to_equal('Y');

    -- the tool is deleted
    delete from uc_ai_tools where code = gc_tool_code;
    l_gone := make_approval(l_exec, 'pending', 30, l_updated);
    ut.expect(changed(l_gone), 'tool deleted').to_equal('Y');
    select v.tool_description into l_descr from uc_ai_v_tool_approvals v where v.approval_id = l_gone;
    ut.expect(l_descr, 'a deleted tool has no description').to_be_null();
  end test_view_tool_changed_flag;


  procedure test_view_hides_result_shows_status
  as
    l_exec    number;
    l_denied  number;
    l_done    number;
    l_cols    number;
    l_status  varchar2(30 char);
    l_status2 varchar2(30 char);
  begin
    l_exec := make_exec(make_agent, gc_session);
    make_tool;
    l_denied := make_approval(l_exec, 'denied', 30, null,
                              '{"status":"denied","message":"The user declined this call. It did not run."}');
    l_done   := make_approval(l_exec, 'executed', 30, null, '{"status":"secret","rows":[{"iban":"DE00"}]}');

    select count(*) into l_cols
      from user_tab_columns
     where table_name = 'UC_AI_V_TOOL_APPROVALS'
       and column_name in ('RESULT', 'TOOL_UPDATED_AT');
    ut.expect(l_cols, 'no result and no tool_updated_at column').to_equal(0);

    select v.result_status into l_status from uc_ai_v_tool_approvals v where v.approval_id = l_denied;
    ut.expect(l_status, 'placeholder status').to_equal('denied');

    -- the output of a tool that ran never reaches the view
    select v.result_status into l_status2 from uc_ai_v_tool_approvals v where v.approval_id = l_done;
    ut.expect(l_status2, 'result of an executed call').to_be_null();
  end test_view_hides_result_shows_status;


  procedure test_view_joins_agent_and_session
  as
    l_agent  number;
    l_exec   number;
    l_resume number;
    l_id     number;
    l_row    uc_ai_v_tool_approvals%rowtype;
  begin
    l_agent  := make_agent;
    make_session(l_agent);
    make_tool;
    l_exec   := make_exec(l_agent, gc_session);
    l_resume := make_exec(l_agent, gc_session);
    l_id     := make_approval(l_exec, 'executed', 30, null, null, l_resume);

    select * into l_row from uc_ai_v_tool_approvals v where v.approval_id = l_id;

    ut.expect(l_row.agent_code, 'agent_code').to_equal(gc_agent_code);
    ut.expect(l_row.agent_version, 'agent_version').to_equal(7);
    ut.expect(l_row.agent_id, 'agent_id').to_equal(l_agent);
    ut.expect(l_row.session_title, 'session_title').to_equal('Pay the invoice');
    ut.expect(l_row.session_id, 'session_id').to_equal(gc_session);
    ut.expect(l_row.execution_id, 'execution_id').to_equal(l_exec);
    ut.expect(l_row.resume_execution_id, 'resume_execution_id').to_equal(l_resume);
    ut.expect(l_row.resume_status, 'resume_status').to_equal('running');
    ut.expect(l_row.run_created_by, 'run_created_by').to_equal(gc_user);
    ut.expect(l_row.apex_app_id, 'apex_app_id').to_equal(100);
    ut.expect(l_row.apex_page_id, 'apex_page_id').to_equal(5);
    ut.expect(l_row.tool_code, 'tool_code').to_equal(gc_tool_code);
    ut.expect(l_row.tool_description, 'tool_description').to_equal('Pays an invoice');
    ut.expect(l_row.approval_mode, 'approval_mode').to_equal('always');
    ut.expect(l_row.approver, 'approver').to_equal(gc_approver);
    ut.expect(l_row.acting_user, 'acting_user').to_equal(gc_acting);
    ut.expect(sys.dbms_lob.substr(l_row.arguments, 100, 1), 'frozen arguments').to_equal('{"invoice":42}');
  end test_view_joins_agent_and_session;


  procedure test_view_pending_without_session_row
  as
    l_exec number;
    l_id   number;
    l_row  uc_ai_v_tool_approvals%rowtype;
  begin
    -- an execution of the session exists, the session header row does not
    l_exec := make_exec(make_agent, gc_session);
    make_tool;
    l_id   := make_approval(l_exec, 'pending', 30);

    select * into l_row from uc_ai_v_tool_approvals v where v.approval_id = l_id;

    ut.expect(l_row.effective_status, 'effective_status').to_equal('pending');
    ut.expect(l_row.session_id, 'session_id').to_equal(gc_session);
    ut.expect(l_row.session_title, 'no session row').to_be_null();
    ut.expect(l_row.resume_execution_id, 'no resume execution').to_be_null();
    ut.expect(l_row.resume_status, 'no resume status').to_be_null();
    ut.expect(l_row.age_minutes, 'age_minutes').to_be_between(0, 5);
  end test_view_pending_without_session_row;

end test_uc_ai_tool_approval_view;
/
