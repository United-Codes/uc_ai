create or replace package body test_uc_ai_tool_approval as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages
  -- @dblinter ignore(g-7210): one suite for the whole tool approval feature; the helpers (freeze, history, run_settings) are shared by every section
  -- @dblinter ignore(g-7230): the probe keeps what a workflow step saw in a package variable, since a step cannot return a record

  gc_plain_code  constant varchar2(50 char) := 'TEST_APPR_PLAIN';
  gc_parent_code constant varchar2(50 char) := 'TEST_APPR_PARENT';
  gc_child_code  constant varchar2(50 char) := 'TEST_APPR_CHILD';
  gc_direct_code constant varchar2(50 char) := 'TEST_APPR_CHILD_DIRECT';
  gc_tool_child  constant varchar2(50 char) := 'TEST_APPR_CHILD_TOOL';
  gc_tool_tag    constant varchar2(50 char) := 'test_appr';

  -- S2-3 fixtures
  gc_tool_prefix   constant varchar2(50 char)  := 'TEST_APPR_TOOL_';
  gc_fixture_agent constant varchar2(50 char)  := 'TEST_APPR_FIXTURE';
  gc_session       constant varchar2(255 char) := 'TEST_APPR_SESSION';
  gc_other_session constant varchar2(255 char) := 'TEST_APPR_OTHER_SESSION';
  gc_write_session constant varchar2(255 char) := 'TEST_APPR_WRITE_SESSION';
  gc_test_user     constant varchar2(255 char) := 'TEST_USER';
  gc_user          constant varchar2(255 char) := 'ALICE';
  gc_approver      constant varchar2(30 char)  := 'uc_ai_chat';
  gc_empty_schema  constant varchar2(200 char) := '{"type": "object", "properties": {}, "required": []}';

  -- S2-5: the agent, the profile and the credential name of the chat tests
  gc_e2e_agent   constant varchar2(50 char) := 'TEST_APPR_E2E_AGENT';
  gc_e2e_profile constant varchar2(50 char) := 'TEST_APPR_E2E_PROFILE';
  gc_e2e_cred    constant varchar2(50 char) := 'APPR_TEST_CREDENTIAL';

  -- WP1: a workflow agent that freezes two test tools in its own run
  gc_freeze_code constant varchar2(50 char) := 'TEST_APPR_FREEZE';
  gc_wp1_session constant varchar2(255 char) := 'TEST_APPR_WP1_SESSION';

  -- What one probe call saw
  type t_seen is record (
    ctx_agent_code   varchar2(255 char)
  , ctx_exec_id      number
  , ctx_acting_user  varchar2(255 char)
  , ctx_approver     varchar2(30 char)
  , ctx_ttl          pls_integer
  , set_ttl          pls_integer
  , set_exec_id      number
  , set_acting_user  varchar2(255 char)
  , set_approver     varchar2(30 char)
  , cfg_exec_id      number
  , cfg_acting_user  varchar2(255 char)
  , cfg_approver     varchar2(30 char)
  );
  type t_seen_tab is table of t_seen index by varchar2(100 char);

  -- @dblinter ignore(g-9105): package-level test state keeps the g_ prefix like every other package variable; the l_..._map pattern is for locals
  g_seen t_seen_tab;

  -- Runs of the test tools (see ran, ran_validator) and the execution row the
  -- approval tests hang their requests on
  -- @dblinter ignore(g-9105): package-level test state keeps the g_ prefix like every other package variable
  g_runs    pls_integer := 0;
  -- @dblinter ignore(g-9105): same reason
  g_exec_id number;

  -- What the spy tools saw (see record_spy)
  -- @dblinter ignore(g-9105): package-level test state keeps the g_ prefix like every other package variable
  g_spy_calls        pls_integer := 0;
  -- @dblinter ignore(g-9105): same reason
  g_spy_approver     varchar2(30 char);
  -- @dblinter ignore(g-9105): same reason
  g_spy_set_approver varchar2(30 char);
  -- @dblinter ignore(g-9105): same reason
  g_spy_user         varchar2(255 char);


  function make_exec(p_session in varchar2) return number
  as
    l_agent_id number;
    l_exec_id  number;
  begin
    begin
      select a.id into l_agent_id from uc_ai_agents a where a.code = gc_fixture_agent;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row means the fixture agent is created below
        insert into uc_ai_agents (code, version, status, description, agent_type, workflow_definition,
                                  created_by, created_at, updated_by, updated_at)
        values (gc_fixture_agent, 1, 'draft', 'tool approval fixture', 'workflow', '{}',
                gc_test_user, systimestamp, gc_test_user, systimestamp)
        returning id into l_agent_id;
    end;
    insert into uc_ai_agent_executions (agent_id, session_id, status, started_at)
    values (l_agent_id, p_session, 'running', systimestamp)
    returning id into l_exec_id;
    return l_exec_id;
  end make_exec;


  procedure end_exec(p_exec_id in number)
  as
  begin
    update uc_ai_agent_executions set status = 'failed', completed_at = systimestamp where id = p_exec_id;
    commit;
  end end_exec;

  -- The same in its own transaction: it keeps the changes of the open transaction of the test
  procedure end_exec_apart(p_exec_id in number)
  as
    -- @dblinter ignore(G-3330): the test needs an execution that is over while its own transaction stays open
    pragma autonomous_transaction;
  begin
    update uc_ai_agent_executions set status = 'failed', completed_at = systimestamp where id = p_exec_id;
    commit;
  end end_exec_apart;


  function ran(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    return '{"ran":"' || p_label || '"}';
  end ran;


  function ran_validator(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    return null; -- a valid call
  end ran_validator;


  function boom(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    raise_application_error(-20123, 'secret detail of ' || p_label);
  end boom;


  function ran_write(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, created_by)
    values (gc_write_session, 'user', p_label, 'done', gc_test_user);
    return '{"ran":"' || p_label || '"}';
  end ran_write;


  procedure record_spy
  as
    l_ctx uc_ai.t_exec_context := uc_ai.get_exec_context;
    l_set uc_ai_settings.t_settings := uc_ai_settings.build_from_globals;
  begin
    g_runs              := g_runs + 1;
    g_spy_calls         := g_spy_calls + 1;
    g_spy_approver      := l_ctx.approver;
    g_spy_set_approver  := l_set.ctx_approver;
    g_spy_user          := l_ctx.acting_user;
  end record_spy;

  function spy(p_label in varchar2) return varchar2
  as
  begin
    record_spy;
    return '{"ran":"' || p_label || '"}';
  end spy;

  function spy_boom(p_label in varchar2) return varchar2
  as
  begin
    record_spy;
    raise_application_error(-20124, 'spy failure of ' || p_label);
  end spy_boom;

  function spy_validator(p_label in varchar2) return varchar2
  as
  begin
    record_spy;
    return null; -- a valid call
  end spy_validator;

  function ran_error(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    return '{"error":"nothing found for ' || p_label || '"}';
  end ran_error;

  function ran_refused(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    return '{"status":"refused"}';
  end ran_refused;

  function reject_validator(p_label in varchar2) return varchar2
  as
  begin
    g_runs := g_runs + 1;
    return 'The call is not valid.'; -- a reason: the validator rejects the call
  end reject_validator;


  function probe(p_label in varchar2) return varchar2
  as
    l_ctx uc_ai.t_exec_context := uc_ai.get_exec_context;
    l_set uc_ai_settings.t_settings := uc_ai_settings.build_from_globals;
    l_cfg uc_ai_settings.t_settings := uc_ai_settings.build_from_config(
                                         p_config   => null
                                       , p_provider => uc_ai.c_provider_openai
                                       );
    l_row t_seen;
  begin
    l_row.ctx_agent_code  := l_ctx.agent_code;
    l_row.ctx_exec_id     := l_ctx.exec_id;
    l_row.ctx_acting_user := l_ctx.acting_user;
    l_row.ctx_approver    := l_ctx.approver;
    l_row.ctx_ttl         := l_ctx.approval_ttl_minutes;
    l_row.set_ttl         := l_set.ctx_approval_ttl_minutes;
    l_row.set_exec_id     := l_set.ctx_exec_id;
    l_row.set_acting_user := l_set.ctx_acting_user;
    l_row.set_approver    := l_set.ctx_approver;
    l_row.cfg_exec_id     := l_cfg.ctx_exec_id;
    l_row.cfg_acting_user := l_cfg.ctx_acting_user;
    l_row.cfg_approver    := l_cfg.ctx_approver;
    g_seen(p_label) := l_row;
    return p_label;
  end probe;


  procedure reset_probe
  as
  begin
    g_seen.delete;
    g_spy_calls        := 0;
    g_spy_approver     := null;
    g_spy_set_approver := null;
    g_spy_user         := null;
    g_runs    := 0;
    g_exec_id := make_exec(gc_session);
  end reset_probe;


  procedure delete_tool(p_code in varchar2)
  as
    l_id uc_ai_tools.id%type;
  begin
    select id into l_id from uc_ai_tools where code = p_code;

    delete from uc_ai_tool_tags where tool_id = l_id;
    delete from uc_ai_tool_parameters where tool_id = l_id;
    delete from uc_ai_tools where id = l_id;
    commit;
  exception
    when no_data_found then
      null;
  end delete_tool;


  -- The tools of the approval tests. Their parameters and tags go with them: both
  -- tables reference uc_ai_tools with on delete cascade, and nothing else does. The
  -- underscores of the prefix are escaped: they are no wildcards here.
  procedure delete_approval_tools
  as
  begin
    delete from uc_ai_tools where code like replace(gc_tool_prefix, '_', '\_') || '%' escape '\';
    commit;
  end delete_approval_tools;

  -- The agents of this suite, by their exact codes (a pattern of the helper has no escape)
  procedure delete_fixture_agents
  as
  begin
    uc_ai_test_agent_utils.delete_agents_cascade(gc_plain_code);
    uc_ai_test_agent_utils.delete_agents_cascade(gc_parent_code);
    uc_ai_test_agent_utils.delete_agents_cascade(gc_child_code);
    uc_ai_test_agent_utils.delete_agents_cascade(gc_direct_code);
    uc_ai_test_agent_utils.delete_agents_cascade(gc_freeze_code);
    uc_ai_test_agent_utils.delete_agents_cascade(gc_fixture_agent);
  end delete_fixture_agents;


  procedure delete_e2e_fixtures
  as
  begin
    uc_ai_test_agent_utils.delete_agents_cascade(gc_e2e_agent);
    delete from uc_ai_prompt_profiles where code = gc_e2e_profile;
    commit;
    -- the run of a profile agent sets the globals of the model configuration (tool
    -- tags, the provider); the next suite must not see them
    uc_ai.reset_globals;
  end delete_e2e_fixtures;

  procedure create_workflow(
    p_code in varchar2
  , p_def  in clob
  )
  as
    l_id number;
  begin
    l_id := uc_ai_agents_api.create_agent(
      p_code                => p_code
    , p_description         => 'Tool approval test agent ' || p_code
    , p_agent_type          => uc_ai_agents_api.c_type_workflow
    , p_workflow_definition => p_def
    , p_status              => uc_ai_agents_api.c_status_active
    );
    commit; -- agents must be committed before execution (autonomous telemetry)
    ut.expect(l_id).to_be_not_null();
  end create_workflow;


  procedure setup
  as
    l_id number;
  begin
    uc_ai.g_enable_tools := false;
    uc_ai.g_enable_reasoning := false;

    -- executions commit autonomously and survive rollback, so purge by pattern
    delete_tool(gc_tool_child);
    delete_approval_tools;
    delete_fixture_agents;
    commit;

    -- Child: only records what it sees
    create_workflow(gc_child_code, q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.probe('child');",
          "output_key": "seen"
        }
      ]
    }#');

    -- Second child, started by a direct execute_agent call
    create_workflow(gc_direct_code, q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.probe('child_direct');",
          "output_key": "seen"
        }
      ]
    }#');

    -- Plain agent: one probe
    create_workflow(gc_plain_code, q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.probe('plain');",
          "output_key": "seen"
        }
      ]
    }#');

    -- The child as a tool, the way a delegating tool reaches another agent
    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code     => gc_tool_child
    , p_description   => 'Runs the approval test child agent'
    , p_function_call => 'return uc_ai_agents_api.run_agent_as_tool(''' || gc_child_code || ''', :parameters);'
    , p_json_schema   => json_object_t('{"type": "object", "properties": {}}')
    , p_tags          => apex_t_varchar2(gc_tool_tag)
    );
    commit;
    ut.expect(l_id).to_be_not_null();

    -- Freezes two test tools (see freeze_in_run)
    create_workflow(gc_freeze_code, q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.freeze_in_run('WP1_A');",
          "output_key": "a"
        },
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.freeze_in_run('WP1_B');",
          "output_key": "b"
        }
      ]
    }#');

    -- Parent: probes, starts the child twice (once with the parameters a caller
    -- could use to impersonate somebody, once as a tool), and probes again to
    -- show the caller's context came back
    create_workflow(gc_parent_code, q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "return test_uc_ai_tool_approval.probe('parent');",
          "output_key": "p1"
        },
        {
          "step_type": "plsql",
          "plsql_function_call": "declare l_r json_object_t; begin l_r := uc_ai_agents_api.execute_agent(p_agent_code => 'TEST_APPR_CHILD_DIRECT', p_acting_user => 'mallory', p_approver => 'evil'); return test_uc_ai_tool_approval.probe('after_direct_child'); end;",
          "output_key": "p2"
        },
        {
          "step_type": "plsql",
          "plsql_function_call": "declare l_r clob; begin l_r := uc_ai_tools_api.execute_tool('TEST_APPR_CHILD_TOOL', json_object_t('{}')); return test_uc_ai_tool_approval.probe('after_tool_child'); end;",
          "output_key": "p3"
        }
      ]
    }#');
  end setup;


  procedure teardown
  as
  begin
    rollback;
    delete_tool(gc_tool_child);
    delete_approval_tools;
    delete_fixture_agents;
    delete from uc_ai_tool_approvals where session_id like 'TEST\_APPR%' escape '\';
    commit;
    delete_e2e_fixtures;
  end teardown;


  function created_by_of(p_exec_id in number) return varchar2
  as
    l_created_by uc_ai_agent_executions.created_by%type;
  begin
    select created_by into l_created_by from uc_ai_agent_executions where id = p_exec_id;
    return l_created_by;
  end created_by_of;


  procedure test_acting_user_defaults_to_created_by
  as
    l_result json_object_t;
    l_by     varchar2(255 char);
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code => gc_plain_code
    );
    l_by := created_by_of(l_result.get_number('execution_id'));

    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);
    ut.expect(l_by).to_be_not_null();
    ut.expect(g_seen.exists('plain')).to_be_true();
    ut.expect(g_seen('plain').ctx_acting_user).to_equal(l_by);
    ut.expect(g_seen('plain').ctx_approver).to_be_null();
  end test_acting_user_defaults_to_created_by;


  procedure test_acting_user_from_param
  as
    l_result json_object_t;
    l_by     varchar2(255 char);
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_plain_code
    , p_acting_user => 'ALICE'
    , p_approver    => 'uc_ai_chat'
    );
    l_by := created_by_of(l_result.get_number('execution_id'));

    ut.expect(g_seen('plain').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('plain').ctx_approver).to_equal('uc_ai_chat');
    -- the audit column keeps the real caller; only the acting principal changes
    ut.expect(l_by).to_be_not_null();
    ut.expect(l_by).not_to_equal('ALICE');
  end test_acting_user_from_param;


  procedure test_nested_run_has_no_approver
  as
    l_result json_object_t;
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_parent_code
    , p_acting_user => 'ALICE'
    , p_approver    => 'uc_ai_chat'
    );
    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);

    -- the parent holds both
    ut.expect(g_seen('parent').ctx_agent_code).to_equal(gc_parent_code);
    ut.expect(g_seen('parent').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('parent').ctx_approver).to_equal('uc_ai_chat');

    -- a child started by execute_agent that asks for its own user and approver
    -- gets neither: it inherits the user and has no approver
    ut.expect(g_seen('child_direct').ctx_agent_code).to_equal(gc_direct_code);
    ut.expect(g_seen('child_direct').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('child_direct').ctx_approver).to_be_null();
    ut.expect(g_seen('after_direct_child').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('after_direct_child').ctx_approver).to_equal('uc_ai_chat');

    -- a child started as a tool inherits the user, not the approver
    ut.expect(g_seen('child').ctx_agent_code).to_equal(gc_child_code);
    ut.expect(g_seen('child').ctx_exec_id).not_to_equal(g_seen('parent').ctx_exec_id);
    ut.expect(g_seen('child').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('child').ctx_approver).to_be_null();
    ut.expect(g_seen('child').set_acting_user).to_equal('ALICE');
    ut.expect(g_seen('child').set_approver).to_be_null();
    ut.expect(g_seen('child').cfg_acting_user).to_equal('ALICE');
    ut.expect(g_seen('child').cfg_approver).to_be_null();

    -- the caller's context is back after the tool run, approver included
    ut.expect(g_seen('after_tool_child').ctx_agent_code).to_equal(gc_parent_code);
    ut.expect(g_seen('after_tool_child').ctx_acting_user).to_equal('ALICE');
    ut.expect(g_seen('after_tool_child').ctx_approver).to_equal('uc_ai_chat');
  end test_nested_run_has_no_approver;


  procedure test_settings_carry_exec_id_and_approver
  as
    l_result  json_object_t;
    l_exec_id number;
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_plain_code
    , p_acting_user => 'BOB'
    , p_approver    => 'uc_ai_chat'
    );
    l_exec_id := l_result.get_number('execution_id');

    ut.expect(l_exec_id).to_be_not_null();
    -- build_from_globals
    ut.expect(g_seen('plain').set_exec_id).to_equal(l_exec_id);
    ut.expect(g_seen('plain').set_acting_user).to_equal('BOB');
    ut.expect(g_seen('plain').set_approver).to_equal('uc_ai_chat');
    -- build_from_config
    ut.expect(g_seen('plain').cfg_exec_id).to_equal(l_exec_id);
    ut.expect(g_seen('plain').cfg_acting_user).to_equal('BOB');
    ut.expect(g_seen('plain').cfg_approver).to_equal('uc_ai_chat');
    -- the execution context itself
    ut.expect(g_seen('plain').ctx_exec_id).to_equal(l_exec_id);
  end test_settings_carry_exec_id_and_approver;


  procedure test_by_id_passes_acting_user
  as
    l_id     uc_ai_agents.id%type;
    l_result json_object_t;
  begin
    select id
      into l_id
      from uc_ai_agents
     where code = gc_plain_code
       and status = uc_ai_agents_api.c_status_active;

    l_result := uc_ai_agents_api.execute_agent(
      p_agent_id    => l_id
    , p_acting_user => 'CAROL'
    , p_approver    => 'uc_ai_chat'
    );

    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);
    ut.expect(g_seen('plain').ctx_acting_user).to_equal('CAROL');
    ut.expect(g_seen('plain').ctx_approver).to_equal('uc_ai_chat');
  end test_by_id_passes_acting_user;


  procedure test_context_cleared_after_run
  as
    l_result json_object_t;
    l_ctx    uc_ai.t_exec_context;
    l_set    uc_ai_settings.t_settings;
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_plain_code
    , p_acting_user => 'ALICE'
    , p_approver    => 'uc_ai_chat'
    );
    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);

    l_ctx := uc_ai.get_exec_context;
    ut.expect(l_ctx.acting_user).to_be_null();
    ut.expect(l_ctx.approver).to_be_null();
    ut.expect(l_ctx.exec_id).to_be_null();

    l_set := uc_ai_settings.build_from_globals;
    ut.expect(l_set.ctx_exec_id).to_be_null();
    ut.expect(l_set.ctx_acting_user).to_be_null();
    ut.expect(l_set.ctx_approver).to_be_null();
  end test_context_cleared_after_run;

  -- ==========================================================================
  -- S2-3: policy, registration, gate
  --
  -- The tests call execute_agent_tool with a settings record that carries the
  -- session, the execution, the acting user and the approver of a run, the way
  -- the chat job would. The tools count their runs in g_runs, so a test can tell
  -- a call that did not run from one that did. Every test rolls back.
  -- ==========================================================================

  function status_of(p_result in clob) return varchar2
  as
  begin
    return json_value(p_result, '$.status');
  end status_of;

  function is_unavailable(p_result in clob) return boolean
  as
  begin
    return json_value(p_result, '$.error') like 'The tool % is not available anymore. Do not call it again.'
           and json_value(p_result, '$.status') is null;
  end is_unavailable;

  -- The S2-4 tests commit their requests, executions and tools (decide and the claim
  -- of a call are autonomous). This removes them. Only what this suite owns is
  -- touched: the sessions and tools with the prefix of this suite, and the
  -- executions of the fixture agent. The requests go with their executions
  -- (on delete cascade), the chat rows of the client tool tests with the session.
  procedure purge_committed
  as
  begin
    delete from uc_ai_chat_messages where session_id like 'TEST\_APPR%' escape '\';
    delete from uc_ai_tool_approvals where session_id like 'TEST\_APPR%' escape '\';
    delete from uc_ai_agent_executions e
     where e.session_id like 'TEST\_APPR%' escape '\'
       and e.agent_id in (select a.id from uc_ai_agents a where a.code = gc_fixture_agent);
    delete_approval_tools;
  end purge_committed;

  procedure rollback_each
  as
  begin
    rollback;
    uc_ai.clear_exec_context;
    uc_ai_agents_api.set_execution_hook(null);
    test_uc_ai_hook_stub.reset;
    uc_ai_http.set_transport(null);
    uc_ai_test_http_mock.reset;
    purge_committed;
  end rollback_each;

  -- Registers (or merges) a test tool. A null mode keeps the stored mode and
  -- condition of an existing tool, 'never' for a new one.
  function register_tool(
    p_suffix           in varchar2
  , p_mode             in varchar2 default null
  , p_condition        in clob     default null
  , p_access           in varchar2 default null
  , p_server_condition in clob     default null
  , p_active           in number   default 1
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code            => gc_tool_prefix || p_suffix
    , p_description          => 'Tool approval test tool'
    , p_function_call        => 'return test_uc_ai_tool_approval.ran(''' || p_suffix || ''');'
    , p_json_schema          => json_object_t.parse(gc_empty_schema)
    , p_active               => p_active
    , p_created_by           => gc_test_user
    , p_tags                 => apex_t_varchar2(gc_tool_tag)
    , p_code_mode_access     => p_access
    , p_server_condition     => p_server_condition
    , p_approval_mode        => p_mode
    , p_approval_condition   => p_condition
    );
  end register_tool;

  -- The settings of a run: tools on, the tag of the test tools, and the context
  -- fields that identify the run. A parameter that is passed as null stays null.
  function run_settings(
    p_user        in varchar2 default gc_user
  , p_approver    in varchar2 default gc_approver
  , p_session     in varchar2 default gc_session
  , p_exec_id     in number   default null
  , p_run_context in clob     default null
  ) return uc_ai_settings.t_settings
  as
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings                 := uc_ai_settings.build_from_globals;
    l_settings.initialized     := true;
    l_settings.enable_tools    := true;
    l_settings.tool_tags       := apex_t_varchar2(gc_tool_tag);
    l_settings.ctx_session_id  := p_session;
    l_settings.ctx_exec_id     := coalesce(p_exec_id, g_exec_id);
    l_settings.ctx_acting_user := p_user;
    l_settings.ctx_approver    := p_approver;
    l_settings.ctx_run_context := p_run_context;
    return l_settings;
  end run_settings;

  function call_tool(
    p_suffix   in varchar2
  , p_args     in clob
  , p_settings in uc_ai_settings.t_settings
  ) return clob
  as
  begin
    return uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_tool_prefix || p_suffix
    , p_arguments => json_object_t.parse(p_args)
    , p_settings  => p_settings
    );
  end call_tool;

  -- The call of the usual user in the usual session
  function call_alice(
    p_suffix in varchar2
  , p_args   in clob default '{}'
  ) return clob
  as
  begin
    return call_tool(p_suffix, p_args, run_settings);
  end call_alice;

  function approval_rows(p_suffix in varchar2) return pls_integer
  as
    l_cnt pls_integer;
  begin
    select count(*) into l_cnt from uc_ai_tool_approvals where tool_code = gc_tool_prefix || p_suffix;
    return l_cnt;
  end approval_rows;

  procedure insert_approval(
    p_suffix  in varchar2
  , p_status  in varchar2
  , p_session in varchar2 default gc_session
  , p_user    in varchar2 default gc_user
  , p_args    in clob     default '{}'
  )
  as
  begin
    insert into uc_ai_tool_approvals (
      session_id, execution_id, tool_code, tool_updated_at, arguments, acting_user, approver, status, expires_at
    ) values (
      p_session, g_exec_id, gc_tool_prefix || p_suffix, systimestamp, p_args, p_user, gc_approver, p_status
    , systimestamp + numtodsinterval(60, 'minute')
    );
  end insert_approval;

  -- 'mode/condition' of a tool; '-' for no condition
  function policy_of(p_suffix in varchar2) return varchar2
  as
    l_policy varchar2(4000 char);
  begin
    select approval_mode || '/' || coalesce(sys.dbms_lob.substr(approval_condition, 200, 1), '-')
      into l_policy
      from uc_ai_tools
     where code = gc_tool_prefix || p_suffix;
    return l_policy;
  exception
    when no_data_found then -- @dblinter ignore(G-5040): no tool is the answer
      return null;
  end policy_of;

  function access_of(p_suffix in varchar2) return varchar2
  as
    l_access uc_ai_tools.code_mode_access%type;
  begin
    select code_mode_access into l_access from uc_ai_tools where code = gc_tool_prefix || p_suffix;
    return l_access;
  exception
    when no_data_found then -- @dblinter ignore(G-5040): no tool is the answer
      return null;
  end access_of;

  function tool_rows(p_suffix in varchar2) return pls_integer
  as
    l_cnt pls_integer;
  begin
    select count(*) into l_cnt from uc_ai_tools where code = gc_tool_prefix || p_suffix;
    return l_cnt;
  end tool_rows;

  -- 0 when the registration worked, else the sqlcode it raised
  function register_code(
    p_suffix    in varchar2
  , p_mode      in varchar2
  , p_condition in clob     default null
  , p_access    in varchar2 default null
  ) return pls_integer
  as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_tool(p_suffix, p_mode, p_condition, p_access);
    return 0;
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return sqlcode;
  end register_code;

  function create_code(
    p_suffix    in varchar2
  , p_mode      in varchar2
  , p_condition in clob     default null
  , p_access    in varchar2 default 'both'
  ) return pls_integer
  as
    l_id uc_ai_tools.id%type;
  begin
    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code          => gc_tool_prefix || p_suffix
    , p_description        => 'Tool approval test tool'
    , p_function_call      => 'return test_uc_ai_tool_approval.ran(''' || p_suffix || ''');'
    , p_json_schema        => json_object_t.parse(gc_empty_schema)
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_code_mode_access   => p_access
    , p_approval_mode      => p_mode
    , p_approval_condition => p_condition
    );
    return 0;
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return sqlcode;
  end create_code;

  function set_code(
    p_suffix    in varchar2
  , p_mode      in varchar2
  , p_condition in clob default null
  ) return pls_integer
  as
  begin
    uc_ai_tools_api.set_tool_approval(gc_tool_prefix || p_suffix, p_mode, p_condition);
    return 0;
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return sqlcode;
  end set_code;

  procedure test_never_runs_directly
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    l_id     := register_tool('NEVER', 'never');
    l_result := call_alice('NEVER');

    ut.expect(json_value(l_result, '$.ran')).to_equal('NEVER');
    ut.expect(g_runs).to_equal(1);
    ut.expect(approval_rows('NEVER')).to_equal(0);

    -- a tool registered without any approval parameter is a tool with the mode never
    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code     => gc_tool_prefix || 'PLAIN'
    , p_description   => 'Plain tool'
    , p_function_call => 'return test_uc_ai_tool_approval.ran(''PLAIN'');'
    , p_json_schema   => json_object_t.parse(gc_empty_schema)
    , p_created_by    => gc_test_user
    , p_tags          => apex_t_varchar2(gc_tool_tag)
    );
    ut.expect(policy_of('PLAIN'), 'default policy').to_equal('never/-');
    ut.expect(json_value(call_alice('PLAIN'), '$.ran'), 'plain tool runs').to_equal('PLAIN');
    ut.expect(g_runs).to_equal(2);
  end test_never_runs_directly;


  procedure test_always_freezes_returns_placeholder
  as
    l_id      uc_ai_tools.id%type;
    l_result  clob;
    l_obj     json_object_t;
    l_row     uc_ai_tool_approvals%rowtype;
    l_updated uc_ai_tools.updated_at%type;
    l_ttl     interval day to second;
    l_approval_id number;
  begin
    l_id     := register_tool('ALWAYS', 'always');
    l_result := call_alice('ALWAYS', '{"invoice_id":42}');
    l_obj    := json_object_t.parse(l_result);

    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(l_obj.get_size, 'placeholder members').to_equal(3);
    ut.expect(l_obj.get_string('status')).to_equal('approval_pending');
    ut.expect(l_obj.get_string('message')).to_equal(
      'This call needs the user''s approval. It did not run. Do not call it again. '
      || 'Tell the user it waits for approval and end your answer.'
    );
    ut.expect(l_obj.get_number('approval_id')).to_be_not_null();

    l_approval_id := l_obj.get_number('approval_id');
    select a.* into l_row from uc_ai_tool_approvals a where a.id = l_approval_id;
    select t.updated_at into l_updated from uc_ai_tools t where t.code = gc_tool_prefix || 'ALWAYS';

    ut.expect(l_row.status).to_equal('pending');
    ut.expect(l_row.session_id).to_equal(gc_session);
    ut.expect(l_row.execution_id).to_equal(g_exec_id);
    ut.expect(l_row.tool_code).to_equal(gc_tool_prefix || 'ALWAYS');
    ut.expect(l_row.acting_user).to_equal(gc_user);
    ut.expect(l_row.approver).to_equal(gc_approver);
    ut.expect(json_value(l_row.arguments, '$.invoice_id')).to_equal('42');
    ut.expect(l_row.tool_updated_at).to_equal(l_updated);
    l_ttl := l_row.expires_at - l_row.created_at;
    ut.expect(extract(day from l_ttl) * 1440 + extract(hour from l_ttl) * 60 + extract(minute from l_ttl), 'expires in minutes')
      .to_equal(uc_ai_tool_approval.c_ttl_minutes);
    ut.expect(l_row.decided_by).to_be_null();
    ut.expect(l_row.result).to_be_null();
  end test_always_freezes_returns_placeholder;


  procedure test_no_approver_refuses_no_raise
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    l_obj    json_object_t;
  begin
    l_id     := register_tool('NOAPPR', 'always');
    l_result := call_tool('NOAPPR', '{}', run_settings(p_approver => null));
    l_obj    := json_object_t.parse(l_result);

    ut.expect(l_obj.get_size).to_equal(2);
    ut.expect(l_obj.get_string('status')).to_equal('refused');
    ut.expect(l_obj.get_string('message')).to_equal(
      'This tool needs user approval, which this run cannot ask for. It did not run.'
    );
    ut.expect(l_result).to_equal(uc_ai_tool_approval.refusal);
    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(approval_rows('NOAPPR'), 'nothing is stored').to_equal(0);

    -- the same for first_use_per_session, which has no prior use here
    l_id := register_tool('NOAPPR_FIRST', 'first_use_per_session');
    ut.expect(status_of(call_tool('NOAPPR_FIRST', '{}', run_settings(p_approver => null)))).to_equal('refused');
    ut.expect(g_runs).to_equal(0);
  end test_no_approver_refuses_no_raise;


  procedure test_condition_false_runs
  as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_tool('CFALSE', 'always', 'return false;');
    ut.expect(json_value(call_alice('CFALSE'), '$.ran'), 'always, condition false').to_equal('CFALSE');
    ut.expect(g_runs).to_equal(1);
    ut.expect(approval_rows('CFALSE')).to_equal(0);

    l_id := register_tool('CFALSE_FIRST', 'first_use_per_session', 'return false;');
    ut.expect(json_value(call_alice('CFALSE_FIRST'), '$.ran'), 'first use, condition false').to_equal('CFALSE_FIRST');
    ut.expect(g_runs).to_equal(2);

    -- a false condition lets the call run even where nobody can approve
    ut.expect(json_value(call_tool('CFALSE', '{}', run_settings(p_approver => null)), '$.ran'), 'no approver, condition false')
      .to_equal('CFALSE');
    ut.expect(g_runs).to_equal(3);

    -- control: a true condition freezes the call
    l_id := register_tool('CTRUE', 'always', 'return true;');
    ut.expect(status_of(call_alice('CTRUE')), 'condition true').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(3);
  end test_condition_false_runs;


  procedure test_condition_error_requires_approval
  as
    l_id     uc_ai_tools.id%type;
    l_logged pls_integer;
    l_last_log number;
  begin
    select coalesce(max(id), 0) into l_last_log from logger_logs;
    l_id := register_tool(
      'CERR', 'always'
    , q'[raise_application_error(-20001, 'boom'); return false;]'
    );
    l_id := register_tool('CNULL', 'always', 'return null;');

    ut.expect(status_of(call_alice('CERR')), 'condition raises').to_equal('approval_pending');
    ut.expect(status_of(call_alice('CNULL')), 'condition returns null').to_equal('approval_pending');
    ut.expect(g_runs, 'neither tool ran').to_equal(0);
    ut.expect(approval_rows('CERR')).to_equal(1);
    ut.expect(approval_rows('CNULL')).to_equal(1);

    -- without an approver the same failures refuse the call: the gate is never open
    ut.expect(status_of(call_tool('CERR', '{}', run_settings(p_approver => null))), 'raises, no approver').to_equal('refused');
    ut.expect(status_of(call_tool('CNULL', '{}', run_settings(p_approver => null))), 'null, no approver').to_equal('refused');
    ut.expect(g_runs).to_equal(0);

    -- the failure is logged
    select count(*)
      into l_logged
      from logger_logs
     where id > l_last_log
       and text like 'Approval condition of tool ' || gc_tool_prefix || 'CERR failed%';
    ut.expect(l_logged, 'failure is logged').to_be_greater_than(0);

    -- a condition for first_use_per_session that fails does not skip the approval either
    l_id := register_tool('CERR_FIRST', 'first_use_per_session', q'[raise_application_error(-20001, 'boom'); return false;]');
    ut.expect(status_of(call_alice('CERR_FIRST')), 'first use, condition raises').to_equal('approval_pending');
  end test_condition_error_requires_approval;


  procedure test_condition_rejects_unknown_bind
  as
  begin
    ut.expect(create_code('BIND_APP', 'always', 'return :APP_USER is not null;'), 'create').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('BIND_APP', 'always', 'return :APP_USER is not null;'), 'merge').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('BIND_P', 'always', 'return :P1_ITEM is not null;'), 'page item').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('BIND_MIX', 'always', 'return :ARGS is not null and :other is null;'), 'allowed and unknown')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(tool_rows('BIND_APP'), 'no tool is left').to_equal(0);
    ut.expect(tool_rows('BIND_MIX'), 'no tool is left').to_equal(0);

    ut.expect(register_code('BIND_SYNTAX', 'always', 'retrun tru;'), 'syntax error').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(tool_rows('BIND_SYNTAX')).to_equal(0);

    -- the three binds of the evaluator and colons in literals and comments are fine
    ut.expect(
      register_code(
        'BIND_OK'
      , 'always'
      , q'[
          -- :comment_bind is a comment
          return :args is null or :user is null or :ctx is null
                 or to_char(sysdate, 'HH24:MI') = ':literal_bind';
        ]'
      )
    , 'allowed binds').to_equal(0);
    ut.expect(tool_rows('BIND_OK')).to_equal(1);

    -- the server condition keeps its single bind variable
    declare
      l_id uc_ai_tools.id%type;
    begin
      l_id := register_tool('BIND_SRV', p_server_condition => 'return :args is null;');
      ut.fail('The server condition must not accept :ARGS');
    exception
      when others then -- @dblinter ignore(G-5040): the test asserts on the error code of the expected error
        ut.expect(sqlcode, 'server condition').to_equal(uc_ai_error.c_err_invalid_config);
    end;
  end test_condition_rejects_unknown_bind;


  procedure test_condition_binds_args_user
  as
    l_id uc_ai_tools.id%type;
  begin
    -- approval above an amount, and only for a user who is not ADMIN
    l_id := register_tool(
      'AMOUNT', 'always'
    , q'[return to_number(json_value(:args, '$.amount')) > 1000 and :user <> 'ADMIN';]'
    );

    ut.expect(json_value(call_alice('AMOUNT', '{"amount":500}'), '$.ran'), 'small amount runs').to_equal('AMOUNT');
    ut.expect(g_runs).to_equal(1);
    ut.expect(status_of(call_alice('AMOUNT', '{"amount":5000}')), 'large amount waits').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(1);
    ut.expect(
      json_value(call_tool('AMOUNT', '{"amount":5000}', run_settings(p_user => 'ADMIN')), '$.ran')
    , 'admin runs').to_equal('AMOUNT');
    ut.expect(g_runs).to_equal(2);
    -- a call with no amount: null > 1000 is null, so the call waits
    ut.expect(status_of(call_alice('AMOUNT', '{}')), 'no amount').to_equal('approval_pending');
    -- no acting user: the condition is null, so the call needs approval, and with no user nobody is stored
    ut.expect(status_of(call_tool('AMOUNT', '{"amount":5000}', run_settings(p_user => null))), 'no user').to_equal('refused');
    ut.expect(g_runs).to_equal(2);

    -- :CTX holds the run context
    l_id := register_tool('TENANT', 'always', q'[return json_value(:ctx, '$.tenant') <> 'ACME';]');
    ut.expect(json_value(call_tool('TENANT', '{}', run_settings(p_run_context => '{"tenant":"ACME"}')), '$.ran'), 'tenant ACME runs')
      .to_equal('TENANT');
    ut.expect(status_of(call_tool('TENANT', '{}', run_settings(p_run_context => '{"tenant":"OTHER"}'))), 'other tenant waits')
      .to_equal('approval_pending');
    ut.expect(status_of(call_alice('TENANT')), 'no run context waits').to_equal('approval_pending');

    -- the condition sees the arguments the handler reads: the wrapper of a single object parameter is removed
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_prefix || 'WRAPPED'
    , p_description        => 'Tool with one object parameter'
    , p_function_call      => 'return test_uc_ai_tool_approval.ran(''WRAPPED'');'
    , p_json_schema        => json_object_t.parse(
        '{"type":"object","properties":{"order":{"type":"object","properties":{"amount":{"type":"number"}}}}}'
      )
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_approval_mode      => 'always'
    , p_approval_condition => q'[return to_number(json_value(:args, '$.amount')) > 1000;]'
    );
    ut.expect(json_value(call_alice('WRAPPED', '{"order":{"amount":10}}'), '$.ran'), 'wrapped, small').to_equal('WRAPPED');
    ut.expect(status_of(call_alice('WRAPPED', '{"order":{"amount":9999}}')), 'wrapped, large').to_equal('approval_pending');
    ut.expect(status_of(call_alice('WRAPPED', '{"amount":9999}')), 'flat, large').to_equal('approval_pending');
  end test_condition_binds_args_user;


  procedure test_first_use_skips_after_executed
  as
    l_id uc_ai_tools.id%type;
    l_first number;
  begin
    l_id := register_tool('FIRST', 'first_use_per_session');
    l_id := register_tool('FIRST_B', 'first_use_per_session');

    l_first := json_object_t.parse(call_alice('FIRST')).get_number('approval_id');
    ut.expect(l_first, 'first call waits').to_be_not_null();
    ut.expect(g_runs).to_equal(0);

    -- a call that waits is no prior use
    ut.expect(status_of(call_alice('FIRST')), 'still waits').to_equal('approval_pending');

    -- after an executed call of the same user, tool and session the tool runs
    insert_approval('FIRST', 'executed');
    ut.expect(json_value(call_alice('FIRST'), '$.ran'), 'same user, tool, session').to_equal('FIRST');
    ut.expect(g_runs).to_equal(1);

    -- other user, other session and other tool still need approval
    ut.expect(status_of(call_tool('FIRST', '{}', run_settings(p_user => 'BOB'))), 'other user').to_equal('approval_pending');
    ut.expect(status_of(call_tool('FIRST', '{}', run_settings(p_session => 'TEST_APPR_OTHER_SESSION'))), 'other session')
      .to_equal('approval_pending');
    ut.expect(status_of(call_alice('FIRST_B')), 'other tool').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(1);

    -- the mode always ignores a prior use
    l_id := register_tool('ALWAYS_USED', 'always');
    insert_approval('ALWAYS_USED', 'executed');
    ut.expect(status_of(call_alice('ALWAYS_USED')), 'always').to_equal('approval_pending');

    -- a prior use does not let the call run where nobody can approve: the refusal
    ut.expect(status_of(call_tool('FIRST', '{}', run_settings(p_approver => null))), 'prior use, no approver')
      .to_equal('refused');
    ut.expect(g_runs).to_equal(1);

    -- with a condition the condition alone decides: it says "approval" (true), a
    -- prior use does not override it
    l_id := register_tool('FIRST_COND', 'first_use_per_session', 'return true;');
    insert_approval('FIRST_COND', 'executed');
    ut.expect(status_of(call_alice('FIRST_COND')), 'condition true, prior use').to_equal('approval_pending');
    ut.expect(status_of(call_tool('FIRST_COND', '{}', run_settings(p_approver => null))), 'condition true, no approver')
      .to_equal('refused');
    -- a condition that returns false lets the call run, with or without a prior use
    l_id := register_tool('FIRST_COND_F', 'first_use_per_session', 'return false;');
    ut.expect(json_value(call_alice('FIRST_COND_F'), '$.ran'), 'condition false, no prior use').to_equal('FIRST_COND_F');
    -- a condition that fails needs approval, a prior use does not change that
    l_id := register_tool('FIRST_COND_E', 'first_use_per_session', 'raise_application_error(-20001, ''x''); return false;');
    insert_approval('FIRST_COND_E', 'executed');
    ut.expect(status_of(call_alice('FIRST_COND_E')), 'condition fails, prior use').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(2);
  end test_first_use_skips_after_executed;


  procedure test_duplicate_call_reuses_id
  as
    l_id   uc_ai_tools.id%type;
    l_id1  number;
    l_id2  number;
    l_id3  number;
    l_id4  number;
  begin
    l_id  := register_tool('DUP', 'always');
    l_id1 := json_object_t.parse(call_alice('DUP', '{"x":1}')).get_number('approval_id');
    l_id2 := json_object_t.parse(call_alice('DUP', '{"x":1}')).get_number('approval_id');
    l_id3 := json_object_t.parse(call_alice('DUP', '{"x":2}')).get_number('approval_id');
    l_id4 := json_object_t.parse(call_tool('DUP', '{"x":1}', run_settings(p_user => 'BOB'))).get_number('approval_id');

    ut.expect(l_id1).to_be_not_null();
    ut.expect(l_id2, 'identical call').to_equal(l_id1);
    ut.expect(l_id3, 'other arguments').not_to_equal(l_id1);
    ut.expect(l_id4, 'other user').not_to_equal(l_id1);
    ut.expect(approval_rows('DUP')).to_equal(3);

    -- the same call in another session is another request
    ut.expect(
      json_object_t.parse(call_tool('DUP', '{"x":1}', run_settings(p_session => 'TEST_APPR_OTHER_SESSION'))).get_number('approval_id')
    , 'other session').not_to_equal(l_id1);
    ut.expect(approval_rows('DUP')).to_equal(4);
  end test_duplicate_call_reuses_id;


  procedure test_expired_row_not_reused
  as
    l_id  uc_ai_tools.id%type;
    l_id1 number;
    l_id2 number;
    l_id3 number;
  begin
    l_id  := register_tool('EXPIRED', 'always');
    l_id1 := json_object_t.parse(call_alice('EXPIRED')).get_number('approval_id');

    update uc_ai_tool_approvals set expires_at = systimestamp - numtodsinterval(1, 'minute') where id = l_id1;
    l_id2 := json_object_t.parse(call_alice('EXPIRED')).get_number('approval_id');
    ut.expect(l_id2, 'expired row').not_to_equal(l_id1);

    -- a row that was decided is no waiting call either
    update uc_ai_tool_approvals set status = 'denied' where id = l_id2;
    l_id3 := json_object_t.parse(call_alice('EXPIRED')).get_number('approval_id');
    ut.expect(l_id3, 'denied row').not_to_equal(l_id2);
    ut.expect(approval_rows('EXPIRED')).to_equal(3);
  end test_expired_row_not_reused;


  procedure test_approval_tool_forced_direct
  as
    l_id uc_ai_tools.id%type;
  begin
    -- the default access of create is 'both'
    ut.expect(create_code('FD_CREATE', 'always'), 'create').to_equal(0);
    ut.expect(access_of('FD_CREATE'), 'create, default access').to_equal('direct');
    ut.expect(create_code('FD_CREATE_FIRST', 'first_use_per_session', null, 'both'), 'create first use').to_equal(0);
    ut.expect(access_of('FD_CREATE_FIRST'), 'create, first use').to_equal('direct');
    ut.expect(create_code('FD_CREATE_DIRECT', 'always', null, 'direct'), 'create direct').to_equal(0);
    ut.expect(access_of('FD_CREATE_DIRECT')).to_equal('direct');

    l_id := register_tool('FD_MERGE', 'always');
    ut.expect(access_of('FD_MERGE'), 'merge, no access').to_equal('direct');
    l_id := register_tool('FD_MERGE_BOTH', 'always', p_access => 'both');
    ut.expect(access_of('FD_MERGE_BOTH'), 'merge, access both').to_equal('direct');

    -- set_tool_approval on a tool that code mode may call
    l_id := register_tool('FD_SET', 'never', p_access => 'both');
    ut.expect(access_of('FD_SET'), 'control: no approval, access both').to_equal('both');
    ut.expect(set_code('FD_SET', 'always'), 'set').to_equal(0);
    ut.expect(access_of('FD_SET'), 'after set').to_equal('direct');

    -- going back to never does not widen the access again
    ut.expect(set_code('FD_SET', 'never'), 'set never').to_equal(0);
    ut.expect(access_of('FD_SET'), 'after set never').to_equal('direct');

    -- a client tool may have an approval mode, and it stays direct
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_prefix || 'FD_CLIENT'
    , p_description        => 'Client tool with approval'
    , p_function_call      => 'return null;'
    , p_json_schema        => json_object_t.parse(gc_empty_schema)
    , p_created_by         => gc_test_user
    , p_execution_target   => 'client'
    , p_approval_mode      => 'always'
    );
    ut.expect(access_of('FD_CLIENT'), 'client tool').to_equal('direct');
    ut.expect(policy_of('FD_CLIENT')).to_equal('always/-');
  end test_approval_tool_forced_direct;


  procedure test_approval_code_access_rejected
  as
    l_id uc_ai_tools.id%type;
  begin
    ut.expect(create_code('CA_CREATE', 'always', null, 'code'), 'create').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(create_code('CA_CREATE', 'first_use_per_session', null, 'code'), 'create first use')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('CA_MERGE', 'always', null, 'code'), 'merge new').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('CA_MERGE', 'always', null, 'CODE'), 'merge, wrong case').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(tool_rows('CA_CREATE') + tool_rows('CA_MERGE'), 'no tool is left').to_equal(0);

    -- an existing tool that is stored for code mode only: the merge keeps the access, so it raises
    l_id := register_tool('CA_STORED', 'never', p_access => 'code');
    ut.expect(register_code('CA_STORED', 'always'), 'merge keeps code access').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(set_code('CA_STORED', 'always'), 'set on code access').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(policy_of('CA_STORED'), 'the tool is unchanged').to_equal('never/-');
    ut.expect(access_of('CA_STORED')).to_equal('code');
  end test_approval_code_access_rejected;


  procedure test_ptc_refuses_approval_tool
  as
    l_id       uc_ai_tools.id%type;
    l_settings uc_ai_settings.t_settings := run_settings;
    l_tools    json_array_t;
    l_obj      json_object_t;
    l_direct   varchar2(4000 char);
    l_catalog  clob;
    l_runner   pls_integer;
    l_server   clob;
    l_appr     clob;
    l_unknown  clob;

    function run_program(p_tool in varchar2, p_settings in uc_ai_settings.t_settings) return clob is
      l_args json_object_t := json_object_t();
    begin
      l_args.put('code', 'const result = await callTool("' || p_tool || '", {});');
      return uc_ai_tools_api.execute_agent_tool(
               uc_ai_tools_api.c_code_mode_tool_code, l_args, p_settings);
    end run_program;
  begin
    l_id := register_tool('PTC_SERVER', 'never', p_access => 'code');
    l_id := register_tool('PTC_APPR', 'always', p_access => 'both');
    ut.expect(access_of('PTC_APPR'), 'control: forced direct').to_equal('direct');

    -- the catalog of the meta-tool lists the server tool, not the approval tool
    l_tools := uc_ai_tools_api.get_tools_array(
      p_provider           => uc_ai.c_provider_anthropic
    , p_tool_tags          => apex_t_varchar2(gc_tool_tag)
    , p_enable_tools       => true
    , p_programmatic_tools => true
    );
    <<tool_loop>>
    for i in 0 .. l_tools.get_size - 1 loop
      l_obj := treat(l_tools.get(i) as json_object_t);
      if l_obj.get_string('name') = uc_ai_tools_api.c_code_mode_tool_code then
        l_catalog := l_obj.get_object('input_schema').get_object('properties').get_object('code').get_string('description');
      else
        l_direct := l_direct || l_obj.get_string('name') || ',';
      end if;
    end loop tool_loop;
    ut.expect(instr(l_catalog, gc_tool_prefix || 'PTC_SERVER'), 'server tool is in the catalog').to_be_greater_than(0);
    ut.expect(instr(l_catalog, gc_tool_prefix || 'PTC_APPR'), 'approval tool is not in the catalog').to_equal(0);
    ut.expect(instr(l_direct, gc_tool_prefix || 'PTC_APPR'), 'approval tool is a direct tool').to_be_greater_than(0);

    -- a direct call still waits for approval while code mode is on
    l_settings.enable_programmatic_tools := true;
    ut.expect(status_of(call_tool('PTC_APPR', '{}', l_settings)), 'direct call, code mode on').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(0);

    -- a program cannot reach it: the call path refuses it like an unknown tool
    select count(*)
      into l_runner
      from user_synonyms
     where synonym_name = uc_ai_tools_api.c_ptc_runner_synonym;
    if l_runner = 0 then
      sys.dbms_output.put_line('test_ptc_refuses_approval_tool: program part skipped, the code mode sandbox is not installed');
      ut.expect(l_runner, 'skipped: the code mode sandbox is not installed').to_equal(0);
      return;
    end if;

    l_server  := run_program(gc_tool_prefix || 'PTC_SERVER', l_settings);
    ut.expect(json_value(l_server, '$.ran'), 'control: a server tool runs from a program').to_equal('PTC_SERVER');
    ut.expect(g_runs).to_equal(1);

    l_appr    := run_program(gc_tool_prefix || 'PTC_APPR', l_settings);
    l_unknown := run_program(gc_tool_prefix || 'PTC_NO_SUCH_TOOL', l_settings);
    ut.expect(json_object_t.parse(l_appr).has('error'), 'approval tool call fails').to_be_true();
    ut.expect(g_runs, 'the approval tool did not run').to_equal(1);
    ut.expect(approval_rows('PTC_APPR'), 'no request is stored from a program').to_equal(1); -- the one of the direct call
    ut.expect(replace(l_appr, gc_tool_prefix || 'PTC_APPR', 'X'), 'same refusal as an unknown tool')
      .to_equal(replace(l_unknown, gc_tool_prefix || 'PTC_NO_SUCH_TOOL', 'X'));
  end test_ptc_refuses_approval_tool;


  procedure test_merge_keeps_approval_mode
  as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_tool('KEEP', 'always', 'return true;');
    ut.expect(policy_of('KEEP'), 'created').to_equal('always/return true;');

    l_id := register_tool('KEEP');
    ut.expect(policy_of('KEEP'), 'merge without a mode keeps mode and condition').to_equal('always/return true;');

    l_id := register_tool('KEEP', 'first_use_per_session');
    ut.expect(policy_of('KEEP'), 'a mode replaces the condition').to_equal('first_use_per_session/-');

    l_id := register_tool('KEEP', p_condition => 'return false;');
    ut.expect(policy_of('KEEP'), 'a condition keeps the mode').to_equal('first_use_per_session/return false;');

    l_id := register_tool('KEEP');
    ut.expect(policy_of('KEEP'), 'kept again').to_equal('first_use_per_session/return false;');

    l_id := register_tool('KEEP', 'never');
    ut.expect(policy_of('KEEP'), 'never removes the condition').to_equal('never/-');

    ut.expect(register_code('KEEP', null, 'return true;'), 'a condition for the stored mode never').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(policy_of('KEEP'), 'unchanged').to_equal('never/-');

    -- a merge of a tool that was never registered with a mode creates the mode never
    l_id := register_tool('KEEP_NEW');
    ut.expect(policy_of('KEEP_NEW')).to_equal('never/-');

    -- the call after a merge without a mode still waits
    l_id := register_tool('KEEP_CALL', 'always');
    l_id := register_tool('KEEP_CALL');
    ut.expect(status_of(call_alice('KEEP_CALL')), 'call after the keeping merge').to_equal('approval_pending');
    ut.expect(g_runs).to_equal(0);
  end test_merge_keeps_approval_mode;


  procedure test_args_frozen_without_ctx
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    l_args   clob;
  begin
    l_id     := register_tool('FROZEN', 'always');
    l_result := call_alice('FROZEN', '{"a":1,"' || uc_ai.c_run_context_key || '":{"secret":"s3cret"}}');
    ut.expect(status_of(l_result)).to_equal('approval_pending');
    ut.expect(instr(l_result, 's3cret'), 'placeholder').to_equal(0);

    select a.arguments
      into l_args
      from uc_ai_tool_approvals a
     where a.id = json_value(l_result, '$.approval_id');
    ut.expect(json_value(l_args, '$.a')).to_equal('1');
    ut.expect(json_object_t.parse(l_args).has(uc_ai.c_run_context_key), 'no run context key').to_be_false();
    ut.expect(instr(l_args, 's3cret'), 'no run context value').to_equal(0);

    -- the condition does not see the run context in :ARGS either
    l_id := register_tool('FROZEN_COND', 'always', q'[return instr(:args, '_ctx') > 0;]');
    ut.expect(json_value(call_alice('FROZEN_COND', '{"a":1,"' || uc_ai.c_run_context_key || '":{"x":1}}'), '$.ran'), 'condition input')
      .to_equal('FROZEN_COND');
    ut.expect(uc_ai.c_run_context_key, 'the key is _ctx').to_equal('_ctx');
  end test_args_frozen_without_ctx;


  procedure test_approval_values_strict
  as
    l_id    uc_ai_tools.id%type;
    l_long  varchar2(60 char) := rpad('a', 60, 'a');
    l_bad   apex_t_varchar2 := apex_t_varchar2('ALWAYS', 'Never', 'bogus', 'first_use', 'always ', l_long);
  begin
    l_id := register_tool('STRICT', 'never');

    <<value_loop>>
    for i in 1 .. l_bad.count loop
      ut.expect(create_code('STRICT_NEW', l_bad(i)), 'create ' || substr(l_bad(i), 1, 20)).to_equal(uc_ai_error.c_err_invalid_config);
      ut.expect(register_code('STRICT_NEW', l_bad(i)), 'merge new ' || substr(l_bad(i), 1, 20)).to_equal(uc_ai_error.c_err_invalid_config);
      ut.expect(register_code('STRICT', l_bad(i)), 'merge ' || substr(l_bad(i), 1, 20)).to_equal(uc_ai_error.c_err_invalid_config);
      ut.expect(set_code('STRICT', l_bad(i)), 'set ' || substr(l_bad(i), 1, 20)).to_equal(uc_ai_error.c_err_invalid_config);
    end loop value_loop;
    ut.expect(tool_rows('STRICT_NEW'), 'no tool is left').to_equal(0);
    ut.expect(policy_of('STRICT'), 'unchanged').to_equal('never/-');

    -- never with a condition has no use and raises
    ut.expect(create_code('STRICT_NC', 'never', 'return true;'), 'create never + condition').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(create_code('STRICT_NC', null, 'return true;'), 'create default + condition').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('STRICT_NC', 'never', 'return true;'), 'merge never + condition').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(register_code('STRICT_NC', null, 'return true;'), 'merge default + condition').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(set_code('STRICT', 'never', 'return true;'), 'set never + condition').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(tool_rows('STRICT_NC')).to_equal(0);
    ut.expect(policy_of('STRICT')).to_equal('never/-');

    -- the three exact values work; an empty LOB is no condition
    ut.expect(create_code('STRICT_OK1', 'always', empty_clob()), 'always, empty condition').to_equal(0);
    ut.expect(policy_of('STRICT_OK1')).to_equal('always/-');
    ut.expect(create_code('STRICT_OK2', 'first_use_per_session', 'return true;'), 'first use').to_equal(0);
    ut.expect(create_code('STRICT_OK3', 'never'), 'never').to_equal(0);
    ut.expect(policy_of('STRICT_OK3')).to_equal('never/-');
  end test_approval_values_strict;


  procedure test_set_tool_approval
  as
    l_id      uc_ai_tools.id%type;
    l_before  uc_ai_tools.updated_at%type;
    l_after   uc_ai_tools.updated_at%type;
  begin
    l_id := register_tool('SET', 'never', p_access => 'both');
    select updated_at into l_before from uc_ai_tools where code = gc_tool_prefix || 'SET';
    sys.dbms_session.sleep(0.05);

    ut.expect(set_code('SET', 'always', 'return true;'), 'set').to_equal(0);
    ut.expect(policy_of('SET')).to_equal('always/return true;');
    ut.expect(access_of('SET')).to_equal('direct');
    select updated_at into l_after from uc_ai_tools where code = gc_tool_prefix || 'SET';
    ut.expect(l_after, 'the tool counts as changed').to_be_greater_than(l_before);
    ut.expect(status_of(call_alice('SET')), 'the policy applies at once').to_equal('approval_pending');

    ut.expect(set_code('SET', 'first_use_per_session'), 'replace the condition').to_equal(0);
    ut.expect(policy_of('SET')).to_equal('first_use_per_session/-');

    ut.expect(set_code('SET', 'always', 'return :APP_USER is null;'), 'unknown bind').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(policy_of('SET'), 'unchanged after an error').to_equal('first_use_per_session/-');
    ut.expect(set_code('SET', null), 'null mode').to_equal(uc_ai_error.c_err_invalid_config);

    ut.expect(set_code('SET', 'never'), 'never').to_equal(0);
    ut.expect(policy_of('SET')).to_equal('never/-');
    ut.expect(json_value(call_alice('SET'), '$.ran'), 'runs again').to_equal('SET');

    ut.expect(set_code('NO_SUCH_TOOL', 'always'), 'unknown tool').to_equal(uc_ai_error.c_err_tool_not_found);
    ut.expect(tool_rows('NO_SUCH_TOOL')).to_equal(0);
  end test_set_tool_approval;


  procedure test_call_outside_run_refuses
  as
    l_id       uc_ai_tools.id%type;
    l_result   clob;
    l_settings uc_ai_settings.t_settings;
  begin
    l_id := register_tool('OUTSIDE', 'always');

    -- no settings at all: the record is not initialized
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_tool_prefix || 'OUTSIDE'
    , p_arguments => json_object_t()
    );
    ut.expect(status_of(l_result), 'no settings').to_equal('refused');

    -- settings of a plain generate_text call: no run, so no context
    l_settings := run_settings(p_user => null, p_approver => null, p_session => null);
    l_settings.ctx_exec_id := null;
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_tool_prefix || 'OUTSIDE'
    , p_arguments => json_object_t()
    , p_settings  => l_settings
    );
    ut.expect(status_of(l_result), 'settings without a run').to_equal('refused');

    -- an approver alone is not enough: the request needs the session, the user and the execution
    ut.expect(status_of(call_tool('OUTSIDE', '{}', run_settings(p_session => null))), 'no session').to_equal('refused');
    ut.expect(status_of(call_tool('OUTSIDE', '{}', run_settings(p_user => null))), 'no acting user').to_equal('refused');
    l_settings := run_settings;
    l_settings.ctx_exec_id := null;
    ut.expect(status_of(call_tool('OUTSIDE', '{}', l_settings)), 'no execution').to_equal('refused');

    ut.expect(g_runs, 'the tool never ran').to_equal(0);
    ut.expect(approval_rows('OUTSIDE'), 'nothing is stored').to_equal(0);
  end test_call_outside_run_refuses;


  procedure test_gate_fails_closed
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    l_id := register_tool('CLOSED', 'always');

    -- an execution that does not exist: the insert fails on the foreign key
    l_result := call_tool('CLOSED', '{}', run_settings(p_exec_id => -1));
    ut.expect(status_of(l_result), 'request fails').to_equal('refused');
    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(approval_rows('CLOSED'), 'nothing is stored').to_equal(0);

    -- the same for a tool that waits on a condition that cannot be evaluated
    l_id := register_tool('CLOSED_COND', 'always', q'[raise_application_error(-20001, 'x'); return false;]');
    ut.expect(status_of(call_tool('CLOSED_COND', '{}', run_settings(p_exec_id => -1))), 'condition error and request error')
      .to_equal('refused');
    ut.expect(g_runs).to_equal(0);
  end test_gate_fails_closed;


  procedure test_unoffered_tool_wins_over_gate
  as
    l_id       uc_ai_tools.id%type;
    l_settings uc_ai_settings.t_settings := run_settings;
  begin
    -- inactive
    l_id := register_tool('UNOFFERED_OFF', 'always', p_active => 0);
    ut.expect(is_unavailable(call_alice('UNOFFERED_OFF')), 'inactive').to_be_true();

    -- a server condition that hides the tool
    l_id := register_tool('UNOFFERED_COND', 'always', p_server_condition => 'return false;');
    ut.expect(is_unavailable(call_alice('UNOFFERED_COND')), 'server condition').to_be_true();

    -- the run did not select the tag of the tool
    l_id := register_tool('UNOFFERED_TAG', 'always');
    l_settings.tool_tags := apex_t_varchar2('test_appr_other_tag');
    ut.expect(is_unavailable(call_tool('UNOFFERED_TAG', '{}', l_settings)), 'other tag').to_be_true();

    -- tools are off for the run
    l_settings := run_settings;
    l_settings.enable_tools := false;
    ut.expect(is_unavailable(call_tool('UNOFFERED_TAG', '{}', l_settings)), 'tools off').to_be_true();

    -- an unknown tool
    ut.expect(is_unavailable(call_alice('UNOFFERED_NONE')), 'unknown tool').to_be_true();

    ut.expect(g_runs).to_equal(0);
    ut.expect(
      approval_rows('UNOFFERED_OFF') + approval_rows('UNOFFERED_COND') + approval_rows('UNOFFERED_TAG') + approval_rows('UNOFFERED_NONE')
    , 'no request for a tool that was not offered').to_equal(0);

    -- control: the tool is offered with the right tag
    ut.expect(status_of(call_alice('UNOFFERED_TAG')), 'control').to_equal('approval_pending');
  end test_unoffered_tool_wins_over_gate;


  procedure test_client_tool_returns_placeholder
  as
    l_id       uc_ai_tools.id%type;
    l_ctx      uc_ai.t_exec_context;
    l_result   clob;
    l_policy   clob := '{"' || gc_tool_prefix || 'CLIENT_APPR":[],"' || gc_tool_prefix || 'CLIENT_NEVER":[]}';

    function client_tool(p_suffix in varchar2, p_mode in varchar2) return uc_ai_tools.id%type is
    begin
      return uc_ai_tools_api.merge_tool_from_schema(
        p_tool_code          => gc_tool_prefix || p_suffix
      , p_description        => 'Client tool test'
      , p_function_call      => 'return test_uc_ai_tool_approval.ran_validator(''' || p_suffix || ''');'
      , p_json_schema        => json_object_t.parse(gc_empty_schema)
      , p_created_by         => gc_test_user
      , p_tags               => apex_t_varchar2(gc_tool_tag)
      , p_execution_target   => 'client'
      , p_approval_mode      => p_mode
      );
    end client_tool;
  begin
    l_id := client_tool('CLIENT_APPR', 'always');
    l_id := client_tool('CLIENT_NEVER', 'never');

    -- outside a chat turn the client tool is hidden: the unavailable result wins
    ut.expect(is_unavailable(call_alice('CLIENT_APPR')), 'no chat turn').to_be_true();
    ut.expect(approval_rows('CLIENT_APPR')).to_equal(0);

    -- a chat turn that enables both tools
    l_ctx.session_id := gc_session;
    l_ctx.exec_id    := g_exec_id;
    l_ctx.created_by := gc_test_user;
    uc_ai.set_exec_context(l_ctx);
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, client_tools, created_by)
    values (gc_session, 'user', 'test', 'processing', l_policy, gc_test_user);

    -- control: a client tool without approval runs its validator
    l_result := call_alice('CLIENT_NEVER');
    ut.expect(status_of(l_result), 'control: no approval').to_equal('queued');
    ut.expect(g_runs, 'control: validator ran').to_equal(1);

    -- a client tool with approval: the placeholder, no validator run
    l_result := call_alice('CLIENT_APPR');
    ut.expect(status_of(l_result), 'placeholder, not queued').to_equal('approval_pending');
    ut.expect(g_runs, 'the validator did not run').to_equal(1);
    ut.expect(approval_rows('CLIENT_APPR')).to_equal(1);
  end test_client_tool_returns_placeholder;
  procedure test_request_direct
  as
    l_id     uc_ai_tools.id%type;
    l_r1     clob;
    l_r2     clob;
    l_cnt    pls_integer;
    l_code   pls_integer;
    l_now    timestamp := systimestamp;
  begin
    l_id := register_tool('REQ', 'always');

    l_r1 := uc_ai_tool_approval.request(gc_tool_prefix || 'REQ', null, run_settings, l_now);
    l_r2 := uc_ai_tool_approval.request(gc_tool_prefix || 'REQ', '{}', run_settings, l_now);
    ut.expect(status_of(l_r1)).to_equal('approval_pending');
    ut.expect(l_r2, 'null arguments are the empty object').to_equal(l_r1);
    ut.expect(approval_rows('REQ')).to_equal(1);

    -- no commit: the row goes with the rollback of the turn
    rollback;
    ut.expect(approval_rows('REQ'), 'rolled back').to_equal(0);

    -- a settings record without what the row needs raises, the gate never calls it that way
    begin
      l_r1 := uc_ai_tool_approval.request(gc_tool_prefix || 'REQ', '{}', run_settings(p_approver => null), l_now);
      l_code := 0;
    exception
      when others then -- @dblinter ignore(G-5040): the test asserts on the error code of the expected error
        l_code := sqlcode;
    end;
    ut.expect(l_code).to_equal(uc_ai_error.c_err_missing_config);

    select count(*) into l_cnt from uc_ai_tool_approvals where tool_code = gc_tool_prefix || 'REQ';
    ut.expect(l_cnt).to_equal(0);
  end test_request_direct;


  procedure test_has_prior_use
  as
    l_id uc_ai_tools.id%type;
    l_statuses apex_t_varchar2 := apex_t_varchar2('pending', 'approved', 'denied', 'expired', 'running', 'failed');
    l_tool     varchar2(255 char) := gc_tool_prefix || 'PRIOR';
  begin
    l_id := register_tool('PRIOR', 'first_use_per_session');
    <<status_loop>>
    for i in 1 .. l_statuses.count loop
      insert_approval('PRIOR', l_statuses(i));
    end loop status_loop;
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, l_tool, gc_user), 'only executed counts').to_be_false();

    insert_approval('PRIOR', 'executed');
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, l_tool, gc_user), 'executed').to_be_true();
    ut.expect(uc_ai_tool_approval.has_prior_use('OTHER', l_tool, gc_user), 'other session').to_be_false();
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, l_tool, 'BOB'), 'other user').to_be_false();
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, l_tool || '_X', gc_user), 'other tool').to_be_false();
    ut.expect(uc_ai_tool_approval.has_prior_use(null, l_tool, gc_user), 'no session').to_be_false();
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, l_tool, null), 'no user').to_be_false();
  end test_has_prior_use;


  -- ==========================================================================
  -- S2-4: decide and resume
  -- ==========================================================================

  function placeholder_text(p_id in number) return clob
  as
  begin
    return to_clob('{"status":"approval_pending","approval_id":' || p_id || ',"message":"waits"}');
  end placeholder_text;

  -- Adds what a provider stores for one tool call: an assistant message with the
  -- call, then a tool message with the result
  procedure add_exchange(
    pio_msgs  in out nocopy json_array_t
  , p_suffix  in varchar2
  , p_id      in number
  , p_call_id in varchar2 default 'call_1'
  , p_result  in clob     default null
  )
  as
    l_calls   json_array_t := json_array_t();
    l_results json_array_t := json_array_t();
  begin
    l_calls.append(uc_ai_message_api.create_tool_call_content(p_call_id, gc_tool_prefix || p_suffix, '{}'));
    pio_msgs.append(uc_ai_message_api.create_assistant_message(l_calls));
    l_results.append(
      uc_ai_message_api.create_tool_result_content(
        p_call_id
      , gc_tool_prefix || p_suffix
      , coalesce(p_result, placeholder_text(p_id))
      )
    );
    pio_msgs.append(uc_ai_message_api.create_tool_message(l_results));
  end add_exchange;

  -- A history of one turn that ended with the placeholder of the request
  function history(
    p_suffix  in varchar2
  , p_id      in number
  , p_call_id in varchar2 default 'call_1'
  ) return json_array_t
  as
    l_msgs json_array_t := json_array_t();
  begin
    l_msgs.append(uc_ai_message_api.create_simple_user_message('Send invoice 42'));
    add_exchange(l_msgs, p_suffix, p_id, p_call_id);
    return l_msgs;
  end history;

  -- The result of the p_n-th tool result of a history
  function nth_result(
    p_msgs in json_array_t
  , p_n    in pls_integer default 1
  ) return clob
  as
    l_msg     json_object_t;
    l_content json_array_t;
    l_count   pls_integer := 0;
  begin
    <<message_loop>>
    for i in 0 .. p_msgs.get_size - 1 loop
      l_msg := treat(p_msgs.get(i) as json_object_t);
      continue message_loop when l_msg.get_string('role') <> 'tool';
      l_content := l_msg.get_array('content');
      <<content_loop>>
      for j in 0 .. l_content.get_size - 1 loop
        l_count := l_count + 1;
        if l_count = p_n then
          return treat(l_content.get(j) as json_object_t).get_clob('result');
        end if;
      end loop content_loop;
    end loop message_loop;
    return null;
  end nth_result;

  -- Registers the tool, calls it (the gate freezes the call), commits, and returns
  -- the id of the request. The commit makes the request visible to the autonomous
  -- transactions of decide and of the claim.
  function freeze(
    p_suffix   in varchar2
  , p_args     in clob     default '{}'
  , p_register in boolean  default true
  , p_mode     in varchar2 default 'always'
  ) return number
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    if p_register then
      l_id := register_tool(p_suffix, p_mode);
    end if;
    l_result := call_alice(p_suffix, p_args);
    ut.expect(status_of(l_result), 'the call is frozen').to_equal('approval_pending');
    commit;
    return to_number(json_value(l_result, '$.approval_id'));
  end freeze;

  function frozen_and_approved(
    p_suffix   in varchar2
  , p_args     in clob    default '{}'
  , p_register in boolean default true
  ) return number
  as
    l_id number := freeze(p_suffix, p_args, p_register);
  begin
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true), 'approve').to_be_null();
    return l_id;
  end frozen_and_approved;

  function row_status(p_id in number) return varchar2
  as
    l_status uc_ai_tool_approvals.status%type;
  begin
    select a.status into l_status from uc_ai_tool_approvals a where a.id = p_id;
    return l_status;
  end row_status;

  function row_result(p_id in number) return clob
  as
    l_result clob;
  begin
    select a.result into l_result from uc_ai_tool_approvals a where a.id = p_id;
    return l_result;
  end row_result;

  procedure expire_now(p_id in number)
  as
  begin
    update uc_ai_tool_approvals
       -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
       set expires_at = cast(systimestamp as timestamp) - numtodsinterval(1, 'minute')
     where id = p_id;
    commit;
  end expire_now;

  procedure apply(
    p_msgs     in json_array_t
  , p_settings in uc_ai_settings.t_settings default run_settings
  )
  as
  begin
    uc_ai_tool_approval.apply_decisions(p_msgs, p_settings);
  end apply;

  -- a client tool, as in test_client_tool_returns_placeholder
  function register_client_tool(
    p_suffix in varchar2
  , p_mode   in varchar2
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_prefix || p_suffix
    , p_description        => 'Client tool test'
    , p_function_call      => 'return test_uc_ai_tool_approval.ran_validator(''' || p_suffix || ''');'
    , p_json_schema        => json_object_t.parse(gc_empty_schema)
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_execution_target   => 'client'
    , p_approval_mode      => p_mode
    );
  end register_client_tool;

  -- The run: the context that carries the session, the execution, the user and the approver
  procedure set_run_context(
    p_session in varchar2 default gc_session
  )
  as
    l_ctx uc_ai.t_exec_context;
  begin
    l_ctx.session_id  := p_session;
    l_ctx.exec_id     := g_exec_id;
    l_ctx.created_by  := gc_test_user;
    l_ctx.acting_user := gc_user;
    l_ctx.approver    := gc_approver;
    uc_ai.set_exec_context(l_ctx);
  end set_run_context;

  -- The turn of the chat that enables the client tools: the context of the run and
  -- a user row that is processing
  procedure open_chat_turn(
    p_suffix in varchar2
  )
  as
  begin
    set_run_context;
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, client_tools, created_by)
    values (gc_session, 'user', 'test', 'processing', '{"' || gc_tool_prefix || p_suffix || '":[]}', gc_test_user);
  end open_chat_turn;

  procedure test_decide_once
  as
    l_id number := freeze('DECIDE');
  begin
    ut.expect(row_status(l_id), 'frozen').to_equal('pending');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true), 'first decision').to_be_null();
    ut.expect(row_status(l_id)).to_equal('approved');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true), 'same decision again').to_equal('already_decided');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, false), 'the other decision').to_equal('already_decided');
    ut.expect(row_status(l_id), 'the first decision stays').to_equal('approved');

    <<row_loop>>
    for rec in (select a.decided_by, a.decided_at from uc_ai_tool_approvals a where a.id = l_id) loop
      ut.expect(rec.decided_by).to_equal(gc_user);
      ut.expect(rec.decided_at).to_be_not_null();
    end loop row_loop;

    -- a denial, and no decision at all (null is a denial)
    l_id := freeze('DECIDE', p_register => false, p_args => '{"x":1}');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, false), 'deny').to_be_null();
    ut.expect(row_status(l_id)).to_equal('denied');
    l_id := freeze('DECIDE', p_register => false, p_args => '{"x":2}');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, null), 'null').to_be_null();
    ut.expect(row_status(l_id), 'null is a denial').to_equal('denied');
  end test_decide_once;


  procedure test_decide_other_user_not_found
  as
    l_id number := freeze('DECIDE_OTHER');
  begin
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, 'BOB', true), 'other user').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_other_session, gc_user, true), 'other session').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide(l_id + 1000000, gc_session, gc_user, true), 'unknown id').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide(l_id, null, gc_user, true), 'no session').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, null, true), 'no user').to_equal('not_found');
    ut.expect(row_status(l_id), 'nothing changed').to_equal('pending');

    -- a row that was decided is not shown to another user either
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, 'BOB', false), 'decided row, other user').to_equal('not_found');
    ut.expect(row_status(l_id)).to_equal('approved');
  end test_decide_other_user_not_found;


  procedure test_decide_expired
  as
    l_id number := freeze('DECIDE_EXP');
  begin
    expire_now(l_id);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true), 'pending, time is over').to_equal('expired');
    ut.expect(row_status(l_id), 'decide does not approve').to_equal('pending');

    update uc_ai_tool_approvals set status = 'expired' where id = l_id;
    commit;
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true), 'status expired').to_equal('expired');
  end test_decide_expired;


  procedure test_decide_commits_independently
  as
    l_id   number := freeze('DECIDE_AUTO');
    l_desc uc_ai_tools.description%type;
  begin
    -- an open change of the caller
    update uc_ai_tools set description = 'rolled back' where code = gc_tool_prefix || 'DECIDE_AUTO';
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    rollback;

    ut.expect(row_status(l_id), 'the decision stays').to_equal('approved');
    select description into l_desc from uc_ai_tools where code = gc_tool_prefix || 'DECIDE_AUTO';
    ut.expect(l_desc, 'the change of the caller is gone').not_to_equal('rolled back');
  end test_decide_commits_independently;


  procedure test_apply_patches_approved_result_in_place
  as
    l_id     number := frozen_and_approved('PATCH', '{"invoice_id":42}');
    l_msgs   json_array_t := history('PATCH', l_id, 'call_77');
    l_before clob := treat(l_msgs.get(1) as json_object_t).to_clob;
    l_item   json_object_t;
  begin
    apply(l_msgs);

    -- the caller's own array holds the real result now
    ut.expect(g_runs, 'the tool ran').to_equal(1);
    ut.expect(json_value(nth_result(l_msgs), '$.ran'), 'real result').to_equal('PATCH');
    ut.expect(nth_result(l_msgs) not like '%approval_pending%', 'no placeholder left').to_be_true();

    -- only the result changed
    l_item := treat(treat(l_msgs.get(2) as json_object_t).get_array('content').get(0) as json_object_t);
    ut.expect(l_item.get_size).to_equal(4);
    ut.expect(l_item.get_string('type')).to_equal('tool_result');
    ut.expect(l_item.get_string('toolCallId')).to_equal('call_77');
    ut.expect(l_item.get_string('toolName')).to_equal(gc_tool_prefix || 'PATCH');
    -- the assistant message with the call is untouched
    ut.expect(treat(l_msgs.get(1) as json_object_t).to_clob, 'assistant message').to_equal(l_before);
    ut.expect(l_msgs.get_size).to_equal(3);

    -- the row
    <<row_loop>>
    for rec in (select a.status, a.resume_execution_id, a.tool_call_id, a.result from uc_ai_tool_approvals a where a.id = l_id) loop
      ut.expect(rec.status).to_equal('executed');
      ut.expect(rec.resume_execution_id).to_equal(g_exec_id);
      ut.expect(rec.tool_call_id, 'the call id is kept for the audit').to_equal('call_77');
      ut.expect(json_value(rec.result, '$.ran')).to_equal('PATCH');
    end loop row_loop;
  end test_apply_patches_approved_result_in_place;


  procedure test_apply_runs_call_once
  as
    l_id    number := frozen_and_approved('ONCE');
    l_msgs1 json_array_t := history('ONCE', l_id);
    l_msgs2 json_array_t := history('ONCE', l_id, 'call_2');
    l_first clob;
  begin
    apply(l_msgs1);
    ut.expect(g_runs, 'first apply').to_equal(1);
    l_first := nth_result(l_msgs1);

    -- the same history again (a placeholder is gone, nothing to do)
    apply(l_msgs1);
    ut.expect(g_runs, 'patched history').to_equal(1);

    -- a history that still holds the placeholder (an older copy): the stored result
    apply(l_msgs2);
    ut.expect(g_runs, 'second history: not a second run').to_equal(1);
    ut.expect(nth_result(l_msgs2), 'second history: the stored result').to_equal(l_first);
    ut.expect(row_status(l_id)).to_equal('executed');
    ut.expect(approval_rows('ONCE')).to_equal(1);
  end test_apply_runs_call_once;


  procedure test_apply_denied_patches_declined
  as
    l_id   number := freeze('DENIED');
    l_msgs json_array_t := history('DENIED', l_id);
  begin
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, false)).to_be_null();
    apply(l_msgs);

    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('denied');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The user declined this call. It did not run.');
    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(row_status(l_id)).to_equal('denied');
  end test_apply_denied_patches_declined;


  procedure test_apply_expires_pending
  as
    l_id   number := freeze('EXPIRES');
    l_msgs json_array_t := history('EXPIRES', l_id);
  begin
    expire_now(l_id);
    apply(l_msgs);

    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('expired');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The approval request expired. The call did not run.');
    ut.expect(row_status(l_id)).to_equal('expired');
    ut.expect(g_runs).to_equal(0);
  end test_apply_expires_pending;


  procedure test_apply_expired_approved_not_run
  as
    l_id   number := frozen_and_approved('EXP_APPR');
    l_msgs json_array_t := history('EXP_APPR', l_id);
  begin
    expire_now(l_id);
    apply(l_msgs);

    ut.expect(g_runs, 'an approved call that is too old does not run').to_equal(0);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('expired');
    ut.expect(row_status(l_id)).to_equal('expired');
  end test_apply_expired_approved_not_run;


  procedure test_apply_ignores_other_session
  as
    l_id    number := frozen_and_approved('SESSION');
    l_msgs1 json_array_t := history('SESSION', l_id);
    l_msgs2 json_array_t := history('SESSION', l_id);
    l_msgs3 json_array_t := history('SESSION', l_id);
  begin
    apply(l_msgs1, run_settings(p_session => gc_other_session));
    ut.expect(json_value(nth_result(l_msgs1), '$.status'), 'other session').to_equal('not_available');

    apply(l_msgs2, run_settings(p_user => 'BOB'));
    ut.expect(json_value(nth_result(l_msgs2), '$.status'), 'other user').to_equal('not_available');

    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(row_status(l_id), 'the request is not touched').to_equal('approved');

    -- the right session and user
    apply(l_msgs3);
    ut.expect(json_value(nth_result(l_msgs3), '$.ran'), 'control').to_equal('SESSION');
    ut.expect(g_runs).to_equal(1);
  end test_apply_ignores_other_session;


  procedure test_apply_tool_changed_fails
  as
    l_id   number := frozen_and_approved('CHANGED');
    l_msgs json_array_t := history('CHANGED', l_id);
  begin
    update uc_ai_tools set description = 'Another description' where code = gc_tool_prefix || 'CHANGED';
    commit;

    apply(l_msgs);
    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('failed');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The tool changed after the request. The call did not run.');
    ut.expect(row_status(l_id)).to_equal('failed');
    ut.expect(json_value(row_result(l_id), '$.message')).to_equal('The tool changed after the request. The call did not run.');
  end test_apply_tool_changed_fails;


  procedure test_apply_gate_closed_fails_no_raise
  as
    l_tool uc_ai_tools.id%type;
    l_id   number;
    l_msgs json_array_t;
  begin
    l_tool := register_client_tool('GATE', 'always');
    open_chat_turn('GATE');
    l_id := freeze('GATE', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();

    -- the turn of the chat is over: the client tool is not offered any more
    update uc_ai_chat_messages set turn_status = 'done' where session_id = gc_session;
    commit;

    l_msgs := history('GATE', l_id);
    apply(l_msgs);

    ut.expect(g_runs, 'the validator did not run').to_equal(0);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('failed');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The tool is not available. The call did not run.');
    ut.expect(row_status(l_id)).to_equal('failed');
  end test_apply_gate_closed_fails_no_raise;


  procedure test_apply_unknown_id_not_available
  as
    l_id    number := frozen_and_approved('KNOWN');
    l_other number;
    l_msgs  json_array_t := history('KNOWN', l_id + 1000000);
    l_wrong json_array_t;
  begin
    apply(l_msgs);
    ut.expect(json_value(nth_result(l_msgs), '$.status'), 'no row').to_equal('not_available');
    ut.expect(g_runs).to_equal(0);

    -- the id of a request for another tool
    l_other := frozen_and_approved('KNOWN_OTHER');
    l_wrong := history('KNOWN', l_other);
    apply(l_wrong);
    ut.expect(json_value(nth_result(l_wrong), '$.status'), 'other tool').to_equal('not_available');
    ut.expect(g_runs, 'neither tool ran').to_equal(0);
    ut.expect(row_status(l_other)).to_equal('approved');
    ut.expect(row_status(l_id)).to_equal('approved');
  end test_apply_unknown_id_not_available;


  procedure test_apply_veto_marks_failed
  as
    l_id   number := frozen_and_approved('VETO');
    l_msgs json_array_t := history('VETO', l_id);
  begin
    test_uc_ai_hook_stub.reset;
    test_uc_ai_hook_stub.g_tool_raise := true;
    uc_ai_agents_api.set_execution_hook('test_uc_ai_hook_stub');

    apply(l_msgs);

    ut.expect(test_uc_ai_hook_stub.g_tool_count, 'the hook was asked').to_equal(1);
    ut.expect(g_runs, 'the tool did not run').to_equal(0);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('failed');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The call was blocked. It did not run. Reason: stub tool veto');
    ut.expect(row_status(l_id)).to_equal('failed');
    ut.expect(json_value(row_result(l_id), '$.message')).to_be_like('%stub tool veto');
  end test_apply_veto_marks_failed;


  procedure test_apply_tool_error_marks_failed
  as
    l_tool uc_ai_tools.id%type;
    l_id   number;
    l_msgs json_array_t;
  begin
    l_tool := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_prefix || 'BOOM'
    , p_description        => 'A tool that fails'
    , p_function_call      => 'return test_uc_ai_tool_approval.boom(''BOOM'');'
    , p_json_schema        => json_object_t.parse(gc_empty_schema)
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_approval_mode      => 'always'
    );
    l_id := freeze('BOOM', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    l_msgs := history('BOOM', l_id);

    apply(l_msgs);

    ut.expect(g_runs, 'the tool ran and raised').to_equal(1);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('failed');
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The approved call failed.');
    ut.expect(nth_result(l_msgs) not like '%secret%', 'the error text is not for the model').to_be_true();
    ut.expect(row_status(l_id)).to_equal('failed');
    ut.expect(row_result(l_id) not like '%secret%', 'the row holds no error text either').to_be_true();

    -- a second history does not run the tool again
    l_msgs := history('BOOM', l_id);
    apply(l_msgs);
    ut.expect(g_runs, 'no second run').to_equal(1);
    ut.expect(json_value(nth_result(l_msgs), '$.message')).to_equal('The approved call failed.');
  end test_apply_tool_error_marks_failed;


  procedure test_apply_two_approvals_in_order
  as
    l_a    number := frozen_and_approved('ORDER_A');
    l_b    number := freeze('ORDER_B');
    l_msgs json_array_t := json_array_t();
  begin
    ut.expect(uc_ai_tool_approval.decide(l_b, gc_session, gc_user, false)).to_be_null();

    l_msgs.append(uc_ai_message_api.create_simple_user_message('Do both'));
    add_exchange(l_msgs, 'ORDER_A', l_a, 'call_a');
    add_exchange(l_msgs, 'ORDER_B', l_b, 'call_b');
    -- the same call twice in one history (a repeated call of one request)
    add_exchange(l_msgs, 'ORDER_A', l_a, 'call_c');

    apply(l_msgs);

    ut.expect(json_value(nth_result(l_msgs, 1), '$.ran'), 'first').to_equal('ORDER_A');
    ut.expect(json_value(nth_result(l_msgs, 2), '$.status'), 'second').to_equal('denied');
    ut.expect(nth_result(l_msgs, 3), 'third: the same result as the first').to_equal(nth_result(l_msgs, 1));
    ut.expect(g_runs, 'one run for the one approval').to_equal(1);
    ut.expect(row_status(l_a)).to_equal('executed');
    ut.expect(row_status(l_b)).to_equal('denied');
  end test_apply_two_approvals_in_order;


  procedure test_apply_pending_untouched
  as
    l_id   number := freeze('WAITING');
    l_msgs json_array_t := history('WAITING', l_id);
    l_text clob := l_msgs.to_clob;
  begin
    apply(l_msgs);
    ut.expect(l_msgs.to_clob, 'the history is as it was').to_equal(l_text);
    ut.expect(json_value(nth_result(l_msgs), '$.status')).to_equal('approval_pending');
    ut.expect(row_status(l_id)).to_equal('pending');
    ut.expect(g_runs).to_equal(0);
  end test_apply_pending_untouched;


  procedure test_apply_noop_without_placeholder
  as
    l_id    number := frozen_and_approved('NOOP');
    l_msgs  json_array_t := json_array_t();
    l_other json_array_t;
    l_text  clob;
  begin
    -- results that look like a placeholder but are none
    l_msgs.append(uc_ai_message_api.create_simple_user_message('hello'));
    add_exchange(l_msgs, 'NOOP', l_id, 'c1', '{"result":"ok"}');
    add_exchange(l_msgs, 'NOOP', l_id, 'c2', 'the text approval_pending is no JSON');
    add_exchange(l_msgs, 'NOOP', l_id, 'c3', '{"status":"approval_pending"}');
    add_exchange(l_msgs, 'NOOP', l_id, 'c4', '{"status":"approval_pending","approval_id":"17"}');
    add_exchange(l_msgs, 'NOOP', l_id, 'c5', '{"status":"done","approval_id":' || l_id || '}');
    add_exchange(l_msgs, 'NOOP', l_id, 'c6', '[{"status":"approval_pending","approval_id":' || l_id || '}]');
    l_text := l_msgs.to_clob;
    apply(l_msgs);
    ut.expect(l_msgs.to_clob, 'no placeholder: nothing changes').to_equal(l_text);
    ut.expect(g_runs).to_equal(0);
    ut.expect(row_status(l_id)).to_equal('approved');

    -- a real placeholder, but a run without a session or without a user
    l_other := history('NOOP', l_id);
    l_text := l_other.to_clob;
    apply(l_other, run_settings(p_session => null));
    ut.expect(l_other.to_clob, 'no session').to_equal(l_text);
    apply(l_other, run_settings(p_user => null));
    ut.expect(l_other.to_clob, 'no user').to_equal(l_text);
    ut.expect(g_runs).to_equal(0);
    ut.expect(row_status(l_id)).to_equal('approved');

    -- no history at all
    uc_ai_tool_approval.apply_decisions(null, run_settings);
    uc_ai_tool_approval.apply_decisions(json_array_t(), run_settings);
  end test_apply_noop_without_placeholder;


  procedure test_apply_running_stuck
  as
    l_id1   number := frozen_and_approved('STUCK1');
    l_id2   number := frozen_and_approved('STUCK2');
    l_msgs1 json_array_t := history('STUCK1', l_id1);
    l_msgs2 json_array_t := history('STUCK2', l_id2);
    l_old   number;
  begin
    -- claimed by a run that is over
    l_old := make_exec(gc_session);
    update uc_ai_agent_executions set status = 'failed', completed_at = systimestamp where id = l_old;
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = l_old where id = l_id1;
    -- claimed by a run that is going
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_id2;
    commit;

    apply(l_msgs1);
    ut.expect(json_value(nth_result(l_msgs1), '$.message'), 'run is over').to_equal('The approved call did not complete. It may not have run. Ask for it again.');
    ut.expect(row_status(l_id1)).to_equal('failed');

    apply(l_msgs2);
    ut.expect(json_value(nth_result(l_msgs2), '$.status'), 'run is going').to_equal('approval_pending');
    ut.expect(row_status(l_id2)).to_equal('running');
    ut.expect(g_runs).to_equal(0);
  end test_apply_running_stuck;


  procedure test_resume_bypass_needs_running_row
  as
    l_id1    number := freeze('BYPASS');
    l_id2    number := freeze('BYPASS', p_register => false, p_args => '{"n":2}');
    l_id3    number := freeze('BYPASS', p_register => false, p_args => '{"n":3}');
    l_id4    number := freeze('BYPASS', p_register => false, p_args => '{"n":4}');
    l_id5    number := freeze('BYPASS', p_register => false, p_args => '{"n":5}');
    l_id6    number := freeze('BYPASS', p_register => false, p_args => '{"n":6}');
    l_id7    number := freeze('BYPASS', p_register => false, p_args => '{"n":7}');
    l_tool   uc_ai_tools.id%type;
    l_other  number;
    l_result clob;

    function resume_call(p_id in number, p_suffix in varchar2 default 'BYPASS') return clob is
    begin
      return uc_ai_tools_api.execute_agent_tool(
        p_tool_code   => gc_tool_prefix || p_suffix
      , p_arguments   => json_object_t()
      , p_settings    => run_settings
      , p_approval_id => p_id
      );
    end resume_call;
  begin
    l_tool := register_tool('BYPASS_OTHER', 'always');

    -- pending
    ut.expect(is_unavailable(resume_call(l_id1)), 'pending').to_be_true();
    -- approved, but nobody claimed it
    update uc_ai_tool_approvals set status = 'approved' where id = l_id2;
    ut.expect(is_unavailable(resume_call(l_id2)), 'approved, not running').to_be_true();
    -- running, but for another tool
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_id3;
    ut.expect(is_unavailable(resume_call(l_id3, 'BYPASS_OTHER')), 'other tool').to_be_true();
    -- running, but the session of the row is not the session of the run
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id, session_id = gc_other_session where id = l_id4;
    ut.expect(is_unavailable(resume_call(l_id4)), 'other session').to_be_true();
    -- running, claimed by another execution
    l_other := make_exec(gc_session);
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = l_other where id = l_id5;
    ut.expect(is_unavailable(resume_call(l_id5)), 'other execution').to_be_true();
    -- this run and this tool, but the row is not claimed: executed (a replay), approved
    update uc_ai_tool_approvals set status = 'executed', resume_execution_id = g_exec_id where id = l_id6;
    ut.expect(is_unavailable(resume_call(l_id6)), 'executed').to_be_true();
    update uc_ai_tool_approvals set status = 'approved', resume_execution_id = g_exec_id where id = l_id7;
    ut.expect(is_unavailable(resume_call(l_id7)), 'approved, this execution').to_be_true();
    -- an id that does not exist, and a null id of no request
    ut.expect(is_unavailable(resume_call(l_id1 + 1000000)), 'no row').to_be_true();
    ut.expect(is_unavailable(resume_call(0)), 'zero').to_be_true();

    ut.expect(g_runs, 'the tool body never ran').to_equal(0);
    ut.expect(approval_rows('BYPASS'), 'no new request').to_equal(7);

    -- control: the row this run claimed, for this tool, opens the gate (the tool
    -- has the mode always, and still runs)
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_id1;
    l_result := resume_call(l_id1);
    ut.expect(json_value(l_result, '$.ran'), 'control').to_equal('BYPASS');
    ut.expect(g_runs).to_equal(1);

    -- the other gates still apply: a tool that is not offered gets no run either
    update uc_ai_tools set active = 0 where code = gc_tool_prefix || 'BYPASS';
    ut.expect(is_unavailable(resume_call(l_id1)), 'tool is off').to_be_true();
    ut.expect(g_runs).to_equal(1);
  end test_resume_bypass_needs_running_row;


  procedure test_close_unresumed_marks_failed
  as
    l_approved number := frozen_and_approved('CLOSE_A');
    l_pending  number := freeze('CLOSE_P');
    l_executed number := freeze('CLOSE_E');
    l_running  number := freeze('CLOSE_R');
    l_other    number := freeze('CLOSE_O');
  begin
    update uc_ai_tool_approvals set status = 'executed', result = '{"ran":"E"}' where id = l_executed;
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_running;
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id + 1000000 where id = l_other;
    -- the execution of the resume turn is over
    commit;
    end_exec(g_exec_id);

    uc_ai_tool_approval.close_unresumed(l_approved, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_pending, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_executed, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_running, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_other, g_exec_id);

    ut.expect(row_status(l_approved), 'approved, never run').to_equal('failed');
    ut.expect(json_value(row_result(l_approved), '$.message')).to_equal('The approved call was not found in the conversation. It did not run.');
    ut.expect(row_status(l_pending), 'pending stays').to_equal('pending');
    ut.expect(row_status(l_executed), 'executed stays').to_equal('executed');
    ut.expect(json_value(row_result(l_executed), '$.ran'), 'result stays').to_equal('E');
    ut.expect(row_status(l_running), 'running under this execution').to_equal('failed');
    ut.expect(json_value(row_result(l_running), '$.message')).to_equal('The approved call did not complete. It may not have run. Ask for it again.');
    ut.expect(row_status(l_other), 'running under another execution stays').to_equal('running');

    -- an unknown id is no error
    uc_ai_tool_approval.close_unresumed(l_approved + 1000000, g_exec_id);
    uc_ai_tool_approval.close_unresumed(null, null);
  end test_close_unresumed_marks_failed;


  procedure test_executed_calls_shape
  as
    l_ok     number := frozen_and_approved('CALLS_OK', '{"invoice_id":42}');
    l_denied number := freeze('CALLS_DENIED');
    l_msgs   json_array_t := history('CALLS_OK', l_ok, 'call_9');
    l_calls  json_array_t;
    l_call   json_object_t;
  begin
    ut.expect(uc_ai_tool_approval.decide(l_denied, gc_session, gc_user, false)).to_be_null();
    ut.expect(uc_ai_tool_approval.executed_calls(g_exec_id).get_size, 'before the resume').to_equal(0);

    apply(l_msgs);
    apply(history('CALLS_DENIED', l_denied));

    l_calls := uc_ai_tool_approval.executed_calls(g_exec_id);
    ut.expect(l_calls.get_size, 'only the executed call').to_equal(1);
    l_call := treat(l_calls.get(0) as json_object_t);
    ut.expect(l_call.get_string('name')).to_equal(gc_tool_prefix || 'CALLS_OK');
    ut.expect(l_call.get_string('toolCallId')).to_equal('call_9');
    ut.expect(l_call.get_object('args').get_number('invoice_id'), 'args are an object').to_equal(42);
    ut.expect(l_call.get_object('output').get_string('ran'), 'output is an object').to_equal('CALLS_OK');

    ut.expect(uc_ai_tool_approval.executed_calls(g_exec_id + 1000000).get_size, 'other execution').to_equal(0);
    ut.expect(uc_ai_tool_approval.executed_calls(null).get_size, 'no execution').to_equal(0);
  end test_executed_calls_shape;


  procedure test_apply_client_tool_queued
  as
    l_tool  uc_ai_tools.id%type;
    l_id    number;
    l_msgs  json_array_t;
    l_calls json_array_t;
  begin
    l_tool := register_client_tool('CLIENT_RESUME', 'always');
    open_chat_turn('CLIENT_RESUME');
    l_id := freeze('CLIENT_RESUME', p_register => false, p_args => '{"x":1}');
    ut.expect(g_runs, 'the validator did not run while the call waited').to_equal(0);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();

    -- the resume turn: the chat turn is open
    l_msgs := history('CLIENT_RESUME', l_id);
    apply(l_msgs);

    ut.expect(g_runs, 'the validator ran').to_equal(1);
    ut.expect(json_value(nth_result(l_msgs), '$.status'), 'queued for the browser').to_equal('queued');
    ut.expect(row_status(l_id)).to_equal('executed');

    l_calls := uc_ai_tool_approval.executed_calls(g_exec_id);
    ut.expect(l_calls.get_size).to_equal(1);
    ut.expect(treat(l_calls.get(0) as json_object_t).get_object('output').get_string('status')).to_equal('queued');
    ut.expect(treat(l_calls.get(0) as json_object_t).get_object('args').get_number('x')).to_equal(1);
  end test_apply_client_tool_queued;


  -- A call of generate_text with the wire mock: the context of the run carries the
  -- session, the execution and the user, the history holds the placeholder
  function call_anthropic(
    p_msgs in json_array_t
  ) return json_object_t
  as
  begin
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    uc_ai_test_http_mock.reset;
    uc_ai_test_http_mock.enqueue(
      '{"id":"msg_x","type":"message","role":"assistant","model":"claude-test","content":[{"type":"text","text":"Done."}],'
      || '"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":3,"output_tokens":2}}'
    );
    return uc_ai.generate_text(
      p_messages => p_msgs
    , p_provider => uc_ai.c_provider_anthropic
    , p_model    => uc_ai_anthropic.c_model_claude_4_5_haiku
    , p_config   => test_uc_ai_wire.config('{"g_enable_tools":true,"g_tool_tags":["' || gc_tool_tag || '"]}')
    );
  end call_anthropic;


  procedure test_dispatch_hook_integration
  as
    l_id     number := frozen_and_approved('DISPATCH', '{"invoice_id":42}');
    l_msgs   json_array_t := history('DISPATCH', l_id);
    l_result json_object_t;
    l_req    clob;
  begin
    set_run_context;
    l_result := call_anthropic(l_msgs);

    ut.expect(g_runs, 'the call ran once').to_equal(1);
    ut.expect(uc_ai_test_http_mock.request_count).to_equal(1);
    l_req := uc_ai_test_http_mock.request(1).body;
    -- the provider got the real result, never the placeholder
    ut.expect(l_req like '%DISPATCH%ran%', 'request holds the result').to_be_true();
    ut.expect(l_req not like '%approval_pending%', 'request holds no placeholder').to_be_true();
    -- the history the provider returns holds the patched result (it is stored for the next turn)
    ut.expect(nth_result(l_result.get_array('messages')) not like '%approval_pending%', 'returned history').to_be_true();
    ut.expect(json_value(nth_result(l_result.get_array('messages')), '$.ran'), 'returned history: result').to_equal('DISPATCH');
    ut.expect(row_status(l_id)).to_equal('executed');

    -- the next turn of the conversation sends the history that was returned: no second run
    l_msgs := l_result.get_array('messages');
    l_msgs.append(uc_ai_message_api.create_simple_user_message('And now?'));
    l_result := call_anthropic(l_msgs);
    ut.expect(g_runs, 'no second run in the next turn').to_equal(1);
  end test_dispatch_hook_integration;


  procedure test_dispatch_hook_needs_session
  as
    l_id     number := frozen_and_approved('DISPATCH_NOSESS');
    l_msgs   json_array_t := history('DISPATCH_NOSESS', l_id);
    l_result json_object_t;
    l_req    clob;
  begin
    -- no execution context: the settings carry no session
    uc_ai.clear_exec_context;
    l_result := call_anthropic(l_msgs);

    l_req := uc_ai_test_http_mock.request(1).body;
    ut.expect(g_runs).to_equal(0);
    ut.expect(l_req like '%approval_pending%', 'the placeholder goes to the provider as it is').to_be_true();
    ut.expect(row_status(l_id)).to_equal('approved');
  end test_dispatch_hook_needs_session;


  -- ==========================================================================
  -- Follow-up of the review
  -- ==========================================================================

  -- a tool with its own body: p_function is the name of a fixture function
  function register_custom(
    p_suffix   in varchar2
  , p_function in varchar2
  , p_mode     in varchar2 default 'always'
  , p_target   in varchar2 default 'server'
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_prefix || p_suffix
    , p_description        => 'Tool approval test tool'
    , p_function_call      => 'return test_uc_ai_tool_approval.' || p_function || '(''' || p_suffix || ''');'
    , p_json_schema        => json_object_t.parse(gc_empty_schema)
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_execution_target   => p_target
    , p_approval_mode      => p_mode
    );
  end register_custom;

  -- the context of the run as the code of a tool would read it
  function ctx_approver return varchar2
  as
    l_ctx uc_ai.t_exec_context := uc_ai.get_exec_context;
  begin
    return l_ctx.approver;
  end ctx_approver;

  function ctx_user return varchar2
  as
    l_ctx uc_ai.t_exec_context := uc_ai.get_exec_context;
  begin
    return l_ctx.acting_user;
  end ctx_user;

  function settings_approver return varchar2
  as
    l_set uc_ai_settings.t_settings := uc_ai_settings.build_from_globals;
  begin
    return l_set.ctx_approver;
  end settings_approver;

  function write_rows return pls_integer
  as
    l_cnt pls_integer;
  begin
    select count(*) into l_cnt from uc_ai_chat_messages where session_id = gc_write_session;
    return l_cnt;
  end write_rows;

  -- An execution that carries the resume turn: committed, so that other
  -- transactions see it
  function committed_exec return number
  as
    l_id number := make_exec(gc_session);
  begin
    commit;
    return l_id;
  end committed_exec;

  procedure test_turn_rollback_not_executed
  as
    l_tool   uc_ai_tools.id%type;
    l_id     number;
    l_resume number;
    l_msgs   json_array_t;
  begin
    l_tool   := register_custom('TURN_RB', 'ran_write');
    l_id     := freeze('TURN_RB', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    l_resume := committed_exec;

    -- the resume turn: the tool runs and writes, the row says executed
    savepoint turn_start;
    l_msgs := history('TURN_RB', l_id);
    apply(l_msgs, run_settings(p_exec_id => l_resume));
    ut.expect(g_runs, 'the tool ran').to_equal(1);
    ut.expect(write_rows, 'the tool wrote').to_equal(1);
    ut.expect(row_status(l_id), 'inside the turn').to_equal('executed');
    ut.expect(json_value(nth_result(l_msgs), '$.ran'), 'the model gets the result').to_equal('TURN_RB');

    -- the turn fails and is rolled back
    rollback to savepoint turn_start;
    ut.expect(write_rows, 'the write is gone').to_equal(0);
    ut.expect(row_status(l_id), 'the row is NOT executed').to_equal('running');
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, gc_tool_prefix || 'TURN_RB', gc_user), 'no prior use').to_be_false();
    ut.expect(row_result(l_id), 'no result is stored').to_be_null();

    -- while the claiming execution still runs, nothing is decided about the row
    l_msgs := history('TURN_RB', l_id);
    apply(l_msgs, run_settings(p_exec_id => g_exec_id));
    ut.expect(json_value(nth_result(l_msgs), '$.status'), 'claimer still runs').to_equal('approval_pending');
    ut.expect(row_status(l_id)).to_equal('running');

    -- the execution of the failed turn is over: the next turn fails the row
    end_exec(l_resume);
    l_msgs := history('TURN_RB', l_id);
    apply(l_msgs, run_settings(p_exec_id => g_exec_id));
    ut.expect(json_value(nth_result(l_msgs), '$.message'), 'did not complete')
      .to_equal('The approved call did not complete. It may not have run. Ask for it again.');
    ut.expect(row_status(l_id)).to_equal('failed');
    ut.expect(g_runs, 'the tool did not run again').to_equal(1);
    ut.expect(write_rows).to_equal(0);
  end test_turn_rollback_not_executed;


  procedure test_turn_commit_keeps_executed
  as
    l_tool   uc_ai_tools.id%type;
    l_id     number;
    l_resume number;
    l_msgs   json_array_t;
  begin
    l_tool := register_custom('TURN_OK', 'ran_write');
    l_id := freeze('TURN_OK', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    l_resume := committed_exec;

    l_msgs := history('TURN_OK', l_id);
    apply(l_msgs, run_settings(p_exec_id => l_resume));
    commit;

    ut.expect(row_status(l_id)).to_equal('executed');
    ut.expect(write_rows).to_equal(1);
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, gc_tool_prefix || 'TURN_OK', gc_user), 'prior use').to_be_true();

    -- the committed result is replayed, never run again
    l_msgs := history('TURN_OK', l_id);
    apply(l_msgs, run_settings(p_exec_id => l_resume));
    ut.expect(g_runs).to_equal(1);
    ut.expect(json_value(nth_result(l_msgs), '$.ran')).to_equal('TURN_OK');
  end test_turn_commit_keeps_executed;


  procedure test_open_turn_row_is_not_waited_for
  as
    l_tool   uc_ai_tools.id%type;
    l_id     number;
    l_resume number;
    l_msgs   json_array_t;
  begin
    l_tool := register_custom('TURN_LOCK', 'ran_write');
    l_id := freeze('TURN_LOCK', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, true)).to_be_null();
    l_resume := committed_exec;

    -- the turn changed the row and did not commit: it holds the row lock
    l_msgs := history('TURN_LOCK', l_id);
    apply(l_msgs, run_settings(p_exec_id => l_resume));
    ut.expect(row_status(l_id), 'changed in this transaction').to_equal('executed');

    -- the autonomous transactions must not wait for this transaction (a deadlock).
    -- The execution is over, so the closing looks at the row and has to skip it.
    end_exec_apart(l_resume);
    uc_ai_tool_approval.close_unresumed(l_id, l_resume);
    ut.expect(row_status(l_id), 'close_unresumed skipped the locked row').to_equal('executed');
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, false), 'decide on it').to_equal('already_decided');

    -- the turn is rolled back: the row is "running" and the closing fails it
    rollback;
    ut.expect(row_status(l_id)).to_equal('running');
    uc_ai_tool_approval.close_unresumed(l_id, l_resume);
    ut.expect(row_status(l_id), 'closed after the rollback').to_equal('failed');
    ut.expect(json_value(row_result(l_id), '$.message'))
      .to_equal('The approved call did not complete. It may not have run. Ask for it again.');
  end test_open_turn_row_is_not_waited_for;


  procedure test_tool_body_has_no_approver
  as
    l_tool  uc_ai_tools.id%type;
    l_id    number;
    l_msgs  json_array_t;
    l_error pls_integer := 0;
    l_res   clob;
  begin
    l_tool := register_custom('SPY', 'spy', 'never');
    l_tool := register_custom('SPY_BOOM', 'spy_boom', 'never');
    l_tool := register_custom('SPY_APPROVED', 'spy', 'always');
    l_tool := register_custom('SPY_CLIENT', 'spy_validator', 'never', 'client');
    open_chat_turn('SPY_CLIENT');

    -- control: the run has the approver and the user
    ut.expect(ctx_approver, 'before').to_equal(gc_approver);

    -- a server tool
    l_res := call_alice('SPY');
    ut.expect(json_value(l_res, '$.ran'), 'result').to_equal('SPY');
    ut.expect(g_spy_calls).to_equal(1);
    ut.expect(g_spy_approver, 'context in the body').to_be_null();
    ut.expect(g_spy_set_approver, 'build_from_globals in the body').to_be_null();
    ut.expect(g_spy_user, 'acting user stays').to_equal(gc_user);
    ut.expect(ctx_approver, 'restored after the body').to_equal(gc_approver);
    ut.expect(ctx_user, 'user after the body').to_equal(gc_user);
    ut.expect(settings_approver, 'settings after the body').to_equal(gc_approver);

    -- a client tool (the validator)
    l_res := call_alice('SPY_CLIENT');
    ut.expect(json_value(l_res, '$.status'), 'validator result').to_equal('queued');
    ut.expect(g_spy_calls).to_equal(2);
    ut.expect(g_spy_approver, 'validator').to_be_null();
    ut.expect(ctx_approver, 'restored after the validator').to_equal(gc_approver);

    -- a body that raises: the context is back as well
    begin
      l_res := call_alice('SPY_BOOM');
      ut.fail('the body must raise');
    exception
      when others then
        l_error := sqlcode;
    end;
    ut.expect(l_error, 'the body raised').to_equal(-20124);
    ut.expect(g_spy_calls).to_equal(3);
    ut.expect(g_spy_approver, 'body that raises').to_be_null();
    ut.expect(ctx_approver, 'restored after an error').to_equal(gc_approver);

    -- the resume of an approved call runs the body without the approver as well
    g_spy_approver := 'unset';
    l_id := frozen_and_approved('SPY_APPROVED', p_register => false);
    l_msgs := history('SPY_APPROVED', l_id);
    apply(l_msgs);
    ut.expect(g_spy_calls, 'the resume ran the body').to_equal(4);
    ut.expect(g_spy_approver, 'resume').to_be_null();
    ut.expect(ctx_approver, 'restored after the resume').to_equal(gc_approver);
  end test_tool_body_has_no_approver;


  procedure test_resume_needs_same_arguments
  as
    l_id   number := freeze('SAME_ARGS', '{"a":1,"b":{"c":2}}');

    function resume_with(p_args in clob, p_id in number) return clob is
    begin
      return uc_ai_tools_api.execute_agent_tool(
        p_tool_code   => gc_tool_prefix || 'SAME_ARGS'
      , p_arguments   => json_object_t.parse(p_args)
      , p_settings    => run_settings
      , p_approval_id => p_id
      );
    end resume_with;
  begin
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_id;

    ut.expect(is_unavailable(resume_with('{"a":2,"b":{"c":2}}', l_id)), 'other value').to_be_true();
    ut.expect(is_unavailable(resume_with('{"a":1,"b":{"c":3}}', l_id)), 'other nested value').to_be_true();
    ut.expect(is_unavailable(resume_with('{"a":1}', l_id)), 'missing argument').to_be_true();
    ut.expect(is_unavailable(resume_with('{"a":1,"b":{"c":2},"d":3}', l_id)), 'extra argument').to_be_true();
    ut.expect(is_unavailable(resume_with('{}', l_id)), 'no arguments').to_be_true();
    ut.expect(g_runs, 'the tool body did not run').to_equal(0);

    -- the same arguments: the order of keys does not matter, the run context is not an argument
    ut.expect(json_value(resume_with('{"b":{"c":2},"a":1}', l_id), '$.ran'), 'other key order').to_equal('SAME_ARGS');
    ut.expect(
      json_value(resume_with('{"a":1,"b":{"c":2},"' || uc_ai.c_run_context_key || '":{"x":"y"}}', l_id), '$.ran')
    , 'with the run context').to_equal('SAME_ARGS');
    ut.expect(g_runs).to_equal(2);

    -- is_resuming directly: no arguments are the empty object
    ut.expect(uc_ai_tool_approval.is_resuming(l_id, gc_tool_prefix || 'SAME_ARGS', g_exec_id, '{"a":1,"b":{"c":2}}')).to_be_true();
    ut.expect(uc_ai_tool_approval.is_resuming(l_id, gc_tool_prefix || 'SAME_ARGS', g_exec_id, '{"a":1}')).to_be_false();
    ut.expect(uc_ai_tool_approval.is_resuming(l_id, gc_tool_prefix || 'SAME_ARGS', g_exec_id, null)).to_be_false();
    ut.expect(uc_ai_tool_approval.is_resuming(l_id, gc_tool_prefix || 'SAME_ARGS', g_exec_id, 'no json')).to_be_false();
  end test_resume_needs_same_arguments;


  procedure test_failure_result_marks_failed
  as
    l_tool  uc_ai_tools.id%type;
    l_id1   number;
    l_id2   number;
    l_id3   number;
    l_msgs1 json_array_t;
    l_msgs2 json_array_t;
    l_msgs3 json_array_t;
    l_msgs4 json_array_t;
    l_again json_array_t;
  begin
    l_tool := register_custom('FAIL_ERR', 'ran_error');
    l_tool := register_custom('FAIL_REF', 'ran_refused');
    l_tool := register_custom('FAIL_CLIENT', 'reject_validator', 'always', 'client');
    -- a tool with first_use_per_session: a failed call must not unlock it
    l_tool := register_custom('FAIL_FIRST', 'ran_error', 'first_use_per_session');
    open_chat_turn('FAIL_CLIENT');

    l_id1 := frozen_and_approved('FAIL_ERR', p_register => false);
    l_id2 := freeze('FAIL_REF', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id2, gc_session, gc_user, true)).to_be_null();
    l_id3 := freeze('FAIL_CLIENT', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id3, gc_session, gc_user, true)).to_be_null();

    l_msgs1 := history('FAIL_ERR', l_id1);
    l_msgs2 := history('FAIL_REF', l_id2);
    l_msgs3 := history('FAIL_CLIENT', l_id3);
    apply(l_msgs1);
    apply(l_msgs2);
    apply(l_msgs3);

    -- the model gets the real result of the tool
    ut.expect(json_value(nth_result(l_msgs1), '$.error'), 'error result').to_equal('nothing found for FAIL_ERR');
    ut.expect(json_value(nth_result(l_msgs2), '$.status'), 'refused result').to_equal('refused');
    ut.expect(json_value(nth_result(l_msgs3), '$.status'), 'rejected by the validator').to_equal('rejected');
    ut.expect(json_value(nth_result(l_msgs3), '$.reason')).to_equal('The call is not valid.');
    ut.expect(g_runs, 'the tools ran').to_equal(3);

    -- the rows are failed, with the result as it was
    ut.expect(row_status(l_id1)).to_equal('failed');
    ut.expect(row_status(l_id2)).to_equal('failed');
    ut.expect(row_status(l_id3)).to_equal('failed');
    ut.expect(json_value(row_result(l_id3), '$.status')).to_equal('rejected');
    ut.expect(uc_ai_tool_approval.executed_calls(g_exec_id).get_size, 'executed_calls lists no failure').to_equal(0);

    -- a failed call is no success for the replay: the stored result comes back, no second run
    l_again := history('FAIL_ERR', l_id1);
    apply(l_again);
    ut.expect(json_value(nth_result(l_again), '$.error')).to_equal('nothing found for FAIL_ERR');
    ut.expect(g_runs, 'no second run').to_equal(3);

    -- and it unlocks no first use
    l_id1 := freeze('FAIL_FIRST', p_register => false);
    ut.expect(uc_ai_tool_approval.decide(l_id1, gc_session, gc_user, true)).to_be_null();
    l_msgs4 := history('FAIL_FIRST', l_id1);
    apply(l_msgs4);
    ut.expect(row_status(l_id1)).to_equal('failed');
    ut.expect(uc_ai_tool_approval.has_prior_use(gc_session, gc_tool_prefix || 'FAIL_FIRST', gc_user), 'no prior use').to_be_false();
    ut.expect(status_of(call_alice('FAIL_FIRST', '{"again":true}')), 'the next call needs approval again').to_equal('approval_pending');
  end test_failure_result_marks_failed;


  procedure test_apply_needs_same_approver
  as
    l_id   number := frozen_and_approved('APPROVER');
    l_msgs json_array_t := history('APPROVER', l_id);
    l_text clob := l_msgs.to_clob;
  begin
    apply(l_msgs, run_settings(p_approver => null));
    ut.expect(l_msgs.to_clob, 'no approver').to_equal(l_text);
    apply(l_msgs, run_settings(p_approver => 'another_approver'));
    ut.expect(l_msgs.to_clob, 'another approver').to_equal(l_text);
    ut.expect(g_runs).to_equal(0);
    ut.expect(row_status(l_id), 'the row is not claimed').to_equal('approved');

    -- the run of the approver of the request
    apply(l_msgs);
    ut.expect(json_value(nth_result(l_msgs), '$.ran'), 'control').to_equal('APPROVER');
    ut.expect(g_runs).to_equal(1);
  end test_apply_needs_same_approver;


  procedure test_decide_refreshes_deadline
  as
    l_id1   number := freeze('DEADLINE');
    l_id2   number := freeze('DEADLINE', p_register => false, p_args => '{"n":2}');
    l_msgs  json_array_t;
    l_old   timestamp;
    l_after timestamp;
    l_now   timestamp;
  begin
    -- the request is old and its time is almost over
    update uc_ai_tool_approvals
       -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
       set expires_at = cast(systimestamp as timestamp) + numtodsinterval(5, 'second')
         , created_at = created_at - numtodsinterval(uc_ai_tool_approval.c_ttl_minutes + 1, 'minute')
     where id in (l_id1, l_id2);
    commit;

    select expires_at into l_old from uc_ai_tool_approvals where id = l_id2;

    ut.expect(uc_ai_tool_approval.decide(l_id1, gc_session, gc_user, true), 'approve').to_be_null();
    ut.expect(uc_ai_tool_approval.decide(l_id2, gc_session, gc_user, false), 'deny').to_be_null();

    l_now := cast(systimestamp as timestamp); -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
    select expires_at into l_after from uc_ai_tool_approvals where id = l_id1;
    ut.expect(l_after > l_now + numtodsinterval(uc_ai_tool_approval.c_ttl_minutes - 1, 'minute'), 'fresh deadline').to_be_true();
    select expires_at into l_after from uc_ai_tool_approvals where id = l_id2;
    ut.expect(l_after, 'a denial keeps the old deadline').to_equal(l_old);

    -- the approval of an old request still runs: the new deadline counts
    l_msgs := history('DEADLINE', l_id1);
    apply(l_msgs);
    ut.expect(json_value(nth_result(l_msgs), '$.ran'), 'runs').to_equal('DEADLINE');
    ut.expect(row_status(l_id1)).to_equal('executed');
  end test_decide_refreshes_deadline;


  -- ==========================================================================
  -- S2-5: pending requests for the browser
  -- ==========================================================================

  -- One request row, inserted by hand (no commit: the test rolls back). The time
  -- to expiry is given in minutes, a negative number makes an expired row.
  function insert_row(
    p_tool     in varchar2
  , p_status   in varchar2
  , p_session  in varchar2 default gc_session
  , p_user     in varchar2 default gc_user
  , p_approver in varchar2 default gc_approver
  , p_minutes  in number   default 60
  , p_args     in clob     default '{}'
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_tool_approvals (
      session_id, execution_id, tool_code, tool_updated_at, arguments, acting_user, approver, status, expires_at
    ) values (
      p_session, g_exec_id, p_tool, systimestamp, p_args, p_user, p_approver, p_status
    , cast(systimestamp as timestamp) + numtodsinterval(p_minutes, 'minute') -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
    )
    returning id into l_id;
    return l_id;
  end insert_row;

  -- 'id,id' of the approvals in the list, in order; 'none' for an empty list
  function ids_of(p_list in json_array_t) return varchar2
  as
    l_text varchar2(1000 char);
  begin
    <<item_loop>>
    for i in 0 .. p_list.get_size - 1 loop
      l_text := l_text || case when i > 0 then ',' end
                || treat(p_list.get(i) as json_object_t).get_number('approvalId');
    end loop item_loop;
    return coalesce(l_text, 'none');
  end ids_of;

  procedure test_pending_approvals_only_owner_unexpired
  as
    l_other  number; -- the ids of the rows that must not be listed are not needed
    l_own_a  number;
    l_own_b  number;
    l_list   json_array_t;
    l_item   json_object_t;
    l_keys   json_key_list;
    l_span   interval day to second;
    l_minutes number;
  begin
    l_other := register_tool('PEND_A');
    l_own_a := insert_row(gc_tool_prefix || 'PEND_A', 'pending', p_args => '{"invoice_id":42}');
    -- no tool row: the description is left out
    l_own_b := insert_row(gc_tool_prefix || 'PEND_GONE', 'pending', p_args => '{ "b" : 2 }');

    -- rows that must never be listed
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'pending', p_user => 'BOB');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'pending', p_session => gc_other_session);
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'pending', p_minutes => -1);
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'approved');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'denied');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'executed');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'expired');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'failed');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'running');
    l_other := insert_row(gc_tool_prefix || 'PEND_A', 'pending', p_approver => 'other_app');

    l_list := uc_ai_tool_approval.pending_approvals(gc_session, gc_user, gc_approver);
    ut.expect(ids_of(l_list), 'own pending, unexpired, approver of the chat; oldest first')
      .to_equal(to_char(l_own_a) || ',' || to_char(l_own_b));

    -- shape
    l_item := treat(l_list.get(0) as json_object_t);
    l_keys := l_item.get_keys;
    ut.expect(l_keys.count, 'six members').to_equal(6);
    ut.expect(l_keys(1) || ',' || l_keys(2) || ',' || l_keys(3) || ',' || l_keys(4) || ',' || l_keys(5) || ',' || l_keys(6))
      .to_equal('approvalId,toolCode,toolDescription,arguments,createdAt,expiresAt');
    ut.expect(l_item.get_string('toolCode')).to_equal(gc_tool_prefix || 'PEND_A');
    ut.expect(l_item.get_string('toolDescription'), 'developer text').to_equal('Tool approval test tool');
    ut.expect(l_item.get('arguments').is_string, 'arguments are a string').to_be_true();
    ut.expect(l_item.get_string('arguments'), 'as stored').to_equal('{"invoice_id":42}');
    ut.expect(regexp_like(l_item.get_string('createdAt'), '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{2}:[0-9]{2}$'), 'ISO 8601 with offset').to_be_true();
    ut.expect(regexp_like(l_item.get_string('expiresAt'), '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{2}:[0-9]{2}$'), 'ISO 8601 with offset').to_be_true();
    l_span := to_timestamp_tz(l_item.get_string('expiresAt'), 'YYYY-MM-DD"T"HH24:MI:SSTZH:TZM')
            - to_timestamp_tz(l_item.get_string('createdAt'), 'YYYY-MM-DD"T"HH24:MI:SSTZH:TZM');
    l_minutes := extract(hour from l_span) * 60 + extract(minute from l_span);
    ut.expect(l_minutes, 'expires about an hour after the request').to_be_between(55, 61);

    -- no tool row: no description member
    l_item := treat(l_list.get(1) as json_object_t);
    ut.expect(l_item.has('toolDescription'), 'the tool is gone').to_be_false();
    ut.expect(l_item.get_string('arguments')).to_equal('{ "b" : 2 }');

    -- without an approver filter the row of the other approver is listed too
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, gc_user).get_size, 'every approver').to_equal(3);

    -- other session and other user see their own rows only
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_other_session, gc_user, gc_approver).get_size, 'other session').to_equal(1);
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, 'BOB', gc_approver).get_size, 'other user').to_equal(1);
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, 'CAROL', gc_approver).get_size, 'a user without requests').to_equal(0);

    -- nothing is read without a session or a user
    ut.expect(uc_ai_tool_approval.pending_approvals(null, gc_user, gc_approver).get_size, 'no session').to_equal(0);
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, null, gc_approver).get_size, 'no user').to_equal(0);
  end test_pending_approvals_only_owner_unexpired;

  procedure test_pending_approvals_leaves_decided_rows
  as
    l_id   number := freeze('PEND_D');
    l_list json_array_t;
  begin
    l_list := uc_ai_tool_approval.pending_approvals(gc_session, gc_user, gc_approver);
    ut.expect(ids_of(l_list), 'the frozen call waits').to_equal(to_char(l_id));
    ut.expect(uc_ai_tool_approval.decide(l_id, gc_session, gc_user, false), 'deny').to_be_null();
    ut.expect(ids_of(uc_ai_tool_approval.pending_approvals(gc_session, gc_user, gc_approver)), 'a decided request is gone').to_equal('none');
  end test_pending_approvals_leaves_decided_rows;


  -- ==========================================================================
  -- S2-5: the chat job. execute_agent_job runs here directly (no scheduler job):
  -- a plain workflow agent with a PL/SQL step is the agent, so no model is called.
  -- The user row is committed, the job commits, purge_committed cleans up.
  -- ==========================================================================

  function chat_user_row(
    p_agent_code  in varchar2
  , p_approval_id in number   default null
  , p_status      in varchar2 default 'pending'
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_messages (
      session_id, role, content, agent_code, agent_request_params, turn_status, approval_id, created_by
    ) values (
      gc_session, 'user', 'resume', p_agent_code, '{}', p_status, p_approval_id, gc_user
    )
    returning id into l_id;
    commit;
    return l_id;
  end chat_user_row;

  function turn_status_of(p_id in number) return varchar2
  as
    l_status uc_ai_chat_messages.turn_status%type;
  begin
    select m.turn_status into l_status from uc_ai_chat_messages m where m.id = p_id;
    return l_status;
  end turn_status_of;

  procedure test_chat_job_passes_user_and_approver
  as
    l_turn number := chat_user_row(gc_plain_code);
  begin
    uc_ai_chat.execute_agent_job(l_turn);

    ut.expect(turn_status_of(l_turn), 'the turn ran').to_equal('done');
    ut.expect(g_seen('plain').ctx_acting_user, 'the user of the user row, not the database user').to_equal(gc_user);
    ut.expect(g_seen('plain').ctx_approver, 'the chat is the approver').to_equal('uc_ai_chat');
    ut.expect(g_seen('plain').ctx_approver).to_equal(uc_ai_chat_client.c_approver);
  end test_chat_job_passes_user_and_approver;

  procedure test_chat_job_closes_unresumed_approval
  as
    l_approved number := frozen_and_approved('JOB_CLOSE');
    l_pending  number := freeze('JOB_PENDING');
    l_plain    number := freeze('JOB_PLAIN');
    l_turn     number;
  begin
    -- the agent has no history, so nothing can resume the approved call
    l_turn := chat_user_row(gc_plain_code, l_approved);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(turn_status_of(l_turn), 'the turn itself is fine').to_equal('done');
    ut.expect(row_status(l_approved), 'approved, no run claimed it: closed').to_equal('failed');
    ut.expect(json_value(row_result(l_approved), '$.message')).to_equal('The approved call was not found in the conversation. It did not run.');

    -- a request that is still pending is left as it is, and a turn without an approval closes nothing
    l_turn := chat_user_row(gc_plain_code, l_pending);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(row_status(l_pending), 'pending stays').to_equal('pending');
    l_turn := chat_user_row(gc_plain_code);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(row_status(l_plain), 'a normal turn does not touch requests').to_equal('pending');
  end test_chat_job_closes_unresumed_approval;

  procedure test_chat_job_error_leaves_decided_request
  as
    l_approved number := frozen_and_approved('JOB_ERR');
    l_running  number := frozen_and_approved('JOB_ERR_RUN');
    l_turn     number;
  begin
    -- a request that another run claimed, and that run is still going (g_exec_id
    -- is a running execution)
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_running;
    commit;

    -- The run raises before an execution exists (the agent is unknown; a guardrail
    -- veto, a failed session init or a context conflict end the same way). The
    -- request was never looked at: a decided request stays decided.
    l_turn := chat_user_row('TEST_APPR_NO_SUCH_AGENT', l_approved);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(turn_status_of(l_turn), 'the turn failed').to_equal('error');
    ut.expect(row_status(l_approved), 'the decision stays, the next turn applies it').to_equal('approved');

    -- no execution of this turn: a request that another, running execution claimed is not closed
    l_turn := chat_user_row('TEST_APPR_NO_SUCH_AGENT', l_running);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(turn_status_of(l_turn), 'the second turn failed').to_equal('error');
    ut.expect(row_status(l_running), 'a row claimed by a running execution is not failed').to_equal('running');
  end test_chat_job_error_leaves_decided_request;

  procedure test_close_unresumed_needs_finished_execution
  as
    l_approved number := frozen_and_approved('CLOSE_EXEC_A');
    l_running  number := frozen_and_approved('CLOSE_EXEC_R');
  begin
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_running;
    commit;

    -- no execution, an unknown execution, an execution that still runs: nothing is closed
    uc_ai_tool_approval.close_unresumed(l_approved, null);
    uc_ai_tool_approval.close_unresumed(l_running, null);
    ut.expect(row_status(l_approved), 'no execution id').to_equal('approved');
    ut.expect(row_status(l_running), 'no execution id, claimed row').to_equal('running');
    uc_ai_tool_approval.close_unresumed(l_approved, g_exec_id + 1000000);
    ut.expect(row_status(l_approved), 'unknown execution').to_equal('approved');
    uc_ai_tool_approval.close_unresumed(l_approved, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_running, g_exec_id);
    ut.expect(row_status(l_approved), 'execution is running').to_equal('approved');
    ut.expect(row_status(l_running), 'claimed by a running execution').to_equal('running');

    -- the execution is over
    end_exec(g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_approved, g_exec_id);
    uc_ai_tool_approval.close_unresumed(l_running, g_exec_id);
    ut.expect(row_status(l_approved), 'execution is over').to_equal('failed');
    ut.expect(row_status(l_running), 'claimed by an execution that is over').to_equal('failed');
  end test_close_unresumed_needs_finished_execution;

  procedure test_cancel_approval_fails_approved_only
  as
    l_approved number := frozen_and_approved('CANCEL_A');
    l_pending  number := freeze('CANCEL_P');
    l_denied   number := freeze('CANCEL_D');
    l_executed number := freeze('CANCEL_E');
    l_running  number := freeze('CANCEL_R');
    l_failed   number := freeze('CANCEL_F');
    l_msgs     json_array_t;
  begin
    ut.expect(uc_ai_tool_approval.decide(l_denied, gc_session, gc_user, false), 'deny').to_be_null();
    update uc_ai_tool_approvals set status = 'executed', result = '{"ran":"E"}' where id = l_executed;
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_running;
    update uc_ai_tool_approvals set status = 'failed', result = '{"status":"failed"}' where id = l_failed;
    commit;

    uc_ai_tool_approval.cancel_approval(l_approved);
    uc_ai_tool_approval.cancel_approval(l_pending);
    uc_ai_tool_approval.cancel_approval(l_denied);
    uc_ai_tool_approval.cancel_approval(l_executed);
    uc_ai_tool_approval.cancel_approval(l_running);
    uc_ai_tool_approval.cancel_approval(l_failed);
    -- never raises
    uc_ai_tool_approval.cancel_approval(null);
    uc_ai_tool_approval.cancel_approval(l_approved + 1000000);

    ut.expect(row_status(l_approved), 'approved, not claimed').to_equal('failed');
    ut.expect(json_value(row_result(l_approved), '$.status')).to_equal('failed');
    ut.expect(json_value(row_result(l_approved), '$.message'))
      .to_equal('The turn was cancelled. The call did not run. Ask for it again.');
    ut.expect(row_status(l_pending), 'pending stays').to_equal('pending');
    ut.expect(row_status(l_denied), 'denied stays').to_equal('denied');
    ut.expect(row_status(l_executed), 'executed stays').to_equal('executed');
    ut.expect(json_value(row_result(l_executed), '$.ran'), 'result stays').to_equal('E');
    ut.expect(row_status(l_running), 'running stays').to_equal('running');
    ut.expect(json_value(row_result(l_failed), '$.status'), 'failed keeps its result').to_equal('failed');

    -- a later turn does not run the call: it gets the cancel result
    l_msgs := history('CANCEL_A', l_approved);
    apply(l_msgs);
    ut.expect(g_runs, 'the call did not run').to_equal(0);
    ut.expect(json_value(nth_result(l_msgs), '$.message'), 'the model is told').to_equal('The turn was cancelled. The call did not run. Ask for it again.');
    ut.expect(row_status(l_approved)).to_equal('failed');
  end test_cancel_approval_fails_approved_only;

  procedure test_chat_job_not_claimed_cancels_approval
  as
    l_approved number := frozen_and_approved('JOB_CANCEL');
    l_other    number := frozen_and_approved('JOB_CANCEL_OTHER');
    l_turn     number;
    l_plain    number;
  begin
    -- the user cancelled the resume turn before its job started: the claim fails
    l_turn := chat_user_row(gc_plain_code, l_approved, p_status => 'cancelled');
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(turn_status_of(l_turn), 'the turn stays cancelled').to_equal('cancelled');
    ut.expect(g_seen.count, 'the agent did not run').to_equal(0);
    ut.expect(row_status(l_approved), 'the call must not run later').to_equal('failed');
    ut.expect(row_status(l_other), 'another approved request is not touched').to_equal('approved');

    -- a cancelled turn without an approval touches no request
    l_plain := chat_user_row(gc_plain_code, p_status => 'cancelled');
    uc_ai_chat.execute_agent_job(l_plain);
    ut.expect(row_status(l_other), 'a normal turn that did not start').to_equal('approved');
  end test_chat_job_not_claimed_cancels_approval;

  procedure test_cancel_turn_approval_by_user_row
  as
    l_approved number := frozen_and_approved('CANCEL_TURN');
    l_running  number := frozen_and_approved('CANCEL_TURN_R');
    l_other    number := frozen_and_approved('CANCEL_TURN_O');
    l_turn     number;
  begin
    update uc_ai_tool_approvals set status = 'running', resume_execution_id = g_exec_id where id = l_running;
    commit;

    -- AI_CANCEL: the user row of the cancelled turn names the request
    l_turn := chat_user_row(gc_plain_code, l_approved, p_status => 'cancelled');
    uc_ai_chat.cancel_turn_approval(l_turn);
    ut.expect(row_status(l_approved), 'approved, cancelled').to_equal('failed');
    ut.expect(row_status(l_other), 'a request of another turn').to_equal('approved');

    -- a request that a run claimed is not touched
    l_turn := chat_user_row(gc_plain_code, l_running, p_status => 'cancelled');
    uc_ai_chat.cancel_turn_approval(l_turn);
    ut.expect(row_status(l_running), 'running stays').to_equal('running');

    -- a turn without an approval, and an unknown row, change nothing and raise nothing
    l_turn := chat_user_row(gc_plain_code, p_status => 'cancelled');
    uc_ai_chat.cancel_turn_approval(l_turn);
    uc_ai_chat.cancel_turn_approval(l_turn + 1000000);
    uc_ai_chat.cancel_turn_approval(null);
    ut.expect(row_status(l_other), 'a request of another turn').to_equal('approved');
  end test_cancel_turn_approval_by_user_row;

  procedure test_orphaned_resume_turn_cancels_approval
  as
    l_approved number := frozen_and_approved('ORPHAN');
    l_other    number := frozen_and_approved('ORPHAN_O');
    l_turn     number;
    l_plain    number;
    l_old      timestamp := cast(systimestamp as timestamp) - numtodsinterval(10, 'minute'); -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
  begin
    -- a resume turn whose job never ran (no scheduler job UC_AI_EXEC_n exists)
    l_turn := chat_user_row(gc_plain_code, l_approved);
    uc_ai_chat.check_orphaned_turn(l_turn, gc_session, 'pending', l_old);
    ut.expect(turn_status_of(l_turn), 'marked as error').to_equal('error');
    ut.expect(row_status(l_approved), 'its approved call must not run later').to_equal('failed');
    ut.expect(row_status(l_other), 'another request').to_equal('approved');

    -- inside the grace window nothing happens
    l_turn := chat_user_row(gc_plain_code, l_other);
    uc_ai_chat.check_orphaned_turn(l_turn, gc_session, 'pending', cast(systimestamp as timestamp)); -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
    ut.expect(turn_status_of(l_turn), 'a young turn is not orphaned').to_equal('pending');
    ut.expect(row_status(l_other), 'and its request stays').to_equal('approved');

    -- an orphaned normal turn touches no request
    l_plain := chat_user_row(gc_plain_code);
    uc_ai_chat.check_orphaned_turn(l_plain, gc_session, 'pending', l_old);
    ut.expect(turn_status_of(l_plain), 'a normal turn is marked').to_equal('error');
    ut.expect(row_status(l_other), 'a request of another turn').to_equal('approved');
  end test_orphaned_resume_turn_cancels_approval;

  -- ==========================================================================
  -- S2-5: freeze and resume through the chat job, with a profile agent and the
  -- mocked wire of the provider (no model is called). Turn 1 asks for the tool,
  -- the gate freezes the call. The decision is stored with decide, a user row with
  -- approval_id is the resume turn, and execute_agent_job runs it (the follow-up
  -- path of the job: p_acting_user and p_approver reach the engine, the history is
  -- patched, the call runs once).
  -- ==========================================================================

  -- An OpenAI chat completion answer: plain text, or one call of the tool
  function wire_text(p_text in varchar2) return clob
  as
  begin
    return '{"id":"chatcmpl-e2e","object":"chat.completion","model":"gpt-4o-mini","choices":[{"index":0,'
      || '"message":{"role":"assistant","content":"' || p_text || '"},"finish_reason":"stop"}],'
      || '"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}';
  end wire_text;

  function wire_tool_call(p_tool in varchar2, p_call_id in varchar2) return clob
  as
  begin
    return '{"id":"chatcmpl-e2e-tool","object":"chat.completion","model":"gpt-4o-mini","choices":[{"index":0,'
      || '"message":{"role":"assistant","content":null,"tool_calls":[{"id":"' || p_call_id || '","type":"function",'
      || '"function":{"name":"' || p_tool || '","arguments":"{}"}}]},"finish_reason":"tool_calls"}],'
      || '"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}';
  end wire_tool_call;

  procedure create_e2e_fixtures(p_suffix in varchar2)
  as
    l_config json_object_t := json_object_t();
    l_id     number;
  begin
    delete_e2e_fixtures;
    l_id := register_tool(p_suffix, 'always');
    l_config.put('g_apex_web_credential', gc_e2e_cred);
    l_config.put('openai', json_object_t('{"g_use_responses_api":false}'));
    l_config.put('g_enable_tools', true);
    l_config.put('g_tool_tags', json_array_t('["' || gc_tool_tag || '"]'));
    l_id := uc_ai_prompt_profiles_api.create_prompt_profile(
      p_code                   => gc_e2e_profile
    , p_description            => 'Tool approval chat test profile'
    , p_system_prompt_template => 'You are a test assistant.'
    , p_user_prompt_template   => 'hello'
    , p_provider               => uc_ai.c_provider_openai
    , p_model                  => 'gpt-4o-mini'
    , p_model_config_json      => l_config.to_clob
    , p_status                 => uc_ai_prompt_profiles_api.c_status_active
    );
    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_e2e_agent
    , p_description         => 'Tool approval chat test agent'
    , p_agent_type          => uc_ai_agents_api.c_type_profile
    , p_prompt_profile_code => gc_e2e_profile
    , p_status              => uc_ai_agents_api.c_status_active
    );
    commit; -- agents must be committed before execution (autonomous telemetry)
    uc_ai.reset_globals;
    uc_ai.clear_exec_context;
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    uc_ai_test_http_mock.reset;
  end create_e2e_fixtures;

  -- Turn 1 of the chat: the model asks for the tool, the gate freezes the call and
  -- the model answers that it waits. Returns the id of the request.
  function e2e_first_turn(p_suffix in varchar2) return number
  as
    l_turn number;
    l_id   number;
  begin
    uc_ai_test_http_mock.enqueue(wire_tool_call(gc_tool_prefix || p_suffix, 'call_e2e'));
    uc_ai_test_http_mock.enqueue(wire_text('It waits for your approval.'));
    l_turn := chat_user_row(gc_e2e_agent);
    uc_ai_chat.execute_agent_job(l_turn);

    ut.expect(turn_status_of(l_turn), 'turn 1 is done').to_equal('done');
    ut.expect(g_runs, 'the tool did not run in turn 1').to_equal(0);
    select max(a.id)
      into l_id
      from uc_ai_tool_approvals a
     where a.session_id = gc_session
       and a.tool_code  = gc_tool_prefix || p_suffix;
    ut.expect(l_id, 'the call is frozen').to_be_not_null();
    ut.expect(row_status(l_id)).to_equal('pending');
    return l_id;
  end e2e_first_turn;

  -- AI_APPROVE / AI_DENY up to the scheduler job: the decision, the checks and the
  -- user row of the resume turn. Returns the id of the user row, which is pending.
  -- Checks what lands in the row: the fixed text, the approval id, the user, and the
  -- values copied from the newest user row.
  function resume_turn(
    p_id      in number
  , p_approve in boolean
  ) return number
  as
    l_reason varchar2(20 char);
    l_msg_id number;
    l_failed boolean;
    l_tool   uc_ai_tool_approvals.tool_code%type;
    l_row    uc_ai_chat_messages%rowtype;
    l_old_ctx    uc_ai_chat_messages.run_context%type;
    l_old_params uc_ai_chat_messages.agent_request_params%type;
  begin
    select a.tool_code into l_tool from uc_ai_tool_approvals a where a.id = p_id;
    select m.run_context, m.agent_request_params
      into l_old_ctx, l_old_params
      from uc_ai_chat_messages m
     where m.session_id = gc_session
       and m.role = 'user'
     order by m.id desc
     fetch first 1 row only;

    uc_ai_chat.resume_after_decision(
      p_session_id        => gc_session
    , p_approval_text     => to_char(p_id)
    , p_user              => gc_user
    , p_approve           => p_approve
    , p_cfg_agent_code    => gc_e2e_agent
    , p_cfg_agent_version => null
    , p_client_tools      => '{"apex_show_message":[]}'
    , po_reason           => l_reason
    , po_user_msg_id      => l_msg_id
    , po_submit_failed    => l_failed
    , p_start_job         => false
    );
    ut.expect(l_reason, 'the decision is stored').to_be_null();
    ut.expect(l_failed, 'the user row was written').to_be_false();
    ut.expect(l_msg_id, 'a resume turn').to_be_not_null();
    ut.expect(row_status(p_id), 'decided').to_equal(case when p_approve then 'approved' else 'denied' end);

    select * into l_row from uc_ai_chat_messages m where m.id = l_msg_id;
    ut.expect(l_row.role).to_equal('user');
    ut.expect(to_char(l_row.content), 'the fixed text').to_equal(uc_ai_chat.resume_message(p_approve, p_id, l_tool));
    ut.expect(to_char(l_row.content), 'the text of the approval').to_equal(
      case when p_approve
        then 'I approved call #' || p_id || ' of tool ' || l_tool || '. Its real result is now in that call''s tool result. Continue.'
        else 'I declined call #' || p_id || ' of tool ' || l_tool || '. Do not run it again unless I ask.'
      end);
    ut.expect(l_row.approval_id, 'the request it resumes').to_equal(p_id);
    ut.expect(l_row.created_by, 'the user of the request').to_equal(gc_user);
    ut.expect(l_row.turn_status, 'waits for the job').to_equal('pending');
    ut.expect(l_row.session_id).to_equal(gc_session);
    ut.expect(l_row.agent_code, 'agent of the region').to_equal(gc_e2e_agent);
    ut.expect(to_char(l_row.client_tools), 'policy of the page').to_equal('{"apex_show_message":[]}');
    ut.expect(l_row.run_context is null and l_old_ctx is null, 'run context copied').to_be_true();
    ut.expect(to_char(l_row.agent_request_params), 'input parameters copied').to_equal(to_char(l_old_params));
    return l_msg_id;
  end resume_turn;

  procedure test_chat_resume_runs_approved_call_once
  as
    l_id     number;
    l_turn   number;
    l_req    clob;
    l_resume number;
    l_list   json_array_t;
  begin
    create_e2e_fixtures('E2E');
    l_id := e2e_first_turn('E2E');

    -- what the browser sees at the fetch, and the user of the request
    l_list := uc_ai_tool_approval.pending_approvals(gc_session, gc_user, uc_ai_chat_client.c_approver);
    ut.expect(ids_of(l_list), 'the request is listed for the user').to_equal(to_char(l_id));
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, 'BOB', uc_ai_chat_client.c_approver).get_size, 'not for another user').to_equal(0);

    -- the decision and the resume turn, the way AI_APPROVE does it, up to the
    -- scheduler job: resume_after_decision decides, writes the user row with the fixed
    -- text and the approval id, and starts no job. The job body runs by hand.
    l_turn := resume_turn(l_id, true);
    ut.expect(uc_ai_tool_approval.pending_approvals(gc_session, gc_user, uc_ai_chat_client.c_approver).get_size, 'decided: not listed').to_equal(0);
    uc_ai_test_http_mock.enqueue(wire_text('The call ran.'));
    uc_ai_chat.execute_agent_job(l_turn);

    ut.expect(turn_status_of(l_turn), 'the resume turn is done').to_equal('done');
    ut.expect(g_runs, 'the call ran once').to_equal(1);
    ut.expect(row_status(l_id)).to_equal('executed');
    select a.resume_execution_id into l_resume from uc_ai_tool_approvals a where a.id = l_id;
    ut.expect(l_resume, 'the resume turn claimed it').to_be_not_null();

    -- the third request of the mock is the call of the resume turn: it holds the real result
    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(3);
    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req like '%E2E%ran%', 'the model gets the real result').to_be_true();
    ut.expect(l_req not like '%approval_pending%', 'and no placeholder').to_be_true();

    -- a later normal turn does not run the call again
    uc_ai_test_http_mock.enqueue(wire_text('Anything else?'));
    l_turn := chat_user_row(gc_e2e_agent);
    uc_ai_chat.execute_agent_job(l_turn);
    ut.expect(turn_status_of(l_turn), 'the next turn is done').to_equal('done');
    ut.expect(g_runs, 'no second run').to_equal(1);

    delete_e2e_fixtures;
  end test_chat_resume_runs_approved_call_once;

  procedure test_chat_resume_denied_does_not_run
  as
    l_id   number;
    l_turn number;
    l_req  clob;
  begin
    create_e2e_fixtures('E2E_DENY');
    l_id := e2e_first_turn('E2E_DENY');

    l_turn := resume_turn(l_id, false);
    uc_ai_test_http_mock.enqueue(wire_text('Understood.'));
    uc_ai_chat.execute_agent_job(l_turn);

    ut.expect(turn_status_of(l_turn), 'the resume turn is done').to_equal('done');
    ut.expect(g_runs, 'a denied call never runs').to_equal(0);
    ut.expect(row_status(l_id)).to_equal('denied');
    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req not like '%approval_pending%', 'the placeholder is replaced').to_be_true();

    delete_e2e_fixtures;
  end test_chat_resume_denied_does_not_run;


  -- The decision flow of AI_APPROVE and AI_DENY reads committed rows (decide is
  -- autonomous). A request of another user or of another approver is never decided
  -- by it, and the call does not run.
  procedure test_resume_flow_ignores_foreign_requests
  as
    l_foreign_user     number := freeze('FLOW_USER');
    l_foreign_approver number := freeze('FLOW_APPR');
    l_mine             number := freeze('FLOW_MINE');
    l_turn             number;
    l_reason           varchar2(20 char);
    l_msg_id           number;
    l_failed           boolean;
  begin
    update uc_ai_tool_approvals set acting_user = 'BOB' where id = l_foreign_user;
    update uc_ai_tool_approvals set approver = 'other_app' where id = l_foreign_approver;
    l_turn := chat_user_row(gc_plain_code, p_status => 'done');
    commit;

    <<id_loop>>
    for rec in (select l_foreign_user as id, 'another user' as label from dual
                union all
                select l_foreign_approver, 'another approver' from dual) loop
      uc_ai_chat.resume_after_decision(
        p_session_id        => gc_session
      , p_approval_text     => to_char(rec.id)
      , p_user              => gc_user
      , p_approve           => true
      , p_cfg_agent_code    => gc_plain_code
      , p_cfg_agent_version => null
      , p_client_tools      => null
      , po_reason           => l_reason
      , po_user_msg_id      => l_msg_id
      , po_submit_failed    => l_failed
      );
      ut.expect(l_reason, 'request of ' || rec.label).to_equal('not_found');
      ut.expect(l_msg_id, 'no resume turn for ' || rec.label).to_be_null();
      ut.expect(row_status(rec.id), 'still pending: ' || rec.label).to_equal('pending');
    end loop id_loop;

    -- a turn that runs blocks the decision of an own request
    update uc_ai_chat_messages set turn_status = 'processing' where id = l_turn;
    commit;
    uc_ai_chat.resume_after_decision(gc_session, to_char(l_mine), gc_user, true, gc_plain_code, null, null, l_reason, l_msg_id, l_failed);
    ut.expect(l_reason, 'turn runs').to_equal('turn_running');
    ut.expect(row_status(l_mine), 'own request stays pending').to_equal('pending');
  end test_resume_flow_ignores_foreign_requests;

  -- ==========================================================================
  -- WP1: approval time, approver label, result member, API helpers
  -- ==========================================================================

  function freeze_in_run(p_suffix in varchar2) return varchar2
  as
    l_settings uc_ai_settings.t_settings := uc_ai_settings.build_from_globals;
  begin
    l_settings.initialized  := true;
    l_settings.enable_tools := true;
    l_settings.tool_tags    := apex_t_varchar2(gc_tool_tag);
    return status_of(call_tool(p_suffix, '{}', l_settings));
  end freeze_in_run;

  -- The two tools of the freeze agent
  procedure register_freeze_tools
  as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_tool('WP1_A', 'always');
    l_id := register_tool('WP1_B', 'always');
    commit;
  end register_freeze_tools;

  -- Minutes until a request expires
  function minutes_left(p_id in number) return number
  as
    l_minutes number;
  begin
    -- @dblinter ignore(G-9010): a timestamp to a date takes no format model
    select (cast(a.expires_at as date) - sysdate) * 1440 into l_minutes from uc_ai_tool_approvals a where a.id = p_id;
    return l_minutes;
  end minutes_left;

  -- The code of the error of a run: 0 when the run worked
  function run_code(
    p_agent_code in varchar2
  , p_approver   in varchar2 default null
  , p_ttl        in pls_integer default null
  ) return pls_integer
  as
    l_result json_object_t;
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code           => p_agent_code
    , p_acting_user          => gc_user
    , p_approver             => p_approver
    , p_approval_ttl_minutes => p_ttl
    );
    return 0;
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return sqlcode;
  end run_code;

  procedure test_ttl_from_run_param
  as
    l_result json_object_t;
    l_pend   json_array_t;
    l_id     number;
  begin
    register_freeze_tools;

    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code           => gc_freeze_code
    , p_session_id           => gc_wp1_session
    , p_acting_user          => gc_user
    , p_approver             => 'invoice_queue'
    , p_approval_ttl_minutes => 500
    );
    l_pend := l_result.get_array('pending_approvals');
    l_id   := treat(l_pend.get(0) as json_object_t).get_number('approvalId');
    ut.expect(minutes_left(l_id), 'run time').to_be_between(499, 501);
    commit;

    -- the default is the 60 minutes of the package
    delete from uc_ai_tool_approvals where session_id = gc_wp1_session;
    commit;
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_freeze_code
    , p_session_id  => gc_wp1_session
    , p_acting_user => gc_user
    , p_approver    => 'invoice_queue'
    );
    l_pend := l_result.get_array('pending_approvals');
    l_id   := treat(l_pend.get(0) as json_object_t).get_number('approvalId');
    ut.expect(minutes_left(l_id), 'default').to_be_between(59, 61);

    -- the context and the settings carry the value
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code           => gc_plain_code
    , p_acting_user          => gc_user
    , p_approver             => 'invoice_queue'
    , p_approval_ttl_minutes => 7
    );
    ut.expect(g_seen('plain').ctx_ttl, 'context').to_equal(7);
    ut.expect(g_seen('plain').set_ttl, 'settings').to_equal(7);
  end test_ttl_from_run_param;


  procedure test_ttl_bounds_rejected
  as
    l_settings uc_ai_settings.t_settings;
    l_id       uc_ai_tools.id%type;
    l_code     pls_integer;
    l_text     clob;
  begin
    ut.expect(run_code(gc_plain_code, 'invoice_queue', 0), '0').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'invoice_queue', -5), 'negative').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'invoice_queue', 43201), 'too large').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'invoice_queue', 1), 'lower bound').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'invoice_queue', 43200), 'upper bound').to_equal(0);

    -- request raises as well: a context can come from set_exec_context
    l_id := register_tool('TTL_BOUNDS', 'always');
    l_settings := run_settings;
    l_settings.ctx_approval_ttl_minutes := 43201;
    begin
      l_code := 0;
      l_text := uc_ai_tool_approval.request(gc_tool_prefix || 'TTL_BOUNDS', '{}', l_settings, systimestamp);
    exception
      when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this test
        l_code := sqlcode;
    end;
    ut.expect(l_code, 'request').to_equal(-20503);
    ut.expect(approval_rows('TTL_BOUNDS'), 'no row').to_equal(0);
  end test_ttl_bounds_rejected;


  procedure test_ttl_not_inherited_by_nested
  as
    l_result json_object_t;
  begin
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code           => gc_parent_code
    , p_acting_user          => 'ALICE'
    , p_approver             => 'invoice_queue'
    , p_approval_ttl_minutes => 500
    );
    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);

    ut.expect(g_seen('parent').ctx_ttl, 'parent').to_equal(500);
    ut.expect(g_seen('parent').set_ttl, 'parent settings').to_equal(500);
    ut.expect(g_seen('child_direct').ctx_ttl, 'direct child').to_be_null();
    ut.expect(g_seen('child').ctx_ttl, 'tool child').to_be_null();
    ut.expect(g_seen('child').set_ttl, 'tool child settings').to_be_null();
    ut.expect(g_seen('after_direct_child').ctx_ttl, 'parent after the child').to_equal(500);
    ut.expect(g_seen('after_tool_child').ctx_ttl, 'parent after the tool child').to_equal(500);
    ut.expect(uc_ai.get_exec_context().approval_ttl_minutes, 'cleared after the run').to_be_null();
  end test_ttl_not_inherited_by_nested;


  procedure test_approver_label_validated
  as
  begin
    -- accepted
    ut.expect(run_code(gc_plain_code, null), 'no approver').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'invoice_queue'), 'plain label').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'ab'), 'two characters').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'a' || rpad('b', 29, '1')), '30 characters').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'queue_2'), 'digit and underscore').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'uc_ai_chat'), 'chat label').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'uc_ai_a2a'), 'a2a label').to_equal(0);
    ut.expect(run_code(gc_plain_code, 'uc_aix'), 'a name that only looks like the prefix').to_equal(0);

    -- rejected
    ut.expect(run_code(gc_plain_code, 'a'), 'one character').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'a' || rpad('b', 30, '1')), '31 characters').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'Invoice_Queue'), 'upper case').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'UC_AI_CHAT'), 'upper case chat label').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, '1queue'), 'digit first').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, '_queue'), 'underscore first').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'my queue'), 'blank').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'queue-1'), 'hyphen').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'queue' || chr(10)), 'line break').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'uc_ai_other'), 'reserved prefix').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'uc_ai_'), 'prefix only').to_equal(-20503);
    ut.expect(run_code(gc_plain_code, 'uc_ai_chat2'), 'chat label with a suffix').to_equal(-20503);

    -- a run with an approver that starts nested runs still works, and no context stays
    ut.expect(run_code(gc_parent_code, 'invoice_queue'), 'nested runs').to_equal(0);
    ut.expect(uc_ai.get_exec_context().exec_id, 'no context after the errors').to_be_null();
  end test_approver_label_validated;


  procedure test_result_lists_pending_approvals
  as
    l_result json_object_t;
    l_pend   json_array_t;
    l_item   json_object_t;
    l_a      number;
    l_b      number;
    l_exec   number;
  begin
    register_freeze_tools;

    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_freeze_code
    , p_session_id  => gc_wp1_session
    , p_acting_user => gc_user
    , p_approver    => 'invoice_queue'
    );

    ut.expect(l_result.get_string('status'), 'status stays completed').to_equal(uc_ai_agents_api.c_exec_completed);
    ut.expect(l_result.has('pending_approvals'), 'member').to_be_true();
    l_pend := l_result.get_array('pending_approvals');
    l_exec := l_result.get_number('execution_id');
    ut.expect(l_pend.get_size, 'two requests').to_equal(2);

    select min(a.id), max(a.id)
      into l_a, l_b
      from uc_ai_tool_approvals a
     where a.session_id   = gc_wp1_session
       and a.execution_id = l_exec;

    l_item := treat(l_pend.get(0) as json_object_t);
    ut.expect(l_item.get_size, 'members').to_equal(3);
    ut.expect(l_item.get_number('approvalId'), 'first id').to_equal(l_a);
    ut.expect(l_item.get_string('toolCode'), 'first tool').to_equal(gc_tool_prefix || 'WP1_A');
    ut.expect(l_item.get_string('expiresAt'), 'first time').to_match('^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$');
    l_item := treat(l_pend.get(1) as json_object_t);
    ut.expect(l_item.get_number('approvalId'), 'second id').to_equal(l_b);
    ut.expect(l_item.get_string('toolCode'), 'second tool').to_equal(gc_tool_prefix || 'WP1_B');

    -- the same array that pending_for_execution gives
    ut.expect(uc_ai_tool_approval.pending_for_execution(gc_wp1_session, 'invoice_queue', gc_user).to_clob, 'same as the helper')
      .to_equal(l_pend.to_clob);
    ut.expect(uc_ai_tool_approval.pending_for_execution(null, 'invoice_queue', gc_user).get_size, 'no session').to_equal(0);

    -- a request that is decided does not wait any more
    commit;
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_a, 'invoice_queue', 'bob', false), 'decide').to_be_null();
    ut.expect(uc_ai_tool_approval.pending_for_execution(gc_wp1_session, 'invoice_queue', gc_user).get_size, 'one left').to_equal(1);
  end test_result_lists_pending_approvals;


  procedure test_result_no_member_without_requests
  as
    l_result json_object_t;
  begin
    register_freeze_tools;

    -- an approver, but no tool call that needs approval
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_plain_code
    , p_acting_user => gc_user
    , p_approver    => 'invoice_queue'
    );
    ut.expect(l_result.get_string('status')).to_equal(uc_ai_agents_api.c_exec_completed);
    ut.expect(l_result.has('pending_approvals'), 'plain run').to_be_false();

    -- tool calls that need approval, but nobody can answer: refused, nothing stored
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code  => gc_freeze_code
    , p_session_id  => gc_wp1_session
    , p_acting_user => gc_user
    );
    ut.expect(l_result.has('pending_approvals'), 'run without approver').to_be_false();
    ut.expect(approval_rows('WP1_A') + approval_rows('WP1_B'), 'no row').to_equal(0);
  end test_result_no_member_without_requests;


  -- A request of any approver, committed (decide_for_approver is autonomous)
  function insert_request(
    p_suffix   in varchar2
  , p_approver in varchar2
  , p_status   in varchar2  default 'pending'
  , p_minutes  in number    default 5
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_tool_approvals (
      session_id, execution_id, tool_code, tool_updated_at, arguments, acting_user, approver, status, expires_at
    ) values (
      gc_session, g_exec_id, gc_tool_prefix || p_suffix, systimestamp, '{}', gc_user, p_approver, p_status
    , systimestamp + numtodsinterval(p_minutes, 'minute')
    ) returning id into l_id;
    commit;
    return l_id;
  end insert_request;

  function resume_exec_of(p_id in number) return number
  as
    l_exec number;
  begin
    select a.resume_execution_id into l_exec from uc_ai_tool_approvals a where a.id = p_id;
    return l_exec;
  end resume_exec_of;

  procedure test_decide_for_approver_matches_channel
  as
    l_yes    number;
    l_no     number;
    l_late   number;
    l_before timestamp;
    l_row    uc_ai_tool_approvals%rowtype;
  begin
    l_yes  := insert_request('DFA_YES', 'invoice_queue');
    l_no   := insert_request('DFA_NO', 'invoice_queue');
    l_late := insert_request('DFA_LATE', 'invoice_queue', p_minutes => -5);

    -- an approval: status, decider, time, and a fresh deadline for the claim
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_yes, 'invoice_queue', 'bob', true), 'approve').to_be_null();
    select a.* into l_row from uc_ai_tool_approvals a where a.id = l_yes;
    ut.expect(l_row.status).to_equal('approved');
    ut.expect(l_row.decided_by).to_equal('bob');
    ut.expect(l_row.decided_at).to_be_not_null();
    ut.expect(l_row.acting_user, 'acting user is not changed').to_equal(gc_user);
    ut.expect(minutes_left(l_yes), 'deadline').to_be_between(59, 61);

    -- a denial keeps the old deadline; null is a denial
    select a.expires_at into l_before from uc_ai_tool_approvals a where a.id = l_no;
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_no, 'invoice_queue', 'carol', null), 'deny').to_be_null();
    select a.* into l_row from uc_ai_tool_approvals a where a.id = l_no;
    ut.expect(l_row.status).to_equal('denied');
    ut.expect(l_row.decided_by).to_equal('carol');
    ut.expect(l_row.expires_at = l_before, 'old deadline').to_be_true();

    -- the first decision wins
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_yes, 'invoice_queue', 'dave', false), 'second').to_equal('already_decided');
    ut.expect(row_status(l_yes), 'still approved').to_equal('approved');
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_no, 'invoice_queue', 'dave', true), 'second on denied').to_equal('already_decided');

    -- a request that waited too long, and an id that does not exist
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_late, 'invoice_queue', 'bob', true), 'late').to_equal('expired');
    ut.expect(row_status(l_late), 'late row not decided').to_equal('pending');
    ut.expect(uc_ai_tool_approval.decide_for_approver(-1, 'invoice_queue', 'bob', true), 'unknown').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide_for_approver(null, 'invoice_queue', 'bob', true), 'null id').to_equal('not_found');
  end test_decide_for_approver_matches_channel;


  procedure test_decide_for_approver_other_channel_not_found
  as
    l_queue number;
    l_chat  number;
  begin
    l_queue := insert_request('DFA_OTHER', 'invoice_queue');
    l_chat  := insert_request('DFA_CHAT', gc_approver);

    ut.expect(uc_ai_tool_approval.decide_for_approver(l_queue, 'other_queue', 'bob', true), 'other approver').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_queue, null, 'bob', true), 'no approver').to_equal('not_found');
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_queue, gc_approver, 'bob', true), 'chat label on a queue row').to_equal('not_found');
    ut.expect(row_status(l_queue), 'queue row untouched').to_equal('pending');

    -- the session and the acting user do not decide: only the approver does
    ut.expect(uc_ai_tool_approval.decide_for_approver(l_chat, 'invoice_queue', gc_user, true), 'queue label on a chat row').to_equal('not_found');
    ut.expect(row_status(l_chat), 'chat row untouched').to_equal('pending');
  end test_decide_for_approver_other_channel_not_found;


  procedure test_resume_message_text_unchanged
  as
  begin
    ut.expect(uc_ai_tool_approval.resume_message(true, 17, 'send_invoice'), 'approve').to_equal(
      'I approved call #17 of tool send_invoice. Its real result is now in that call''s tool result. Continue.'
    );
    ut.expect(uc_ai_tool_approval.resume_message(false, 17, 'send_invoice'), 'deny').to_equal(
      'I declined call #17 of tool send_invoice. Do not run it again unless I ask.'
    );
    ut.expect(uc_ai_tool_approval.resume_message(null, 1234567, 'x'), 'no clear yes is a denial').to_equal(
      'I declined call #1234567 of tool x. Do not run it again unless I ask.'
    );
    -- the chat gives the same text
    ut.expect(uc_ai_chat.resume_message(true, 17, 'send_invoice'), 'chat approve')
      .to_equal(uc_ai_tool_approval.resume_message(true, 17, 'send_invoice'));
    ut.expect(uc_ai_chat.resume_message(false, 17, 'send_invoice'), 'chat deny')
      .to_equal(uc_ai_tool_approval.resume_message(false, 17, 'send_invoice'));
  end test_resume_message_text_unchanged;


  procedure test_apply_marks_denied_expired_with_run
  as
    l_exec2   number;
    l_denied  number := freeze('MK_DENIED');
    l_expired number := frozen_and_approved('MK_EXPIRED');
    l_pending number := freeze('MK_PENDING');
    l_lapsed  number := freeze('MK_LAPSED');
    l_set     number := freeze('MK_SET');
    l_msgs    json_array_t;
  begin
    l_exec2 := make_exec(gc_session);
    ut.expect(uc_ai_tool_approval.decide(l_denied, gc_session, gc_user, false)).to_be_null();
    ut.expect(uc_ai_tool_approval.decide(l_set, gc_session, gc_user, false)).to_be_null();
    update uc_ai_tool_approvals set resume_execution_id = l_exec2 where id = l_set;
    expire_now(l_expired);
    expire_now(l_lapsed);

    l_msgs := history('MK_DENIED', l_denied);
    apply(l_msgs);
    l_msgs := history('MK_EXPIRED', l_expired);
    apply(l_msgs);
    l_msgs := history('MK_PENDING', l_pending);
    apply(l_msgs);
    l_msgs := history('MK_LAPSED', l_lapsed);
    apply(l_msgs);
    l_msgs := history('MK_SET', l_set);
    apply(l_msgs);

    ut.expect(resume_exec_of(l_denied), 'denied').to_equal(g_exec_id);
    ut.expect(resume_exec_of(l_expired), 'approved, too old').to_equal(g_exec_id);
    ut.expect(resume_exec_of(l_set), 'set once').to_equal(l_exec2);
    ut.expect(resume_exec_of(l_pending), 'a request that waits').to_be_null();
    ut.expect(resume_exec_of(l_lapsed), 'expired without a decision').to_be_null();
    ut.expect(row_status(l_denied), 'status unchanged').to_equal('denied');
    ut.expect(row_status(l_expired)).to_equal('expired');

    -- the mark stays when the calling transaction is rolled back
    rollback;
    ut.expect(resume_exec_of(l_denied), 'after a rollback').to_equal(g_exec_id);
  end test_apply_marks_denied_expired_with_run;


  procedure test_request_not_reused_across_approvers
  as
    l_id     number := freeze('XAPPR');
    l_other  number;
    l_result clob;
  begin
    -- the same call by another approver is another request
    l_result := call_tool('XAPPR', '{}', run_settings(p_approver => 'invoice_queue'));
    l_other  := to_number(json_value(l_result, '$.approval_id'));
    ut.expect(l_other, 'another approver').not_to_equal(l_id);

    -- the same approver reuses it
    l_result := call_tool('XAPPR', '{}', run_settings(p_approver => 'invoice_queue'));
    ut.expect(to_number(json_value(l_result, '$.approval_id')), 'same approver').to_equal(l_other);
    l_result := call_alice('XAPPR');
    ut.expect(to_number(json_value(l_result, '$.approval_id')), 'the chat reuses its own').to_equal(l_id);
  end test_request_not_reused_across_approvers;


  procedure test_pending_for_execution_by_session
  as
    l_a    number := freeze('PFE_A');
    l_b    number := freeze('PFE_B');
    l_c    number := freeze('PFE_C');
    l_d    number := freeze('PFE_D');
    l_list json_array_t;
  begin
    update uc_ai_tool_approvals set approver = 'invoice_queue' where id in (l_a, l_b, l_d);
    update uc_ai_tool_approvals set session_id = gc_other_session where id = l_d;
    update uc_ai_tool_approvals set status = 'approved' where id = l_b;
    commit;

    l_list := uc_ai_tool_approval.pending_for_execution(gc_session, 'invoice_queue', gc_user);
    ut.expect(ids_of(l_list), 'pending, this session, approver and user').to_equal(to_char(l_a));
    ut.expect(uc_ai_tool_approval.pending_for_execution(gc_session, 'uc_ai_chat', gc_user).get_size, 'other approver').to_equal(1);
    ut.expect(uc_ai_tool_approval.pending_for_execution(gc_session, 'invoice_queue', 'BOB').get_size, 'other user').to_equal(0);
    ut.expect(uc_ai_tool_approval.pending_for_execution(null, 'invoice_queue', gc_user).get_size, 'no session').to_equal(0);
    ut.expect(uc_ai_tool_approval.pending_for_execution(gc_session, null, gc_user).get_size, 'no approver').to_equal(0);
    ut.expect(l_c, 'unused').to_be_not_null();
  end test_pending_for_execution_by_session;


end test_uc_ai_tool_approval;
/
