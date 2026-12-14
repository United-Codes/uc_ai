create or replace package body test_uc_ai_chat_follow_up as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages

  gc_prof_code   constant varchar2(50 char) := 'TEST_CHATFU_PROF';
  gc_agent       constant varchar2(50 char) := 'TEST_CHATFU_AGENT';
  gc_wf_agent    constant varchar2(50 char) := 'TEST_CHATFU_WORKFLOW';
  gc_session_pfx constant varchar2(50 char) := 'TEST_CHATFU_SESS_';
  gc_user        constant varchar2(50 char) := 'TEST_CHATFU_USER';

  -- Named on the profile so no provider asks uc_ai_get_key for a key. The mock
  -- records the name; nothing resolves it.
  gc_credential  constant varchar2(50 char) := 'CHATFU_TEST_CREDENTIAL';

  gc_generic_error constant varchar2(100 char) := 'An error occurred while processing your request. Please try again.';

  -- ==========================================================================
  -- Helpers
  -- ==========================================================================

  procedure delete_fixtures
  as
  begin
    -- execute_agent_job and the executions commit, so delete by pattern
    delete from uc_ai_chat_messages where session_id like gc_session_pfx || '%';
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_CHATFU%');
    delete from uc_ai_prompt_profiles where code like 'TEST_CHATFU%';
    commit;
  end delete_fixtures;


  /*
   * An OpenAI Chat Completions answer with plain text.
   */
  function text_response(p_text in varchar2) return clob
  as
    l_body json_object_t := json_object_t();
  begin
    l_body.put('id', 'chatcmpl-chatfu');
    l_body.put('object', 'chat.completion');
    l_body.put('model', 'gpt-4o-mini');
    l_body.put('choices', json_array_t(
      '[{"index":0,"message":{"role":"assistant","content":"' || p_text || '"},"finish_reason":"stop"}]'));
    l_body.put('usage', json_object_t('{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}'));
    return l_body.to_clob;
  end text_response;


  procedure enqueue_failure
  as
  begin
    uc_ai_test_http_mock.enqueue(
      p_body        => '{"error":{"message":"mock provider failure","type":"server_error"}}'
    , p_status_code => 500
    );
  end enqueue_failure;


  /*
   * Inserts a pending user row the way submit_agent_job does and runs the job
   * for it. Returns the id of the user row.
   */
  function run_turn(
    p_session_id in varchar2,
    p_text       in varchar2,
    p_agent_code in varchar2 default gc_agent
  ) return number
  as
    l_user_msg_id number;
  begin
    insert into uc_ai_chat_messages (
      session_id, role, content, agent_code, agent_request_params, turn_status, created_by
    ) values (
      p_session_id, 'user', p_text, p_agent_code, '{}', 'pending', gc_user
    ) returning id into l_user_msg_id;
    commit;

    uc_ai_chat.execute_agent_job(p_user_msg_id => l_user_msg_id);
    return l_user_msg_id;
  end run_turn;


  function turn_status_of(p_user_msg_id in number) return varchar2
  as
    l_status uc_ai_chat_messages.turn_status%type;
  begin
    select turn_status into l_status from uc_ai_chat_messages where id = p_user_msg_id;
    return l_status;
  end turn_status_of;


  function error_detail_of(p_user_msg_id in number) return varchar2
  as
    l_detail uc_ai_chat_messages.error_detail%type;
  begin
    select error_detail into l_detail from uc_ai_chat_messages where id = p_user_msg_id;
    return l_detail;
  end error_detail_of;


  /*
   * The number of messages with the given role and content in the p_index-th
   * recorded request. The content may be a string or an array of parts, so it
   * is searched in its JSON text.
   */
  function count_in_request(
    p_index   in pls_integer,
    p_role    in varchar2,
    p_content in varchar2
  ) return pls_integer
  as
    l_messages json_array_t := uc_ai_test_http_mock.request_json(p_index).get_array('messages');
    l_message  json_object_t;
    l_count    pls_integer := 0;
  begin
    <<message_loop>>
    for i in 0 .. l_messages.get_size - 1 loop
      l_message := treat(l_messages.get(i) as json_object_t);
      if l_message.get_string('role') = p_role
         and sys.dbms_lob.instr(l_message.get('content').to_clob, p_content) > 0
      then
        l_count := l_count + 1;
      end if;
    end loop message_loop;

    return l_count;
  end count_in_request;


  -- ==========================================================================
  -- Fixture
  -- ==========================================================================

  procedure setup
  as
    l_config json_object_t := json_object_t();
    l_id     number;
  begin
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    uc_ai.reset_globals;
    uc_ai.clear_exec_context;
    uc_ai_agents_api.set_execution_hook(null);

    delete_fixtures;

    -- Chat Completions, not the Responses API: the request shape is simpler to read
    l_config.put('g_apex_web_credential', gc_credential);
    l_config.put('openai', json_object_t('{"g_use_responses_api":false}'));

    l_id := uc_ai_prompt_profiles_api.create_prompt_profile(
      p_code                   => gc_prof_code,
      p_description            => 'Chat follow-up test profile',
      p_system_prompt_template => 'You are a test assistant.',
      p_user_prompt_template   => 'hello',
      p_provider               => uc_ai.c_provider_openai,
      p_model                  => 'gpt-4o-mini',
      p_model_config_json      => l_config.to_clob,
      p_status                 => uc_ai_prompt_profiles_api.c_status_active
    );
    ut.expect(l_id, 'profile created').to_be_not_null();

    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_agent,
      p_description         => 'Chat follow-up test agent',
      p_agent_type          => uc_ai_agents_api.c_type_profile,
      p_prompt_profile_code => gc_prof_code,
      p_status              => uc_ai_agents_api.c_status_active
    );
    ut.expect(l_id, 'agent created').to_be_not_null();

    -- A sequential workflow with one step: the profile agent above
    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_wf_agent,
      p_description         => 'Chat follow-up test workflow',
      p_agent_type          => uc_ai_agents_api.c_type_workflow,
      p_workflow_definition => '{"workflow_type": "sequential", "steps": [{"agent_code": "' || gc_agent || '", "input_mapping": {}, "output_key": "answer"}]}',
      p_status              => uc_ai_agents_api.c_status_active
    );
    ut.expect(l_id, 'workflow agent created').to_be_not_null();

    -- agents must be committed before execution (autonomous telemetry)
    commit;
  end setup;


  procedure teardown
  as
  begin
    uc_ai_http.set_transport(null);
    delete_fixtures;
    uc_ai.reset_globals;
  end teardown;


  procedure reset_state
  as
  begin
    uc_ai.reset_globals;
    uc_ai.clear_exec_context;
    uc_ai_agents_api.set_execution_hook(null);
    uc_ai_test_http_mock.reset;
  end reset_state;


  -- ==========================================================================
  -- Tests
  -- ==========================================================================

  procedure failed_first_turn_recovers
  as
    c_session constant varchar2(100 char) := gc_session_pfx || 'RECOVER';
    l_turn1   number;
    l_turn2   number;
    l_count   pls_integer;
  begin
    enqueue_failure;
    l_turn1 := run_turn(c_session, 'first question');

    ut.expect(turn_status_of(l_turn1), 'first turn status').to_equal('error');
    select count(*)
      into l_count
      from uc_ai_chat_messages
     where session_id = c_session
       and role = 'assistant'
       and execution_id is null
       and sys.dbms_lob.compare(content, to_clob(gc_generic_error)) = 0;
    ut.expect(l_count, 'generic assistant row of the failed turn').to_equal(1);

    uc_ai_test_http_mock.enqueue(text_response('second answer'));
    l_turn2 := run_turn(c_session, 'second question');

    ut.expect(turn_status_of(l_turn2), 'second turn status').to_equal('done');
    ut.expect(error_detail_of(l_turn2), 'second turn error detail').to_be_null();
    select count(*)
      into l_count
      from uc_ai_chat_messages
     where session_id = c_session
       and role = 'assistant'
       and execution_id is not null
       and sys.dbms_lob.compare(content, to_clob('second answer')) = 0;
    ut.expect(l_count, 'answer row with an execution id').to_equal(1);

    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(2);
    ut.expect(uc_ai_test_http_mock.pending_count, 'responses nobody asked for').to_equal(0);
    -- an initial call: the profile's user prompt, not the chat text as a follow-up
    ut.expect(count_in_request(2, 'user', 'hello'), 'profile user prompt sent').to_equal(1);
    ut.expect(count_in_request(2, 'user', 'second question'), 'chat text sent as follow-up').to_equal(0);
  end failed_first_turn_recovers;


  procedure follow_up_survives_failed_turn
  as
    c_session constant varchar2(100 char) := gc_session_pfx || 'FOLLOWUP';
    l_turn    number;
  begin
    uc_ai_test_http_mock.enqueue(text_response('first answer'));
    l_turn := run_turn(c_session, 'first question');
    ut.expect(turn_status_of(l_turn), 'first turn status').to_equal('done');

    enqueue_failure;
    l_turn := run_turn(c_session, 'second question');
    ut.expect(turn_status_of(l_turn), 'second turn status').to_equal('error');

    uc_ai_test_http_mock.enqueue(text_response('third answer'));
    l_turn := run_turn(c_session, 'third question');
    ut.expect(turn_status_of(l_turn), 'third turn status').to_equal('done');
    ut.expect(error_detail_of(l_turn), 'third turn error detail').to_be_null();

    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(3);
    -- a follow-up: history of the completed first turn plus the new chat text
    ut.expect(count_in_request(3, 'assistant', 'first answer'), 'history loaded').to_equal(1);
    ut.expect(count_in_request(3, 'user', 'third question'), 'chat text sent as follow-up').to_equal(1);
  end follow_up_survives_failed_turn;

  procedure workflow_agent_second_turn
  as
    c_session constant varchar2(100 char) := gc_session_pfx || 'WORKFLOW';
    l_turn    number;
  begin
    uc_ai_test_http_mock.enqueue(text_response('first answer'));
    l_turn := run_turn(c_session, 'first question', gc_wf_agent);
    ut.expect(turn_status_of(l_turn), 'first turn status').to_equal('done');

    -- The core accepts a follow-up message only from profile, orchestrator and
    -- handoff agents. The chat sent one after any completed turn, so the second
    -- turn of a workflow failed, and every later turn too.
    uc_ai_test_http_mock.enqueue(text_response('second answer'));
    l_turn := run_turn(c_session, 'second question', gc_wf_agent);
    ut.expect(turn_status_of(l_turn), 'second turn status').to_equal('done');
    ut.expect(error_detail_of(l_turn), 'second turn error detail').to_be_null();
    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(2);
  end workflow_agent_second_turn;

end test_uc_ai_chat_follow_up;
/
