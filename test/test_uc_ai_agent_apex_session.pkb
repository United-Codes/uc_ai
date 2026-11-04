create or replace package body test_uc_ai_agent_apex_session as
  -- @dblinter ignore(g-5010): allow logger in test packages

  procedure choice_is_lowest_and_stable
  as
    l_min number;
    l_first number;
  begin
    select min(application_id) into l_min
      from apex_applications where workspace_display_name != 'INTERNAL';
    ut.expect(l_min).to_be_not_null();

    l_first := uc_ai_agent_exec_api.choose_apex_session_app;
    ut.expect(l_first).to_equal(l_min);
    ut.expect(uc_ai_agent_exec_api.choose_apex_session_app).to_equal(l_first);
    ut.expect(uc_ai_agent_exec_api.choose_apex_session_app).to_equal(l_first);
  end choice_is_lowest_and_stable;


  procedure prefers_current_workspace
  as
    l_ws       apex_applications.workspace_display_name%type;
    l_ws_id    number;
    l_expected number;
    l_chosen   number;
  begin
    -- take the workspace of the highest app id, so a preference is distinguishable
    select workspace_display_name, workspace_id
      into l_ws, l_ws_id
      from apex_applications
     where workspace_display_name != 'INTERNAL'
     order by application_id desc
     fetch first 1 row only;

    apex_util.set_security_group_id(apex_util.find_security_group_id(p_workspace => l_ws));

    select min(application_id) into l_expected
      from apex_applications
     where workspace_id = l_ws_id;

    l_chosen := uc_ai_agent_exec_api.choose_apex_session_app;
    ut.expect(l_chosen).to_equal(l_expected);
    ut.expect(uc_ai_agent_exec_api.choose_apex_session_app).to_equal(l_chosen);
  end prefers_current_workspace;


  procedure explicit_app_id
  as
    l_max number;
  begin
    select max(application_id) into l_max
      from apex_applications where workspace_display_name != 'INTERNAL';
    ut.expect(uc_ai_agent_exec_api.choose_apex_session_app(p_app_id => l_max)).to_equal(l_max);
  end explicit_app_id;


  procedure unknown_app_id_raises
  as
    l_app_id number;
  begin
    l_app_id := uc_ai_agent_exec_api.choose_apex_session_app(p_app_id => -1);
    ut.expect(l_app_id).to_be_null();
  end unknown_app_id_raises;

end test_uc_ai_agent_apex_session;
/
