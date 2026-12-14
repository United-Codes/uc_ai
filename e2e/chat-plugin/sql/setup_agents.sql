-- E2E fixtures for the UC AI Chat plug-in: the tools, the custom widget type
-- and the agents that the test pages use. Every agent calls the mock LLM
-- (mock-llm/server.mjs) through the Ollama provider, so no test calls a real
-- model.
-- Re-runnable. Run as the parsing schema of the test app.
--   sql -name local-apex242-uc_ai @sql/setup_agents.sql <mock base url>
-- From a Docker database, http://host.docker.internal:11999/api reaches the mock
-- on the host.
set define on verify off feedback off serveroutput on
whenever sqlerror exit failure rollback

define base_url = '&1'

-- The tools of the E2E agents. The mock decides when a tool runs; these only
-- return fixed data, free of dynamic SQL.
-- Calls of E2E_SEND that really ran (tool approval tests): one row per run
create table if not exists e2e_sent (
  id         number generated always as identity primary key,
  recipient  varchar2(100 char),
  sent_at    timestamp default systimestamp not null
);

create or replace package e2e_tools
  authid definer
as
  -- E2E_CALC: the mock only ever asks for 6*7.
  function calc(p_arguments in json_object_t) return clob;

  -- E2E_CTX: echoes the run context that UC AI hands every tool under the key
  -- _ctx, so a test can see in the answer which values the turn was bound to.
  function ctx(p_arguments in json_object_t) return clob;

  -- E2E_ROWS: fixed rows for the table and chart widgets bound to tool:E2E_ROWS.
  function fruit_rows return clob;

  -- Session Init Code of page 9 stores a marker; E2E_INIT returns it, so a test
  -- can see that the code ran in the job with the page values of the request.
  procedure set_marker(p_marker in varchar2);
  function init_marker return clob;
  -- E2E_SEND (approval mode always): records the call in e2e_sent
  function send(p_arguments in json_object_t) return clob;
end e2e_tools;
/

create or replace package body e2e_tools
as
  g_marker varchar2(200 char);

  function calc(p_arguments in json_object_t) return clob
  is
  begin
    if p_arguments.get_string('expression') = '6*7' then
      return '{"result": 42}';
    end if;
    return '{"error": "unsupported expression"}';
  end calc;

  function ctx(p_arguments in json_object_t) return clob
  is
  begin
    if p_arguments.has('_ctx') and p_arguments.get('_ctx').is_object then
      return p_arguments.get_object('_ctx').to_clob;
    end if;
    return '{}';
  end ctx;

  function fruit_rows return clob
  is
  begin
    return '{"rows": [{"name": "apple", "qty": 3}, {"name": "pear", "qty": 5}]}';
  end fruit_rows;

  procedure set_marker(p_marker in varchar2)
  is
  begin
    g_marker := substr(p_marker, 1, 200);
  end set_marker;

  function init_marker return clob
  is
    l_out json_object_t := json_object_t();
  begin
    l_out.put('marker', g_marker);
    return l_out.to_clob;
  end init_marker;

  function send(p_arguments in json_object_t) return clob
  is
    pragma autonomous_transaction;
    l_to varchar2(100 char) := substr(p_arguments.get_string('to'), 1, 100);
  begin
    insert into e2e_sent (recipient) values (l_to);
    commit;
    return '{"sent_to": "' || replace(l_to, '"') || '"}';
  end send;
end e2e_tools;
/

-- Standalone functions of an earlier version of this script.
declare
  l_sql varchar2(200 char);
begin
  <<old_functions>>
  for r_fn in (select o.object_name
                 from user_objects o
                where o.object_type = 'FUNCTION'
                  and o.object_name in ('E2E_CALC', 'E2E_CTX', 'E2E_ROWS')) loop
    l_sql := 'drop function ' || sys.dbms_assert.simple_sql_name(r_fn.object_name);
    execute immediate l_sql;
  end loop old_functions;
end;
/

-- Provider of the custom widget type e2e_files: turns {"ids": [...]} into an
-- item_list. See uc_ai_chat_widgets.pks, CUSTOM WIDGET TYPES.
create or replace package e2e_widget_provider
  authid definer
