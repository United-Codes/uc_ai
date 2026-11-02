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

  -- S2-3 fixtures
  gc_tool_prefix   constant varchar2(50 char)  := 'TEST_APPR_TOOL_';
  gc_fixture_agent constant varchar2(50 char)  := 'TEST_APPR_FIXTURE';
  gc_session       constant varchar2(255 char) := 'TEST_APPR_SESSION';
  gc_test_user     constant varchar2(255 char) := 'TEST_USER';
  gc_user          constant varchar2(255 char) := 'ALICE';
  gc_approver      constant varchar2(30 char)  := 'uc_ai_chat';
  gc_empty_schema  constant varchar2(200 char) := '{"type": "object", "properties": {}, "required": []}';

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

  -- Runs of the test tools (see ran, ran_validator) and the execution row the
  -- approval tests hang their requests on
  -- @dblinter ignore(g-9105): package-level test state keeps the g_ prefix like every other package variable
  g_runs    pls_integer := 0;
  -- @dblinter ignore(g-9105): same reason
  g_exec_id number;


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


  -- the tools of the approval tests (their parameters and tags go with them)
  procedure delete_approval_tools
  as
  begin
    delete from uc_ai_tools where code like gc_tool_prefix || '%';
    commit;
  end delete_approval_tools;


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
    rollback;
    delete_tool(gc_tool_child);
    delete_approval_tools;
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_APPR%');
    delete from uc_ai_tool_approvals where session_id like 'TEST_APPR%';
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

  procedure rollback_each
  as
  begin
    rollback;
    uc_ai.clear_exec_context;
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

    -- a prior use lets the call run even where nobody can approve
    ut.expect(json_value(call_tool('FIRST', '{}', run_settings(p_approver => null)), '$.ran'), 'prior use, no approver')
      .to_equal('FIRST');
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


  procedure test_approval_id_refused_until_resume
  as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    -- S2-4 replaces this: a call with an approval id then skips the gate only for a call that resumes
    l_id     := register_tool('WITH_ID', 'always');
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code   => gc_tool_prefix || 'WITH_ID'
    , p_arguments   => json_object_t()
    , p_settings    => run_settings
    , p_approval_id => 1
    );
    ut.expect(is_unavailable(l_result), 'an approval id is no key to the tool').to_be_true();
    ut.expect(g_runs).to_equal(0);

    l_id     := register_tool('WITH_ID_NEVER', 'never');
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code   => gc_tool_prefix || 'WITH_ID_NEVER'
    , p_arguments   => json_object_t()
    , p_settings    => run_settings
    , p_approval_id => 1
    );
    ut.expect(is_unavailable(l_result), 'not even for a tool without approval').to_be_true();
    ut.expect(g_runs).to_equal(0);
  end test_approval_id_refused_until_resume;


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

end test_uc_ai_tool_approval;
/
