create or replace package body test_uc_ai_chat_client as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): asserting on the raised error is the point of these tests
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages

  gc_app           constant number := 99901;
  gc_session       constant varchar2(255 char) := 'TEST_CT_SESSION';
  gc_other_session constant varchar2(255 char) := 'TEST_CT_SESSION_OTHER';
  gc_user          constant varchar2(255 char) := 'TEST_CT_USER';

  gc_custom_tool   constant varchar2(255 char) := 'TEST_CT_CUSTOM';
  gc_server_tool   constant varchar2(255 char) := 'TEST_CT_SERVER';

  gc_policy_nav    constant varchar2(200 char) := '{"apex_navigate":["10","ORDERS"]}';
  gc_policy_item   constant varchar2(200 char) := '{"apex_set_item":["P1_NAME","P1_X_Y"]}';
  gc_policy_region constant varchar2(200 char) := '{"apex_refresh_region":["orders","Detail-1"]}';
  gc_policy_all    constant varchar2(500 char) :=
    '{"apex_navigate":["10","ORDERS"],"apex_set_item":["P1_NAME"],"apex_refresh_region":["orders"],"apex_show_message":[]}';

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

  procedure before_each
  as
  begin
    rollback;
    uc_ai.clear_exec_context;
  end before_each;

  procedure after_each
  as
  begin
    rollback;
    uc_ai.clear_exec_context;
  end after_each;

  procedure teardown
  as
  begin
    rollback;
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

end test_uc_ai_chat_client;
/
