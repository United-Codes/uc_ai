create or replace package body test_uc_ai_chat_client as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): asserting on the raised error is the point of these tests
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages
  -- @dblinter ignore(g-4395): the builder tests need exact row and action counts (500, 501, 10, 12) to hit the limits
  -- @dblinter ignore(g-3210): fixtures insert a few rows, one statement for each row is the clearest form
  -- @dblinter ignore(g-7210): one test package for the whole uc_ai_chat_client package, its tests share the fixture helpers

  gc_app           constant number := 99901;
  gc_session       constant varchar2(255 char) := 'TEST_CT_SESSION';
  gc_other_session constant varchar2(255 char) := 'TEST_CT_SESSION_OTHER';
  gc_user          constant varchar2(255 char) := 'TEST_CT_USER';
  gc_other_user    constant varchar2(255 char) := 'TEST_CT_USER_OTHER';

  gc_custom_tool   constant varchar2(255 char) := 'TEST_CT_CUSTOM';
  gc_server_tool   constant varchar2(255 char) := 'TEST_CT_SERVER';

  gc_policy_nav    constant varchar2(200 char) := '{"apex_navigate":["10","ORDERS"]}';
  gc_policy_item   constant varchar2(200 char) := '{"apex_set_item":["P1_NAME","P1_X_Y"]}';
  gc_policy_region constant varchar2(200 char) := '{"apex_refresh_region":["orders","Detail-1"]}';
  gc_policy_all    constant varchar2(500 char) :=
    '{"apex_navigate":["10","ORDERS"],"apex_set_item":["P1_NAME"],"apex_refresh_region":["orders"],"apex_show_message":[]}';

  gc_pl_message constant varchar2(200 char) :=
    '{"name":"apex_show_message","args":{"text":"Order 42 is closed.","type":"success"}}';
  gc_pl_nav     constant varchar2(200 char) :=
    '{"name":"apex_navigate","toolCallId":"c4","args":{"page":"ORDERS"}}';
  gc_pl_nav_url constant varchar2(200 char) :=
    '{"name":"apex_navigate","args":{"page":"http://evil.example"}}';
  gc_pl_chart   constant varchar2(300 char) :=
    '{"name":"TEST_CT_CUSTOM","args":{"title":"Sales"},"data":[{"month":"Jan","total":1200}]}';

  gc_policy_ask constant varchar2(100 char) := '{"ask_user":[]}';

  gc_queued   constant varchar2(100 char) := '{"status":"queued","message":"Queued."}';
  gc_rejected constant varchar2(100 char) := '{"status":"rejected","reason":"no"}';

  -- A custom client tool is allowed by its code as key of the snapshot
  gc_policy_custom constant varchar2(500 char) :=
    '{"apex_navigate":["10","ORDERS"],"apex_set_item":["P1_NAME"],"apex_refresh_region":["orders","Detail-1"],'
    || '"apex_show_message":[],"TEST_CT_CUSTOM":["get_sales"]}';

  -- ==========================================================================
  -- Fixtures. Every row is inserted without a commit and rolled back after each
  -- test, so the shared dev schema never keeps a row of these tests.
  -- ==========================================================================

  -- A built-in tool may already exist (the post-script of a later package
  -- registers them): then it is used as it is. Else a minimal row is added.
  procedure ensure_tool(
    p_code   in varchar2,
    p_target in varchar2 default 'client',
    p_active in number   default 1
  )
  as
    l_found pls_integer;
  begin
    -- @dblinter ignore(G-8110): count(*) over dual with exists is the existence probe itself
    select count(*)
      into l_found
      from dual
     where exists (select 1 from uc_ai_tools t where t.code = p_code);
    if l_found = 0 then
      insert into uc_ai_tools (code, description, function_call, execution_target, code_mode_access, active)
      values (p_code, 'test tool', 'return null;', p_target,
              case p_target when 'client' then 'direct' else 'both' end, p_active);
    end if;
  end ensure_tool;

  procedure ensure_builtins
  as
  begin
    ensure_tool(uc_ai_chat_client.c_tool_navigate);
    ensure_tool(uc_ai_chat_client.c_tool_set_item);
    ensure_tool(uc_ai_chat_client.c_tool_refresh_region);
    ensure_tool(uc_ai_chat_client.c_tool_show_message);
  end ensure_builtins;

  function make_exec(
    p_session in varchar2,
    p_parent  in number default null
  ) return number
  as
    l_agent_id number;
    l_exec_id  number;
  begin
    select a.id into l_agent_id from uc_ai_agents a where a.code = 'TEST_CT_AGENT';
    insert into uc_ai_agent_executions (agent_id, parent_execution_id, session_id, status, started_at)
    values (l_agent_id, p_parent, p_session, 'running', systimestamp)
    returning id into l_exec_id;
    return l_exec_id;
  exception
    when no_data_found then
      insert into uc_ai_agents (code, version, status, description, agent_type, workflow_definition,
                                created_by, created_at, updated_by, updated_at)
      values ('TEST_CT_AGENT', 1, 'draft', 'test agent', 'workflow', '{}',
              gc_user, systimestamp, gc_user, systimestamp)
      returning id into l_agent_id;
      insert into uc_ai_agent_executions (agent_id, parent_execution_id, session_id, status, started_at)
      values (l_agent_id, p_parent, p_session, 'running', systimestamp)
      returning id into l_exec_id;
      return l_exec_id;
  end make_exec;

  procedure set_ctx(
    p_session in varchar2,
    p_exec_id in number
  )
  as
    l_ctx uc_ai.t_exec_context;
  begin
    l_ctx.session_id := p_session;
    l_ctx.exec_id    := p_exec_id;
    l_ctx.created_by := gc_user;
    uc_ai.set_exec_context(l_ctx);
  end set_ctx;

  -- A top-level execution of the test session, published as the running one.
  function top_exec return number
  as
    l_exec_id number;
  begin
    l_exec_id := make_exec(gc_session);
    set_ctx(gc_session, l_exec_id);
    return l_exec_id;
  end top_exec;

  function make_turn(
    p_session in varchar2,
    p_status  in varchar2,
    p_policy  in clob
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, client_tools, created_by)
    values (p_session, 'user', 'test', p_status, p_policy, gc_user)
    returning id into l_id;
    return l_id;
  end make_turn;

  procedure set_status(
    p_id     in number,
    p_status in varchar2
  )
  as
  begin
    update uc_ai_chat_messages set turn_status = p_status where id = p_id;
  end set_status;

  -- 0 when allow_tool worked, else the error code it raised
  function allow_code(
    p_tool  in varchar2,
    p_value in varchar2 default null,
    p_page  in number   default null
  ) return pls_integer
  as
  begin
    uc_ai_chat_client.allow_tool(gc_app, p_tool, p_value, p_page);
    return 0;
  exception
    when others then
      return sqlcode;
  end allow_code;

  function policy_count(
    p_tool in varchar2 default null
  ) return pls_integer
  as
    l_count pls_integer;
  begin
    select count(*) into l_count
      from uc_ai_chat_client_policy p
     where p.app_id = gc_app
       and (p_tool is null or p.tool_code = p_tool);
    return l_count;
  end policy_count;

  -- Same serialisation on both sides, so key order and spacing cannot differ
  function norm(
    p_json in clob
  ) return varchar2
  as
  begin
    return case when p_json is null then null else json_element_t.parse(p_json).to_string end;
  end norm;

  function args_s(
    p_key in varchar2,
    p_val in varchar2
  ) return clob
  as
    l_obj json_object_t := json_object_t();
  begin
    l_obj.put(p_key, p_val);
    return l_obj.to_clob;
  end args_s;

  function args_n(
    p_key in varchar2,
    p_val in number
  ) return clob
  as
    l_obj json_object_t := json_object_t();
  begin
    l_obj.put(p_key, p_val);
    return l_obj.to_clob;
  end args_n;

  function args_item(
    p_item  in varchar2,
    p_value in varchar2
  ) return clob
  as
    l_obj json_object_t := json_object_t();
  begin
    l_obj.put('item', p_item);
    l_obj.put('value', p_value);
    return l_obj.to_clob;
  end args_item;

  -- The pure validator, with the policy passed in
  function nav(
    p_args   in clob,
    p_policy in clob default gc_policy_nav
  ) return varchar2
  as
  begin
    return uc_ai_chat_client.validate_call(uc_ai_chat_client.c_tool_navigate, p_args, p_policy);
  end nav;

  -- The claim tests commit their rows (see the header of the spec). This removes
  -- them: the actions go with the user rows (on delete cascade). Only rows of the
  -- two test sessions are touched.
  procedure purge_committed
  as
  begin
    delete from uc_ai_chat_messages m
     where m.session_id in (gc_session, gc_other_session)
       and m.created_by in (gc_user, gc_other_user);
    commit;
  end purge_committed;

  procedure before_each
  as
  begin
    rollback;
    purge_committed;
    uc_ai.clear_exec_context;
  end before_each;

  procedure after_each
  as
  begin
    rollback;
    purge_committed;
    uc_ai.clear_exec_context;
  end after_each;

  procedure teardown
  as
  begin
    rollback;
    purge_committed;
    uc_ai.clear_exec_context;
  end teardown;

  -- ==========================================================================
  -- Policy API
  -- ==========================================================================

  procedure test_allow_tool_rejects_server_tool
  as
  begin
    ensure_tool(gc_server_tool, 'server');

    ut.expect(allow_code(gc_server_tool), 'a server tool').to_equal(-20910);
    ut.expect(allow_code('TEST_CT_NO_SUCH_TOOL'), 'an unknown tool').to_equal(-20910);
    ut.expect(allow_code(null), 'no tool').to_equal(-20910);
    ut.expect(policy_count, 'nothing was written').to_equal(0);

    ensure_tool(gc_custom_tool);
    ut.expect(allow_code(gc_custom_tool), 'a client tool').to_equal(0);
    ut.expect(policy_count(gc_custom_tool)).to_equal(1);

    begin
      uc_ai_chat_client.allow_tool(null, gc_custom_tool);
      ut.fail('an app id is required');
    exception
      when others then
        ut.expect(sqlcode, 'no app id').to_equal(-20910);
    end;
  end test_allow_tool_rejects_server_tool;

  procedure test_allow_tool_rejects_bad_item_name
  as
  begin
    ensure_builtins;

    -- item names
    ut.expect(allow_code('apex_set_item', 'P1_X;DROP'), 'semicolon').to_equal(-20910);
    ut.expect(allow_code('apex_set_item', 'P1 X'), 'blank').to_equal(-20910);
    ut.expect(allow_code('apex_set_item', 'P1.X'), 'dot').to_equal(-20910);
    ut.expect(allow_code('apex_set_item', 'P1_X' || chr(10)), 'trailing line break').to_equal(-20910);
    ut.expect(allow_code('apex_set_item', rpad('P', 256, 'A')), 'longer than 255').to_equal(-20910);
    ut.expect(allow_code('apex_set_item'), 'no value').to_equal(-20910);
    -- pages: never a URL
    ut.expect(allow_code('apex_navigate', 'http://x'), 'url').to_equal(-20910);
    ut.expect(allow_code('apex_navigate', 'javascript:alert(1)'), 'script url').to_equal(-20910);
    ut.expect(allow_code('apex_navigate', '//evil'), 'protocol relative').to_equal(-20910);
    ut.expect(allow_code('apex_navigate', 'f?p=1:2'), 'f?p url').to_equal(-20910);
    ut.expect(allow_code('apex_navigate'), 'no page').to_equal(-20910);
    -- regions
    ut.expect(allow_code('apex_refresh_region', '1orders'), 'region starts with a digit').to_equal(-20910);
    ut.expect(allow_code('apex_refresh_region', 'a b'), 'region with blank').to_equal(-20910);
    -- show_message takes no value
    ut.expect(allow_code('apex_show_message', 'x'), 'show message value').to_equal(-20910);

    ut.expect(policy_count, 'no bad value was stored').to_equal(0);

    ut.expect(allow_code('apex_set_item', 'p1_name'), 'good item').to_equal(0);
    ut.expect(allow_code('apex_navigate', 'orders'), 'good alias').to_equal(0);
    ut.expect(allow_code('apex_navigate', '10'), 'good id').to_equal(0);
    ut.expect(allow_code('apex_refresh_region', 'orders'), 'good region').to_equal(0);
    ut.expect(allow_code('apex_show_message'), 'show message').to_equal(0);
    ut.expect(policy_count, 'good values are stored').to_equal(5);
  end test_allow_tool_rejects_bad_item_name;

  procedure test_allow_tool_idempotent
  as
    l_stored varchar2(255 char);
  begin
    ensure_builtins;

    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', 'orders');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', 'ORDERS');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_show_message');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_show_message');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_refresh_region', 'Orders');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_refresh_region', 'orders');

    ut.expect(policy_count('apex_navigate'), 'page value once').to_equal(1);
    ut.expect(policy_count('apex_show_message'), 'null value once').to_equal(1);
    ut.expect(policy_count('apex_refresh_region'), 'region is case sensitive').to_equal(2);

    select p.allowed_value into l_stored
      from uc_ai_chat_client_policy p
     where p.app_id = gc_app and p.tool_code = 'apex_navigate';
    ut.expect(l_stored, 'page stored upper case').to_equal('ORDERS');
  end test_allow_tool_idempotent;

  procedure test_revoke_tool
  as
  begin
    ensure_builtins;
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', '10');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', 'orders');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', '10', 5);
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', 'orders', 5);

    uc_ai_chat_client.revoke_tool(gc_app, 'apex_navigate', 'Orders');
    ut.expect(policy_count('apex_navigate'), 'one app value removed, case ignored').to_equal(3);

    uc_ai_chat_client.revoke_tool(gc_app, 'apex_navigate', null, 5);
    ut.expect(policy_count('apex_navigate'), 'every value of page 5 removed').to_equal(1);

    uc_ai_chat_client.revoke_tool(gc_app, 'apex_navigate', 'nothing');
    uc_ai_chat_client.revoke_tool(gc_app, 'apex_navigate');
    ut.expect(policy_count('apex_navigate'), 'every app value removed').to_equal(0);
  end test_revoke_tool;

  -- ==========================================================================
  -- Snapshot
  -- ==========================================================================

  procedure test_snapshot_page_and_app_rows
  as
  begin
    ensure_builtins;
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', '10');
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', 'orders', 5);
    uc_ai_chat_client.allow_tool(gc_app, 'apex_show_message');

    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 5)), 'page 5')
      .to_equal(norm('{"apex_navigate":["10","ORDERS"],"apex_show_message":[]}'));
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 6)), 'other page')
      .to_equal(norm('{"apex_navigate":["10"],"apex_show_message":[]}'));
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, null)), 'no page')
      .to_equal(norm('{"apex_navigate":["10"],"apex_show_message":[]}'));

    -- the same value on the page and on the app is listed once
    uc_ai_chat_client.allow_tool(gc_app, 'apex_navigate', '10', 5);
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 5)), 'value of page and app')
      .to_equal(norm('{"apex_navigate":["10","ORDERS"],"apex_show_message":[]}'));

    ut.expect(uc_ai_chat_client.policy_snapshot(gc_app + 1, 5), 'other app').to_be_null();
    ut.expect(uc_ai_chat_client.policy_snapshot(null, 5), 'no app').to_be_null();
  end test_snapshot_page_and_app_rows;

  procedure test_snapshot_skips_inactive_tool
  as
  begin
    ensure_tool(gc_custom_tool);
    ensure_tool(gc_server_tool, 'server');
    uc_ai_chat_client.allow_tool(gc_app, gc_custom_tool);
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 1)), 'active')
      .to_equal(norm('{"' || gc_custom_tool || '":[]}'));

    update uc_ai_tools set active = 0 where code = gc_custom_tool;
    ut.expect(uc_ai_chat_client.policy_snapshot(gc_app, 1), 'inactive').to_be_null();

    update uc_ai_tools set active = 1 where code = gc_custom_tool;

    -- a row for a tool that is no client tool (made by a direct insert; allow_tool
    -- would refuse it) must not reach the snapshot either
    insert into uc_ai_chat_client_policy (app_id, tool_code) values (gc_app, gc_server_tool);
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 1)), 'server tool row')
      .to_equal(norm('{"' || gc_custom_tool || '":[]}'));

    -- a row of a tool that does not exist does not either
    insert into uc_ai_chat_client_policy (app_id, tool_code) values (gc_app, 'TEST_CT_NO_SUCH_TOOL');
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 1)), 'unknown tool row')
      .to_equal(norm('{"' || gc_custom_tool || '":[]}'));
  end test_snapshot_skips_inactive_tool;

  -- ==========================================================================
  -- The gate
  -- ==========================================================================

  procedure test_enabled_needs_processing_turn
  as
    l_turn number;
  begin
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'no exec context').to_be_false();

    l_turn := make_turn(gc_session, 'pending', gc_policy_nav);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'no exec context, turn exists').to_be_false();

    set_ctx(gc_session, null);
    set_status(l_turn, 'processing');
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'no execution id').to_be_false();

    set_ctx(gc_session, make_exec(gc_session));
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'processing, tool in snapshot').to_be_true();
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_set_item'), 'tool not in snapshot').to_be_false();
    ut.expect(uc_ai_chat_client.is_tool_enabled(null), 'no tool').to_be_false();

    <<status_loop>>
    for st in (select column_value as status from table(apex_t_varchar2('pending', 'done', 'error', 'cancelled'))) loop
      set_status(l_turn, st.status);
      ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'turn ' || st.status).to_be_false();
    end loop status_loop;

    set_status(l_turn, 'processing');
    update uc_ai_chat_messages set client_tools = null where id = l_turn;
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'turn without snapshot').to_be_false();

    update uc_ai_chat_messages set client_tools = '{}' where id = l_turn;
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'empty snapshot').to_be_false();
  end test_enabled_needs_processing_turn;

  procedure test_enabled_fails_closed_two_turns
  as
    l_first  number;
    l_second number;
  begin
    set_ctx(gc_session, make_exec(gc_session));
    l_first  := make_turn(gc_session, 'processing', gc_policy_nav);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'one turn').to_be_true();

    l_second := make_turn(gc_session, 'processing', gc_policy_nav);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'two turns').to_be_false();
    ut.expect(uc_ai_chat_client.validate_call('apex_navigate', args_s('page', '10')), 'two turns validate')
      .to_be_not_null();

    set_status(l_first, 'done');
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'one turn left').to_be_true();
    ut.expect(l_second).to_be_not_null();
  end test_enabled_fails_closed_two_turns;

  procedure test_enabled_false_nested_execution
  as
    l_top   number;
    l_child number;
    l_turn  number;
  begin
    l_top   := make_exec(gc_session);
    l_child := make_exec(gc_session, l_top);
    l_turn  := make_turn(gc_session, 'processing', gc_policy_nav);
    ut.expect(l_turn).to_be_not_null();

    set_ctx(gc_session, l_top);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'top-level execution').to_be_true();

    set_ctx(gc_session, l_child);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'nested execution').to_be_false();
    ut.expect(uc_ai_chat_client.validate_call('apex_navigate', args_s('page', '10')), 'nested validate')
      .to_be_not_null();

    set_ctx(gc_session, -1);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate'), 'execution that does not exist').to_be_false();
  end test_enabled_false_nested_execution;

  procedure test_enabled_ignores_other_session
  as
    l_turn number;
  begin
    set_ctx(gc_session, make_exec(gc_session));
    l_turn := make_turn(gc_other_session, 'processing', gc_policy_nav);
    l_turn := make_turn(gc_session, 'done', gc_policy_nav);
    ut.expect(uc_ai_chat_client.is_tool_enabled('apex_navigate')).to_be_false();
    ut.expect(l_turn).to_be_not_null();
  end test_enabled_ignores_other_session;

  -- ==========================================================================
  -- Validation
  -- ==========================================================================

  procedure test_validate_navigate_allow_list
  as
  begin
    ut.expect(nav(args_s('page', 'ORDERS')), 'alias').to_be_null();
    ut.expect(nav(args_s('page', 'orders')), 'lower case alias').to_be_null();
    ut.expect(nav(args_s('page', 'Orders')), 'mixed case alias').to_be_null();
    ut.expect(nav(args_s('page', '10')), 'page id as text').to_be_null();
    ut.expect(nav(args_n('page', 10)), 'page id as JSON number').to_be_null();
    ut.expect(nav(args_s('page', 'LOGIN')), 'not in list').to_be_not_null();
    ut.expect(nav(args_s('page', 'LOGIN')), 'reason names the allowed values').to_be_like('%10%ORDERS%');
    ut.expect(nav(args_n('page', 11)), 'number not in list').to_be_not_null();
    ut.expect(nav(args_s('page', '010')), 'leading zero is another page').to_be_not_null();
    ut.expect(nav(args_s('other', '10')), 'page missing').to_be_not_null();
    ut.expect(nav(args_s('page', null)), 'page null').to_be_not_null();
    ut.expect(nav('{"page":true}'), 'page boolean').to_be_not_null();
    ut.expect(nav('{"page":{"id":10}}'), 'page object').to_be_not_null();
    ut.expect(nav('{"page":["10"]}'), 'page array').to_be_not_null();
    ut.expect(nav(args_s('page', '10'), '{"apex_navigate":[]}'), 'empty allow-list').to_be_like('%No page is allowed%');
    ut.expect(nav(args_s('page', '10'), '{"apex_navigate":["11"]}'), 'other list').to_be_not_null();
  end test_validate_navigate_allow_list;

  procedure test_validate_navigate_rejects_url
  as
    -- Every value is also put into the policy: only the character check can stop it
    function url_policy(p_value in varchar2) return clob
    as
      l_arr json_array_t := json_array_t();
      l_obj json_object_t := json_object_t();
    begin
      l_arr.append(p_value);
      l_obj.put('apex_navigate', l_arr);
      return l_obj.to_clob;
    end url_policy;

    procedure check_rejected(p_value in varchar2, p_label in varchar2)
    as
    begin
      ut.expect(nav(args_s('page', p_value), url_policy(p_value)), p_label).to_be_not_null();
      ut.expect(nav(args_s('page', p_value)), p_label || ' (default policy)').to_be_not_null();
    end check_rejected;
  begin
    check_rejected('javascript:alert(1)', 'javascript url');
    check_rejected('http://x', 'http url');
    check_rejected('//evil', 'protocol relative');
    check_rejected('/ords/f?p=1', 'path');
    check_rejected('ORDERS.html', 'dot');
    check_rejected('f?p=100:10', 'f?p');
    check_rejected('10 ', 'trailing blank');
    check_rejected(' 10', 'leading blank');
    check_rejected('OR DERS', 'inner blank');
    check_rejected('ORDERS' || chr(10), 'trailing line break');
    check_rejected('ORDERS' || chr(9), 'tab');
    check_rejected('ORDERS?x=1', 'query');
    check_rejected('ORDERS#top', 'fragment');
    check_rejected(rpad('A', 256, 'A'), 'longer than 255');
    check_rejected(null, 'empty');
    -- a letter that turns into an ASCII letter in upper(): the dotless i
    check_rejected(unistr('ORDERS\0131'), 'dotless i');
    -- a fraction does not turn into a page id
    ut.expect(nav(args_n('page', 10.5), '{"apex_navigate":["10.5"]}'), 'fraction').to_be_not_null();
    -- the only thing that passes is a plain name from the list
    ut.expect(nav(args_s('page', 'ORDERS'), url_policy('ORDERS')), 'control').to_be_null();
  end test_validate_navigate_rejects_url;

  procedure test_validate_set_item_pattern
  as
    function setit(p_item in varchar2, p_value in varchar2, p_pol in varchar2 default null) return varchar2
    as
    begin
      return uc_ai_chat_client.validate_call(
        'apex_set_item', args_item(p_item, p_value), coalesce(p_pol, gc_policy_item));
    end setit;
  begin
    ut.expect(setit('P1_NAME', 'Alice'), 'valid').to_be_null();
    ut.expect(setit('p1_name', 'Alice'), 'lower case item').to_be_null();
    ut.expect(
      uc_ai_chat_client.validate_call('apex_set_item', '{"item":"P1_NAME","value":""}', gc_policy_item),
      'empty text value clears the item'
    ).to_be_null();
    ut.expect(setit('P1_NAME', rpad('x', 4000, 'x')), '4000 characters').to_be_null();
    ut.expect(setit('P1_NAME', rpad('x', 4001, 'x')), '4001 characters').to_be_not_null();
    ut.expect(setit('P1_OTHER', 'x'), 'item not in list').to_be_like('%P1_NAME%');
    ut.expect(setit('P1_X;DROP', 'x', '{"apex_set_item":["P1_X;DROP"]}'), 'semicolon').to_be_not_null();
    ut.expect(setit('P1 NAME', 'x', '{"apex_set_item":["P1 NAME"]}'), 'blank').to_be_not_null();
    ut.expect(setit('P1.NAME', 'x', '{"apex_set_item":["P1.NAME"]}'), 'dot').to_be_not_null();
    ut.expect(setit('P1_NAME' || chr(10), 'x', '{"apex_set_item":["P1_NAME"]}'), 'trailing line break').to_be_not_null();
    ut.expect(setit(rpad('P', 256, 'A'), 'x', '{"apex_set_item":["' || rpad('P', 256, 'A') || '"]}'), '256 characters').to_be_not_null();
    ut.expect(setit(rpad('P', 255, 'A'), 'x', '{"apex_set_item":["' || rpad('P', 255, 'A') || '"]}'), '255 characters').to_be_null();
    ut.expect(setit(null, 'x', '{"apex_set_item":[""]}'), 'empty item').to_be_not_null();
    ut.expect(setit('P1_NAME', 'x', '{"apex_set_item":[]}'), 'empty list').to_be_like('%No item is allowed%');

    ut.expect(uc_ai_chat_client.validate_call('apex_set_item', '{"item":"P1_NAME"}', gc_policy_item), 'value missing')
      .to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_set_item', '{"item":"P1_NAME","value":12.5}', gc_policy_item), 'number value')
      .to_be_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_set_item', '{"item":"P1_NAME","value":{"a":1}}', gc_policy_item), 'object value')
      .to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_set_item', '{"item":"P1_NAME","value":null}', gc_policy_item), 'null value')
      .to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_set_item', '{"value":"x"}', gc_policy_item), 'item missing')
      .to_be_not_null();
  end test_validate_set_item_pattern;

  procedure test_validate_refresh_region
  as
    function refresh(p_region in varchar2, p_pol in varchar2 default null) return varchar2
    as
    begin
      return uc_ai_chat_client.validate_call(
        'apex_refresh_region', args_s('region', p_region), coalesce(p_pol, gc_policy_region));
    end refresh;
  begin
    ut.expect(refresh('orders'), 'valid').to_be_null();
    ut.expect(refresh('Detail-1'), 'valid with dash').to_be_null();
    ut.expect(refresh('ORDERS'), 'region is case sensitive').to_be_like('%orders%');
    ut.expect(refresh('detail-1'), 'case sensitive too').to_be_not_null();
    ut.expect(refresh('customers'), 'not in list').to_be_like('%Detail-1%');
    ut.expect(refresh('1orders', '{"apex_refresh_region":["1orders"]}'), 'starts with digit').to_be_not_null();
    ut.expect(refresh('_orders', '{"apex_refresh_region":["_orders"]}'), 'starts with underscore').to_be_not_null();
    ut.expect(refresh('a b', '{"apex_refresh_region":["a b"]}'), 'blank').to_be_not_null();
    ut.expect(refresh('a.b', '{"apex_refresh_region":["a.b"]}'), 'dot').to_be_not_null();
    ut.expect(refresh('a#b', '{"apex_refresh_region":["a#b"]}'), 'hash').to_be_not_null();
    ut.expect(refresh('a"]);alert(1);//', '{"apex_refresh_region":["a\"]);alert(1);//"]}'), 'script injection').to_be_not_null();
    ut.expect(refresh('orders' || chr(10), '{"apex_refresh_region":["orders"]}'), 'trailing line break').to_be_not_null();
    ut.expect(refresh(rpad('a', 255, 'a'), '{"apex_refresh_region":["' || rpad('a', 255, 'a') || '"]}'), '255 characters').to_be_null();
    ut.expect(refresh(rpad('a', 256, 'a'), '{"apex_refresh_region":["' || rpad('a', 256, 'a') || '"]}'), '256 characters').to_be_not_null();
    ut.expect(refresh('orders', '{"apex_refresh_region":[]}'), 'empty list').to_be_like('%No region is allowed%');
    ut.expect(uc_ai_chat_client.validate_call('apex_refresh_region', '{}', gc_policy_region), 'region missing').to_be_not_null();
  end test_validate_refresh_region;

  procedure test_validate_show_message_length
  as
    c_policy constant varchar2(100 char) := '{"apex_show_message":[]}';

    function msg(p_text in varchar2, p_type in varchar2 default null) return varchar2
    as
      l_obj json_object_t := json_object_t();
    begin
      l_obj.put('text', p_text);
      if p_type is not null then
        l_obj.put('type', p_type);
      end if;
      return uc_ai_chat_client.validate_call('apex_show_message', l_obj.to_clob, c_policy);
    end msg;
  begin
    ut.expect(msg('Order 42 is closed.'), 'valid').to_be_null();
    ut.expect(msg('x', 'success'), 'type success').to_be_null();
    ut.expect(msg('x', 'error'), 'type error').to_be_null();
    ut.expect(msg('x', 'warning'), 'type warning').to_be_not_null();
    ut.expect(msg('x', 'SUCCESS'), 'type in upper case').to_be_not_null();
    ut.expect(msg(rpad('a', 500, 'a')), '500 characters').to_be_null();
    ut.expect(msg(rpad('a', 501, 'a')), '501 characters').to_be_not_null();
    -- the length is judged after the control characters are removed
    ut.expect(msg(rpad('a', 500, 'a') || chr(10) || chr(9) || chr(0) || chr(27)), '500 plus control characters').to_be_null();
    ut.expect(msg(rpad('a', 501, 'a') || chr(10)), '501 plus control character').to_be_not_null();
    ut.expect(msg(null), 'empty').to_be_not_null();
    ut.expect(msg(chr(10) || chr(9) || chr(1)), 'only control characters').to_be_not_null();
    ut.expect(msg('   '), 'only blanks').to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', '{}', c_policy), 'text missing').to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', '{"text":"x","type":5}', c_policy), 'type number').to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', '{"text":["x"]}', c_policy), 'text array').to_be_not_null();
  end test_validate_show_message_length;

  procedure test_validate_empty_array_vs_null
  as
    l_show clob := args_s('text', 'hello');
  begin
    -- tool on without values: show_message needs no value
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, '{"apex_show_message":[]}'), 'on, empty list')
      .to_be_null();
    -- tool listed as a non-array: treated as an empty list, show_message still works
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, '{"apex_show_message":null}'), 'on, null list')
      .to_be_null();
    -- tool missing from the policy
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, '{"apex_navigate":["10"]}'), 'tool missing')
      .to_be_like('%not enabled%');
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, '{}'), 'empty policy')
      .to_be_like('%not enabled%');
    -- no policy at all, a policy that is no object, a policy that does not parse
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, null), 'null policy')
      .to_be_like('%not enabled%');
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, '[]'), 'array policy')
      .to_be_like('%not enabled%');
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', l_show, 'no json'), 'broken policy')
      .to_be_like('%not enabled%');
    -- a value tool with an empty list can never succeed, but says why
    ut.expect(nav(args_s('page', '10'), '{"apex_navigate":[]}'), 'navigate, empty list')
      .to_be_like('%No page is allowed%');
    ut.expect(nav(args_s('page', '10'), '{"apex_navigate":null}'), 'navigate, null list')
      .to_be_like('%No page is allowed%');
  end test_validate_empty_array_vs_null;

  procedure test_validate_bad_arguments
  as
    l_reason varchar2(4000 char);
  begin
    ut.expect(nav(null), 'null').to_be_like('%JSON object%');
    ut.expect(nav(null), 'empty text').to_be_not_null();
    ut.expect(nav('not json'), 'text').to_be_not_null();
    ut.expect(nav('{"page":'), 'cut off').to_be_not_null();
    ut.expect(nav('[]'), 'array').to_be_like('%JSON object%');
    ut.expect(nav('"10"'), 'string').to_be_like('%JSON object%');
    ut.expect(nav('10'), 'number').to_be_like('%JSON object%');
    ut.expect(nav('null'), 'JSON null').to_be_not_null();
    ut.expect(nav('{}'), 'empty object').to_be_not_null();

    -- never raises, also for a tool that is not enabled and for a null tool
    l_reason := uc_ai_chat_client.validate_call('apex_navigate', null, null);
    ut.expect(l_reason).to_be_not_null();
    l_reason := uc_ai_chat_client.validate_call(null, null, null);
    ut.expect(l_reason, 'no tool code').to_be_null();
  end test_validate_bad_arguments;

  procedure test_validate_reason_lists_20_values
  as
    c_values constant pls_integer := 25;
    l_arr    json_array_t := json_array_t();
    l_obj    json_object_t := json_object_t();
    l_reason varchar2(4000 char);
  begin
    <<value_loop>>
    for i in 1 .. c_values loop
      l_arr.append('R' || to_char(i, 'FM00'));
    end loop value_loop;
    l_obj.put('apex_refresh_region', l_arr);

    l_reason := uc_ai_chat_client.validate_call('apex_refresh_region', args_s('region', 'zzz'), l_obj.to_clob);
    ut.expect(l_reason).to_be_like('%R01%');
    ut.expect(l_reason, 'twentieth value').to_be_like('%R20%');
    ut.expect(l_reason, 'twenty-first value').not_to_be_like('%R21%');
    ut.expect(l_reason, 'rest is counted').to_be_like('%5 more%');
    ut.expect(length(l_reason), 'fits a tool result').to_be_less_than(4001);
  end test_validate_reason_lists_20_values;

  procedure test_validate_custom_tool_null
  as
  begin
    ut.expect(uc_ai_chat_client.validate_call(gc_custom_tool, '{"a":1}', null), 'no policy').to_be_null();
    ut.expect(uc_ai_chat_client.validate_call(gc_custom_tool, 'no json', '{}'), 'bad arguments').to_be_null();
    ut.expect(uc_ai_chat_client.validate_call(gc_custom_tool, null), 'no turn').to_be_null();
    -- a custom tool is still gated by the policy, only the argument check is missing
    set_ctx(gc_session, make_exec(gc_session));
    ut.expect(make_turn(gc_session, 'processing', '{"' || gc_custom_tool || '":[]}')).to_be_not_null();
    ut.expect(uc_ai_chat_client.is_tool_enabled(gc_custom_tool), 'custom tool in snapshot').to_be_true();
  end test_validate_custom_tool_null;

  procedure test_validate_reads_turn_policy
  as
    l_turn number;
  begin
    set_ctx(gc_session, make_exec(gc_session));
    l_turn := make_turn(gc_session, 'processing', gc_policy_all);

    ut.expect(uc_ai_chat_client.validate_call('apex_navigate', args_s('page', 'orders')), 'allowed').to_be_null();
    ut.expect(uc_ai_chat_client.validate_call('apex_navigate', args_s('page', 'login')), 'not allowed').to_be_like('%ORDERS%');
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', args_s('text', 'hi')), 'message').to_be_null();

    update uc_ai_chat_messages set client_tools = '{"apex_show_message":[]}' where id = l_turn;
    ut.expect(uc_ai_chat_client.validate_call('apex_navigate', args_s('page', 'orders')), 'tool left the snapshot')
      .to_be_like('%not enabled%');

    set_status(l_turn, 'done');
    ut.expect(uc_ai_chat_client.validate_call('apex_show_message', args_s('text', 'hi')), 'turn is done')
      .to_be_like('%not enabled%');
  end test_validate_reads_turn_policy;

  procedure test_clean_message_text
  as
  begin
    ut.expect(uc_ai_chat_client.clean_message_text('a' || chr(10) || 'b' || chr(9) || 'c' || chr(0) || chr(127)))
      .to_equal('abc');
    ut.expect(uc_ai_chat_client.clean_message_text('plain text.')).to_equal('plain text.');
    ut.expect(uc_ai_chat_client.clean_message_text(null)).to_be_null();
  end test_clean_message_text;

  -- ==========================================================================
  -- Built-in tools
  -- ==========================================================================

  -- The built-in tools in the tool table, whoever registered them
  function builtin_rows return pls_integer
  as
    l_count pls_integer;
  begin
    select count(*)
      into l_count
      from uc_ai_tools t
     where t.code in (uc_ai_chat_client.c_tool_refresh_region, uc_ai_chat_client.c_tool_navigate,
                      uc_ai_chat_client.c_tool_set_item, uc_ai_chat_client.c_tool_show_message);
    return l_count;
  end builtin_rows;

  -- Comma list of the parameter names of a tool, optionally only the required ones
  function param_names(
    p_tool_code in varchar2,
    p_required  in boolean default false
  ) return varchar2
  as
    l_names varchar2(4000 char);
  begin
    select listagg(p.name, ',') within group (order by p.name)
      into l_names
      from uc_ai_tool_parameters p
      join uc_ai_tools t on t.id = p.tool_id
     where t.code = p_tool_code
       and (not p_required or p.required = 1);
    return l_names;
  end param_names;

  -- How many built-in tools the tools array of the current state offers
  function offered_builtins return pls_integer
  as
    l_tools json_array_t;
    l_count pls_integer := 0;
  begin
    l_tools := uc_ai_tools_api.get_tools_array(
      p_provider     => uc_ai.c_provider_anthropic,
      p_tool_tags    => apex_t_varchar2('apex_client'),
      p_enable_tools => true
    );
    <<tool_loop>>
    for i in 0 .. l_tools.get_size - 1 loop
      if treat(l_tools.get(i) as json_object_t).get_string('name') in (
           uc_ai_chat_client.c_tool_refresh_region, uc_ai_chat_client.c_tool_navigate,
           uc_ai_chat_client.c_tool_set_item, uc_ai_chat_client.c_tool_show_message)
      then
        l_count := l_count + 1;
      end if;
    end loop tool_loop;
    return l_count;
  end offered_builtins;

  procedure test_builtins_registered_as_client
  as
    l_ok pls_integer;
  begin
    uc_ai_chat_client.register_builtin_tools;

    ut.expect(builtin_rows, 'four rows').to_equal(4);

    select count(*)
      into l_ok
      from uc_ai_tools t
     where t.code in (uc_ai_chat_client.c_tool_refresh_region, uc_ai_chat_client.c_tool_navigate,
                      uc_ai_chat_client.c_tool_set_item, uc_ai_chat_client.c_tool_show_message)
       and t.execution_target = 'client'
       and t.code_mode_access = 'direct'
       and t.active = 1
       and sys.dbms_lob.substr(t.function_call, 4000, 1) = 'return uc_ai_chat_client.validate_call(''' || t.code || ''', :ARGUMENTS);'
       and exists (select 1 from uc_ai_tool_tags g where g.tool_id = t.id and g.tag_name = 'apex_client');
    ut.expect(l_ok, 'client, direct, active, tagged, validator body').to_equal(4);

    ut.expect(param_names(uc_ai_chat_client.c_tool_refresh_region), 'refresh_region params').to_equal('region');
    ut.expect(param_names(uc_ai_chat_client.c_tool_navigate), 'navigate params').to_equal('page');
    ut.expect(param_names(uc_ai_chat_client.c_tool_set_item), 'set_item params').to_equal('item,value');
    ut.expect(param_names(uc_ai_chat_client.c_tool_show_message), 'show_message params').to_equal('text,type');
    ut.expect(param_names(uc_ai_chat_client.c_tool_show_message, true), 'show_message required').to_equal('text');
    ut.expect(param_names(uc_ai_chat_client.c_tool_set_item, true), 'set_item required').to_equal('item,value');
  end test_builtins_registered_as_client;

  procedure test_builtins_reregister_idempotent
  as
    l_ids_before varchar2(4000 char);
    l_ids_after  varchar2(4000 char);
    l_params_1   varchar2(4000 char);
    l_params_2   varchar2(4000 char);
    l_tags_1     pls_integer;
    l_tags_2     pls_integer;

    function ids return varchar2
    as
      l_list varchar2(4000 char);
    begin
      select listagg(t.code || '=' || t.id, ',') within group (order by t.code)
        into l_list
        from uc_ai_tools t
       where t.code in (uc_ai_chat_client.c_tool_refresh_region, uc_ai_chat_client.c_tool_navigate,
                        uc_ai_chat_client.c_tool_set_item, uc_ai_chat_client.c_tool_show_message);
      return l_list;
    end ids;

    function tag_count return pls_integer
    as
      l_count pls_integer;
    begin
      select count(*)
        into l_count
        from uc_ai_tool_tags g
        join uc_ai_tools t on t.id = g.tool_id
       where t.code in (uc_ai_chat_client.c_tool_refresh_region, uc_ai_chat_client.c_tool_navigate,
                        uc_ai_chat_client.c_tool_set_item, uc_ai_chat_client.c_tool_show_message);
      return l_count;
    end tag_count;
  begin
    uc_ai_chat_client.register_builtin_tools;
    l_ids_before := ids;
    l_params_1   := param_names('apex_set_item') || '|' || param_names('apex_show_message');
    l_tags_1     := tag_count;

    uc_ai_chat_client.register_builtin_tools;
    l_ids_after := ids;
    l_params_2  := param_names('apex_set_item') || '|' || param_names('apex_show_message');
    l_tags_2    := tag_count;

    ut.expect(builtin_rows, 'still four rows').to_equal(4);
    ut.expect(l_ids_after, 'ids unchanged').to_equal(l_ids_before);
    ut.expect(l_params_2, 'parameters unchanged').to_equal(l_params_1);
    ut.expect(l_tags_2, 'tags unchanged').to_equal(l_tags_1);
    ut.expect(l_tags_2, 'one tag per tool').to_equal(4);
  end test_builtins_reregister_idempotent;

  procedure test_builtins_hidden_outside_turn
  as
    l_exec number;
    l_turn number;
  begin
    uc_ai_chat_client.register_builtin_tools;

    ut.expect(offered_builtins, 'no exec context').to_equal(0);

    l_exec := top_exec;
    ut.expect(offered_builtins, 'exec context, no turn').to_equal(0);

    l_turn := make_turn(gc_session, 'pending', gc_policy_all);
    ut.expect(offered_builtins, 'turn pending').to_equal(0);

    set_status(l_turn, 'done');
    ut.expect(offered_builtins, 'turn done').to_equal(0);

    -- a processing turn that enables one tool offers only this tool
    set_status(l_turn, 'processing');
    update uc_ai_chat_messages set client_tools = '{"apex_show_message":[]}' where id = l_turn;
    ut.expect(offered_builtins, 'turn processing, one tool enabled').to_equal(1);

    -- control: a processing turn that enables all four
    update uc_ai_chat_messages set client_tools = gc_policy_all where id = l_turn;
    ut.expect(offered_builtins, 'turn processing, all enabled').to_equal(4);
  end test_builtins_hidden_outside_turn;

  -- The "status" of the result of a call through execute_agent_tool, as the
  -- provider makes it, or 'raised <sqlcode>'
  function call_status(
    p_tool in varchar2,
    p_args in varchar2
  ) return varchar2
  as
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings              := uc_ai_settings.build_from_globals;
    l_settings.initialized  := true;
    l_settings.enable_tools := true;
    l_settings.tool_tags    := apex_t_varchar2('apex_client');
    return json_value(
             uc_ai_tools_api.execute_agent_tool(
               p_tool_code => p_tool,
               p_arguments => json_object_t.parse(p_args),
               p_settings  => l_settings
             ),
             '$.status');
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return 'raised ' || sqlcode;
  end call_status;

  procedure test_builtins_reject_bad_input
  as
    l_exec number;
    l_turn number;
  begin
    uc_ai_chat_client.register_builtin_tools;
    l_exec := top_exec;
    l_turn := make_turn(gc_session, 'processing', gc_policy_all);

    -- control: a call that the policy allows is queued
    ut.expect(call_status('apex_refresh_region', '{"region":"orders"}'), 'refresh ok').to_equal('queued');
    ut.expect(call_status('apex_navigate', '{"page":"orders"}'), 'navigate ok').to_equal('queued');
    ut.expect(call_status('apex_set_item', '{"item":"P1_NAME","value":"x"}'), 'set_item ok').to_equal('queued');
    ut.expect(call_status('apex_show_message', '{"text":"Done."}'), 'message ok').to_equal('queued');

    -- one canonical bad input for each tool
    ut.expect(call_status('apex_refresh_region', '{"region":"secret"}'), 'region not allowed').to_equal('rejected');
    ut.expect(call_status('apex_navigate', '{"page":"https://example.com/"}'), 'url as page').to_equal('rejected');
    ut.expect(call_status('apex_set_item', '{"item":"P9_OTHER","value":"x"}'), 'item not allowed').to_equal('rejected');
    ut.expect(call_status('apex_show_message', '{"text":"ok","type":"warning"}'), 'bad type').to_equal('rejected');
  end test_builtins_reject_bad_input;

  -- ==========================================================================
  -- Builder fixtures
  -- ==========================================================================

  -- A recorded call as uc_ai_chat_widgets.turn_tool_calls shapes it. A null
  -- p_output leaves the member out, as for a result that is no JSON.
  function mk_call(
    p_name    in varchar2,
    p_args    in clob,
    p_output  in varchar2 default gc_queued,
    p_call_id in varchar2 default null
  ) return json_object_t
  as
    l_call json_object_t := json_object_t();
  begin
    l_call.put('name', p_name);
    if p_call_id is not null then
      l_call.put('toolCallId', p_call_id);
    end if;
    l_call.put('args', json_object_t.parse(p_args));
    if p_output is null then
      null;
    elsif substr(p_output, 1, 1) = '"' then
      -- a bare JSON string: the parser of this DOM does not take a scalar
      l_call.put('output', substr(p_output, 2, length(p_output) - 2));
    else
      l_call.put('output', json_element_t.parse(p_output));
    end if;
    return l_call;
  end mk_call;

  procedure add_call(
    pio_calls in out nocopy json_array_t,
    p_call    in json_object_t
  )
  as
  begin
    pio_calls.append(p_call);
  end add_call;

  -- The custom client tool with the given top level parameters. A name that
  -- starts with "~" is declared as a child of the parameter before it.
  procedure custom_tool(
    p_names in apex_t_varchar2
  )
  as
    l_tool_id   number;
    l_parent_id number;
    l_param_id  number;
  begin
    ensure_tool(gc_custom_tool);
    select t.id into l_tool_id from uc_ai_tools t where t.code = gc_custom_tool;
    <<name_loop>>
    for i in 1 .. p_names.count loop
      if substr(p_names(i), 1, 1) = '~' then
        insert into uc_ai_tool_parameters (tool_id, name, description, required, data_type, parent_param_id)
        values (l_tool_id, substr(p_names(i), 2), 'test', 0, 'string', l_parent_id);
      else
        insert into uc_ai_tool_parameters (tool_id, name, description, required, data_type)
        values (l_tool_id, p_names(i), 'test', 0, 'string')
        returning id into l_param_id;
        l_parent_id := l_param_id;
      end if;
    end loop name_loop;
  end custom_tool;

  -- Names of the actions, comma separated
  function names(
    p_list in json_array_t
  ) return varchar2
  as
    l_names varchar2(4000 char);
  begin
    <<action_loop>>
    for i in 0 .. p_list.get_size - 1 loop
      l_names := l_names || case when i > 0 then ',' end
                 || treat(p_list.get(i) as json_object_t).get_string('name');
    end loop action_loop;
    return l_names;
  end names;

  function act(
    p_list in json_array_t,
    p_idx  in pls_integer
  ) return json_object_t
  as
  begin
    return treat(p_list.get(p_idx) as json_object_t);
  end act;

  -- The args member of an action, in one serialisation
  function args_of(
    p_list in json_array_t,
    p_idx  in pls_integer
  ) return varchar2
  as
  begin
    return act(p_list, p_idx).get_object('args').to_string;
  end args_of;

  function build(
    p_calls  in json_array_t,
    p_policy in clob default gc_policy_custom
  ) return json_array_t
  as
  begin
    return uc_ai_chat_client.build_action_list(p_calls, p_policy);
  end build;

  function msg_call(
    p_text in varchar2
  ) return json_object_t
  as
  begin
    return mk_call('apex_show_message', args_s('text', p_text));
  end msg_call;

  procedure ensure_session(
    p_session in varchar2
  )
  as
    l_found pls_integer;
  begin
    -- @dblinter ignore(G-8110): count(*) over dual with exists is the existence probe itself
    select count(*)
      into l_found
      from dual
     where exists (select 1 from uc_ai_agent_sessions s where s.session_id = p_session);
    if l_found = 0 then
      insert into uc_ai_agent_sessions (session_id, status, created_by, last_activity_at)
      values (p_session, 'running', gc_user, systimestamp);
    end if;
  end ensure_session;

  -- A tool_call row and its tool_result row in the message log of an execution
  procedure add_tool_pair(
    p_exec    in number,
    p_seq     in number,
    p_name    in varchar2,
    p_input   in clob,
    p_output  in clob,
    p_call_id in varchar2
  )
  as
  begin
    insert into uc_ai_agent_messages (session_id, execution_id, seq, role, tool_name, tool_input, tool_call_id, created_at)
    values (gc_session, p_exec, p_seq, 'tool_call', p_name, p_input, p_call_id, systimestamp);
    insert into uc_ai_agent_messages (session_id, execution_id, seq, role, tool_name, tool_output, tool_call_id, tool_status, created_at)
    values (gc_session, p_exec, p_seq + 1, 'tool_result', p_name, p_output, p_call_id, 'success', systimestamp);
  end add_tool_pair;

  function action_count(
    p_user_msg in number
  ) return pls_integer
  as
    l_count pls_integer;
  begin
    select count(*) into l_count from uc_ai_chat_client_actions a where a.user_msg_id = p_user_msg;
    return l_count;
  end action_count;

  -- ==========================================================================
  -- Widgets package: turn_tool_calls and resolve_source
  -- ==========================================================================

  procedure test_turn_tool_calls_shape
  as
    l_exec  number;
    l_calls json_array_t;
    l_call  json_object_t;
  begin
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    add_tool_pair(l_exec, 1, 'functions.get_sales', '{"year":2025}', '[{"a":1}]', 'c1');
    add_tool_pair(l_exec, 3, 'show', 'not json {', 'plain text, no json', 'c2');
    -- a row from before the tool_call_id column: paired by order within the name
    add_tool_pair(l_exec, 5, 'old_tool', '{}', '{"x":1}', null);

    l_calls := uc_ai_chat_widgets.turn_tool_calls(l_exec);
    ut.expect(l_calls.get_size, 'three calls').to_equal(3);

    l_call := treat(l_calls.get(0) as json_object_t);
    ut.expect(l_call.get_string('name')).to_equal('functions.get_sales');
    ut.expect(l_call.get_string('toolCallId')).to_equal('c1');
    ut.expect(l_call.get_object('args').get_number('year')).to_equal(2025);
    ut.expect(l_call.get('output').is_array, 'output parsed').to_be_true();

    l_call := treat(l_calls.get(1) as json_object_t);
    ut.expect(l_call.get('args').is_string, 'args that are no JSON stay text').to_be_true();
    ut.expect(l_call.has('output'), 'output that is no JSON is left out').to_be_false();
    ut.expect(l_call.get_string('toolCallId')).to_equal('c2');

    l_call := treat(l_calls.get(2) as json_object_t);
    ut.expect(l_call.has('toolCallId'), 'legacy row has no call id').to_be_false();
    ut.expect(l_call.get_object('output').get_number('x'), 'legacy pairing by order').to_equal(1);

    ut.expect(uc_ai_chat_widgets.turn_tool_calls(l_exec + 100000).get_size, 'other execution').to_equal(0);
  end test_turn_tool_calls_shape;

  procedure test_resolve_source
  as
    l_calls json_array_t := json_array_t();
    l_rows  json_array_t;

    -- 0 when the source resolved, else the error code
    function code_of(
      p_source in varchar2,
      p_calls  in json_array_t
    ) return pls_integer
    as
    begin
      return case when uc_ai_chat_widgets.resolve_source(p_source, p_calls) is not null then 0 else 1 end;
    exception
      when others then
        return sqlcode;
    end code_of;
  begin
    add_call(l_calls, mk_call('get_sales', '{}', '[{"m":"Jan"}]'));
    add_call(l_calls, mk_call('get_sales', '{}', '{"rows":[{"m":"Feb"},{"m":"Mar"}]}'));

    l_rows := uc_ai_chat_widgets.resolve_source('tool:get_sales', l_calls);
    ut.expect(l_rows.get_size, 'latest call wins').to_equal(2);
    l_rows := uc_ai_chat_widgets.resolve_source('tool:GET_SALES', l_calls);
    ut.expect(l_rows.get_size, 'case ignored').to_equal(2);
    l_rows := uc_ai_chat_widgets.resolve_source('tool:functions.get_sales', l_calls);
    ut.expect(l_rows.get_size, 'prefix ignored').to_equal(2);

    ut.expect(code_of('get_sales', l_calls), 'no tool: prefix').to_equal(-20900);
    ut.expect(code_of('tool:nothing', l_calls), 'tool did not run').to_equal(-20900);
    ut.expect(code_of(null, l_calls), 'no source').to_equal(-20900);
  end test_resolve_source;

  -- ==========================================================================
  -- build_action_list
  -- ==========================================================================

  procedure test_build_skips_rejected_calls
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), gc_rejected));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), null));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), '"queued"'));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), '{"status":"queued-ish"}'));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), '{"status":["queued"]}'));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), '["queued"]'));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'nothing but a queued result counts').to_equal(0);

    -- control: the same call with a queued result
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), gc_queued));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'control').to_equal('apex_navigate');
  end test_build_skips_rejected_calls;

  procedure test_build_skips_approval_pending_call
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    -- the placeholder of the tool approval gate, and the refusal for a run with no approver
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'),
      '{"status":"approval_pending","approval_id":17,"message":"This call needs the user''s approval. It did not run."}'));
    add_call(l_calls, mk_call('apex_show_message', args_s('text', 'Hi'),
      '{"status":"refused","message":"This tool needs user approval, which this run cannot ask for. It did not run."}'));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'only a queued result gives an action').to_equal(0);

    -- control: the same call with a queued result is an action
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), gc_queued));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'control').to_equal('apex_navigate');
  end test_build_skips_approval_pending_call;

  procedure test_build_skips_server_tools
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    ensure_tool(gc_server_tool, 'server');
    custom_tool(apex_t_varchar2('title'));
    add_call(l_calls, mk_call(gc_server_tool, '{"title":"x"}'));
    add_call(l_calls, mk_call('TEST_CT_NO_SUCH_TOOL', '{"title":"x"}'));
    add_call(l_calls, mk_call('get_sales', '{"title":"x"}'));
    add_call(l_calls, mk_call(null, '{"title":"x"}'));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'server tool, unknown tool, no name').to_equal(0);

    -- a client tool the policy does not enable is dropped, an enabled one stays
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"x"}'));
    l_list := build(l_calls, gc_policy_nav);
    ut.expect(l_list.get_size, 'custom tool not in the policy').to_equal(0);
    l_list := build(l_calls);
    ut.expect(names(l_list), 'custom tool in the policy').to_equal(gc_custom_tool);

    -- a server tool is no action even when the policy names it
    l_list := build(l_calls, '{"' || gc_server_tool || '":[],"' || gc_custom_tool || '":[]}');
    ut.expect(names(l_list), 'policy names a server tool').to_equal(gc_custom_tool);
  end test_build_skips_server_tools;

  procedure test_build_matches_prefixed_name
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    add_call(l_calls, mk_call('functions.apex_navigate', args_s('page', 'orders')));
    add_call(l_calls, mk_call('APEX_SHOW_MESSAGE', args_s('text', 'Hi')));
    add_call(l_calls, mk_call('Functions.Apex_Set_Item', args_item('p1_name', 'x')));
    add_call(l_calls, mk_call('apex_refresh_region', args_s('region', 'orders')));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'canonical code, navigation last')
      .to_equal('apex_show_message,apex_set_item,apex_refresh_region,apex_navigate');
  end test_build_matches_prefixed_name;

  procedure test_build_drops_when_policy_disallows
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('title'));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', '99')));
    add_call(l_calls, mk_call('apex_set_item', args_item('P9_X', 'x')));
    add_call(l_calls, mk_call('apex_refresh_region', args_s('region', 'secret')));
    add_call(l_calls, mk_call('apex_show_message', args_s('text', 'Hi')));
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"x"}'));

    l_list := build(l_calls, gc_policy_all);
    ut.expect(names(l_list), 'only the show message is allowed').to_equal('apex_show_message');

    ut.expect(build(l_calls, '{"apex_navigate":["10"]}').get_size, 'tool not in policy, value not allowed').to_equal(0);
    ut.expect(build(l_calls, '{"apex_navigate":[]}').get_size, 'empty allow-list').to_equal(0);
    ut.expect(build(l_calls, '{}').get_size, 'empty policy').to_equal(0);
    ut.expect(build(l_calls, '[]').get_size, 'policy is an array').to_equal(0);
    ut.expect(build(l_calls, 'not json').get_size, 'policy does not parse').to_equal(0);
    ut.expect(build(l_calls, null).get_size, 'no policy').to_equal(0);
    ut.expect(build(null, gc_policy_all).get_size, 'no calls').to_equal(0);
  end test_build_drops_when_policy_disallows;

  procedure test_build_strips_ctx_and_undeclared_args
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('title', 'config', '~color', '_ctx', 'data_source'));

    -- built-in tool: canonical keys only
    add_call(l_calls, mk_call('apex_navigate', '{"page":"orders","evil":"x","_ctx":{"a":1},"url":"http://x"}'));
    -- custom tool: declared top level parameters only
    add_call(l_calls, mk_call(gc_custom_tool,
      '{"title":"T","config":{"color":"red","x":1},"color":"stray","extra":1,"_ctx":{"a":1},"data_source":null}',
      gc_queued, 'call-1'));
    l_list := build(l_calls);

    ut.expect(names(l_list)).to_equal('TEST_CT_CUSTOM,apex_navigate');
    ut.expect(norm(args_of(l_list, 0)), 'custom args')
      .to_equal(norm('{"title":"T","config":{"color":"red","x":1}}'));
    ut.expect(act(l_list, 0).has('data'), 'no data without a data_source').to_be_false();
    ut.expect(act(l_list, 0).get_string('toolCallId')).to_equal('call-1');
    ut.expect(norm(args_of(l_list, 1)), 'built-in args').to_equal(norm('{"page":"ORDERS"}'));
    ut.expect(act(l_list, 1).has('toolCallId'), 'no call id given').to_be_false();
    ut.expect(act(l_list, 0).to_string like '%_ctx%', 'no _ctx anywhere').to_be_false();
    ut.expect(act(l_list, 1).to_string like '%_ctx%', 'no _ctx in built-in').to_be_false();
  end test_build_strips_ctx_and_undeclared_args;

  procedure test_build_normalizes_values
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    add_call(l_calls, mk_call('apex_set_item', '{"item":"p1_name","value":123}'));
    add_call(l_calls, mk_call('apex_refresh_region', args_s('region', 'Detail-1')));
    add_call(l_calls, mk_call('apex_navigate', args_n('page', 10)));
    l_list := build(l_calls);

    ut.expect(l_list.get_size).to_equal(3);
    ut.expect(norm(args_of(l_list, 0)), 'item upper case, value as text')
      .to_equal(norm('{"item":"P1_NAME","value":"123"}'));
    ut.expect(norm(args_of(l_list, 1)), 'region as it is').to_equal(norm('{"region":"Detail-1"}'));
    ut.expect(norm(args_of(l_list, 2)), 'page number as text').to_equal(norm('{"page":"10"}'));

    -- a region differs by case: the validator refuses it, so no action
    l_calls := json_array_t();
    add_call(l_calls, mk_call('apex_refresh_region', args_s('region', 'DETAIL-1')));
    ut.expect(build(l_calls).get_size, 'region is case sensitive').to_equal(0);
  end test_build_normalizes_values;

  procedure test_build_show_message_clean
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    add_call(l_calls, msg_call('Order' || chr(10) || '42' || chr(7) || ' closed' || chr(9) || '.'));
    add_call(l_calls, mk_call('apex_show_message', '{"text":"Bad","type":"error"}'));
    add_call(l_calls, mk_call('apex_show_message', '{"text":"Odd","type":"warning"}'));
    add_call(l_calls, msg_call(chr(7) || chr(10)));
    l_list := build(l_calls);

    ut.expect(l_list.get_size, 'bad type and empty text are no action').to_equal(2);
    ut.expect(norm(args_of(l_list, 0)), 'control characters removed, default type')
      .to_equal(norm('{"text":"Order42 closed.","type":"success"}'));
    ut.expect(norm(args_of(l_list, 1)), 'type error stays').to_equal(norm('{"text":"Bad","type":"error"}'));
  end test_build_show_message_clean;

  procedure test_build_single_navigate_last
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    add_call(l_calls, mk_call('apex_navigate', args_s('page', '10'), gc_queued, 'n1'));
    add_call(l_calls, msg_call('one'));
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders'), gc_queued, 'n2'));
    add_call(l_calls, mk_call('apex_refresh_region', args_s('region', 'orders')));
    l_list := build(l_calls);

    ut.expect(names(l_list), 'one navigation, last')
      .to_equal('apex_show_message,apex_refresh_region,apex_navigate');
    ut.expect(norm(args_of(l_list, 2)), 'the last navigation wins').to_equal(norm('{"page":"ORDERS"}'));
    ut.expect(act(l_list, 2).get_string('toolCallId')).to_equal('n2');

    -- a rejected later navigation does not replace the earlier one
    add_call(l_calls, mk_call('apex_navigate', args_s('page', '10'), gc_rejected));
    l_list := build(l_calls);
    ut.expect(norm(args_of(l_list, 2)), 'rejected call keeps the earlier one').to_equal(norm('{"page":"ORDERS"}'));
  end test_build_single_navigate_last;

  procedure test_build_caps_action_count
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    <<msg_loop>>
    for i in 1 .. 12 loop
      add_call(l_calls, msg_call('m' || i));
    end loop msg_loop;

    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'at most 10').to_equal(uc_ai_chat_client.c_max_actions);
    ut.expect(act(l_list, 9).get_object('args').get_string('text'), 'the first ones stay').to_equal('m10');

    -- a navigation after the cap still comes last, the list stays at 10
    add_call(l_calls, mk_call('apex_navigate', args_s('page', 'orders')));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'still 10 with a navigation').to_equal(10);
    ut.expect(names(l_list) like '%apex_navigate', 'navigation last').to_be_true();
    ut.expect(act(l_list, 8).get_object('args').get_string('text'), 'nine messages before').to_equal('m9');

    -- exactly 10 actions are all kept
    l_calls := json_array_t();
    <<ten_loop>>
    for i in 1 .. 10 loop
      add_call(l_calls, msg_call('t' || i));
    end loop ten_loop;
    ut.expect(build(l_calls).get_size, 'ten are kept').to_equal(10);
  end test_build_caps_action_count;

  procedure test_build_drops_oversize_payload
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
    l_items json_array_t := json_array_t();
    l_args  json_object_t := json_object_t();
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('items'));

    <<chunk_loop>>
    for i in 1 .. 10 loop
      l_items.append(rpad('x', 30000, 'x'));
    end loop chunk_loop;
    l_args.put('items', l_items);
    add_call(l_calls, mk_call(gc_custom_tool, l_args.to_clob));
    add_call(l_calls, msg_call('stays'));

    l_list := build(l_calls);
    ut.expect(names(l_list), 'the big action is dropped, the other stays').to_equal('apex_show_message');

    -- control: a payload below the limit is kept
    l_items := json_array_t();
    <<small_loop>>
    for i in 1 .. 5 loop
      l_items.append(rpad('x', 30000, 'x'));
    end loop small_loop;
    l_args := json_object_t();
    l_args.put('items', l_items);
    l_calls := json_array_t();
    add_call(l_calls, mk_call(gc_custom_tool, l_args.to_clob));
    ut.expect(names(build(l_calls)), 'a payload below the limit').to_equal(gc_custom_tool);
  end test_build_drops_oversize_payload;

  procedure test_build_resolves_data_source
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
    l_rows  json_array_t := json_array_t();
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('title', 'data_source'));
    add_call(l_calls, mk_call('get_sales', '{"year":2024}', '[{"month":"Old","total":1}]'));
    add_call(l_calls, mk_call('get_sales', '{"year":2025}',
      '[{"month":"Jan","total":1200,"open":true,"note":null},{"month":"Feb","total":900.5}]'));
    add_call(l_calls, mk_call(gc_custom_tool,
      '{"title":"Sales 2025","data_source":"tool:get_sales","extra":1}'));
    l_list := build(l_calls);

    ut.expect(l_list.get_size).to_equal(1);
    ut.expect(norm(args_of(l_list, 0)), 'data_source is not sent').to_equal(norm('{"title":"Sales 2025"}'));
    ut.expect(norm(act(l_list, 0).get('data').to_string), 'latest call, scalar cells')
      .to_equal(norm('[{"month":"Jan","total":1200,"open":true,"note":null},{"month":"Feb","total":900.5}]'));
    ut.expect(act(l_list, 0).to_string like '%data_source%', 'no data_source anywhere').to_be_false();

    -- an object result: its first array member
    l_calls := json_array_t();
    add_call(l_calls, mk_call('get_sales', '{}', '{"count":1,"rows":[{"month":"Mar"}]}'));
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"T","data_source":"tool:GET_SALES"}'));
    l_list := build(l_calls);
    ut.expect(norm(act(l_list, 0).get('data').to_string), 'object result').to_equal(norm('[{"month":"Mar"}]'));

    -- exactly 500 rows are fine
    l_calls := json_array_t();
    <<row_loop>>
    for i in 1 .. 500 loop
      l_rows.append(json_object_t('{"n":' || i || '}'));
    end loop row_loop;
    add_call(l_calls, mk_call('get_sales', '{}', l_rows.to_string));
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"T","data_source":"tool:get_sales"}'));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, '500 rows').to_equal(1);
    ut.expect(treat(act(l_list, 0).get('data') as json_array_t).get_size).to_equal(500);

    -- a data_source that is missing or null gives an action without data
    l_calls := json_array_t();
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"A"}'));
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"B","data_source":null}'));
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'no data source').to_equal(2);
    ut.expect(act(l_list, 1).has('data')).to_be_false();
  end test_build_resolves_data_source;

  procedure test_build_drops_bad_data_source
  as
    l_rows json_array_t := json_array_t();

    -- The custom action with the given source and the output of get_sales is
    -- dropped, the show message after it stays.
    procedure check_dropped(
      p_label  in varchar2,
      p_source in varchar2,
      p_rows   in clob
    )
    as
      l_calls json_array_t := json_array_t();
      l_list  json_array_t;
    begin
      add_call(l_calls, mk_call('get_sales', '{}', p_rows));
      add_call(l_calls, mk_call(gc_custom_tool, '{"title":"T","data_source":' || p_source || '}'));
      add_call(l_calls, msg_call('stays'));
      l_list := build(l_calls);
      ut.expect(names(l_list), p_label).to_equal('apex_show_message');
    end check_dropped;
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('title', 'data_source'));

    check_dropped('not a tool source', '"https://example.com/x"', '[{"a":1}]');
    check_dropped('source of a tool that did not run', '"tool:nothing"', '[{"a":1}]');
    check_dropped('source is a number', '5', '[{"a":1}]');
    check_dropped('source is an object', '{"a":1}', '[{"a":1}]');
    check_dropped('empty source', '""', '[{"a":1}]');
    check_dropped('nested cell', '"tool:get_sales"', '[{"a":{"b":1}}]');
    check_dropped('array cell', '"tool:get_sales"', '[{"a":[1]}]');
    check_dropped('row is no object', '"tool:get_sales"', '[1,2]');
    check_dropped('output holds no rows', '"tool:get_sales"', '{"status":"ok"}');
    check_dropped('output is a string', '"tool:get_sales"', '"text"');

    <<row_loop>>
    for i in 1 .. 501 loop
      l_rows.append(json_object_t('{"n":' || i || '}'));
    end loop row_loop;
    check_dropped('501 rows', '"tool:get_sales"', l_rows.to_clob);
  end test_build_drops_bad_data_source;

  -- ==========================================================================
  -- store_actions
  -- ==========================================================================

  procedure test_store_actions_writes_rows
  as
    l_exec    number;
    l_turn    number;
    l_seqs    varchar2(200 char);
    l_codes   varchar2(500 char);
    l_ids     varchar2(500 char);
    l_payload clob;
    l_count   pls_integer;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    l_turn := make_turn(gc_session, 'processing', gc_policy_all);

    add_tool_pair(l_exec, 1, 'functions.apex_navigate', '{"page":"orders"}', gc_queued, 'call_nav');
    add_tool_pair(l_exec, 3, 'apex_show_message', '{"text":"Done"}', gc_queued, 'call_msg');
    add_tool_pair(l_exec, 5, 'apex_set_item', '{"item":"p1_name","value":"x"}', gc_queued, 'call_item');
    add_tool_pair(l_exec, 7, 'apex_show_message', '{"text":"Bad"}', 'text that is no JSON', 'call_bad');
    add_tool_pair(l_exec, 9, 'apex_show_message', '{"text":"Rej"}', gc_rejected, 'call_rej');
    add_tool_pair(l_exec, 11, 'apex_refresh_region', '{"region":"secret"}', gc_queued, 'call_secret');

    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_all, gc_user);

    select listagg(a.seq, ',') within group (order by a.seq),
           listagg(a.tool_code, ',') within group (order by a.seq),
           listagg(a.tool_call_id, ',') within group (order by a.seq)
      into l_seqs, l_codes, l_ids
      from uc_ai_chat_client_actions a
     where a.user_msg_id = l_turn;

    ut.expect(l_seqs, 'consecutive seq').to_equal('1,2,3');
    ut.expect(l_codes, 'navigation last').to_equal('apex_show_message,apex_set_item,apex_navigate');
    ut.expect(l_ids, 'tool call ids').to_equal('call_msg,call_item,call_nav');

    select count(*)
      into l_count
      from uc_ai_chat_client_actions a
      join uc_ai_chat_messages m on m.id = a.user_msg_id and m.role = 'user'
     where a.user_msg_id = l_turn
       and a.session_id = gc_session
       and a.execution_id = l_exec
       and a.created_by = gc_user
       and a.claimed_at is null
       and a.created_at is not null;
    ut.expect(l_count, 'session, execution, user, FK to a real user message, unclaimed').to_equal(3);

    select a.payload
      into l_payload
      from uc_ai_chat_client_actions a
     where a.user_msg_id = l_turn and a.seq = 3;
    ut.expect(norm(l_payload), 'payload is the action')
      .to_equal(norm('{"name":"apex_navigate","toolCallId":"call_nav","args":{"page":"ORDERS"}}'));
  end test_store_actions_writes_rows;

  procedure test_store_actions_second_call_keeps_first
  as
    l_exec   number;
    l_turn   number;
    l_before varchar2(1000 char);
    l_after  varchar2(1000 char);

    function snapshot_rows(p_turn in number) return varchar2
    as
      l_text varchar2(1000 char);
    begin
      select listagg(a.id || ':' || a.seq || ':' || a.tool_code, ',') within group (order by a.seq)
        into l_text
        from uc_ai_chat_client_actions a
       where a.user_msg_id = p_turn;
      return l_text;
    end snapshot_rows;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    l_turn := make_turn(gc_session, 'processing', gc_policy_all);
    add_tool_pair(l_exec, 1, 'apex_show_message', '{"text":"One"}', gc_queued, 'a');
    add_tool_pair(l_exec, 3, 'apex_navigate', '{"page":"10"}', gc_queued, 'b');

    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_all, gc_user);
    l_before := snapshot_rows(l_turn);
    ut.expect(action_count(l_turn), 'first call').to_equal(2);

    -- the same call again, then a call with more calls: the first set stays
    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_all, gc_user);
    add_tool_pair(l_exec, 5, 'apex_show_message', '{"text":"Two"}', gc_queued, 'c');
    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_all, gc_user);
    l_after := snapshot_rows(l_turn);

    ut.expect(l_after, 'rows and ids unchanged').to_equal(l_before);
    ut.expect(action_count(l_turn), 'no extra row').to_equal(2);
  end test_store_actions_second_call_keeps_first;

  procedure test_store_actions_never_raises
  as
    l_exec number;
    l_turn number;

    -- 0 when the call returned, else the error code it raised
    function store_code(
      p_turn    in number,
      p_session in varchar2,
      p_exec    in number,
      p_policy  in clob
    ) return pls_integer
    as
    begin
      uc_ai_chat_client.store_actions(p_turn, p_session, p_exec, p_policy, gc_user);
      return 0;
    exception
      when others then
        return sqlcode;
    end store_code;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    l_turn := make_turn(gc_session, 'processing', gc_policy_all);
    add_tool_pair(l_exec, 1, 'apex_show_message', '{"text":"One"}', gc_queued, 'a');

    ut.expect(store_code(l_turn, gc_session, l_exec, null), 'no policy').to_equal(0);
    ut.expect(store_code(l_turn, gc_session, l_exec, 'not json'), 'policy that does not parse').to_equal(0);
    ut.expect(store_code(l_turn, gc_session, null, gc_policy_all), 'no execution').to_equal(0);
    ut.expect(store_code(null, gc_session, l_exec, gc_policy_all), 'no user message').to_equal(0);
    ut.expect(store_code(l_turn, gc_session, l_exec + 100000, gc_policy_all), 'unknown execution').to_equal(0);
    ut.expect(action_count(l_turn), 'nothing stored so far').to_equal(0);

    -- writes that fail: no such user message (FK), no session (not null)
    ut.expect(store_code(-1, gc_session, l_exec, gc_policy_all), 'user message does not exist').to_equal(0);
    ut.expect(store_code(l_turn, null, l_exec, gc_policy_all), 'no session id').to_equal(0);
    ut.expect(action_count(l_turn), 'a failed write leaves no row').to_equal(0);
    ut.expect(action_count(-1), 'no row for the missing message').to_equal(0);

    -- control: the same data with valid arguments is stored
    ut.expect(store_code(l_turn, gc_session, l_exec, gc_policy_all), 'control').to_equal(0);
    ut.expect(action_count(l_turn), 'control wrote the action').to_equal(1);
  end test_store_actions_never_raises;

  -- ==========================================================================
  -- claim_action and write_actions
  -- The rows are COMMITTED (claim_action cannot see more) and removed by
  -- purge_committed.
  -- ==========================================================================

  -- A committed user row of a test session
  function committed_turn(
    p_status  in varchar2 default 'done',
    p_session in varchar2 default gc_session
  ) return number
  as
    l_id number;
  begin
    l_id := make_turn(p_session, p_status, gc_policy_all);
    commit;
    return l_id;
  end committed_turn;

  -- A committed action. p_age_seconds backdates created_at.
  function committed_action(
    p_turn        in number,
    p_seq         in number,
    p_payload     in clob,
    p_tool        in varchar2 default 'apex_show_message',
    p_user        in varchar2 default gc_user,
    p_session     in varchar2 default gc_session,
    p_age_seconds in number   default 0
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_client_actions (
      user_msg_id, session_id, seq, tool_code, payload, created_by, created_at
    ) values (
      p_turn, p_session, p_seq, p_tool, p_payload, p_user,
      systimestamp - numtodsinterval(p_age_seconds, 'second')
    )
    returning id into l_id;
    commit;
    return l_id;
  end committed_action;

  procedure backdate(
    p_action  in number,
    p_seconds in number
  )
  as
  begin
    update uc_ai_chat_client_actions
       set created_at = systimestamp - numtodsinterval(p_seconds, 'second')
     where id = p_action;
    commit;
  end backdate;

  function is_claimed(
    p_action in number
  ) return boolean
  as
    l_claimed_at timestamp;
  begin
    select a.claimed_at into l_claimed_at from uc_ai_chat_client_actions a where a.id = p_action;
    return l_claimed_at is not null;
  end is_claimed;

  -- The result of a claim as text: 'ok' for null
  function claim(
    p_action  in number,
    p_session in varchar2 default gc_session,
    p_user    in varchar2 default gc_user
  ) return varchar2
  as
  begin
    return nvl(uc_ai_chat_client.claim_action(p_action, p_session, p_user), 'ok');
  end claim;

  -- What write_actions writes into an object, as the browser would read it
  function written(
    p_turn in number,
    p_user in varchar2 default gc_user
  ) return json_object_t
  as
    l_out clob;
  begin
    apex_json.initialize_clob_output;
    apex_json.open_object;
    uc_ai_chat_client.write_actions(p_turn, p_user);
    apex_json.close_object;
    l_out := apex_json.get_clob_output;
    apex_json.free_output;
    return treat(json_element_t.parse(l_out) as json_object_t);
  exception
    when others then
      apex_json.free_output;
      raise;
  end written;

  -- 'id:seq:name' of every written action, comma separated, in written order.
  -- 'absent' when the member is missing.
  function listed(
    p_written in json_object_t
  ) return varchar2
  as
    l_arr  json_array_t;
    l_act  json_object_t;
    l_text varchar2(4000 char);
  begin
    if not p_written.has('clientActions') then
      return 'absent';
    end if;
    l_arr := p_written.get_array('clientActions');
    <<action_loop>>
    for i in 0 .. l_arr.get_size - 1 loop
      l_act := treat(l_arr.get(i) as json_object_t);
      l_text := l_text || case when i > 0 then ',' end
        || l_act.get_number('actionId') || ':' || l_act.get_number('seq') || ':' || l_act.get_string('name');
    end loop action_loop;
    return nvl(l_text, 'empty');
  end listed;

  procedure test_claim_once
  as
    l_turn   number;
    l_action number;
    l_other  number;
  begin
    l_turn   := committed_turn;
    l_action := committed_action(l_turn, 1, gc_pl_message);
    l_other  := committed_action(l_turn, 2, gc_pl_message);

    ut.expect(claim(l_action), 'first claim').to_equal('ok');
    ut.expect(is_claimed(l_action), 'claimed_at is set').to_be_true();
    ut.expect(claim(l_action), 'second claim').to_equal(uc_ai_chat_client.c_claim_already_claimed);
    ut.expect(claim(l_action), 'third claim').to_equal(uc_ai_chat_client.c_claim_already_claimed);
    ut.expect(is_claimed(l_other), 'the other action is not touched').to_be_false();

    -- the claim is committed on its own: a rollback of the caller does not undo it
    rollback;
    ut.expect(is_claimed(l_action), 'the claim survives a rollback of the caller').to_be_true();
  end test_claim_once;

  procedure test_claim_other_user_not_found
  as
    l_turn   number;
    l_action number;
  begin
    l_turn   := committed_turn;
    l_action := committed_action(l_turn, 1, gc_pl_message, p_user => gc_other_user);

    ut.expect(claim(l_action, p_user => gc_user), 'claim of an action of another user')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_action), 'it stays unclaimed').to_be_false();

    ut.expect(claim(l_action, p_user => gc_other_user), 'control: the owner can claim it').to_equal('ok');

    -- an action that is claimed already looks the same to a stranger: not found
    ut.expect(claim(l_action, p_user => gc_user), 'stranger after the claim of the owner')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
  end test_claim_other_user_not_found;

  procedure test_claim_wrong_session_not_found
  as
    l_turn   number;
    l_action number;
  begin
    l_turn   := committed_turn;
    l_action := committed_action(l_turn, 1, gc_pl_message);

    ut.expect(claim(l_action, p_session => gc_other_session), 'wrong session')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim(l_action, p_session => null), 'no session')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_action), 'it stays unclaimed').to_be_false();
    ut.expect(claim(l_action), 'control: the right session claims it').to_equal('ok');
  end test_claim_wrong_session_not_found;

  procedure test_claim_unknown_id_not_found
  as
    l_turn   number;
    l_action number;
  begin
    l_turn   := committed_turn;
    l_action := committed_action(l_turn, 1, gc_pl_message);

    ut.expect(claim(l_action + 100000), 'unknown id').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim(-1), 'negative id').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(uc_ai_chat_client.claim_action(null, gc_session, gc_user), 'null id')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(uc_ai_chat_client.claim_action(l_action, gc_session, null), 'no user')
      .to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_action), 'it stays unclaimed').to_be_false();
  end test_claim_unknown_id_not_found;

  procedure test_claim_expired
  as
    l_turn  number;
    l_old   number;
    l_edge  number;
    l_fresh number;
    c_ttl   constant number := uc_ai_chat_client.c_action_ttl_seconds;
  begin
    l_turn  := committed_turn;
    l_old   := committed_action(l_turn, 1, gc_pl_message, p_age_seconds => c_ttl + 5);
    l_fresh := committed_action(l_turn, 2, gc_pl_message, p_age_seconds => c_ttl - 60);
    l_edge  := committed_action(l_turn, 3, gc_pl_message);

    ut.expect(claim(l_old), 'older than the time to live').to_equal(uc_ai_chat_client.c_claim_expired);
    ut.expect(is_claimed(l_old), 'an expired action is not claimed').to_be_false();
    ut.expect(claim(l_old), 'again').to_equal(uc_ai_chat_client.c_claim_expired);

    ut.expect(claim(l_fresh), 'a minute before the end of the time to live').to_equal('ok');
    ut.expect(claim(l_edge), 'new action').to_equal('ok');

    -- an action that is old but claimed reports the claim, not the expiry
    backdate(l_edge, c_ttl + 5);
    ut.expect(claim(l_edge), 'claimed and old').to_equal(uc_ai_chat_client.c_claim_already_claimed);
  end test_claim_expired;

  procedure test_claim_turn_not_done
  as
    l_proc   number;
    l_action number;

    -- A new turn is the newest turn of the session, with an action. Its claim
    -- result is returned.
    function claim_in_status(
      p_status in varchar2
    ) return varchar2
    as
      l_turn number;
    begin
      l_turn := committed_turn(p_status);
      return claim(committed_action(l_turn, 1, gc_pl_message));
    end claim_in_status;
  begin
    ut.expect(claim_in_status('pending'), 'pending turn').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim_in_status('processing'), 'processing turn').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim_in_status('error'), 'turn with an error').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim_in_status('cancelled'), 'cancelled turn').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim_in_status('done'), 'control: done turn').to_equal('ok');

    -- the same action works as soon as its turn is done
    l_proc   := committed_turn('processing');
    l_action := committed_action(l_proc, 1, gc_pl_message);
    ut.expect(claim(l_action), 'processing').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_action), 'no claim on a turn that is not done').to_be_false();
    update uc_ai_chat_messages set turn_status = 'done' where id = l_proc;
    commit;
    ut.expect(claim(l_action), 'turn is done now').to_equal('ok');
  end test_claim_turn_not_done;

  procedure test_claim_older_turn_not_found
  as
    l_old    number;
    l_new    number;
    l_a_old  number;
    l_a_new  number;
  begin
    l_old   := committed_turn;
    l_a_old := committed_action(l_old, 1, gc_pl_message);
    ut.expect(listed(written(l_old)), 'control: the newest turn is served').to_equal(l_a_old || ':1:apex_show_message');

    -- a new message of the user: the actions of the older turn are gone
    l_new   := committed_turn;
    l_a_new := committed_action(l_new, 1, gc_pl_message);

    ut.expect(claim(l_a_old), 'claim of an action of an older turn').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_a_old), 'it stays unclaimed').to_be_false();
    ut.expect(listed(written(l_old)), 'write_actions omits the older turn').to_equal('absent');
    ut.expect(listed(written(l_new)), 'the newest turn is served').to_equal(l_a_new || ':1:apex_show_message');
    ut.expect(claim(l_a_new), 'the newest turn can be claimed').to_equal('ok');

    -- a newer turn of ANOTHER session does not hide this one
    l_old := committed_turn(p_session => gc_other_session);
    ut.expect(claim(l_a_new), 'a turn of another session does not count').to_equal(uc_ai_chat_client.c_claim_already_claimed);
    ut.expect(l_old is not null, 'fixture').to_be_true();
  end test_claim_older_turn_not_found;

  procedure test_claim_leaves_other_actions
  as
    l_turn  number;
    l_turn2 number;
    l_a1    number;
    l_a2    number;
    l_a3    number;
    l_b1    number;
    l_other number;
  begin
    -- l_turn is the newest turn: only its actions can be claimed
    l_turn2 := committed_turn;
    l_turn  := committed_turn;
    l_a1    := committed_action(l_turn, 1, gc_pl_message);
    l_a2    := committed_action(l_turn, 2, gc_pl_message);
    l_a3    := committed_action(l_turn, 3, gc_pl_message);
    l_b1    := committed_action(l_turn2, 1, gc_pl_message);
    l_other := committed_action(l_turn2, 2, gc_pl_message, p_user => gc_other_user);

    ut.expect(claim(l_a2), 'claim the middle one').to_equal('ok');
    ut.expect(is_claimed(l_a1), 'seq 1').to_be_false();
    ut.expect(is_claimed(l_a3), 'seq 3').to_be_false();
    ut.expect(is_claimed(l_b1), 'other turn').to_be_false();
    ut.expect(is_claimed(l_other), 'action of another user').to_be_false();
    ut.expect(is_claimed(l_a2), 'the claimed one').to_be_true();
  end test_claim_leaves_other_actions;

  procedure test_write_actions_only_unclaimed
  as
    l_turn  number;
    l_a1    number;
    l_a2    number;
    l_a3    number;
    l_out   json_object_t;
    l_arr   json_array_t;
    l_chart json_object_t;
  begin
    l_turn := committed_turn;
    -- inserted out of order: the output is ordered by seq
    l_a3 := committed_action(l_turn, 3, gc_pl_chart, 'TEST_CT_CUSTOM');
    l_a1 := committed_action(l_turn, 1, gc_pl_message);
    l_a2 := committed_action(l_turn, 2, gc_pl_message);

    ut.expect(listed(written(l_turn)), 'all three, by seq')
      .to_equal(l_a1 || ':1:apex_show_message,' || l_a2 || ':2:apex_show_message,' || l_a3 || ':3:TEST_CT_CUSTOM');

    ut.expect(claim(l_a2), 'claim the middle one').to_equal('ok');
    l_out := written(l_turn);
    ut.expect(listed(l_out), 'the claimed one is gone')
      .to_equal(l_a1 || ':1:apex_show_message,' || l_a3 || ':3:TEST_CT_CUSTOM');

    -- the keys of the contract: actionId, seq, name, args, and data only when present
    l_arr := l_out.get_array('clientActions');
    ut.expect(norm(treat(l_arr.get(0) as json_object_t).to_clob), 'action without data')
      .to_equal(norm('{"actionId":' || l_a1 || ',"seq":1,"name":"apex_show_message","args":{"text":"Order 42 is closed.","type":"success"}}'));
    l_chart := treat(l_arr.get(1) as json_object_t);
    ut.expect(norm(l_chart.to_clob), 'action with data')
      .to_equal(norm('{"actionId":' || l_a3 || ',"seq":3,"name":"TEST_CT_CUSTOM","args":{"title":"Sales"},"data":[{"month":"Jan","total":1200}]}'));

    ut.expect(claim(l_a1), 'claim the first').to_equal('ok');
    ut.expect(claim(l_a3), 'claim the last').to_equal('ok');
    ut.expect(listed(written(l_turn)), 'all claimed: absent').to_equal('absent');
  end test_write_actions_only_unclaimed;

  procedure test_write_actions_omits_expired
  as
    l_turn  number;
    l_old   number;
    l_fresh number;
    c_ttl   constant number := uc_ai_chat_client.c_action_ttl_seconds;
  begin
    l_turn  := committed_turn;
    l_old   := committed_action(l_turn, 1, gc_pl_message, p_age_seconds => c_ttl + 5);
    l_fresh := committed_action(l_turn, 2, gc_pl_message, p_age_seconds => c_ttl - 60);

    ut.expect(listed(written(l_turn)), 'only the fresh one')
      .to_equal(l_fresh || ':2:apex_show_message');

    backdate(l_fresh, c_ttl + 5);
    ut.expect(listed(written(l_turn)), 'all expired: absent').to_equal('absent');
    ut.expect(is_claimed(l_old), 'write_actions claims nothing').to_be_false();
  end test_write_actions_omits_expired;

  procedure test_write_actions_absent_when_none
  as
    l_none   number;
    l_proc   number;
    l_done   number;
    l_unused number;
    l_other  number;
    l_out    json_object_t;
  begin
    l_none := committed_turn;
    ut.expect(listed(written(l_none)), 'turn without actions').to_equal('absent');
    l_out := written(l_none);
    ut.expect(l_out.get_size, 'the object stays empty: no empty array').to_equal(0);

    l_proc   := committed_turn('processing');
    l_unused := committed_action(l_proc, 1, gc_pl_message);
    ut.expect(listed(written(l_proc)), 'turn that is not done').to_equal('absent');

    l_done  := committed_turn;
    l_other := committed_action(l_done, 1, gc_pl_message, p_user => gc_other_user);
    ut.expect(listed(written(l_done)), 'action of another user').to_equal('absent');
    ut.expect(listed(written(l_done, gc_other_user)), 'control: the other user sees it')
      .to_equal(l_other || ':1:apex_show_message');
    ut.expect(listed(written(null)), 'no user message').to_equal('absent');
    ut.expect(is_claimed(l_unused), 'write_actions claims nothing').to_be_false();
  end test_write_actions_absent_when_none;

  procedure test_write_actions_shape
  as
    l_turn    number;
    l_action  number;
    l_payload json_object_t := json_object_t();
    l_args    json_object_t := json_object_t();
    l_nested  json_object_t := json_object_t();
    l_list    json_array_t  := json_array_t();
    l_row     json_object_t := json_object_t();
    l_data    json_array_t  := json_array_t();
    l_big     clob;
    l_act     json_object_t;
    l_got     json_object_t;
  begin
    l_big := to_clob(rpad('x', 20000, 'x')) || rpad('x', 20000, 'x');

    l_nested.put('flag', true);
    l_nested.put_null('nothing');
    l_nested.put('n', 12.5);
    l_list := json_array_t.parse('["a",2,true,null,{"k":"v"}]');
    l_args.put('text', l_big);
    l_args.put('nested', l_nested);
    l_args.put('list', l_list);
    l_args.put('quote', 'say "hi" \ and <b>bold</b>' || chr(10) || 'line two');
    l_row.put('month', 'Jan');
    l_row.put('total', 1200);
    l_row.put_null('note');
    l_data.append(l_row);
    l_payload.put('name', 'TEST_CT_CUSTOM');
    l_payload.put('args', l_args);
    l_payload.put('data', l_data);

    l_turn   := committed_turn;
    l_action := committed_action(l_turn, 1, l_payload.to_clob, 'TEST_CT_CUSTOM');

    l_act := treat(written(l_turn).get_array('clientActions').get(0) as json_object_t);
    ut.expect(l_act.get_number('actionId'), 'actionId').to_equal(l_action);
    ut.expect(l_act.get_string('name'), 'name').to_equal('TEST_CT_CUSTOM');
    l_got := l_act.get_object('args');
    ut.expect(length(l_got.get_clob('text')), 'text over 32 KB is complete').to_equal(40000);
    ut.expect(norm(l_got.get_object('nested').to_clob), 'nested object')
      .to_equal(norm('{"flag":true,"nothing":null,"n":12.5}'));
    ut.expect(norm(l_got.get_array('list').to_clob), 'array of mixed values')
      .to_equal(norm('["a",2,true,null,{"k":"v"}]'));
    ut.expect(l_got.get_string('quote'), 'quotes, backslash, markup and line break survive as text')
      .to_equal('say "hi" \ and <b>bold</b>' || chr(10) || 'line two');
    ut.expect(norm(l_act.get_array('data').to_clob), 'data rows with a null cell')
      .to_equal(norm('[{"month":"Jan","total":1200,"note":null}]'));
  end test_write_actions_shape;

  -- A page value that is no page id or alias, and a page that is no page of the
  -- application: left out in every context (with or without an APEX session). The
  -- message of the same turn stays. This is what the url tests can always check.
  procedure expect_unusable_pages_omitted(
    p_label in varchar2
  )
  as
    l_turn number;
    l_msg  number;
    l_bad  number;
    l_none number;
  begin
    l_turn := committed_turn;
    l_msg  := committed_action(l_turn, 1, gc_pl_message);
    l_bad  := committed_action(l_turn, 2, gc_pl_nav_url, 'apex_navigate');
    l_none := committed_action(l_turn, 3, '{"name":"apex_navigate","args":{"page":"NO_SUCH_PAGE_XYZ"}}', 'apex_navigate');

    ut.expect(listed(written(l_turn)), p_label || ': a url value and a missing page are left out, the message stays')
      .to_equal(l_msg || ':1:apex_show_message');
    ut.expect(is_claimed(l_bad) or is_claimed(l_none), p_label || ': a left out action is not claimed by the fetch').to_be_false();
  end expect_unusable_pages_omitted;

  procedure test_write_actions_navigate_without_url
  as
    l_turn number;
    l_msg  number;
    l_nav  number;
  begin
    -- Without an APEX session apex_page.get_url does not raise, it gives a url
    -- without application and session ("f?p=:ORDERS::::::"). write_actions leaves
    -- the navigation out then.
    if apex_application.g_instance is not null then
      sys.dbms_output.put_line('test_write_actions_navigate_without_url: an APEX session is active, only the pages that are never usable are checked');
      expect_unusable_pages_omitted('with a session');
      return;
    end if;

    l_turn := committed_turn;
    l_msg  := committed_action(l_turn, 1, gc_pl_message);
    l_nav  := committed_action(l_turn, 2, gc_pl_nav, 'apex_navigate');

    ut.expect(listed(written(l_turn)), 'no session: the navigation is left out, the message stays')
      .to_equal(l_msg || ':1:apex_show_message');
    ut.expect(is_claimed(l_nav), 'a left out action is not claimed by the fetch').to_be_false();
    expect_unusable_pages_omitted('no session');
  end test_write_actions_navigate_without_url;

  procedure test_write_actions_navigate_url
  as
    l_turn    number;
    l_msg     number;
    l_nav     number;
    l_url_row number;
    l_created boolean := false;
    l_out     json_object_t;
    l_arr     json_array_t;
    l_listed  varchar2(4000 char);
    l_url     varchar2(4000 char);
    l_failed  varchar2(4000 char);
    l_page    number;
    l_session number;
    l_missing number;
  begin
    if apex_application.g_instance is not null then
      sys.dbms_output.put_line('test_write_actions_navigate_url: SKIPPED the url part, an APEX session is already active');
      expect_unusable_pages_omitted('session already active');
      return;
    end if;

    begin
      uc_ai_agent_exec_api.create_apex_session_if_needed;
      l_created := apex_application.g_instance is not null;
    exception
      when others then -- @dblinter ignore(G-5040): no application or no rights: the test is skipped, not failed
        l_created := false;
    end;
    if not l_created then
      sys.dbms_output.put_line('test_write_actions_navigate_url: SKIPPED the url part, no APEX session could be created');
      expect_unusable_pages_omitted('no session could be created');
      return;
    end if;

    begin
      l_session := apex_application.g_instance;
      -- a page that exists in the application of the session
      select min(p.page_id)
        into l_page
        from apex_application_pages p
       where p.application_id = apex_application.g_flow_id
         and p.page_id > 0;

      l_turn    := committed_turn;
      l_msg     := committed_action(l_turn, 1, gc_pl_message);
      l_nav     := committed_action(l_turn, 2, '{"name":"apex_navigate","args":{"page":"' || l_page || '"}}', 'apex_navigate');
      -- never a url, whatever the policy says: judged again at fetch time
      l_url_row := committed_action(l_turn, 3, gc_pl_nav_url, 'apex_navigate');
      -- a page value that fits the pattern but is no page of the application
      l_missing := committed_action(l_turn, 4, '{"name":"apex_navigate","args":{"page":"NO_SUCH_PAGE_XYZ"}}', 'apex_navigate');

      l_out    := written(l_turn);
      l_listed := listed(l_out);
      l_arr    := l_out.get_array('clientActions');
      l_url    := treat(l_arr.get(l_arr.get_size - 1) as json_object_t).get_string('url');
      l_failed := case when treat(l_arr.get(0) as json_object_t).has('url') then 'url on the message' end;
    exception
      when others then -- @dblinter ignore(G-5040): the session is ended first, then the error is reported
        l_failed := 'raised ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace;
    end;

    begin
      apex_session.delete_session;
    exception
      when others then -- @dblinter ignore(G-5040): a session that cannot be ended must not hide the test result
        sys.dbms_output.put_line('test_write_actions_navigate_url: the APEX session could not be deleted: ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
    end;

    ut.expect(l_failed, 'no error').to_be_null();
    ut.expect(l_listed, 'message and the valid navigation, not the URL value')
      .to_equal(l_msg || ':1:apex_show_message,' || l_nav || ':2:apex_navigate');
    ut.expect(l_url, 'url of the page').to_be_not_null();
    ut.expect(instr(l_url, to_char(l_session)) > 0, 'the url holds the session: ' || l_url).to_be_true();
    ut.expect(instr(l_url, 'evil') = 0, 'no model text besides the page').to_be_true();
    ut.expect(instr(l_url, 'f?p=:') = 0, 'a url with application and session: ' || l_url).to_be_true();
    ut.expect(l_url_row is not null and l_missing is not null, 'fixture').to_be_true();
  end test_write_actions_navigate_url;

  -- ==========================================================================
  -- Review follow-up: repeated call ids, data source policy, active tools
  -- ==========================================================================

  -- A call and its result as two rows of the message log, with a free seq
  procedure add_call_row(
    p_exec    in number,
    p_seq     in number,
    p_name    in varchar2,
    p_input   in clob,
    p_call_id in varchar2
  )
  as
  begin
    insert into uc_ai_agent_messages (session_id, execution_id, seq, role, tool_name, tool_input, tool_call_id, created_at)
    values (gc_session, p_exec, p_seq, 'tool_call', p_name, p_input, p_call_id, systimestamp);
  end add_call_row;

  procedure add_result_row(
    p_exec    in number,
    p_seq     in number,
    p_name    in varchar2,
    p_output  in clob,
    p_call_id in varchar2
  )
  as
  begin
    insert into uc_ai_agent_messages (session_id, execution_id, seq, role, tool_name, tool_output, tool_call_id, tool_status, created_at)
    values (gc_session, p_exec, p_seq, 'tool_result', p_name, p_output, p_call_id, 'success', systimestamp);
  end add_result_row;

  function status_of(
    p_call in json_element_t
  ) return varchar2
  as
    l_call json_object_t := treat(p_call as json_object_t);
  begin
    return case when l_call.has('output') then treat(l_call.get('output') as json_object_t).get_string('status') end;
  end status_of;

  procedure test_turn_tool_calls_repeated_ids
  as
    l_exec  number;
    l_calls json_array_t;
    l_list  json_array_t;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);

    -- the same id, the same tool, two tool rounds: the first call is rejected,
    -- the second one is queued. Each call keeps its own result.
    add_tool_pair(l_exec, 1, 'apex_show_message', '{"text":"Rejected one"}', gc_rejected, 'tool_call_0');
    add_tool_pair(l_exec, 3, 'apex_show_message', '{"text":"Queued one"}', gc_queued, 'tool_call_0');
    l_calls := uc_ai_chat_widgets.turn_tool_calls(l_exec);
    ut.expect(l_calls.get_size, 'two calls, not four').to_equal(2);
    ut.expect(status_of(l_calls.get(0)), 'first call has its own result').to_equal('rejected');
    ut.expect(status_of(l_calls.get(1)), 'second call has its own result').to_equal('queued');

    l_list := build(l_calls, gc_policy_all);
    ut.expect(l_list.get_size, 'one action').to_equal(1);
    ut.expect(norm(args_of(l_list, 0)), 'the queued call, not the rejected one')
      .to_equal(norm('{"text":"Queued one","type":"success"}'));

    -- a third round with the same id and no result yet: no output
    add_call_row(l_exec, 5, 'apex_show_message', '{"text":"No result"}', 'tool_call_0');
    l_calls := uc_ai_chat_widgets.turn_tool_calls(l_exec);
    ut.expect(l_calls.get_size, 'three calls').to_equal(3);
    ut.expect(status_of(l_calls.get(2)), 'a call without a result of its own has none').to_be_null();
  end test_turn_tool_calls_repeated_ids;

  procedure test_turn_tool_calls_same_id_two_tools
  as
    l_exec  number;
    l_calls json_array_t;
    l_list  json_array_t;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);

    -- parallel calls of one response with the same id: message first, then region.
    -- The results come in the other order.
    add_call_row(l_exec, 1, 'apex_show_message', '{"text":"Bad"}', 'tool_call_0');
    add_call_row(l_exec, 2, 'apex_refresh_region', '{"region":"orders"}', 'tool_call_0');
    add_result_row(l_exec, 3, 'apex_refresh_region', gc_queued, 'tool_call_0');
    add_result_row(l_exec, 4, 'apex_show_message', gc_rejected, 'tool_call_0');

    l_calls := uc_ai_chat_widgets.turn_tool_calls(l_exec);
    ut.expect(l_calls.get_size, 'two calls').to_equal(2);
    ut.expect(status_of(l_calls.get(0)), 'the message call has the result of the message').to_equal('rejected');
    ut.expect(status_of(l_calls.get(1)), 'the region call has the result of the region').to_equal('queued');

    l_list := build(l_calls, gc_policy_all);
    ut.expect(names(l_list), 'only the region call is dispatched').to_equal('apex_refresh_region');
  end test_turn_tool_calls_same_id_two_tools;

  procedure test_build_data_source_policy
  as
    l_calls json_array_t;
    l_list  json_array_t;

    function policy_of(
      p_values in varchar2
    ) return clob
    as
    begin
      return '{"apex_show_message":[],"' || gc_custom_tool || '":' || p_values || '}';
    end policy_of;

    function calls_with(
      p_source in varchar2
    ) return json_array_t
    as
      l_new json_array_t := json_array_t();
    begin
      add_call(l_new, mk_call('get_sales', '{}', '[{"month":"Jan"}]'));
      add_call(l_new, mk_call('get_secret', '{}', '[{"password":"x"}]'));
      add_call(l_new, mk_call(gc_custom_tool, '{"title":"T","data_source":"' || p_source || '"}'));
      return l_new;
    end calls_with;
  begin
    ensure_builtins;
    custom_tool(apex_t_varchar2('title', 'data_source'));

    -- in the list, the case differs, a provider prefix on the call name
    l_calls := calls_with('tool:GET_SALES');
    l_list  := build(l_calls, policy_of('["get_sales"]'));
    ut.expect(names(l_list), 'source in the list').to_equal(gc_custom_tool);
    ut.expect(norm(act(l_list, 0).get('data').to_string), 'data resolved').to_equal(norm('[{"month":"Jan"}]'));

    l_list := build(calls_with('tool:functions.get_sales'), policy_of('["GET_Sales"]'));
    ut.expect(names(l_list), 'prefix of the source and case of the list are ignored').to_equal(gc_custom_tool);

    -- the tool ran in the turn, but the policy does not name it
    l_list := build(calls_with('tool:get_secret'), policy_of('["get_sales"]'));
    ut.expect(l_list.get_size, 'source not in the list').to_equal(0);

    -- no list: a data_source is refused, the tool works without one
    l_list := build(calls_with('tool:get_sales'), policy_of('[]'));
    ut.expect(l_list.get_size, 'no list and a data_source').to_equal(0);

    l_calls := json_array_t();
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"T"}'));
    l_list := build(l_calls, policy_of('[]'));
    ut.expect(names(l_list), 'no list and no data_source works').to_equal(gc_custom_tool);
    ut.expect(act(l_list, 0).has('data'), 'no data').to_be_false();

    -- a list that holds another tool only
    l_list := build(calls_with('tool:get_sales'), policy_of('["get_secret"]'));
    ut.expect(l_list.get_size, 'the list names another tool').to_equal(0);
  end test_build_data_source_policy;

  procedure test_build_skips_inactive_client_tool
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    ensure_tool(gc_custom_tool);
    add_call(l_calls, mk_call(gc_custom_tool, '{"title":"x"}'));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'control: active client tool').to_equal(gc_custom_tool);

    update uc_ai_tools set active = 0 where code = gc_custom_tool;
    l_list := build(l_calls);
    ut.expect(l_list.get_size, 'inactive client tool').to_equal(0);
  end test_build_skips_inactive_client_tool;

  procedure test_allow_tool_custom_value
  as
    l_stored varchar2(255 char);
  begin
    ensure_tool(gc_custom_tool);
    ensure_tool('TEST_CT_SOURCE', 'server');
    ensure_tool('TEST_CT_SOURCE_OFF', 'server', 0);

    ut.expect(allow_code(gc_custom_tool), 'no value').to_equal(0);
    ut.expect(allow_code(gc_custom_tool, 'test_ct_source'), 'active tool, other case').to_equal(0);
    ut.expect(allow_code(gc_custom_tool, 'functions.TEST_CT_SOURCE'), 'provider prefix').to_equal(0);
    ut.expect(allow_code(gc_custom_tool, 'TEST_CT_SOURC'), 'typo').to_equal(-20910);
    ut.expect(allow_code(gc_custom_tool, 'TEST_CT_NO_SUCH_TOOL'), 'unknown tool').to_equal(-20910);
    ut.expect(allow_code(gc_custom_tool, 'TEST_CT_SOURCE_OFF'), 'inactive tool').to_equal(-20910);
    ut.expect(allow_code(gc_custom_tool, 'a b; drop'), 'no code at all').to_equal(-20910);

    select p.allowed_value into l_stored
      from uc_ai_chat_client_policy p
     where p.app_id = gc_app and p.tool_code = gc_custom_tool and p.allowed_value is not null;
    ut.expect(l_stored, 'stored as the tool table spells it, once').to_equal('TEST_CT_SOURCE');
    ut.expect(policy_count(gc_custom_tool), 'the empty value and the source').to_equal(2);

    -- the snapshot lists the allowed source
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 1)), 'snapshot')
      .to_equal(norm('{"' || gc_custom_tool || '":["TEST_CT_SOURCE"]}'));

    -- revoke finds the value in any case
    uc_ai_chat_client.revoke_tool(gc_app, gc_custom_tool, 'test_ct_source');
    ut.expect(policy_count(gc_custom_tool), 'revoked').to_equal(1);
  end test_allow_tool_custom_value;


  -- ==========================================================================
  -- Tool approval: the resume turn and the browser
  -- ==========================================================================

  -- One request row (no commit). The status and the execution that resumed it are
  -- parameters; the result is the output of a client tool that queued its action.
  function add_approval(
    p_tool      in varchar2
  , p_status    in varchar2
  , p_args      in clob
  , p_result    in clob     default null
  , p_resume    in number   default null
  , p_call_id   in varchar2 default null
  , p_session   in varchar2 default gc_session
  , p_user      in varchar2 default gc_user
  , p_approver  in varchar2 default uc_ai_chat_client.c_approver
  ) return number
  as
    l_id   number;
    l_exec number;
  begin
    l_exec := make_exec(p_session);
    insert into uc_ai_tool_approvals (
      session_id, execution_id, tool_code, tool_updated_at, arguments, tool_call_id,
      acting_user, approver, status, expires_at, resume_execution_id, result
    ) values (
      p_session, l_exec, p_tool, systimestamp, p_args, p_call_id,
      p_user, p_approver, p_status, cast(systimestamp as timestamp) + numtodsinterval(60, 'minute'), -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
      p_resume, p_result
    )
    returning id into l_id;
    return l_id;
  end add_approval;

  function approval_status(
    p_id in number
  ) return varchar2
  as
    l_status uc_ai_tool_approvals.status%type;
  begin
    select a.status into l_status from uc_ai_tool_approvals a where a.id = p_id;
    return l_status;
  end approval_status;

  procedure test_build_includes_resumed_client_call
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    ensure_builtins;
    -- the shape of uc_ai_tool_approval.executed_calls: a call that ran as the resume
    -- of an approval, first in the list because it ran before the model call
    add_call(l_calls, mk_call('apex_set_item', args_item('p1_name', 'x'), gc_queued, 'call_resumed'));
    add_call(l_calls, mk_call('apex_show_message', args_s('text', 'Done')));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'the resumed call is an action, in call order').to_equal('apex_set_item,apex_show_message');
    ut.expect(act(l_list, 0).get_string('toolCallId')).to_equal('call_resumed');

    -- the queued filter still applies to a resumed call
    l_calls := json_array_t();
    add_call(l_calls, mk_call('apex_set_item', args_item('p1_name', 'x'), gc_rejected, 'call_resumed'));
    add_call(l_calls, mk_call('apex_show_message', args_s('text', 'Done')));
    l_list := build(l_calls);
    ut.expect(names(l_list), 'a resumed call that was rejected gives no action').to_equal('apex_show_message');
  end test_build_includes_resumed_client_call;

  procedure test_store_actions_includes_resumed_call
  as
    l_exec    number;
    l_turn    number;
    l_other   number;
    l_id      number;
    l_codes   varchar2(500 char);
    l_ids     varchar2(500 char);
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec  := make_exec(gc_session);
    l_other := make_exec(gc_session);
    l_turn  := make_turn(gc_session, 'processing', gc_policy_all);

    -- the call of the message log of the turn
    add_tool_pair(l_exec, 1, 'apex_show_message', '{"text":"Done"}', gc_queued, 'call_log');
    -- calls that an approval resumed in THIS turn: the one that counts, and three that must not
    l_id := add_approval('apex_set_item', 'executed', '{"item":"p1_name","value":"x"}', gc_queued, l_exec, 'call_resumed');
    l_id := add_approval('apex_refresh_region', 'failed', '{"region":"orders"}', gc_queued, l_exec, 'call_failed');
    l_id := add_approval('apex_refresh_region', 'executed', '{"region":"orders"}', gc_queued, l_other, 'call_other_turn');
    l_id := add_approval('apex_show_message', 'executed', '{"text":"Rejected"}', gc_rejected, l_exec, 'call_rejected');

    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_all, gc_user);

    select listagg(a.tool_code, ',') within group (order by a.seq),
           listagg(a.tool_call_id, ',') within group (order by a.seq)
      into l_codes, l_ids
      from uc_ai_chat_client_actions a
     where a.user_msg_id = l_turn;

    ut.expect(l_codes, 'the resumed call comes first, then the call of the log').to_equal('apex_set_item,apex_show_message');
    ut.expect(l_ids, 'tool call ids').to_equal('call_resumed,call_log');
  end test_store_actions_includes_resumed_call;

  procedure test_store_actions_resume_needs_policy
  as
    l_exec number;
    l_turn number;
    l_id   number;
  begin
    ensure_builtins;
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    l_turn := make_turn(gc_session, 'processing', gc_policy_nav);
    l_id   := add_approval('apex_set_item', 'executed', '{"item":"p1_name","value":"x"}', gc_queued, l_exec, 'call_resumed');

    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, gc_policy_nav, gc_user);
    ut.expect(action_count(l_turn), 'the policy of the turn does not allow the item').to_equal(0);
  end test_store_actions_resume_needs_policy;

  -- What write_approvals writes into the open object, as the browser would read it
  function written_approvals(
    p_session in varchar2,
    p_user    in varchar2 default gc_user
  ) return json_object_t
  as
    l_out clob;
  begin
    apex_json.initialize_clob_output;
    apex_json.open_object;
    uc_ai_chat_client.write_approvals(p_session, p_user);
    apex_json.close_object;
    l_out := apex_json.get_clob_output;
    apex_json.free_output;
    return treat(json_element_t.parse(l_out) as json_object_t);
  exception
    when others then
      apex_json.free_output;
      raise;
  end written_approvals;

  procedure test_write_approvals_shape
  as
    l_id1   number;
    l_id2   number;
    l_other number;
    l_big   clob;
    l_got   json_object_t;
    l_arr   json_array_t;
    l_item  json_object_t;
  begin
    -- arguments over 32 KB, with quotes and markup: complete and as text
    l_big := '{"note":"' || rpad('x', 20000, 'x') || rpad('y', 20000, 'y') || ' \"quoted\" <b>bold</b>"}';
    l_id1   := add_approval(gc_custom_tool, 'pending', l_big);
    l_id2   := add_approval(gc_custom_tool, 'pending', '{"a":1}');
    l_other := add_approval(gc_custom_tool, 'pending', '{"a":2}', p_user => gc_other_user);
    l_other := add_approval(gc_custom_tool, 'pending', '{"a":3}', p_session => gc_other_session);
    l_other := add_approval(gc_custom_tool, 'pending', '{"a":4}', p_approver => 'other_app');
    l_other := add_approval(gc_custom_tool, 'approved', '{"a":5}');

    l_got := written_approvals(gc_session);
    ut.expect(l_got.has('approvals'), 'top level member').to_be_true();
    l_arr := l_got.get_array('approvals');
    ut.expect(l_arr.get_size, 'two requests of this user and session').to_equal(2);
    l_item := treat(l_arr.get(0) as json_object_t);
    ut.expect(l_item.get_number('approvalId')).to_equal(l_id1);
    ut.expect(l_item.get_string('toolCode')).to_equal(gc_custom_tool);
    ut.expect(l_item.get('arguments').is_string, 'arguments are a string').to_be_true();
    ut.expect(length(l_item.get_clob('arguments')), 'long arguments are complete').to_equal(length(l_big));
    ut.expect(l_item.get_clob('arguments') = l_big, 'arguments are the stored text').to_be_true();
    ut.expect(treat(l_arr.get(1) as json_object_t).get_string('arguments')).to_equal('{"a":1}');
    ut.expect(treat(l_arr.get(1) as json_object_t).get_number('approvalId')).to_equal(l_id2);
  end test_write_approvals_shape;

  procedure test_write_approvals_absent_when_none
  as
    l_id   number;
    l_got  json_object_t;
    l_keys json_key_list;
  begin
    ut.expect(written_approvals(gc_session).has('approvals'), 'no request: no member').to_be_false();

    l_id := add_approval(gc_custom_tool, 'denied', '{}');
    l_id := add_approval(gc_custom_tool, 'pending', '{}', p_user => gc_other_user);
    l_got := written_approvals(gc_session);
    ut.expect(l_got.has('approvals'), 'only decided or foreign requests: no member').to_be_false();
    l_keys := l_got.get_keys;
    ut.expect(l_keys.count, 'an empty object').to_equal(0);
  end test_write_approvals_absent_when_none;

  procedure test_parse_approval_id
  as
  begin
    ut.expect(uc_ai_chat.parse_approval_id('17')).to_equal(17);
    ut.expect(uc_ai_chat.parse_approval_id('0')).to_equal(0);
    ut.expect(uc_ai_chat.parse_approval_id('123456789012345678'), '18 digits').to_equal(123456789012345678);
    ut.expect(uc_ai_chat.parse_approval_id('1234567890123456789'), '19 digits').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id(null), 'null').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('-1'), 'sign').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('1.5'), 'decimal').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('1e3'), 'exponent').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id(' 17'), 'blank').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('17' || chr(10)), 'line break after the digits').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('17 or 1=1'), 'sql').to_be_null();
    ut.expect(uc_ai_chat.parse_approval_id('abc'), 'letters').to_be_null();
  end test_parse_approval_id;

  procedure test_resume_message_texts
  as
  begin
    ut.expect(uc_ai_chat.resume_message(true, 17, 'send_invoice'), 'approve')
      .to_equal('I approved call #17 of tool send_invoice. Its real result is now in that call''s tool result. Continue.');
    ut.expect(uc_ai_chat.resume_message(false, 17, 'send_invoice'), 'deny')
      .to_equal('I declined call #17 of tool send_invoice. Do not run it again unless I ask.');
    ut.expect(uc_ai_chat.resume_message(null, 1234567, 'x'), 'no clear yes is a denial')
      .to_equal('I declined call #1234567 of tool x. Do not run it again unless I ask.');
  end test_resume_message_texts;

  -- A user row with every value that a resume turn copies
  function make_source_turn(
    p_session in varchar2,
    p_status  in varchar2,
    p_user    in varchar2 default gc_user,
    p_code    in varchar2 default 'TEST_CT_RESUME_AGENT',
    p_ctx     in varchar2 default '{"a":"b","n":1}'
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_messages (
      session_id, role, content, agent_code, agent_version, agent_request_params,
      session_init_code, run_context, widgets, client_tools, turn_status, created_by
    ) values (
      p_session, 'user', 'a question', p_code, 3, '{"message":"a question"}',
      'null;', p_ctx, 'stat_card:chart', gc_policy_nav, p_status, p_user
    )
    returning id into l_id;
    return l_id;
  end make_source_turn;

  procedure test_read_resume_source_copies_newest_row
  as
    l_old    number;
    l_new    number;
    l_source uc_ai_chat.t_resume_source;
    l_reason varchar2(20 char);
  begin
    l_old := make_source_turn(gc_session, 'done', p_ctx => '{"old":"x"}');
    l_new := make_source_turn(gc_session, 'done', p_ctx => '{"a":"b","n":1}');
    l_old := make_source_turn(gc_other_session, 'done', p_ctx => '{"other":"session"}');

    uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
    ut.expect(l_reason, 'a finished turn lets the resume start').to_be_null();
    ut.expect(l_source.user_msg_id, 'the newest row of the session').to_equal(l_new);
    ut.expect(l_source.agent_code).to_equal('TEST_CT_RESUME_AGENT');
    ut.expect(l_source.agent_version).to_equal(3);
    ut.expect(to_char(l_source.input_params)).to_equal('{"message":"a question"}');
    ut.expect(to_char(l_source.session_init_code)).to_equal('null;');
    ut.expect(to_char(l_source.run_context), 'byte for byte the run context of that turn, so the drift check does not fire')
      .to_equal('{"a":"b","n":1}');
    ut.expect(l_source.widgets).to_equal('stat_card:chart');
  end test_read_resume_source_copies_newest_row;

  procedure test_read_resume_source_turn_running
  as
    l_id     number;
    l_source uc_ai_chat.t_resume_source;
    l_reason varchar2(20 char);
  begin
    l_id := make_source_turn(gc_session, 'done');
    <<status_loop>>
    for rec in (
      select column_value as status from table(sys.odcivarchar2list('pending', 'processing', 'done', 'error', 'cancelled'))
    ) loop
      update uc_ai_chat_messages set turn_status = rec.status where id = l_id;
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'status ' || rec.status)
        .to_equal(case when rec.status in ('pending', 'processing') then 'turn_running' end);
      ut.expect(l_source.user_msg_id is null, 'no values when refused, status ' || rec.status)
        .to_equal(rec.status in ('pending', 'processing'));
    end loop status_loop;

    -- a legacy row without a status is a finished turn
    update uc_ai_chat_messages set turn_status = null where id = l_id;
    uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
    ut.expect(l_reason, 'legacy row').to_be_null();

    -- only the NEWEST row counts: an older turn that still runs does not block
    update uc_ai_chat_messages set turn_status = 'processing' where id = l_id;
    l_id := make_source_turn(gc_session, 'done');
    uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
    ut.expect(l_reason, 'older row is not the newest').to_be_null();
    ut.expect(l_source.user_msg_id).to_equal(l_id);
  end test_read_resume_source_turn_running;

  procedure test_read_resume_source_not_found
  as
    l_id     number;
    l_source uc_ai_chat.t_resume_source;
    l_reason varchar2(20 char);
  begin
    uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
    ut.expect(l_reason, 'a session without rows').to_equal('not_found');

    l_id := make_source_turn(gc_session, 'done', p_user => gc_other_user);
    uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
    ut.expect(l_reason, 'the newest row is of another user').to_equal('not_found');
    ut.expect(to_char(l_source.run_context), 'nothing is copied').to_be_null();

    uc_ai_chat.read_resume_source(gc_session, null, l_source, l_reason);
    ut.expect(l_reason, 'no user').to_equal('not_found');
  end test_read_resume_source_not_found;

  -- The call of the flow with the values of a region that runs TEST_CT_RESUME_AGENT
  procedure resume(
    p_text     in  varchar2,
    p_user     in  varchar2 default gc_user,
    p_session  in  varchar2 default gc_session,
    p_code     in  varchar2 default 'TEST_CT_RESUME_AGENT',
    p_version  in  number   default 3,
    po_reason  out varchar2,
    po_msg_id  out number,
    po_failed  out boolean
  )
  as
  begin
    uc_ai_chat.resume_after_decision(
      p_session_id        => p_session,
      p_approval_text     => p_text,
      p_user              => p_user,
      p_approve           => true,
      p_cfg_agent_code    => p_code,
      p_cfg_agent_version => p_version,
      p_client_tools      => null,
      po_reason           => po_reason,
      po_user_msg_id      => po_msg_id,
      po_submit_failed    => po_failed
    );
  end resume;

  function user_rows(
    p_session in varchar2 default gc_session
  ) return pls_integer
  as
    l_count pls_integer;
  begin
    select count(*) into l_count from uc_ai_chat_messages m where m.session_id = p_session and m.role = 'user';
    return l_count;
  end user_rows;

  procedure test_resume_refuses_and_changes_nothing
  as
    l_turn   number;
    l_mine   number;
    l_theirs number;
    l_other  number;
    l_reason varchar2(20 char);
    l_msg_id number;
    l_failed boolean;
  begin
    l_turn   := make_source_turn(gc_session, 'done');
    l_mine   := add_approval(gc_custom_tool, 'pending', '{}');
    l_theirs := add_approval(gc_custom_tool, 'pending', '{}', p_user => gc_other_user);
    l_other  := add_approval(gc_custom_tool, 'pending', '{}', p_approver => 'other_app');

    -- no number
    resume('17 or 1=1', po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'no number').to_equal('not_found');
    resume(null, po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'no id').to_equal('not_found');

    -- the request of another user, of another approver, an unknown id, a request of another session
    resume(to_char(l_theirs), po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'request of another user').to_equal('not_found');
    resume(to_char(l_other), po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'request of another approver').to_equal('not_found');
    resume(to_char(l_mine + 1000000), po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'unknown id').to_equal('not_found');
    resume(to_char(l_mine), p_session => gc_other_session, po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'a session without rows').to_equal('not_found');
    resume(to_char(l_mine), p_user => gc_other_user, po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'the newest turn is not of this user').to_equal('not_found');

    -- the turn runs: the request stays pending
    update uc_ai_chat_messages set turn_status = 'processing' where id = l_turn;
    resume(to_char(l_mine), po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'turn still runs').to_equal('turn_running');
    update uc_ai_chat_messages set turn_status = 'pending' where id = l_turn;
    resume(to_char(l_mine), po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'turn is pending').to_equal('turn_running');
    update uc_ai_chat_messages set turn_status = 'done' where id = l_turn;

    -- another agent than the one of the session: an answer, not the error of AI_SEND_MESSAGE
    resume(to_char(l_mine), p_code => 'TEST_CT_OTHER_AGENT', po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'other agent').to_equal('agent_mismatch');
    resume(to_char(l_mine), p_version => 4, po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'other version').to_equal('agent_mismatch');
    resume(to_char(l_mine), p_code => null, po_reason => l_reason, po_msg_id => l_msg_id, po_failed => l_failed);
    ut.expect(l_reason, 'a region without an agent').to_equal('agent_mismatch');
    ut.expect(l_msg_id, 'no turn for a refusal').to_be_null();

    -- nothing changed: all requests pending, no new user row
    ut.expect(approval_status(l_mine), 'own request stays pending').to_equal('pending');
    ut.expect(approval_status(l_theirs), 'foreign request stays pending').to_equal('pending');
    ut.expect(approval_status(l_other), 'request of another approver stays pending').to_equal('pending');
    ut.expect(user_rows, 'no resume turn was queued').to_equal(1);
  end test_resume_refuses_and_changes_nothing;

  procedure test_is_session_owner
  as
    l_id number;
  begin
    -- no rows and no core session: the first message establishes the owner
    ut.expect(uc_ai_chat.is_session_owner(gc_session, gc_user), 'new session').to_be_true();

    l_id := make_source_turn(gc_session, 'done');
    ut.expect(uc_ai_chat.is_session_owner(gc_session, gc_user), 'the owner').to_be_true();
    ut.expect(uc_ai_chat.is_session_owner(gc_session, gc_other_user), 'another user').to_be_false();
    ut.expect(uc_ai_chat.is_session_owner(gc_session, null), 'no user').to_be_false();
  end test_is_session_owner;

  -- One row of a conversation (no commit)
  function add_row(
    p_role    in varchar2,
    p_session in varchar2 default gc_session,
    p_user    in varchar2 default gc_user
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_messages (session_id, role, content, created_by)
    values (p_session, p_role, 'row', p_user)
    returning id into l_id;
    return l_id;
  end add_row;

  function ids_text(
    p_ids in apex_t_number
  ) return varchar2
  as
    l_text varchar2(4000 char);
  begin
    <<ids_loop>>
    for i in 1 .. p_ids.count loop
      l_text := l_text || case when i > 1 then ',' end || p_ids(i);
    end loop ids_loop;
    return l_text;
  end ids_text;

  procedure test_select_page_ids
  as
    l_u1 number; l_t1 number; l_t2 number; l_t3 number; l_t4 number; l_a1 number;
    l_other number;
  begin
    l_u1 := add_row('user');
    l_t1 := add_row('tool_call');
    l_t2 := add_row('tool_result');
    l_t3 := add_row('tool_call');
    l_t4 := add_row('tool_result');
    l_a1 := add_row('assistant');
    l_other := add_row('assistant', p_user => gc_other_user);
    l_other := add_row('assistant', p_session => gc_other_session);

    -- everything fits: the same as an unlimited page
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, null, 'older', 'Y')), 'initial load, newest first')
      .to_equal(l_a1 || ',' || l_t4 || ',' || l_t3 || ',' || l_t2 || ',' || l_t1 || ',' || l_u1);
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_u1, 'newer', 'Y')), 'poll, oldest first')
      .to_equal(l_t1 || ',' || l_t2 || ',' || l_t3 || ',' || l_t4 || ',' || l_a1);
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_t3, 'older', 'Y')), 'older history')
      .to_equal(l_t2 || ',' || l_t1 || ',' || l_u1);
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_u1, 'newer', 'N')), 'tool rows off')
      .to_equal(to_char(l_a1));

    -- more rows than the limit: a poll keeps the NEWEST rows (so the answer), oldest first
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_u1, 'newer', 'Y', 3)), 'poll over the limit')
      .to_equal(l_t3 || ',' || l_t4 || ',' || l_a1);
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_u1, 'newer', 'Y', 1)), 'limit 1 is the answer')
      .to_equal(to_char(l_a1));
    -- the older pages still start next to the cursor
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, l_a1, 'older', 'Y', 2)), 'older over the limit')
      .to_equal(l_t4 || ',' || l_t3);
    ut.expect(ids_text(uc_ai_chat.select_page_ids(gc_session, gc_user, null, 'older', 'Y', 2)), 'initial load over the limit')
      .to_equal(l_a1 || ',' || l_t4);

    -- nothing newer than the cursor
    ut.expect(uc_ai_chat.select_page_ids(gc_session, gc_user, l_a1, 'newer', 'Y').count, 'nothing new').to_equal(0);
    ut.expect(uc_ai_chat.select_page_ids(gc_session, gc_other_user, null, 'older', 'Y').count, 'rows of this user only')
      .to_equal(1);
    ut.expect(uc_ai_chat.c_page_size, 'the cap is above the tool rows of a long turn').to_be_greater_than(100);
  end test_select_page_ids;

  -- ==========================================================================
  -- ask_user
  -- ==========================================================================


  -- One question object. p_allow is the JSON text of allow_other, null leaves it out.
  function question(
    p_text    in varchar2,
    p_options in apex_t_varchar2 default apex_t_varchar2('Yes', 'No'),
    p_allow   in varchar2 default null
  ) return json_object_t
  as
    l_q    json_object_t := json_object_t();
    l_opts json_array_t  := json_array_t();
  begin
    l_q.put('question', p_text);
    <<option_loop>>
    for i in 1 .. p_options.count loop
      l_opts.append(p_options(i));
    end loop option_loop;
    l_q.put('options', l_opts);
    if p_allow is not null then
      -- the DOM parser takes no bare scalar: read it as the member of an object
      l_q.put('allow_other', json_object_t.parse('{"v":' || p_allow || '}').get('v'));
    end if;
    return l_q;
  end question;

  -- {"questions": [p_q, ... p_q] } with p_count copies of one question
  function ask_args(
    p_q     in json_object_t,
    p_count in pls_integer default 1
  ) return clob
  as
    l_list json_array_t  := json_array_t();
    l_args json_object_t := json_object_t();
  begin
    <<copy_loop>>
    for i in 1 .. p_count loop
      l_list.append(p_q);
    end loop copy_loop;
    l_args.put('questions', l_list);
    return l_args.to_clob;
  end ask_args;

  function ask(
    p_args   in clob,
    p_policy in clob default gc_policy_ask
  ) return varchar2
  as
  begin
    return uc_ai_chat_client.validate_call(uc_ai_chat_client.c_tool_ask_user, p_args, p_policy);
  end ask;

  -- p_count questions in the canonical form, texts p_prefix1, p_prefix2, ...
  function canonical_qs(
    p_count  in pls_integer,
    p_prefix in varchar2
  ) return varchar2
  as
    l_text varchar2(4000 char);
  begin
    <<question_loop>>
    for i in 1 .. p_count loop
      l_text := l_text || case when i > 1 then ',' end
        || '{"question":"' || p_prefix || i || '","options":["a","b"],"allowOther":true}';
    end loop question_loop;
    return '[' || l_text || ']';
  end canonical_qs;

  -- An ask_user action row as store_actions writes it (no commit)
  function add_ask(
    p_turn    in number,
    p_seq     in number,
    p_qs      in varchar2,
    p_user    in varchar2 default gc_user,
    p_session in varchar2 default gc_session
  ) return number
  as
    l_id number;
  begin
    insert into uc_ai_chat_client_actions (user_msg_id, session_id, seq, tool_code, payload, created_by)
    values (p_turn, p_session, p_seq, uc_ai_chat_client.c_tool_ask_user,
            '{"name":"ask_user","args":{"questions":' || p_qs || '}}', p_user)
    returning id into l_id;
    return l_id;
  end add_ask;

  -- What write_questions writes into an object, as the browser would read it
  function questions_written(
    p_session in varchar2 default gc_session,
    p_user    in varchar2 default gc_user
  ) return json_object_t
  as
    l_out clob;
  begin
    apex_json.initialize_clob_output;
    apex_json.open_object;
    uc_ai_chat_client.write_questions(p_session, p_user);
    apex_json.close_object;
    l_out := apex_json.get_clob_output;
    apex_json.free_output;
    return treat(json_element_t.parse(l_out) as json_object_t);
  exception
    when others then
      apex_json.free_output;
      raise;
  end questions_written;

  -- 'absent', or the items of the member "questions" in one serialisation
  function question_items(
    p_written in json_object_t
  ) return varchar2
  as
  begin
    if not p_written.has('questions') then
      return 'absent';
    end if;
    return p_written.get_object('questions').get_array('items').to_string;
  end question_items;

  procedure test_ask_user_validate_limits
  as
    l_ok     json_object_t := question('Which region?');
    l_list   json_array_t;
    l_args   json_object_t;
  begin
    ut.expect(ask(ask_args(l_ok)), 'one question').to_be_null();
    ut.expect(ask(ask_args(l_ok, 4)), 'four questions').to_be_null();
    ut.expect(ask(ask_args(l_ok, 5)), 'five questions').to_equal('Ask 1 to 4 questions in one call.');
    ut.expect(ask('{"questions":[]}'), 'no question').to_equal('Ask 1 to 4 questions in one call.');

    -- options: 2 to 6
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a', 'b', 'c', 'd', 'e', 'f')))), 'six options').to_be_null();
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a', 'b', 'c', 'd', 'e', 'f', 'g')))), 'seven options')
      .to_equal('Question 1 needs 2 to 6 options.');
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a')))), 'one option')
      .to_equal('Question 1 needs 2 to 6 options.');
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2()))), 'no option')
      .to_equal('Question 1 needs 2 to 6 options.');

    -- question text: 1 to 300 characters after cleaning and trimming
    ut.expect(ask(ask_args(question(rpad('q', 300, 'q')))), '300 characters').to_be_null();
    ut.expect(ask(ask_args(question(rpad('q', 301, 'q')))), '301 characters')
      .to_equal('The text of question 1 has more than 300 characters.');
    ut.expect(ask(ask_args(question('  ' || rpad('q', 300, 'q') || chr(10) || chr(9) || '  '))), '300 plus blanks and control characters')
      .to_be_null();
    ut.expect(ask(ask_args(question('   '))), 'only blanks').to_equal('The text of question 1 is empty.');
    ut.expect(ask(ask_args(question(chr(10) || chr(1)))), 'only control characters').to_equal('The text of question 1 is empty.');

    -- option text: 1 to 100 characters after cleaning and trimming
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2(rpad('o', 100, 'o'), 'b')))), '100 characters').to_be_null();
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2(' ' || rpad('o', 100, 'o') || chr(10), 'b')))), '100 plus blank and line break')
      .to_be_null();
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a', rpad('o', 101, 'o'))))), '101 characters')
      .to_equal('Every option of question 1 must have 1 to 100 characters.');
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a', '  ')))), 'blank option')
      .to_equal('Every option of question 1 must have 1 to 100 characters.');
    ut.expect(ask(ask_args(question('Q', apex_t_varchar2('a', chr(9))))), 'control character option')
      .to_equal('Every option of question 1 must have 1 to 100 characters.');

    -- the reason names the question that is wrong
    l_list := json_array_t();
    l_list.append(l_ok);
    l_list.append(l_ok);
    l_list.append(question('Q', apex_t_varchar2('only')));
    l_args := json_object_t();
    l_args.put('questions', l_list);
    ut.expect(ask(l_args.to_clob), 'third question').to_equal('Question 3 needs 2 to 6 options.');
  end test_ask_user_validate_limits;

  procedure test_ask_user_validate_shape
  as
  begin
    ut.expect(ask('{}'), 'questions missing').to_equal('The argument questions must be an array.');
    ut.expect(ask('{"questions":null}'), 'questions null').to_equal('The argument questions must be an array.');
    ut.expect(ask('{"questions":"Which?"}'), 'questions text').to_equal('The argument questions must be an array.');
    ut.expect(ask('{"questions":{"question":"Q","options":["a","b"]}}'), 'one object, no array')
      .to_equal('The argument questions must be an array.');
    ut.expect(ask('{"questions":["Which?"]}'), 'question is text').to_equal('Question 1 must be an object.');
    ut.expect(ask('{"questions":[null]}'), 'question is null').to_equal('Question 1 must be an object.');
    ut.expect(ask('{"questions":[{"options":["a","b"]}]}'), 'question text missing')
      .to_equal('The argument question is required.');
    ut.expect(ask('{"questions":[{"question":["Q"],"options":["a","b"]}]}'), 'question text is an array')
      .to_equal('The argument question must be a string or a number.');
    ut.expect(ask('{"questions":[{"question":"Q"}]}'), 'options missing').to_equal('Question 1 needs an array options.');
    ut.expect(ask('{"questions":[{"question":"Q","options":"a,b"}]}'), 'options text').to_equal('Question 1 needs an array options.');
    ut.expect(ask('{"questions":[{"question":"Q","options":["a",2]}]}'), 'number option')
      .to_equal('Every option of question 1 must be a string.');
    ut.expect(ask('{"questions":[{"question":"Q","options":["a",null]}]}'), 'null option')
      .to_equal('Every option of question 1 must be a string.');
    ut.expect(ask('{"questions":[{"question":"Q","options":["a",{"x":1}]}]}'), 'object option')
      .to_equal('Every option of question 1 must be a string.');

    -- allow_other: true, false or null (the default); anything else is rejected
    ut.expect(ask(ask_args(question('Q', p_allow => 'true'))), 'allow_other true').to_be_null();
    ut.expect(ask(ask_args(question('Q', p_allow => 'false'))), 'allow_other false').to_be_null();
    ut.expect(ask(ask_args(question('Q', p_allow => 'null'))), 'allow_other null').to_be_null();
    ut.expect(ask(ask_args(question('Q', p_allow => '"yes"'))), 'allow_other text')
      .to_equal('The argument allow_other of question 1 must be true or false.');
    ut.expect(ask(ask_args(question('Q', p_allow => '"true"'))), 'allow_other "true"')
      .to_equal('The argument allow_other of question 1 must be true or false.');
    ut.expect(ask(ask_args(question('Q', p_allow => '1'))), 'allow_other 1')
      .to_equal('The argument allow_other of question 1 must be true or false.');
    ut.expect(ask(ask_args(question('Q', p_allow => '[]'))), 'allow_other array')
      .to_equal('The argument allow_other of question 1 must be true or false.');

    ut.expect(ask('no json'), 'arguments no JSON').to_equal('The arguments must be a valid JSON object.');
    ut.expect(ask('[]'), 'arguments an array').to_equal('The arguments must be a valid JSON object.');
  end test_ask_user_validate_shape;

  procedure test_ask_user_not_enabled
  as
    l_args clob := ask_args(question('Which region?'));
    c_reason constant varchar2(100 char) := 'The tool ask_user is not enabled in this chat.';
  begin
    ut.expect(ask(l_args, null), 'no policy').to_equal(c_reason);
    ut.expect(ask(l_args, '{}'), 'empty policy').to_equal(c_reason);
    ut.expect(ask(l_args, gc_policy_all), 'policy of the other tools').to_equal(c_reason);
    ut.expect(ask(l_args, 'no json'), 'policy does not parse').to_equal(c_reason);
    ut.expect(ask(l_args, '{"ASK_USER":[]}'), 'the code in another case').to_equal(c_reason);
    -- the policy is checked before the arguments
    ut.expect(ask('{}', '{}'), 'bad arguments, not enabled').to_equal(c_reason);

    ut.expect(ask(l_args, '{"ask_user":null}'), 'null list').to_be_null();
    ut.expect(ask(l_args, '{"ask_user":["x"]}'), 'a value list is ignored').to_be_null();

    -- the overload without a policy reads the snapshot of the running turn
    set_ctx(gc_session, make_exec(gc_session));
    ut.expect(uc_ai_chat_client.validate_call('ask_user', l_args), 'no turn').to_equal(c_reason);
    ut.expect(make_turn(gc_session, 'processing', gc_policy_ask)).to_be_not_null();
    ut.expect(uc_ai_chat_client.validate_call('ask_user', l_args), 'turn enables ask_user').to_be_null();
  end test_ask_user_not_enabled;

  procedure test_ask_user_call_status
  as
    l_exec number;
    l_turn number;
  begin
    uc_ai_chat_client.register_builtin_tools;
    l_exec := top_exec;
    l_turn := make_turn(gc_session, 'processing', '{"ask_user":[],"apex_show_message":[]}');

    ut.expect(call_status('ask_user', ask_args(question('Which region?'))), 'valid call').to_equal('queued');
    ut.expect(call_status('ask_user', ask_args(question('Q', apex_t_varchar2('a')))), 'one option').to_equal('rejected');
    ut.expect(call_status('ask_user', '{}'), 'no questions').to_equal('rejected');

    -- a turn that does not enable ask_user never queues it
    update uc_ai_chat_messages set client_tools = '{"apex_show_message":[]}' where id = l_turn;
    ut.expect(nvl(call_status('ask_user', ask_args(question('Which region?'))), 'no status'), 'not enabled').not_to_equal('queued');
  end test_ask_user_call_status;

  procedure test_ask_user_canonical_args
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
    l_args  json_object_t := json_object_t();
    l_qs    json_array_t  := json_array_t();
    l_q     json_object_t;
  begin
    ensure_tool(uc_ai_chat_client.c_tool_ask_user);

    l_q := question('  Which' || chr(10) || 'region?' || chr(9) || ' ', apex_t_varchar2(' North ', 'So' || chr(1) || 'uth'));
    l_q.put('extra', 'not sent');
    l_qs.append(l_q);
    l_qs.append(question('Size', apex_t_varchar2('S', 'M', 'L'), 'false'));
    l_qs.append(question('Color', apex_t_varchar2('Red', 'Blue'), 'null'));
    l_qs.append(question('Gift', apex_t_varchar2('Yes', 'No'), 'true'));
    l_args.put('questions', l_qs);
    l_args.put('evil', 1);
    l_args.put('_ctx', json_object_t('{"a":1}'));

    add_call(l_calls, mk_call('functions.ask_user', l_args.to_clob, gc_queued, 'call_ask'));
    -- a rejected call and a bad call that was "queued" give no action
    add_call(l_calls, mk_call('ask_user', ask_args(question('Q', apex_t_varchar2('a'))), gc_rejected));
    add_call(l_calls, mk_call('ask_user', ask_args(question('Q', apex_t_varchar2('a')))));
    l_list := build(l_calls, gc_policy_ask);

    ut.expect(names(l_list), 'one action').to_equal('ask_user');
    ut.expect(act(l_list, 0).get_string('toolCallId')).to_equal('call_ask');
    ut.expect(norm(args_of(l_list, 0)), 'canonical form').to_equal(norm(
      '{"questions":['
      || '{"question":"Whichregion?","options":["North","South"],"allowOther":true},'
      || '{"question":"Size","options":["S","M","L"],"allowOther":false},'
      || '{"question":"Color","options":["Red","Blue"],"allowOther":true},'
      || '{"question":"Gift","options":["Yes","No"],"allowOther":true}]}'));

    -- a policy without ask_user gives no action for the same call
    ut.expect(build(l_calls, '{"apex_show_message":[]}').get_size, 'not enabled').to_equal(0);
  end test_ask_user_canonical_args;

  procedure test_allow_tool_ask_user_no_value
  as
    l_msg varchar2(4000 char);
  begin
    ensure_tool(uc_ai_chat_client.c_tool_ask_user);

    begin
      uc_ai_chat_client.allow_tool(gc_app, 'ask_user', 'x');
      ut.fail('allow_tool with a value must raise');
    exception
      when others then
        l_msg := sys.dbms_utility.format_error_stack;
        ut.expect(sqlcode, 'allow with a value').to_equal(-20910);
        ut.expect(l_msg).to_be_like('%ask_user takes no value%');
    end;
    ut.expect(policy_count('ask_user'), 'nothing written').to_equal(0);

    ut.expect(allow_code('ask_user'), 'no value').to_equal(0);
    ut.expect(allow_code('ask_user'), 'again').to_equal(0);
    ut.expect(allow_code('ask_user', p_page => 5), 'for a page').to_equal(0);
    ut.expect(policy_count('ask_user'), 'one row for the app, one for the page').to_equal(2);
    ut.expect(norm(uc_ai_chat_client.policy_snapshot(gc_app, 1)), 'snapshot').to_equal(norm('{"ask_user":[]}'));

    begin
      uc_ai_chat_client.revoke_tool(gc_app, 'ask_user', 'x');
      ut.fail('revoke_tool with a value must raise');
    exception
      when others then
        ut.expect(sqlcode, 'revoke with a value').to_equal(-20910);
    end;
    ut.expect(policy_count('ask_user'), 'nothing revoked').to_equal(2);

    uc_ai_chat_client.revoke_tool(gc_app, 'ask_user');
    ut.expect(policy_count('ask_user'), 'app row revoked, page row stays').to_equal(1);
  end test_allow_tool_ask_user_no_value;

  procedure test_write_questions_shape
  as
    l_turn   number;
    l_unused number;
    l_out    json_object_t;
  begin
    l_turn   := make_turn(gc_session, 'done', gc_policy_ask);
    l_unused := add_ask(l_turn, 1, canonical_qs(2, 'A'));
    -- a client action of the same turn is no question
    insert into uc_ai_chat_client_actions (user_msg_id, session_id, seq, tool_code, payload, created_by)
    values (l_turn, gc_session, 2, 'apex_show_message', gc_pl_message, gc_user);

    l_out := questions_written;
    ut.expect(l_out.get_size, 'only the member questions').to_equal(1);
    ut.expect(l_out.get_object('questions').get_number('userMessageId'), 'userMessageId').to_equal(l_turn);
    ut.expect(l_out.get_object('questions').get_size, 'userMessageId and items only').to_equal(2);
    ut.expect(norm(question_items(l_out)), 'items as stored').to_equal(norm(canonical_qs(2, 'A')));
  end test_write_questions_shape;

  procedure test_write_questions_cap_four
  as
    l_turn   number;
    l_unused number;
  begin
    l_turn   := make_turn(gc_session, 'done', gc_policy_ask);
    -- inserted out of order: the items follow seq
    l_unused := add_ask(l_turn, 2, canonical_qs(3, 'B'));
    l_unused := add_ask(l_turn, 1, canonical_qs(3, 'A'));

    ut.expect(norm(question_items(questions_written)), 'A1-A3 and B1').to_equal(norm(
      '[{"question":"A1","options":["a","b"],"allowOther":true},'
      || '{"question":"A2","options":["a","b"],"allowOther":true},'
      || '{"question":"A3","options":["a","b"],"allowOther":true},'
      || '{"question":"B1","options":["a","b"],"allowOther":true}]'));
  end test_write_questions_cap_four;

  procedure test_write_questions_absent
  as
    l_turn   number;
    l_newer  number;
    l_unused number;
  begin
    ut.expect(questions_written().get_size, 'no rows').to_equal(0);
    ut.expect(questions_written(null, null).get_size, 'no session, no user').to_equal(0);

    l_turn   := make_turn(gc_session, 'processing', gc_policy_ask);
    l_unused := add_ask(l_turn, 1, canonical_qs(1, 'A'));
    ut.expect(question_items(questions_written), 'turn processing').to_equal('absent');
    set_status(l_turn, 'pending');
    ut.expect(question_items(questions_written), 'turn pending').to_equal('absent');
    set_status(l_turn, 'error');
    ut.expect(question_items(questions_written), 'turn error').to_equal('absent');
    set_status(l_turn, 'cancelled');
    ut.expect(question_items(questions_written), 'turn cancelled').to_equal('absent');
    set_status(l_turn, 'done');
    ut.expect(question_items(questions_written), 'control: turn done').not_to_equal('absent');

    ut.expect(question_items(questions_written(gc_session, gc_other_user)), 'another user').to_equal('absent');
    ut.expect(question_items(questions_written(gc_other_session, gc_user)), 'another session').to_equal('absent');

    -- the answer is a newer user row: the card goes, whatever its status
    l_newer := make_turn(gc_session, 'pending', gc_policy_ask);
    ut.expect(question_items(questions_written), 'newer row pending').to_equal('absent');
    set_status(l_newer, 'done');
    ut.expect(question_items(questions_written), 'newer row done without questions').to_equal('absent');

    -- an ask_user row of another user in the newest turn is not shown to this user
    l_unused := add_ask(l_newer, 1, canonical_qs(1, 'X'), p_user => gc_other_user);
    ut.expect(question_items(questions_written), 'row of another user').to_equal('absent');
    ut.expect(norm(question_items(questions_written(gc_session, gc_other_user))), 'control: its user sees it')
      .to_equal(norm(canonical_qs(1, 'X')));
  end test_write_questions_absent;

  procedure test_write_questions_skips_bad_payload
  as
    l_turn number;
    l_out  json_object_t;
    l_id   number;
  begin
    l_turn := make_turn(gc_session, 'done', gc_policy_ask);
    insert into uc_ai_chat_client_actions (user_msg_id, session_id, seq, tool_code, payload, created_by)
    values (l_turn, gc_session, 1, 'ask_user', '{"name":"ask_user","args":{}}', gc_user);
    ut.expect(question_items(questions_written), 'only a bad payload').to_equal('absent');

    l_id  := add_ask(l_turn, 2, canonical_qs(1, 'A'));
    l_out := questions_written;
    ut.expect(norm(question_items(l_out)), 'the readable row').to_equal(norm(canonical_qs(1, 'A')));
    ut.expect(l_out.get_object('questions').get_number('userMessageId')).to_equal(l_turn);
  end test_write_questions_skips_bad_payload;

  procedure test_claim_ask_user_not_found
  as
    l_turn number;
    l_ask  number;
    l_msg  number;
  begin
    l_turn := committed_turn;
    l_ask  := committed_action(l_turn, 1, '{"name":"ask_user","args":{"questions":' || canonical_qs(1, 'A') || '}}', 'ask_user');
    l_msg  := committed_action(l_turn, 2, gc_pl_message);

    ut.expect(claim(l_ask), 'claim of a question').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(claim(l_ask), 'again: still not found, not already claimed').to_equal(uc_ai_chat_client.c_claim_not_found);
    ut.expect(is_claimed(l_ask), 'it stays unclaimed').to_be_false();

    ut.expect(listed(written(l_turn)), 'write_actions leaves the question out').to_equal(l_msg || ':2:apex_show_message');
    ut.expect(claim(l_msg), 'control: the action can be claimed').to_equal('ok');
    ut.expect(listed(written(l_turn)), 'no action left').to_equal('absent');

    ut.expect(norm(question_items(questions_written)), 'the question is still shown')
      .to_equal(norm(canonical_qs(1, 'A')));
  end test_claim_ask_user_not_found;

  procedure test_store_actions_ask_user_is_question
  as
    c_policy constant varchar2(100 char) := '{"ask_user":[],"apex_show_message":[]}';
    l_exec    number;
    l_turn    number;
    l_payload clob;
    l_listed  varchar2(4000 char);
  begin
    ensure_builtins;
    ensure_tool(uc_ai_chat_client.c_tool_ask_user);
    ensure_session(gc_session);
    l_exec := make_exec(gc_session);
    l_turn := make_turn(gc_session, 'processing', c_policy);

    add_tool_pair(l_exec, 1, 'ask_user', '{"questions":[{"question":"Q?","options":["a","b"]}]}', gc_queued, 'call_ask');
    add_tool_pair(l_exec, 3, 'apex_show_message', '{"text":"Hi"}', gc_queued, 'call_msg');

    uc_ai_chat_client.store_actions(l_turn, gc_session, l_exec, c_policy, gc_user);
    ut.expect(action_count(l_turn), 'both rows stored').to_equal(2);

    select a.payload into l_payload
      from uc_ai_chat_client_actions a
     where a.user_msg_id = l_turn and a.tool_code = 'ask_user';
    ut.expect(norm(l_payload), 'payload in the canonical form').to_equal(norm(
      '{"name":"ask_user","toolCallId":"call_ask","args":{"questions":[{"question":"Q?","options":["a","b"],"allowOther":true}]}}'));

    set_status(l_turn, 'done');
    l_listed := listed(written(l_turn));
    ut.expect(l_listed, 'the message is an action').to_be_like('%:2:apex_show_message');
    ut.expect(l_listed, 'the question is no action').not_to_be_like('%ask_user%');
    ut.expect(norm(question_items(questions_written)), 'the question is written')
      .to_equal(norm('[{"question":"Q?","options":["a","b"],"allowOther":true}]'));
  end test_store_actions_ask_user_is_question;

  -- ==========================================================================
  -- Custom client tool with one object parameter (custom_args)
  -- ==========================================================================

  -- The custom client tool with one top level parameter of type object (or an
  -- array of objects) with string children, and optionally a second string parameter
  procedure custom_object_tool(
    p_name     in varchar2,
    p_required in number,
    p_is_array in number,
    p_children in apex_t_varchar2,
    p_second   in varchar2 default null
  )
  as
    l_tool_id  number;
    l_param_id number;
  begin
    ensure_tool(gc_custom_tool);
    select t.id into l_tool_id from uc_ai_tools t where t.code = gc_custom_tool;
    insert into uc_ai_tool_parameters (tool_id, name, description, required, data_type, is_array)
    values (l_tool_id, p_name, 'test', p_required, 'object', p_is_array)
    returning id into l_param_id;
    <<child_loop>>
    for i in 1 .. p_children.count loop
      insert into uc_ai_tool_parameters (tool_id, name, description, required, data_type, parent_param_id)
      values (l_tool_id, p_children(i), 'test', 0, 'string', l_param_id);
    end loop child_loop;
    if p_second is not null then
      insert into uc_ai_tool_parameters (tool_id, name, description, required, data_type)
      values (l_tool_id, p_second, 'test', 0, 'string');
    end if;
  end custom_object_tool;

  -- The args of the one action that a call of the custom tool with p_args gives,
  -- or 'none'
  function custom_action_args(
    p_args in varchar2
  ) return varchar2
  as
    l_calls json_array_t := json_array_t();
    l_list  json_array_t;
  begin
    add_call(l_calls, mk_call(gc_custom_tool, p_args));
    l_list := build(l_calls);
    if l_list.get_size = 0 then
      return 'none';
    end if;
    return norm(args_of(l_list, 0));
  end custom_action_args;

  procedure test_custom_args_wraps_sole_object
  as
  begin
    custom_object_tool('config', 0, 0, apex_t_varchar2('color', 'size'));

    -- Anthropic and Google record the members of the object
    ut.expect(custom_action_args('{"color":"red","size":"L"}'), 'unwrapped members')
      .to_equal(norm('{"config":{"color":"red","size":"L"}}'));
    -- the other providers record the object itself: no second wrapper
    ut.expect(custom_action_args('{"config":{"color":"blue"}}'), 'wrapped already')
      .to_equal(norm('{"config":{"color":"blue"}}'));
    ut.expect(custom_action_args('{"config":{}}'), 'wrapped empty object')
      .to_equal(norm('{"config":{}}'));
  end test_custom_args_wraps_sole_object;

  procedure test_custom_args_empty_object_param
  as
  begin
    custom_object_tool('config', 0, 0, apex_t_varchar2('color'));
    ut.expect(custom_action_args('{}'), 'optional: left out').to_equal(norm('{}'));

    update uc_ai_tool_parameters p
       set p.required = 1
     where p.name = 'config'
       and p.tool_id = (select t.id from uc_ai_tools t where t.code = gc_custom_tool);
    ut.expect(custom_action_args('{}'), 'required: always there').to_equal(norm('{"config":{}}'));
    ut.expect(custom_action_args('{"color":"red"}'), 'required, members').to_equal(norm('{"config":{"color":"red"}}'));
  end test_custom_args_empty_object_param;

  procedure test_custom_args_array_param_not_wrapped
  as
  begin
    custom_object_tool('rows', 1, 1, apex_t_varchar2('name', 'qty'));

    ut.expect(custom_action_args('{"rows":[{"name":"a","qty":"1"},{"name":"b","qty":"2"}]}'), 'array as recorded')
      .to_equal(norm('{"rows":[{"name":"a","qty":"1"},{"name":"b","qty":"2"}]}'));
    ut.expect(custom_action_args('{}'), 'empty, required array: no wrapper').to_equal(norm('{}'));
    ut.expect(custom_action_args('{"name":"a","qty":"1"}'), 'members of one item: no wrapper').to_equal(norm('{}'));
  end test_custom_args_array_param_not_wrapped;

  procedure test_custom_args_two_params_not_wrapped
  as
  begin
    custom_object_tool('config', 1, 0, apex_t_varchar2('color'), p_second => 'title');

    ut.expect(custom_action_args('{"color":"red"}'), 'members are not wrapped').to_equal(norm('{}'));
    ut.expect(custom_action_args('{"title":"T","config":{"color":"red"}}'), 'declared parameters')
      .to_equal(norm('{"config":{"color":"red"},"title":"T"}'));
  end test_custom_args_two_params_not_wrapped;

  -- ==========================================================================
  -- read_resume_source and the job of a turn
  -- ==========================================================================

  -- A disabled job with the name of the job of a turn. Never runs; create_job commits.
  procedure create_turn_job(
    p_user_msg_id in number
  )
  as
  begin
    sys.dbms_scheduler.create_job(
      job_name   => 'UC_AI_EXEC_' || p_user_msg_id,
      job_type   => 'PLSQL_BLOCK',
      job_action => 'begin null; end;',
      enabled    => false,
      auto_drop  => true,
      comments   => 'test_uc_ai_chat_client: fake job of a turn, never enabled'
    );
  end create_turn_job;

  procedure drop_turn_job(
    p_user_msg_id in number
  )
  as
    e_no_job exception;
    pragma exception_init(e_no_job, -27475);
  begin
    sys.dbms_scheduler.drop_job(job_name => 'UC_AI_EXEC_' || p_user_msg_id, force => true);
  exception
    when e_no_job then
      null;
  end drop_turn_job;

  procedure test_read_resume_source_job_blocks
  as
    l_old    number;
    l_new    number;
    l_other  number;
    l_source uc_ai_chat.t_resume_source;
    l_reason varchar2(20 char);
  begin
    l_old   := make_source_turn(gc_session, 'cancelled');
    l_new   := make_source_turn(gc_session, 'done');
    l_other := make_source_turn(gc_other_session, 'done');
    commit;

    begin
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'control: no job').to_be_null();

      -- the job of another session does not block
      create_turn_job(l_other);
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'job of another session').to_be_null();

      -- the job of a stopped (cancelled) older turn still runs: it blocks
      create_turn_job(l_old);
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'job of an older turn').to_equal('turn_running');
      ut.expect(l_source.user_msg_id, 'no values when refused').to_be_null();

      drop_turn_job(l_old);
      create_turn_job(l_new);
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'job of the newest turn, status done').to_equal('turn_running');

      drop_turn_job(l_new);
      uc_ai_chat.read_resume_source(gc_session, gc_user, l_source, l_reason);
      ut.expect(l_reason, 'job gone').to_be_null();
      ut.expect(l_source.user_msg_id).to_equal(l_new);
    exception
      when others then
        drop_turn_job(l_old);
        drop_turn_job(l_new);
        drop_turn_job(l_other);
        raise;
    end;
    drop_turn_job(l_other);
  end test_read_resume_source_job_blocks;

end test_uc_ai_chat_client;
/
