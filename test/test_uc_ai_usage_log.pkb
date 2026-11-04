create or replace package body test_uc_ai_usage_log as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages
  -- @dblinter ignore(g-5080): the error tests catch the expected exception to assert on its code; a backtrace adds nothing
  -- @dblinter ignore(g-7230): the suite start time is state of the test run, not of the product

  -- Named on every call so no provider asks uc_ai_get_key for a key. The mock
  -- records the name; nothing resolves it.
  gc_credential constant varchar2(50 char) := 'ULOG_TEST_CREDENTIAL';

  gc_prof_code  constant varchar2(50 char) := 'TEST_ULOG_PROF';
  gc_agent      constant varchar2(50 char) := 'TEST_ULOG_AGENT';
  gc_dec_agent  constant varchar2(50 char) := 'TEST_ULOG_DEC_AGENT';
  gc_echo_tool  constant varchar2(50 char) := 'TEST_ULOG_ECHO';
  gc_tool_tag   constant varchar2(30 char) := 'test_ulog';

  -- Texts that must never reach a row. Each test that checks for content uses them.
  gc_user_prompt   constant varchar2(100 char) := 'ULOG-USER-PROMPT where is the secret vault';
  gc_system_prompt constant varchar2(100 char) := 'ULOG-SYSTEM-PROMPT you are a vault keeper';
  gc_answer        constant varchar2(100 char) := 'ULOG-ANSWER the vault is under the stairs';

  -- Every row of the suite is newer than this.
  g_started timestamp;

  -- ==========================================================================
  -- Helpers
  -- ==========================================================================

  function config(p_json in varchar2 default '{}') return json_object_t
  as
    l_config json_object_t := json_object_t.parse(p_json);
  begin
    l_config.put('g_apex_web_credential', gc_credential);
    l_config.put('openai', json_object_t('{"g_use_responses_api":false}'));
    return l_config;
  end config;


  -- An OpenAI Chat Completions answer with plain text.
  function text_response(p_text in varchar2) return clob
  as
    l_body json_object_t := json_object_t();
  begin
    l_body.put('id', 'chatcmpl-ulog');
    l_body.put('object', 'chat.completion');
    l_body.put('model', 'gpt-4o-mini');
    l_body.put('choices', json_array_t(
      '[{"index":0,"message":{"role":"assistant","content":"' || p_text || '"},"finish_reason":"stop"}]'));
    l_body.put('usage', json_object_t('{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}'));
    return l_body.to_clob;
  end text_response;


  -- One assistant turn that calls the echo tool once.
  function tool_call_response(p_id in varchar2) return clob
  as
    l_body   json_object_t := json_object_t();
    l_call   json_object_t := json_object_t();
    l_msg    json_object_t := json_object_t();
    l_choice json_object_t := json_object_t();
  begin
    l_call.put('id', p_id);
    l_call.put('type', 'function');
    l_call.put('function', json_object_t(
      '{"name":"' || gc_echo_tool || '","arguments":"{\"query\":\"' || p_id || '\"}"}'));

    l_msg.put('role', 'assistant');
    l_msg.put_null('content');
    l_msg.put('tool_calls', json_array_t('[' || l_call.to_clob || ']'));

    l_choice.put('index', 0);
    l_choice.put('message', l_msg);
    l_choice.put('finish_reason', 'tool_calls');

    l_body.put('id', 'chatcmpl-ulog-tools');
    l_body.put('object', 'chat.completion');
    l_body.put('model', 'gpt-4o-mini');
    l_body.put('choices', json_array_t('[' || l_choice.to_clob || ']'));
    l_body.put('usage', json_object_t('{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}'));
    return l_body.to_clob;
  end tool_call_response;


  function generate(
    p_config      in json_object_t
  , p_model       in varchar2 default 'ulog-model'
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
  begin
    uc_ai_test_http_mock.enqueue(text_response(gc_answer));
    return uc_ai.generate_text(
      p_user_prompt   => gc_user_prompt
    , p_system_prompt => gc_system_prompt
    , p_provider      => uc_ai.c_provider_openai
    , p_model         => p_model
    , p_config        => p_config
    , p_run_context   => p_run_context
    );
  end generate;


  function row_count return pls_integer
  as
    l_count pls_integer;
  begin
    select count(*)
      into l_count
      from uc_ai_usage_log
     where created_at >= g_started;

    return l_count;
  end row_count;


  -- The newest row of the suite
  function last_row return uc_ai_usage_log%rowtype
  as
    l_row uc_ai_usage_log%rowtype;
  begin
    select u.*
      into l_row
      from uc_ai_usage_log u
     where u.id = (select max(m.id) from uc_ai_usage_log m where m.created_at >= g_started);

    return l_row;
  end last_row;


  function last_id return number
  as
    l_row uc_ai_usage_log%rowtype := last_row;
  begin
    return l_row.id;
  end last_id;


  -- The whole row as JSON text, to search it for content that must not be there
  function row_text(p_id in number) return clob
  as
    l_text clob;
  begin
    select json_object(* returning clob)
      into l_text
      from uc_ai_usage_log
     where id = p_id;

    return l_text;
  end row_text;


  procedure delete_fixtures
  as
  begin
    uc_ai_test_agent_utils.delete_agents_cascade('TEST_ULOG%');
    delete from uc_ai_prompt_profiles where code like 'TEST_ULOG%';
    delete from uc_ai_tools where code = gc_echo_tool;
    delete from uc_ai_usage_log where created_at >= g_started;
    commit;
  end delete_fixtures;


  -- ==========================================================================
  -- Fixture
  -- ==========================================================================

  procedure setup
  as
    l_id number;
  begin
    g_started := systimestamp;
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    uc_ai.reset_globals;
    uc_ai.clear_exec_context;
    uc_ai_agents_api.set_execution_hook(null);

    delete_fixtures;

    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code     => gc_echo_tool,
      p_description   => 'Returns its arguments unchanged',
      p_function_call => 'return :parameters;',
      p_json_schema   => json_object_t('{
        "type": "object",
        "properties": { "query": { "type": "string", "description": "Anything" } },
        "required": ["query"]
      }'),
      p_tags          => apex_t_varchar2(gc_tool_tag)
    );
    ut.expect(l_id, 'echo tool created').to_be_not_null();

    l_id := uc_ai_prompt_profiles_api.create_prompt_profile(
      p_code                   => gc_prof_code,
      p_description            => 'Usage log test profile',
      p_system_prompt_template => 'You are a test assistant.',
      p_user_prompt_template   => 'hello',
      p_provider               => uc_ai.c_provider_openai,
      p_model                  => 'gpt-4o-mini',
      p_model_config_json      => config().to_clob,
      p_status                 => uc_ai_prompt_profiles_api.c_status_active
    );
    ut.expect(l_id, 'profile created').to_be_not_null();

    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_agent,
      p_description         => 'Usage log test agent',
      p_agent_type          => uc_ai_agents_api.c_type_profile,
      p_prompt_profile_code => gc_prof_code,
      p_status              => uc_ai_agents_api.c_status_active
    );
    ut.expect(l_id, 'agent created').to_be_not_null();

    -- A decision agent whose model configuration turns the log on: the key works
    -- in a profile model configuration and in a decision model_config alike.
    l_id := uc_ai_agents_api.create_agent(
      p_code            => gc_dec_agent,
      p_description     => 'Usage log test decision agent',
      p_agent_type      => uc_ai_agents_api.c_type_decision,
      p_decision_config => json_object_t('{
        "provider": "openai",
        "model": "gpt-6-luna",
        "state_template": "{message}",
        "questions": { "p": { "type": "boolean", "instructions": "Is it?" } },
        "model_config": { "g_apex_web_credential": "' || gc_credential || '", "g_usage_log": "autonomous" }
      }').to_clob,
      p_status          => uc_ai_agents_api.c_status_active
    );
    ut.expect(l_id, 'decision agent created').to_be_not_null();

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
    uc_ai_test_http_mock.reset;
  end reset_state;


  procedure clean_rows
  as
  begin
    rollback;
    delete from uc_ai_usage_log where created_at >= g_started;
    commit;
  end clean_rows;


  -- ==========================================================================
  -- Mode
  -- ==========================================================================

  procedure off_by_default_writes_nothing
  as
    l_result json_object_t;
  begin
    l_result := generate(config);

    ut.expect(l_result.get_string('final_message'), 'the call works').to_equal(gc_answer);
    ut.expect(row_count, 'rows').to_equal(0);
  end off_by_default_writes_nothing;


  procedure mode_off_writes_nothing
  as
    l_result json_object_t;
  begin
    l_result := generate(config('{"g_usage_log":"off"}'));

    ut.expect(row_count, 'rows').to_equal(0);
  end mode_off_writes_nothing;


  procedure transaction_row_has_metadata
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    l_result := generate(config('{"g_usage_log":"transaction"}'));

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('generate_text');
    ut.expect(l_row.provider, 'provider').to_equal(uc_ai.c_provider_openai);
    ut.expect(l_row.model, 'model').to_equal('ulog-model');
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_equal(10);
    ut.expect(l_row.completion_tokens, 'completion_tokens').to_equal(5);
    ut.expect(l_row.total_tokens, 'total_tokens').to_equal(15);
    ut.expect(l_row.finish_reason, 'finish_reason').to_equal('stop');
    ut.expect(l_row.status, 'status').to_equal('success');
    ut.expect(l_row.duration_ms, 'duration_ms').to_be_greater_or_equal(0);
    ut.expect(l_row.error_code, 'error_code').to_be_null();
    ut.expect(l_row.request_id, 'request_id').to_be_not_null();
    ut.expect(l_row.agent_execution_id, 'no agent run').to_be_null();
    ut.expect(l_row.created_by, 'created_by').to_be_not_null();
  end transaction_row_has_metadata;


  procedure row_holds_no_content
  as
    l_result json_object_t;
    l_text   clob;
  begin
    l_result := generate(config('{"g_usage_log":"transaction"}'), p_run_context => json_object_t('{"document_id":7}'));

    l_text := row_text(last_id);
    ut.expect(l_text, 'row as JSON').to_be_not_null();
    ut.expect(sys.dbms_lob.instr(l_text, 'ULOG-USER-PROMPT'), 'user prompt').to_equal(0);
    ut.expect(sys.dbms_lob.instr(l_text, 'ULOG-SYSTEM-PROMPT'), 'system prompt').to_equal(0);
    ut.expect(sys.dbms_lob.instr(l_text, 'ULOG-ANSWER'), 'answer').to_equal(0);
    ut.expect(sys.dbms_lob.instr(l_text, 'vault'), 'any word of the texts').to_equal(0);
  end row_holds_no_content;


  procedure global_switch
  as
    l_result json_object_t;
  begin
    uc_ai.g_apex_web_credential := gc_credential;
    uc_ai_openai.g_use_responses_api := false;
    uc_ai.g_usage_log := uc_ai.c_usage_log_transaction;

    uc_ai_test_http_mock.enqueue(text_response(gc_answer));
    l_result := uc_ai.generate_text(
      p_user_prompt => gc_user_prompt
    , p_provider    => uc_ai.c_provider_openai
    , p_model       => 'ulog-model'
    );
    ut.expect(row_count, 'rows with the global on').to_equal(1);

    uc_ai.reset_globals;
    ut.expect(uc_ai.g_usage_log, 'global after reset_globals').to_be_null();
  end global_switch;


  procedure config_key_switches_on
  as
    l_result json_object_t;
  begin
    -- the global stays off: the key of the p_config alone switches the log on
    ut.expect(uc_ai.g_usage_log, 'global').to_be_null();
    l_result := generate(config('{"g_usage_log":"Transaction"}'));

    ut.expect(row_count, 'rows').to_equal(1);
  end config_key_switches_on;


  procedure config_key_rejects_unknown_value
  as
    l_result json_object_t;
    l_code   number := 0;
  begin
    begin
      l_result := generate(config('{"g_usage_log":"always"}'));
    exception
      when others then
        l_code := sqlcode;
    end;

    ut.expect(l_code, 'error code').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(row_count, 'rows').to_equal(0);
  end config_key_rejects_unknown_value;


  procedure autonomous_survives_rollback
  as
    l_result json_object_t;
  begin
    l_result := generate(config('{"g_usage_log":"autonomous"}'));
    rollback;

    ut.expect(row_count, 'rows after the rollback of the caller').to_equal(1);
  end autonomous_survives_rollback;


  procedure transaction_follows_rollback
  as
    l_result json_object_t;
  begin
    l_result := generate(config('{"g_usage_log":"transaction"}'));
    ut.expect(row_count, 'rows before the rollback').to_equal(1);
    rollback;

    ut.expect(row_count, 'rows after the rollback of the caller').to_equal(0);
  end transaction_follows_rollback;


  -- ==========================================================================
  -- Call types
  -- ==========================================================================

  procedure tool_loop_logs_one_row
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    -- round 1 and 2 call the tool, round 3 answers: three provider requests
    uc_ai_test_http_mock.enqueue(tool_call_response('call_1'));
    uc_ai_test_http_mock.enqueue(tool_call_response('call_2'));
    uc_ai_test_http_mock.enqueue(text_response(gc_answer));

    l_result := uc_ai.generate_text(
      p_user_prompt => gc_user_prompt
    , p_provider    => uc_ai.c_provider_openai
    , p_model       => 'ulog-model'
    , p_config      => config('{"g_usage_log":"transaction","g_enable_tools":true,"g_tool_tags":["' || gc_tool_tag || '"]}')
    );

    ut.expect(uc_ai_test_http_mock.request_count, 'provider requests').to_equal(3);
    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.prompt_tokens, 'summed prompt_tokens').to_equal(30);
    ut.expect(l_row.completion_tokens, 'summed completion_tokens').to_equal(15);
    ut.expect(l_row.total_tokens, 'summed total_tokens').to_equal(45);
    ut.expect(l_row.prompt_tokens, 'equals what the caller sees')
      .to_equal(l_result.get_object('usage').get_number('prompt_tokens'));
  end tool_loop_logs_one_row;


  procedure embed_logs_prompt_tokens
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    test_uc_ai_wire.enqueue_sample('openai/chat/6-embedding-response');

    l_result := uc_ai.embed(
      p_input    => json_array_t('["APEX Office Print lets you create and manage print jobs."]')
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'ulog-embed-model'
    , p_config   => test_uc_ai_wire.config('{"g_usage_log":"transaction"}')
    );

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('embed');
    ut.expect(l_row.provider, 'provider').to_equal(uc_ai.c_provider_openai);
    ut.expect(l_row.model, 'model').to_equal('ulog-embed-model');
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_equal(19);
    ut.expect(l_row.total_tokens, 'total_tokens').to_equal(19);
    ut.expect(l_row.completion_tokens, 'completion_tokens').to_be_null();
    ut.expect(l_row.finish_reason, 'finish_reason').to_be_null();
    -- the vector is not stored
    ut.expect(sys.dbms_lob.instr(row_text(l_row.id), '0.'), 'no vector values').to_equal(0);
  end embed_logs_prompt_tokens;


  procedure generate_embeddings_logs_once
  as
    l_vectors json_array_t;
    l_row     uc_ai_usage_log%rowtype;
  begin
    test_uc_ai_wire.enqueue_sample('openai/chat/6-embedding-response');

    l_vectors := uc_ai.generate_embeddings(
      p_input    => json_array_t('["APEX Office Print lets you create and manage print jobs."]')
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'ulog-embed-model'
    , p_config   => test_uc_ai_wire.config('{"g_usage_log":"transaction"}')
    );

    ut.expect(l_vectors.get_size, 'one vector').to_equal(1);
    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('embed');
  end generate_embeddings_logs_once;


  function ocr_response return clob
  as
  begin
    return '{"pages":[{"index":0,"markdown":"ULOG-OCR-TEXT"},{"index":1,"markdown":"more"}],'
        || '"model":"mistral-ocr-latest","document_annotation":null,'
        || '"usage_info":{"pages_processed":2,"doc_size_bytes":100}}';
  end ocr_response;


  procedure ocr_logs_pages
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    uc_ai.g_apex_web_credential := gc_credential;
    uc_ai.g_usage_log := uc_ai.c_usage_log_transaction;
    uc_ai_test_http_mock.enqueue(ocr_response);

    l_result := uc_ai.ocr(
      p_document   => sys.utl_raw.cast_to_raw('not a real document, only bytes for the wire')
    , p_media_type => 'application/pdf'
    , p_provider   => uc_ai.c_provider_mistral
    );

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('ocr');
    ut.expect(l_row.provider, 'provider').to_equal(uc_ai.c_provider_mistral);
    ut.expect(l_row.model, 'model the provider reports').to_equal('mistral-ocr-latest');
    ut.expect(l_row.pages, 'pages').to_equal(2);
    ut.expect(sys.dbms_lob.instr(row_text(l_row.id), 'ULOG-OCR-TEXT'), 'no document text').to_equal(0);
  end ocr_logs_pages;


  procedure ocr_text_logs_once
  as
    l_text clob;
  begin
    uc_ai.g_apex_web_credential := gc_credential;
    uc_ai.g_usage_log := uc_ai.c_usage_log_transaction;
    uc_ai_test_http_mock.enqueue(ocr_response);

    l_text := uc_ai.ocr_text(
      p_document   => sys.utl_raw.cast_to_raw('not a real document, only bytes for the wire')
    , p_media_type => 'application/pdf'
    , p_provider   => uc_ai.c_provider_mistral
    );

    ut.expect(l_text, 'text is returned to the caller').to_be_like('%ULOG-OCR-TEXT%');
    ut.expect(row_count, 'rows').to_equal(1);
  end ocr_text_logs_once;


  procedure decide_logs_usage
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    uc_ai.g_apex_web_credential := gc_credential;
    uc_ai.g_usage_log := uc_ai.c_usage_log_transaction;
    uc_ai_test_http_mock.enqueue(
      '{"model":"gpt-6-luna","answers":[{"type":"predicate","name":"p","probability":0.5}],'
      || '"usage":{"input_tokens":10,"output_tokens":3,"total_tokens":13}}');

    l_result := uc_ai.decide(
      p_state     => 'ULOG-STATE some text'
    , p_questions => json_object_t('{"p":{"type":"boolean","instructions":"Is it?"}}')
    , p_provider  => uc_ai.c_provider_openai
    );

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('decide');
    ut.expect(l_row.model, 'model the provider reports').to_equal('gpt-6-luna');
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_equal(10);
    ut.expect(l_row.completion_tokens, 'completion_tokens').to_equal(3);
    ut.expect(l_row.total_tokens, 'total_tokens').to_equal(13);
    ut.expect(sys.dbms_lob.instr(row_text(l_row.id), 'ULOG-STATE'), 'no state text').to_equal(0);
  end decide_logs_usage;


  -- ==========================================================================
  -- Errors
  -- ==========================================================================

  procedure error_row_and_reraise
  as
    l_result json_object_t;
    l_code   number := 0;
    l_row    uc_ai_usage_log%rowtype;
    l_logged_code number;
  begin
    uc_ai_test_http_mock.enqueue(
      '{"error":{"message":"ULOG-ERROR-ECHO the prompt said vault","type":"invalid_request_error"}}'
    , 400);

    begin
      l_result := generate(config('{"g_usage_log":"transaction"}'));
    exception
      when others then
        l_code := sqlcode;
    end;

    ut.expect(l_code, 'the provider error is raised unchanged').to_equal(-20302);
    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    l_logged_code := l_row.error_code;
    ut.expect(l_row.status, 'status').to_equal('error');
    ut.expect(l_logged_code, 'error_code is the sqlcode of the raised error').to_equal(l_code);
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_be_null();
    ut.expect(l_row.completion_tokens, 'completion_tokens').to_be_null();
    ut.expect(l_row.total_tokens, 'total_tokens').to_be_null();
    ut.expect(l_row.finish_reason, 'finish_reason').to_be_null();
    ut.expect(l_row.provider, 'provider').to_equal(uc_ai.c_provider_openai);
    ut.expect(l_row.model, 'model').to_equal('ulog-model');
  end error_row_and_reraise;


  procedure error_row_holds_no_message
  as
    l_result json_object_t;
    l_text   clob;
  begin
    uc_ai_test_http_mock.enqueue(
      '{"error":{"message":"ULOG-ERROR-ECHO the prompt said vault","type":"invalid_request_error"}}'
    , 400);

    begin
      l_result := generate(config('{"g_usage_log":"transaction"}'));
    exception
      when others then
        null; -- the error itself is asserted by error_row_and_reraise
    end;

    l_text := row_text(last_id);
    ut.expect(sys.dbms_lob.instr(l_text, 'ULOG-ERROR-ECHO'), 'error message').to_equal(0);
    ut.expect(sys.dbms_lob.instr(l_text, 'vault'), 'echoed prompt content').to_equal(0);
  end error_row_holds_no_message;


  procedure broken_write_does_not_break_call
  as
    l_result json_object_t;
  begin
    -- A model name wider than the column (128 characters): the insert fails with
    -- ORA-12899, the call itself must still succeed.
    l_result := generate(config('{"g_usage_log":"transaction"}'), p_model => rpad('ulog-model-', 200, 'x'));

    ut.expect(l_result.get_string('final_message'), 'the call works').to_equal(gc_answer);
    ut.expect(row_count, 'no row').to_equal(0);

    -- the same for the autonomous variant: no error, no row, no open transaction
    l_result := generate(config('{"g_usage_log":"autonomous"}'), p_model => rpad('ulog-model-', 200, 'x'));

    ut.expect(l_result.get_string('final_message'), 'the call works, autonomous').to_equal(gc_answer);
    ut.expect(row_count, 'no row, autonomous').to_equal(0);
  end broken_write_does_not_break_call;


  -- ==========================================================================
  -- Attribution
  -- ==========================================================================

  procedure run_context_without_reserved_key
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
    l_ctx    json_object_t;
  begin
    l_result := generate(
      config('{"g_usage_log":"transaction"}')
    , p_run_context => json_object_t('{"document_id":7,"tenant":"acme","' || uc_ai.c_run_context_key || '":{"x":1}}')
    );

    l_row := last_row;
    ut.expect(l_row.run_context, 'run_context').to_be_not_null();
    l_ctx := json_object_t.parse(l_row.run_context);
    ut.expect(l_ctx.get_number('document_id'), 'document_id').to_equal(7);
    ut.expect(l_ctx.get_string('tenant'), 'tenant').to_equal('acme');
    ut.expect(l_ctx.has(uc_ai.c_run_context_key), 'reserved key kept').to_be_false();
  end run_context_without_reserved_key;


  procedure no_run_context_is_null
  as
    l_result json_object_t;
    l_row    uc_ai_usage_log%rowtype;
  begin
    l_result := generate(config('{"g_usage_log":"transaction"}'));

    l_row := last_row;
    ut.expect(l_row.run_context, 'run_context').to_be_null();
  end no_run_context_is_null;


  procedure agent_run_carries_execution_id
  as
    l_result  json_object_t;
    l_exec_id number;
    l_row     uc_ai_usage_log%rowtype;
    l_ctx     json_object_t;
  begin
    uc_ai_test_http_mock.enqueue(text_response('done'));

    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code      => gc_agent
    , p_session_id      => 'ULOG-SESSION-1'
    , p_run_context     => json_object_t('{"document_id":42}')
    , p_config_override => json_object_t('{"g_usage_log":"autonomous"}')
    );
    l_exec_id := l_result.get_number('execution_id');

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('generate_text');
    ut.expect(l_row.agent_execution_id, 'agent_execution_id').to_equal(l_exec_id);
    ut.expect(l_row.session_id, 'session_id').to_equal('ULOG-SESSION-1');
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_equal(10);
    l_ctx := json_object_t.parse(l_row.run_context);
    ut.expect(l_ctx.get_number('document_id'), 'run context of the run').to_equal(42);
    ut.expect(l_ctx.has(uc_ai.c_run_context_key), 'reserved key kept').to_be_false();
  end agent_run_carries_execution_id;


  procedure decision_agent_carries_execution_id
  as
    l_result  json_object_t;
    l_exec_id number;
    l_row     uc_ai_usage_log%rowtype;
  begin
    uc_ai_test_http_mock.enqueue(
      '{"model":"gpt-6-luna","answers":[{"type":"predicate","name":"p","probability":0.5}],'
      || '"usage":{"input_tokens":10,"output_tokens":3,"total_tokens":13}}');

    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code       => gc_dec_agent
    , p_input_parameters => json_object_t('{"message":"hello"}')
    );
    l_exec_id := l_result.get_number('execution_id');

    ut.expect(row_count, 'rows').to_equal(1);
    l_row := last_row;
    ut.expect(l_row.call_type, 'call_type').to_equal('decide');
    ut.expect(l_row.agent_execution_id, 'agent_execution_id').to_equal(l_exec_id);
    ut.expect(l_row.prompt_tokens, 'prompt_tokens').to_equal(10);
    ut.expect(l_row.model, 'model').to_equal('gpt-6-luna');
  end decision_agent_carries_execution_id;


  -- ==========================================================================
  -- Housekeeping
  -- ==========================================================================

  procedure purge_deletes_only_older_rows
  as
    l_row    uc_ai_usage_log%rowtype;
    l_old    number;
    l_new    number;
    l_left   pls_integer;
  begin
    l_row.call_type := 'embed';
    l_row.provider  := uc_ai.c_provider_openai;
    l_row.model     := 'ulog-model';
    l_row.status    := 'success';

    uc_ai_usage_api.insert_row(l_row);
    l_old := last_id;
    update uc_ai_usage_log set created_at = systimestamp - interval '40' day where id = l_old;

    uc_ai_usage_api.insert_row(l_row);
    l_new := last_id;

    -- the cutoff sits between the two rows; clean_rows rolls the purge back, so
    -- real rows older than the cutoff survive the test
    uc_ai_usage_api.purge(systimestamp - interval '30' day);

    select count(*) into l_left from uc_ai_usage_log where id = l_old;
    ut.expect(l_left, 'old row').to_equal(0);
    select count(*) into l_left from uc_ai_usage_log where id = l_new;
    ut.expect(l_left, 'new row').to_equal(1);
  end purge_deletes_only_older_rows;


  procedure daily_view_sums_calls
  as
    l_result json_object_t;
    l_calls  number;
    l_tokens number;
  begin
    l_result := generate(config('{"g_usage_log":"transaction"}'), p_model => 'ulog-view-model');
    l_result := generate(config('{"g_usage_log":"transaction"}'), p_model => 'ulog-view-model');

    select call_count, total_tokens
      into l_calls, l_tokens
      from uc_ai_v_usage_daily
     where model = 'ulog-view-model'
       and call_type = 'generate_text'
       and usage_date = trunc(systimestamp);

    ut.expect(l_calls, 'call_count').to_equal(2);
    ut.expect(l_tokens, 'total_tokens').to_equal(30);
  end daily_view_sums_calls;

end test_uc_ai_usage_log;
/