as
  function get_protocol(p_type in varchar2) return clob;

  procedure build_spec(
    p_type       in  varchar2,
    p_spec       in  clob,
    p_tool_calls in  clob,
    po_spec      out nocopy clob,
    po_reason    out nocopy varchar2
  );
end e2e_widget_provider;
/

create or replace package body e2e_widget_provider
as
  function get_protocol(p_type in varchar2) return clob
  is
  begin
    return '- ' || p_type || ': {"type":"' || p_type || '","ids":["1"]}';
  end get_protocol;

  procedure build_spec(
    p_type       in  varchar2,
    p_spec       in  clob,
    -- @dblinter ignore(G-7150): the provider interface of uc_ai_chat_widgets requires the parameter; e2e_files needs no tool data
    p_tool_calls in  clob,
    po_spec      out nocopy clob,
    po_reason    out nocopy varchar2
  )
  is
    -- @dblinter ignore(G-2160): a spec that does not parse is a rejected widget; uc_ai_chat_widgets turns the error into text
    l_spec  json_object_t := json_object_t.parse(p_spec);
    l_ids   json_array_t;
    l_items json_array_t := json_array_t();
    l_item  json_object_t;
    l_out   json_object_t := json_object_t();
  begin
    if not l_spec.has('ids') or not l_spec.get('ids').is_array then
      po_reason := 'ids must be an array';
      return;
    end if;
    l_ids := l_spec.get_array('ids');
    <<ids_loop>>
    for i in 0 .. l_ids.get_size - 1 loop
      l_item := json_object_t();
      l_item.put('title', 'File ' || l_ids.get_string(i));
      l_item.put('icon', 'pdf');
      l_items.append(l_item);
    end loop ids_loop;
    l_out.put('title', 'E2E files');
    l_out.put('items', l_items);
    po_spec := l_out.to_clob;
  end build_spec;
end e2e_widget_provider;
/

begin
  uc_ai_chat_widgets.register_type(
    p_type             => 'e2e_files',
    p_provider_package => 'E2E_WIDGET_PROVIDER'
  );
  commit;
end;
/

declare
  l_tool_id uc_ai_tools.id%type;
begin
  l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
    p_tool_code     => 'E2E_CALC',
    p_description   => 'Evaluates a math expression',
    p_function_call => 'return e2e_tools.calc(json_object_t(:arguments));',
    p_json_schema   => json_object_t('{
      "type": "object",
      "properties": {"expression": {"type": "string", "description": "Math expression"}},
      "required": ["expression"]
    }'),
    p_tags          => apex_t_varchar2('e2e')
  );
  l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
    p_tool_code     => 'E2E_CTX',
    p_description   => 'Returns the record the conversation is about',
    p_function_call => 'return e2e_tools.ctx(json_object_t(:arguments));',
    p_json_schema   => json_object_t('{
      "type": "object",
      "properties": {"note": {"type": "string", "description": "Optional note"}}
    }'),
    p_tags          => apex_t_varchar2('e2e')
  );
  l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
    p_tool_code     => 'E2E_ROWS',
    p_description   => 'Returns a few fruit rows',
    p_function_call => 'return e2e_tools.fruit_rows;',
    p_json_schema   => json_object_t('{
      "type": "object",
      "properties": {"note": {"type": "string", "description": "Optional note"}}
    }'),
    p_tags          => apex_t_varchar2('e2e')
  );
  l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
    p_tool_code     => 'E2E_INIT',
    p_description   => 'Returns what the session init code stored',
    p_function_call => 'return e2e_tools.init_marker;',
    p_json_schema   => json_object_t('{
      "type": "object",
      "properties": {"note": {"type": "string", "description": "Optional note"}}
    }'),
    p_tags          => apex_t_varchar2('e2e')
  );
  l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
    p_tool_code     => 'E2E_SEND',
    p_description   => 'Sends a message to a person. Needs the approval of the user',
    p_function_call => 'return e2e_tools.send(json_object_t(:arguments));',
    p_json_schema   => json_object_t('{
      "type": "object",
      "properties": {"to": {"type": "string", "description": "Recipient"}},
      "required": ["to"]
    }'),
    p_tags          => apex_t_varchar2('e2e'),
    p_approval_mode => 'always'
  );
  commit;
