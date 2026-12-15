create or replace package body test_uc_ai_history_management as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages

  gc_summarizer_code constant varchar2(50 char) := 'TEST_HIST_SUMMARIZER';
  gc_session_id      constant varchar2(50 char) := 'test-history-management';

  c_big_size   constant pls_integer := 100000;
  c_trail_size constant pls_integer := 6;

  -- --------------------------------------------------------------------------
  -- Setup: a summarizer agent that needs no model. Its PL/SQL step returns
  -- the keys it received in one line:
  --   C=<summarize_count> H=<messages in conversation_history>
  --   R=<first letters of the roles in conversation_history> P=<previous_summary or ->
  -- --------------------------------------------------------------------------

  procedure setup
  as
    l_def clob;
    l_id  number;
  begin
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_HIST%');

    l_def := q'#{
      "workflow_type": "sequential",
      "steps": [
        {
          "step_type": "plsql",
          "plsql_function_call": "declare j json_object_t := json_object_t(:parameters).get_object('input'); h json_array_t := j.get_array('conversation_history'); r varchar2(4000 char); p varchar2(4000 char) := '-'; begin for k in 0 .. h.get_size - 1 loop r := r || substr(nvl(treat(h.get(k) as json_object_t).get_string('role'), '?'), 1, 1); end loop; if j.has('previous_summary') then p := j.get_string('previous_summary'); end if; return 'C=' || j.get_number('summarize_count') || ' H=' || h.get_size || ' R=' || r || ' P=' || p; end;",
          "output_key": "summary"
        }
      ]
    }#';

    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_summarizer_code,
      p_description         => 'Summarizer for history management tests, no model',
      p_agent_type          => uc_ai_agents_api.c_type_workflow,
      p_workflow_definition => l_def,
      p_status              => uc_ai_agents_api.c_status_active
    );
    commit;
    sys.dbms_output.put_line('Created summarizer agent ' || l_id);
  end setup;


  procedure teardown
  as
  begin
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_HIST%');
    commit;
  end teardown;


  -- --------------------------------------------------------------------------
  -- Message builders
  -- --------------------------------------------------------------------------

  function user_msg(p_text in varchar2) return json_object_t
  as
  begin
    return uc_ai_message_api.create_simple_user_message(p_text);
  end user_msg;


  function assistant_msg(p_text in varchar2) return json_object_t
  as
  begin
    return uc_ai_message_api.create_simple_assistant_message(p_text);
  end assistant_msg;


  function system_msg(p_text in varchar2) return json_object_t
  as
  begin
    return uc_ai_message_api.create_system_message(p_text);
  end system_msg;


  -- Assistant message with one tool call per id
  function call_msg(p_ids in apex_t_varchar2) return json_object_t
  as
    l_content json_array_t := json_array_t();
  begin
    <<call_loop>>
    for i in 1 .. p_ids.count loop
      l_content.append(uc_ai_message_api.create_tool_call_content(p_ids(i), 'lookup', '{"q":"' || p_ids(i) || '"}'));
    end loop call_loop;
    return uc_ai_message_api.create_assistant_message(l_content);
  end call_msg;


  -- Tool message with one result per id. Every result is p_result.
  function result_msg(p_ids in apex_t_varchar2, p_result in clob) return json_object_t
  as
    l_content json_array_t := json_array_t();
  begin
    <<result_loop>>
    for i in 1 .. p_ids.count loop
      l_content.append(uc_ai_message_api.create_tool_result_content(p_ids(i), 'lookup', p_result));
    end loop result_loop;
    return uc_ai_message_api.create_tool_message(l_content);
  end result_msg;


  function ids(p_a in varchar2, p_b in varchar2 default null) return apex_t_varchar2
  as
  begin
    if p_b is null then
      return apex_t_varchar2(p_a);
    end if;
    return apex_t_varchar2(p_a, p_b);
  end ids;


  function big_text(p_length in pls_integer, p_char in varchar2 default 'x') return clob
  as
    l_clob  clob;
    l_chunk varchar2(4000 char) := rpad(p_char, 4000, p_char);
    l_len   pls_integer := 0;
  begin
    sys.dbms_lob.createtemporary(l_clob, true);
    <<fill_clob>>
    while l_len < p_length loop
      sys.dbms_lob.append(l_clob, substr(l_chunk, 1, least(4000, p_length - l_len)));
      l_len := l_len + least(4000, p_length - l_len);
    end loop fill_clob;
    return l_clob;
  end big_text;


  -- --------------------------------------------------------------------------
  -- Readers
  -- --------------------------------------------------------------------------

  function msg_at(p_history in json_array_t, p_idx in pls_integer) return json_object_t
  as
  begin
    return treat(p_history.get(p_idx) as json_object_t);
  end msg_at;


  function role_at(p_history in json_array_t, p_idx in pls_integer) return varchar2
  as
  begin
    return msg_at(p_history, p_idx).get_string('role');
  end role_at;


  -- Text of the first text part, or of a plain string content
  function text_at(p_history in json_array_t, p_idx in pls_integer) return varchar2
  as
    l_content json_element_t := msg_at(p_history, p_idx).get('content');
  begin
    if l_content.is_string then
      return msg_at(p_history, p_idx).get_string('content');
    end if;
    return treat(treat(l_content as json_array_t).get(0) as json_object_t).get_string('text');
  end text_at;


  -- Result text of a tool result part
  function result_clob_at(p_history in json_array_t, p_idx in pls_integer, p_part in pls_integer default 0) return clob
  as
    l_content json_array_t := msg_at(p_history, p_idx).get_array('content');
  begin
    return treat(l_content.get(p_part) as json_object_t).get_clob('result');
  end result_clob_at;


  -- The same as a varchar2, for results of up to 4000 characters
  function result_at(p_history in json_array_t, p_idx in pls_integer, p_part in pls_integer default 0) return varchar2
  as
  begin
    return sys.dbms_lob.substr(result_clob_at(p_history, p_idx, p_part), 4000, 1);
  end result_at;


  -- Short description of the roles, one letter per message: s u a t
  function roles(p_history in json_array_t) return varchar2
  as
    l_roles varchar2(4000 char);
  begin
    <<role_loop>>
    for i in 0 .. p_history.get_size - 1 loop
      l_roles := l_roles || substr(nvl(role_at(p_history, i), '?'), 1, 1);
    end loop role_loop;
    return l_roles;
  end roles;


  -- Tool messages that follow no assistant message with tool calls
  function orphan_tool_messages(p_history in json_array_t) return pls_integer
  as
    l_orphans pls_integer := 0;
  begin
    <<orphan_loop>>
    for i in 0 .. p_history.get_size - 1 loop
      if role_at(p_history, i) = 'tool' then
        if i = 0 or role_at(p_history, i - 1) not in ('assistant', 'tool') then
          l_orphans := l_orphans + 1;
        end if;
      end if;
    end loop orphan_loop;
    return l_orphans;
  end orphan_tool_messages;


  -- Appends the user messages 'msg <p_from>' .. 'msg <p_to>'
  procedure append_users(pio_history in out nocopy json_array_t, p_from in pls_integer, p_to in pls_integer)
  as
  begin
    <<user_loop>>
    for i in p_from .. p_to loop
      pio_history.append(user_msg('msg ' || i));
    end loop user_loop;
  end append_users;


  function window(p_history in json_array_t, p_max in pls_integer) return json_array_t
  as
  begin
    return uc_ai_agent_workflow_api.manage_history(
      p_history            => p_history
    , p_history_management => json_object_t('{"strategy":"sliding_window","max_messages":' || p_max || '}')
    , p_session_id         => gc_session_id
    );
  end window;


  function summarize(p_history in json_array_t, p_after in pls_integer) return json_array_t
  as
  begin
    return uc_ai_agent_workflow_api.manage_history(
      p_history            => p_history
    , p_history_management => json_object_t(
        '{"strategy":"summarize","summarize_after":' || p_after
        || ',"summarizer_agent_code":"' || gc_summarizer_code || '"}'
      )
    , p_session_id         => gc_session_id
    );
  end summarize;


  function summary_count(p_history in json_array_t) return pls_integer
  as
    l_count pls_integer := 0;
  begin
    <<count_loop>>
    for i in 0 .. p_history.get_size - 1 loop
      if uc_ai_agent_workflow_api.is_summary_message(msg_at(p_history, i)) then
        l_count := l_count + 1;
      end if;
    end loop count_loop;
    return l_count;
  end summary_count;


  -- --------------------------------------------------------------------------
  -- Window start on an exchange boundary
  -- --------------------------------------------------------------------------

  procedure window_skips_cut_tool_message
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(system_msg('You are helpful'));              -- 0
    l_history.append(user_msg('question 1'));                     -- 1
    l_history.append(call_msg(ids('c1')));                        -- 2
    l_history.append(result_msg(ids('c1'), 'result 1'));          -- 3
    l_history.append(assistant_msg('answer 1'));                  -- 4
    l_history.append(user_msg('question 2'));                     -- 5
    l_history.append(call_msg(ids('c2')));                        -- 6
    l_history.append(result_msg(ids('c2'), 'result 2'));          -- 7
    l_history.append(assistant_msg('answer 2'));                  -- 8

    -- The last 2 messages start with the tool message at index 7
    l_result := window(l_history, 2);

    sys.dbms_output.put_line('window_skips_cut_tool_message: ' || roles(l_result));
    ut.expect(roles(l_result), 'system message stays, tool message is dropped').to_equal('sa');
    ut.expect(text_at(l_result, 0)).to_equal('You are helpful');
    ut.expect(text_at(l_result, 1)).to_equal('answer 2');

    -- The last 3 messages start with the assistant message that has the call: all stay
    l_result := window(l_history, 3);
    ut.expect(roles(l_result)).to_equal('sata');
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
  end window_skips_cut_tool_message;


  procedure window_keeps_exchange_at_end
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(system_msg('You are helpful'));
    l_history.append(user_msg('question'));
    l_history.append(call_msg(ids('c1')));
    l_history.append(result_msg(ids('c1'), 'result 1'));

    -- The last message is a tool message. Dropping it would leave nothing of the
    -- exchange, so the window grows to the assistant message.
    l_result := window(l_history, 1);

    ut.expect(roles(l_result)).to_equal('sat');
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
  end window_keeps_exchange_at_end;


  procedure parallel_calls_one_tool_message
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(user_msg('question'));                       -- 0
    l_history.append(call_msg(ids('c1', 'c2')));                  -- 1
    l_history.append(result_msg(ids('c1', 'c2'), 'result'));      -- 2
    l_history.append(assistant_msg('answer'));                    -- 3
    l_history.append(user_msg('next'));                           -- 4

    l_result := window(l_history, 3);

    ut.expect(roles(l_result)).to_equal('au');
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
  end parallel_calls_one_tool_message;


  procedure parallel_calls_several_tool_messages
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(user_msg('question'));                       -- 0
    l_history.append(call_msg(ids('c1', 'c2')));                  -- 1
    l_history.append(result_msg(ids('c1'), 'result 1'));          -- 2
    l_history.append(result_msg(ids('c2'), 'result 2'));          -- 3
    l_history.append(assistant_msg('answer'));                    -- 4

    -- Starts at the first tool message: both tool messages go
    l_result := window(l_history, 3);
    ut.expect(roles(l_result)).to_equal('a');
    ut.expect(text_at(l_result, 0)).to_equal('answer');

    -- Starts at the second tool message: it goes too
    l_result := window(l_history, 2);
    ut.expect(roles(l_result)).to_equal('a');
  end parallel_calls_several_tool_messages;


  procedure parallel_calls_complete_exchange_kept
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(user_msg('question'));                       -- 0
    l_history.append(call_msg(ids('c1', 'c2')));                  -- 1
    l_history.append(result_msg(ids('c1'), 'result 1'));          -- 2
    l_history.append(result_msg(ids('c2'), 'result 2'));          -- 3
    l_history.append(assistant_msg('answer'));                    -- 4

    l_result := window(l_history, 4);

    ut.expect(roles(l_result)).to_equal('atta');
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
  end parallel_calls_complete_exchange_kept;


  procedure window_keeps_leading_system_messages
  as
    l_history json_array_t := json_array_t();
    l_summary json_object_t := system_msg(uc_ai_agent_workflow_api.c_summary_prefix || 'old stuff');
    l_result  json_array_t;
  begin
    l_summary.put(uc_ai_agent_workflow_api.c_summary_marker_key, true);

    l_history.append(system_msg('You are helpful'));
    l_history.append(l_summary);
    append_users(l_history, 1, 6);

    l_result := window(l_history, 2);

    ut.expect(roles(l_result)).to_equal('ssuu');
    ut.expect(text_at(l_result, 2)).to_equal('msg 5');
    ut.expect(text_at(l_result, 3)).to_equal('msg 6');
  end window_keeps_leading_system_messages;


  procedure window_without_roles
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    -- Conversation and handoff trails hold {agent, response} objects
    <<fill_history>>
    for i in 1 .. c_trail_size loop
      l_history.append(json_object_t('{"agent":"A","response":"r' || i || '"}'));
    end loop fill_history;

    l_result := window(l_history, 3);

    ut.expect(l_result.get_size).to_equal(3);
    ut.expect(msg_at(l_result, 0).get_string('response')).to_equal('r4');
  end window_without_roles;


  -- --------------------------------------------------------------------------
  -- Tool result trimming
  -- --------------------------------------------------------------------------

  -- user, then n exchanges of (assistant call, tool result of p_length characters, assistant text)
  function exchanges(p_count in pls_integer, p_length in pls_integer) return json_array_t
  as
    l_history json_array_t := json_array_t();
  begin
    l_history.append(user_msg('question'));
    <<exchange_loop>>
    for i in 1 .. p_count loop
      l_history.append(call_msg(ids('c' || i)));
      l_history.append(result_msg(ids('c' || i), rpad(to_char(i), p_length, 'x')));
      l_history.append(assistant_msg('answer ' || i));
    end loop exchange_loop;
    return l_history;
  end exchanges;


  procedure trim_old_results_only
  as
    l_history json_array_t := exchanges(4, 500);
    l_result  json_array_t;
    l_part    json_object_t;
  begin
    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 2);

    ut.expect(l_result.get_size, 'same message count').to_equal(l_history.get_size);

    -- exchange 1 and 2 are old: tool messages at 2 and 5
    ut.expect(result_at(l_result, 2)).to_equal(rpad('1', 100, 'x') || '...[truncated, 400 characters omitted]');
    ut.expect(result_at(l_result, 5)).to_equal(rpad('2', 100, 'x') || '...[truncated, 400 characters omitted]');

    -- exchange 3 and 4 are the newest two: tool messages at 8 and 11
    ut.expect(length(result_at(l_result, 8))).to_equal(500);
    ut.expect(length(result_at(l_result, 11))).to_equal(500);

    -- structure and ids stay
    l_part := treat(msg_at(l_result, 2).get_array('content').get(0) as json_object_t);
    ut.expect(l_part.get_string('type')).to_equal('tool_result');
    ut.expect(l_part.get_string('toolCallId')).to_equal('c1');
    ut.expect(l_part.get_string('toolName')).to_equal('lookup');
    ut.expect(roles(l_result)).to_equal(roles(l_history));
  end trim_old_results_only;


  procedure trim_small_results_untouched
  as
    l_history json_array_t := exchanges(4, 50);
    l_result  json_array_t;
  begin
    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 1);

    <<compare_loop>>
    for i in 0 .. l_history.get_size - 1 loop
      ut.expect(msg_at(l_result, i).to_clob, 'message ' || i).to_equal(msg_at(l_history, i).to_clob);
    end loop compare_loop;
  end trim_small_results_untouched;


  procedure trim_does_not_mutate_input
  as
    l_history json_array_t := exchanges(4, 500);
    l_before  clob := l_history.to_clob;
    l_result  json_array_t;
  begin
    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 1);

    ut.expect(length(result_at(l_result, 2)), 'result is shortened').to_be_less_than(200);
    ut.expect(length(result_at(l_history, 2)), 'input still has the full result').to_equal(500);
    ut.expect(l_history.to_clob, 'input is byte for byte the same').to_equal(l_before);

    -- the same through manage_history
    l_result := uc_ai_agent_workflow_api.manage_history(
      p_history            => l_history
    , p_history_management => json_object_t('{"strategy":"full","tool_result_max_chars":100,"keep_recent_tool_exchanges":1}')
    , p_session_id         => gc_session_id
    );
    ut.expect(length(result_at(l_result, 2))).to_be_less_than(200);
    ut.expect(l_history.to_clob).to_equal(l_before);
  end trim_does_not_mutate_input;


  procedure trim_clob_result
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
    l_text    clob;
  begin
    l_history.append(user_msg('question'));
    l_history.append(call_msg(ids('c1')));
    l_history.append(result_msg(ids('c1'), big_text(c_big_size)));
    l_history.append(assistant_msg('answer'));

    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 0);
    l_text   := result_clob_at(l_result, 2);

    ut.expect(length(l_text)).to_equal(100 + length('...[truncated, 99900 characters omitted]'));
    ut.expect(to_char(substr(l_text, 1, 100))).to_equal(rpad('x', 100, 'x'));
    ut.expect(to_char(substr(l_text, 101))).to_equal('...[truncated, 99900 characters omitted]');
    ut.expect(length(result_clob_at(l_history, 2)), 'input keeps the full result').to_equal(c_big_size);

    -- a limit above 32k keeps a big prefix
    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 50000, 0);
    ut.expect(length(result_clob_at(l_result, 2))).to_equal(50000 + length('...[truncated, 50000 characters omitted]'));
  end trim_clob_result;


  procedure trim_multibyte
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
    l_text    clob;
  begin
    l_history.append(call_msg(ids('c1')));
    l_history.append(result_msg(ids('c1'), big_text(300, unistr('\00FC'))));
    l_history.append(assistant_msg('answer'));

    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 0);
    l_text   := result_clob_at(l_result, 1);

    ut.expect(to_char(substr(l_text, 1, 100))).to_equal(rpad(unistr('\00FC'), 100, unistr('\00FC')));
    ut.expect(to_char(substr(l_text, 101))).to_equal('...[truncated, 200 characters omitted]');
  end trim_multibyte;


  procedure trim_is_idempotent
  as
    l_history json_array_t := exchanges(3, 500);
    l_first   json_array_t;
    l_second  json_array_t;
  begin
    l_first  := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 1);
    l_second := uc_ai_agent_workflow_api.trim_tool_results(l_first, 100, 1);

    ut.expect(l_second.to_clob).to_equal(l_first.to_clob);
    ut.expect(result_at(l_second, 2)).to_equal(rpad('1', 100, 'x') || '...[truncated, 400 characters omitted]');
  end trim_is_idempotent;


  procedure trim_parallel_results_one_exchange
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(user_msg('question'));
    l_history.append(call_msg(ids('c1', 'c2')));
    l_history.append(result_msg(ids('c1', 'c2'), rpad('a', 500, 'a')));    -- 2: older exchange
    l_history.append(assistant_msg('answer'));
    l_history.append(call_msg(ids('c3', 'c4')));
    l_history.append(result_msg(ids('c3', 'c4'), rpad('b', 500, 'b')));    -- 5: newest exchange
    l_history.append(assistant_msg('answer'));

    l_result := uc_ai_agent_workflow_api.trim_tool_results(l_history, 100, 1);

    -- both results of the older message are shortened
    ut.expect(length(result_at(l_result, 2, 0))).to_be_less_than(200);
    ut.expect(length(result_at(l_result, 2, 1))).to_be_less_than(200);
    -- both results of the newest message stay
    ut.expect(length(result_at(l_result, 5, 0))).to_equal(500);
    ut.expect(length(result_at(l_result, 5, 1))).to_equal(500);
  end trim_parallel_results_one_exchange;


  procedure trim_default_keep_recent
  as
    l_history json_array_t := exchanges(4, 500);
    l_result  json_array_t;
  begin
    -- keep_recent_tool_exchanges not set: the newest 2 stay
    l_result := uc_ai_agent_workflow_api.manage_history(
      p_history            => l_history
    , p_history_management => json_object_t('{"strategy":"full","tool_result_max_chars":100}')
    , p_session_id         => gc_session_id
    );

    ut.expect(length(result_at(l_result, 2))).to_be_less_than(200);
    ut.expect(length(result_at(l_result, 5))).to_be_less_than(200);
    ut.expect(length(result_at(l_result, 8))).to_equal(500);
    ut.expect(length(result_at(l_result, 11))).to_equal(500);
  end trim_default_keep_recent;


  procedure trim_off_by_default
  as
    l_history json_array_t := exchanges(4, 500);
    l_result  json_array_t;
  begin
    l_result := uc_ai_agent_workflow_api.manage_history(
      p_history            => l_history
    , p_history_management => json_object_t('{"strategy":"full","keep_recent_tool_exchanges":1}')
    , p_session_id         => gc_session_id
    );

    ut.expect(l_result.to_clob).to_equal(l_history.to_clob);
  end trim_off_by_default;


  procedure trim_with_sliding_window
  as
    l_history json_array_t := exchanges(4, 500);
    l_result  json_array_t;
  begin
    -- 13 messages. The window of 5 starts at index 8, the tool message of exchange 3.
    -- That message goes: the result is answer 3, call 4, tool 4, answer 4.
    l_result := uc_ai_agent_workflow_api.manage_history(
      p_history            => l_history
    , p_history_management => json_object_t(
        '{"strategy":"sliding_window","max_messages":5,"tool_result_max_chars":100,"keep_recent_tool_exchanges":0}'
      )
    , p_session_id         => gc_session_id
    );

    sys.dbms_output.put_line('trim_with_sliding_window: ' || roles(l_result));
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
    ut.expect(roles(l_result)).to_equal('aata');

    -- the result that stays is shortened
    ut.expect(length(result_at(l_result, 2))).to_be_less_than(200);
    -- the input is not changed
    ut.expect(length(result_at(l_history, 11))).to_equal(500);
  end trim_with_sliding_window;


  -- --------------------------------------------------------------------------
  -- Summarize
  -- --------------------------------------------------------------------------

  procedure summarize_keeps_system
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
    l_summary json_object_t;
  begin
    l_history.append(system_msg('You are helpful'));
    append_users(l_history, 1, 5);

    l_result := summarize(l_history, 3);

    sys.dbms_output.put_line('summarize_keeps_system: ' || msg_at(l_result, 1).get_clob('content'));
    ut.expect(roles(l_result)).to_equal('ssuuu');
    ut.expect(text_at(l_result, 0), 'original system message first').to_equal('You are helpful');
    ut.expect(summary_count(l_result)).to_equal(1);

    l_summary := msg_at(l_result, 1);
    ut.expect(l_summary.get_string('role')).to_equal('system');
    ut.expect(l_summary.get_boolean(uc_ai_agent_workflow_api.c_summary_marker_key), 'marker').to_be_true();
    -- the summarizer got the 5 messages without the system message, 2 of them to summarize
    ut.expect(l_summary.get_string('content')).to_equal(
      uc_ai_agent_workflow_api.c_summary_prefix || 'C=2 H=5 R=uuuuu P=-'
    );

    ut.expect(text_at(l_result, 2)).to_equal('msg 3');
    ut.expect(text_at(l_result, 4)).to_equal('msg 5');
  end summarize_keeps_system;


  procedure summarize_folds_previous_summary
  as
    l_history json_array_t := json_array_t();
    l_first   json_array_t;
    l_second  json_array_t;
    l_first_summary clob;
  begin
    l_history.append(system_msg('You are helpful'));
    append_users(l_history, 1, 5);

    l_first := summarize(l_history, 3);
    l_first_summary := msg_at(l_first, 1).get_clob('content');

    -- the conversation goes on: 3 new messages after the first result
    append_users(l_first, 6, 8);

    l_second := summarize(l_first, 3);

    sys.dbms_output.put_line('summarize_folds_previous_summary: ' || msg_at(l_second, 1).get_clob('content'));
    ut.expect(roles(l_second)).to_equal('ssuuu');
    ut.expect(summary_count(l_second), 'exactly one summary').to_equal(1);
    ut.expect(text_at(l_second, 0)).to_equal('You are helpful');

    -- The summarizer got the earlier summary text as previous_summary, without the prefix.
    -- conversation_history holds the 6 raw messages (msg 3 .. msg 8): no system message.
    ut.expect(msg_at(l_second, 1).get_clob('content')).to_equal(
      uc_ai_agent_workflow_api.c_summary_prefix
      || 'C=3 H=6 R=uuuuuu P=' || substr(l_first_summary, length(uc_ai_agent_workflow_api.c_summary_prefix) + 1)
    );
    ut.expect(text_at(l_second, 2)).to_equal('msg 6');
    ut.expect(text_at(l_second, 4)).to_equal('msg 8');

    -- the input is not changed
    ut.expect(l_first.get_size).to_equal(8);
    ut.expect(msg_at(l_first, 1).get_clob('content')).to_equal(l_first_summary);
  end summarize_folds_previous_summary;


  procedure summarize_folds_legacy_summary
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    -- Stored by a version without the marker: only the prefix identifies it
    l_history.append(system_msg(uc_ai_agent_workflow_api.c_summary_prefix || 'legacy'));
    append_users(l_history, 1, 5);

    ut.expect(uc_ai_agent_workflow_api.is_summary_message(msg_at(l_history, 0))).to_be_true();
    ut.expect(uc_ai_agent_workflow_api.is_summary_message(msg_at(l_history, 1))).to_be_false();
    ut.expect(uc_ai_agent_workflow_api.is_summary_message(system_msg('You are helpful'))).to_be_false();
    ut.expect(uc_ai_agent_workflow_api.is_summary_message(user_msg(uc_ai_agent_workflow_api.c_summary_prefix || 'x')), 'a user message is no summary').to_be_false();

    l_result := summarize(l_history, 3);

    ut.expect(roles(l_result)).to_equal('suuu');
    ut.expect(summary_count(l_result)).to_equal(1);
    ut.expect(msg_at(l_result, 0).get_string('content')).to_equal(
      uc_ai_agent_workflow_api.c_summary_prefix || 'C=2 H=5 R=uuuuu P=legacy'
    );
    ut.expect(msg_at(l_result, 0).get_boolean(uc_ai_agent_workflow_api.c_summary_marker_key), 'new summary has the marker').to_be_true();
  end summarize_folds_legacy_summary;


  procedure summarize_respects_exchange
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(user_msg('question 1'));                     -- 0
    l_history.append(call_msg(ids('c1')));                        -- 1
    l_history.append(result_msg(ids('c1'), 'result 1'));          -- 2
    l_history.append(assistant_msg('answer 1'));                  -- 3
    l_history.append(user_msg('question 2'));                     -- 4
    l_history.append(call_msg(ids('c2')));                        -- 5
    l_history.append(result_msg(ids('c2'), 'result 2'));          -- 6
    l_history.append(assistant_msg('answer 2'));                  -- 7

    -- The last 2 messages start at the tool message at index 6: 7 messages leave
    l_result := summarize(l_history, 2);

    sys.dbms_output.put_line('summarize_respects_exchange: ' || msg_at(l_result, 0).get_clob('content'));
    ut.expect(roles(l_result)).to_equal('sa');
    ut.expect(orphan_tool_messages(l_result)).to_equal(0);
    ut.expect(msg_at(l_result, 0).get_clob('content')).to_be_like(
      uc_ai_agent_workflow_api.c_summary_prefix || 'C=7 H=8 %'
    );
  end summarize_respects_exchange;


  procedure summarize_fallback_keeps_system
  as
    l_history json_array_t := json_array_t();
    l_result  json_array_t;
  begin
    l_history.append(system_msg('You are helpful'));
    append_users(l_history, 1, 5);

    l_result := uc_ai_agent_workflow_api.manage_history(
      p_history            => l_history
    , p_history_management => json_object_t('{"strategy":"summarize","summarize_after":3}')
    , p_session_id         => gc_session_id
    );

    ut.expect(roles(l_result)).to_equal('suuu');
    ut.expect(text_at(l_result, 0)).to_equal('You are helpful');
    ut.expect(text_at(l_result, 1)).to_equal('msg 3');
  end summarize_fallback_keeps_system;


  procedure marker_not_sent_to_provider
  as
    l_history   json_array_t := json_array_t();
    l_summary   json_object_t := system_msg(uc_ai_agent_workflow_api.c_summary_prefix || 'old stuff');
    l_out       json_array_t;
    l_out2      json_array_t;
    l_system    clob;
    l_instr     clob;
  begin
    l_summary.put(uc_ai_agent_workflow_api.c_summary_marker_key, true);
    l_history.append(system_msg('You are helpful'));
    l_history.append(l_summary);
    l_history.append(user_msg('hello'));

    uc_ai_anthropic.convert_lm_messages_to_anthropic(l_history, l_system, l_out);
    ut.expect(l_system, 'anthropic system').to_be_like('%old stuff%');
    ut.expect(l_system || l_out.to_clob, 'anthropic marker').not_to_be_like('%' || uc_ai_agent_workflow_api.c_summary_marker_key || '%');

    uc_ai_google.convert_lm_messages_to_google(l_history, l_system, l_out);
    ut.expect(l_system || l_out.to_clob, 'google marker').not_to_be_like('%' || uc_ai_agent_workflow_api.c_summary_marker_key || '%');

    uc_ai_ollama.convert_lm_messages_to_ollama(l_history, l_out);
    ut.expect(l_out.to_clob, 'ollama summary').to_be_like('%old stuff%');
    ut.expect(l_out.to_clob, 'ollama marker').not_to_be_like('%' || uc_ai_agent_workflow_api.c_summary_marker_key || '%');

    uc_ai_oci.convert_lm_messages_to_generic_oci(l_history, l_out);
    ut.expect(l_out.to_clob, 'oci summary').to_be_like('%old stuff%');
    ut.expect(l_out.to_clob, 'oci marker').not_to_be_like('%' || uc_ai_agent_workflow_api.c_summary_marker_key || '%');

    uc_ai_responses_api.convert_lm_messages_to_items(l_history, l_out2, l_instr);
    ut.expect(l_instr, 'responses summary').to_be_like('%old stuff%');
    ut.expect(l_instr || l_out2.to_clob, 'responses marker').not_to_be_like('%' || uc_ai_agent_workflow_api.c_summary_marker_key || '%');
  end marker_not_sent_to_provider;

end test_uc_ai_history_management;
/
