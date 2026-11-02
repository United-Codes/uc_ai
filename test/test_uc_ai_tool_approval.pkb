create or replace package body test_uc_ai_tool_approval as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages
  -- @dblinter ignore(g-7230): the probe keeps what a workflow step saw in a package variable, since a step cannot return a record

  gc_plain_code  constant varchar2(50 char) := 'TEST_APPR_PLAIN';
  gc_parent_code constant varchar2(50 char) := 'TEST_APPR_PARENT';
  gc_child_code  constant varchar2(50 char) := 'TEST_APPR_CHILD';
  gc_direct_code constant varchar2(50 char) := 'TEST_APPR_CHILD_DIRECT';
  gc_tool_child  constant varchar2(50 char) := 'TEST_APPR_CHILD_TOOL';
  gc_tool_tag    constant varchar2(50 char) := 'test_appr';

  -- What one probe call saw
  type t_seen is record (
    ctx_agent_code   varchar2(255 char)
  , ctx_exec_id      number
  , ctx_acting_user  varchar2(255 char)
  , ctx_approver     varchar2(30 char)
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
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_APPR%');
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
    delete_tool(gc_tool_child);
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_APPR%');
    commit;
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

end test_uc_ai_tool_approval;
/