end;
/

-- Client tools: only page 13 of the E2E app may use them
begin
  delete from uc_ai_chat_client_policy where app_id = 2641;
  uc_ai_chat_client.allow_tool(p_app_id => 2641, p_tool_code => 'apex_show_message', p_page_id => 13);
  uc_ai_chat_client.allow_tool(p_app_id => 2641, p_tool_code => 'apex_set_item', p_value => 'P13_TARGET', p_page_id => 13);
  uc_ai_chat_client.allow_tool(p_app_id => 2641, p_tool_code => 'ask_user', p_page_id => 13);
  commit;
end;
/

declare
  procedure recreate_agent(
    p_agent_code   in varchar2,
    p_profile_code in varchar2,
    p_user_prompt  in varchar2
  ) is
    l_id number;
  begin
    delete from uc_ai_agent_messages am
     where am.execution_id in (
             select e.id
               from uc_ai_agent_executions e
              where e.agent_id in (select a.id from uc_ai_agents a where a.code = p_agent_code))
        or am.session_id in (
             select ss.session_id
               from uc_ai_agent_sessions ss
              where ss.root_agent_id in (select a.id from uc_ai_agents a where a.code = p_agent_code));
    delete from uc_ai_agent_executions e
     where e.parent_execution_id is not null
       and e.agent_id in (select a.id from uc_ai_agents a where a.code = p_agent_code);
    delete from uc_ai_agent_executions e
     where e.agent_id in (select a.id from uc_ai_agents a where a.code = p_agent_code);
    delete from uc_ai_agent_sessions ss
     where ss.root_agent_id in (select a.id from uc_ai_agents a where a.code = p_agent_code);
    delete from uc_ai_agents a where a.code = p_agent_code;
    delete from uc_ai_prompt_profiles pp where pp.code = p_profile_code;

    l_id := uc_ai_prompt_profiles_api.create_prompt_profile(
      p_code                   => p_profile_code,
      p_description            => 'E2E profile backed by the mock LLM',
      p_system_prompt_template => 'You are a test assistant.',
      p_user_prompt_template   => p_user_prompt,
      p_provider               => uc_ai.c_provider_ollama,
      p_model                  => 'mock-model',
      p_model_config_json      => '{
        "g_enable_tools": true,
        "g_max_tool_calls": 100,
        "g_tool_tags": ["e2e", "apex_client"],
        "g_base_url": "&base_url",
        "g_enable_reasoning": true,
        "ollama": {"g_use_responses_api": false}
      }',
      p_version                => 1,
      p_status                 => uc_ai_prompt_profiles_api.c_status_active
    );

    l_id := uc_ai_agents_api.create_agent(
      p_code                => p_agent_code,
      p_description         => 'E2E agent backed by the mock LLM',
      p_agent_type          => uc_ai_agents_api.c_type_profile,
      p_prompt_profile_code => p_profile_code,
      p_status              => uc_ai_agents_api.c_status_active
    );
  end recreate_agent;
begin
  -- MATH_AGENT is the agent of the demo app 264 (page 1).
  recreate_agent('MATH_AGENT', 'E2E_MATH_PROFILE', '{question}');
  -- The agents of the E2E app 2641. Each page that compares conversations
  -- across page loads (resume latest, one chat per record) has its own agent,
  -- so conversations of other pages never match.
  recreate_agent('E2E_AGENT', 'E2E_PROFILE', '{question}');
  recreate_agent('E2E_RESUME_AGENT', 'E2E_RESUME_PROFILE', '{question}');
  recreate_agent('E2E_RECORD_AGENT', 'E2E_RECORD_PROFILE', '{question}');
  recreate_agent('E2E_MAP_AGENT', 'E2E_MAP_PROFILE',
                 '{question} | user={username} | country={country}');
  commit;
end;
/
prompt E2E agents ready (base URL &base_url)
exit
