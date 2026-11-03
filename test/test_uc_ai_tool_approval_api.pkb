create or replace package body test_uc_ai_tool_approval_api as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-5040): allow special others handling in test packages
  -- @dblinter ignore(g-2160): allow initializing variables in declare in test packages

  gc_tool_code    constant varchar2(50 char)  := 'TEST_APPRAPI_TOOL';
  gc_tool_tag     constant varchar2(50 char)  := 'test_apprapi';
  gc_profile_code constant varchar2(50 char)  := 'TEST_APPRAPI_PROFILE';
  gc_agent_code   constant varchar2(50 char)  := 'TEST_APPRAPI_AGENT';
  gc_cred         constant varchar2(50 char)  := 'APPRAPI_TEST_CREDENTIAL';
  gc_session_pre  constant varchar2(50 char)  := 'TEST_APPRAPI_';
  gc_test_user    constant varchar2(255 char) := 'TEST_USER';
  gc_user         constant varchar2(255 char) := 'ALICE';
  gc_approver     constant varchar2(30 char)  := 'invoice_queue';

  -- What the tool body saw and how often it ran
  -- @dblinter ignore(g-9105): package-level test state keeps the g_ prefix like every other package variable
  g_runs     pls_integer := 0;
  -- @dblinter ignore(g-9105): same reason
  g_seen_doc varchar2(255 char);
  -- @dblinter ignore(g-9105): same reason
  g_seen_app varchar2(255 char);


  function run_tool(p_label in varchar2) return varchar2
  as
    l_ctx uc_ai.t_exec_context := uc_ai.get_exec_context;
  begin
    g_runs     := g_runs + 1;
    g_seen_doc := json_value(l_ctx.run_context, '$.document_id');
    g_seen_app := sys_context('APEX$SESSION', 'APP_ID');
    return '{"ran":"' || p_label || '"}';
  end run_tool;


  -- Everything of the suite is found by the session ids. The approval rows go with
  -- their executions (on delete cascade), the explicit delete is for the rows whose
  -- execution a test made by hand.
  procedure purge
  as
  begin
    delete from uc_ai_tool_approvals where session_id like gc_session_pre || '%';
    delete from uc_ai_agent_messages where session_id like gc_session_pre || '%';
    delete from uc_ai_agent_executions where session_id like gc_session_pre || '%';
    delete from uc_ai_agent_sessions where session_id like gc_session_pre || '%';
    commit;
  end purge;


  procedure delete_fixtures
  as
  begin
    purge;
    uc_ai_test_agent_utils.delete_agents_cascade(gc_agent_code);
    delete from uc_ai_prompt_profiles where code = gc_profile_code;
    delete from uc_ai_tools where code = gc_tool_code;
    commit;
    -- the run of a profile agent sets the globals of the model configuration
    uc_ai.reset_globals;
  end delete_fixtures;


  procedure setup
  as
    l_config json_object_t := json_object_t();
    l_id     number;
  begin
    delete_fixtures;

    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code          => gc_tool_code
    , p_description        => 'Tool approval API test tool'
    , p_function_call      => 'return test_uc_ai_tool_approval_api.run_tool(''x'');'
    , p_json_schema        => json_object_t('{"type": "object", "properties": {}, "required": []}')
    , p_active             => 1
    , p_created_by         => gc_test_user
    , p_tags               => apex_t_varchar2(gc_tool_tag)
    , p_approval_mode      => 'always'
    );

    l_config.put('g_apex_web_credential', gc_cred);
    l_config.put('openai', json_object_t('{"g_use_responses_api":false}'));
    l_config.put('g_enable_tools', true);
    l_config.put('g_tool_tags', json_array_t('["' || gc_tool_tag || '"]'));
    l_id := uc_ai_prompt_profiles_api.create_prompt_profile(
      p_code                   => gc_profile_code
    , p_description            => 'Tool approval API test profile'
    , p_system_prompt_template => 'You are a test assistant.'
    , p_user_prompt_template   => 'hello'
    , p_provider               => uc_ai.c_provider_openai
    , p_model                  => 'gpt-4o-mini'
    , p_model_config_json      => l_config.to_clob
    , p_status                 => uc_ai_prompt_profiles_api.c_status_active
    );
    l_id := uc_ai_agents_api.create_agent(
      p_code                => gc_agent_code
    , p_description         => 'Tool approval API test agent'
    , p_agent_type          => uc_ai_agents_api.c_type_profile
    , p_prompt_profile_code => gc_profile_code
    , p_status              => uc_ai_agents_api.c_status_active
    );
    commit; -- agents must be committed before execution (autonomous telemetry)
  end setup;


  procedure teardown
  as
  begin
    rollback;
    delete_fixtures;
  end teardown;


  procedure reset_state
  as
  begin
    g_runs     := 0;
    g_seen_doc := null;
    g_seen_app := null;
    uc_ai.reset_globals;
    uc_ai.clear_exec_context;
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    uc_ai_test_http_mock.reset;
  end reset_state;


  -- the jobs of the requests of this suite (only these: the schema is shared)
  procedure drop_jobs
  as
  begin
    <<job_loop>>
    for rec in (
      select 'UC_AI_RESUME_' || a.id as job_name
        from uc_ai_tool_approvals a
       where a.session_id like gc_session_pre || '%'
    ) loop
      begin
        sys.dbms_scheduler.drop_job(rec.job_name, force => true);
      exception
        when others then -- @dblinter ignore(G-5040): no such job is the normal case
          null;
      end;
    end loop job_loop;
  end drop_jobs;


  procedure cleanup_each
  as
  begin
    rollback;
    uc_ai.clear_exec_context;
    uc_ai_http.set_transport(null);
    uc_ai_test_http_mock.reset;
    drop_jobs;
    purge;
  end cleanup_each;


  -- An OpenAI chat completion answer: plain text, or one call of the tool
  function wire_text(p_text in varchar2) return clob
  as
  begin
    return '{"id":"chatcmpl-api","object":"chat.completion","model":"gpt-4o-mini","choices":[{"index":0,'
      || '"message":{"role":"assistant","content":"' || p_text || '"},"finish_reason":"stop"}],'
      || '"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}';
  end wire_text;

  function wire_tool_call return clob
  as
  begin
    return '{"id":"chatcmpl-api-tool","object":"chat.completion","model":"gpt-4o-mini","choices":[{"index":0,'
      || '"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_api","type":"function",'
      || '"function":{"name":"' || gc_tool_code || '","arguments":"{}"}}]},"finish_reason":"tool_calls"}],'
      || '"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}';
  end wire_tool_call;


  function row_status(p_id in number) return varchar2
  as
    l_status uc_ai_tool_approvals.status%type;
  begin
    select a.status into l_status from uc_ai_tool_approvals a where a.id = p_id;
    return l_status;
  end row_status;

  -- The status as another transaction sees it: only what is committed
  -- Turn 1: the model asks for the tool, the gate freezes the call, the model says
  -- that it waits. The requests of the turn are committed, as an application does.
  -- Returns the id of the request.
  function freeze_turn(
    p_session     in varchar2
  , p_approver    in varchar2 default gc_approver
  , p_run_context in varchar2 default null
  ) return number
  as
    l_context json_object_t;
    l_result  json_object_t;
    l_id      number;
  begin
    if p_run_context is not null then
      l_context := json_object_t.parse(p_run_context);
    end if;

    uc_ai_test_http_mock.enqueue(wire_tool_call);
    uc_ai_test_http_mock.enqueue(wire_text('It waits for your approval.'));
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code   => gc_agent_code
    , p_session_id   => p_session
    , p_run_context  => l_context
    , p_acting_user  => gc_user
    , p_approver     => p_approver
    );
    commit;

    ut.expect(g_runs, 'the tool did not run in turn 1').to_equal(0);
    ut.expect(l_result.has('pending_approvals'), 'the result lists the request').to_be_true();
    select max(a.id)
      into l_id
      from uc_ai_tool_approvals a
     where a.session_id = p_session
       and a.tool_code  = gc_tool_code;
    ut.expect(l_id, 'the call is frozen').to_be_not_null();
    ut.expect(row_status(l_id)).to_equal('pending');
    return l_id;
  end freeze_turn;


  function committed_status(p_id in number) return varchar2
  as
    -- @dblinter ignore(G-3330): the test needs the view of another transaction
    pragma autonomous_transaction;
    l_status uc_ai_tool_approvals.status%type;
  begin
    select a.status into l_status from uc_ai_tool_approvals a where a.id = p_id;
    rollback;
    return l_status;
  end committed_status;

  function resume_exec_of(p_id in number) return number
  as
    l_id uc_ai_tool_approvals.resume_execution_id%type;
  begin
    select a.resume_execution_id into l_id from uc_ai_tool_approvals a where a.id = p_id;
    return l_id;
  end resume_exec_of;

  function agent_id_of_fixture return number
  as
    l_id uc_ai_agents.id%type;
  begin
    select a.id into l_id from uc_ai_agents a where a.code = gc_agent_code;
    return l_id;
  end agent_id_of_fixture;


  procedure test_decide_requires_decided_by
  as
    l_code number := 0;
    l_res  varchar2(30 char);
  begin
    begin
      l_res := uc_ai_tool_approval_api.decide(1, gc_approver, null, true);
    exception
      when others then
        l_code := sqlcode;
    end;
    ut.expect(l_code, 'a null decided_by is a configuration error').to_equal(uc_ai_error.c_err_invalid_config);
  end test_decide_requires_decided_by;


  procedure test_decide_reserved_approver_raises
  as
    l_labels apex_t_varchar2 := apex_t_varchar2(
                                  uc_ai_tool_approval.c_approver_chat
                                , uc_ai_tool_approval.c_approver_a2a
                                , 'uc_ai_mine'
                                , 'Queue'
                                , 'a'
                                , '1queue'
                                , 'my-queue'
                                , rpad('q', 31, 'q')
                                );
    l_code   number;
    l_res    varchar2(30 char);
    l_json   json_object_t;
  begin
    <<label_loop>>
    for i in 1 .. l_labels.count loop
      l_code := 0;
      begin
        l_res := uc_ai_tool_approval_api.decide(1, l_labels(i), gc_user, true);
      exception
        when others then
          l_code := sqlcode;
      end;
      ut.expect(l_code, 'decide: ' || l_labels(i)).to_equal(uc_ai_error.c_err_invalid_config);

      l_code := 0;
      begin
        l_json := uc_ai_tool_approval_api.resume(1, l_labels(i));
        ut.expect(l_json is null, 'resume did not raise').to_be_false();
      exception
        when others then
          l_code := sqlcode;
      end;
      ut.expect(l_code, 'resume: ' || l_labels(i)).to_equal(uc_ai_error.c_err_invalid_config);
    end loop label_loop;

    -- no approver at all
    l_code := 0;
    begin
      l_res := uc_ai_tool_approval_api.decide(1, null, gc_user, true);
    exception
      when others then
        l_code := sqlcode;
    end;
    ut.expect(l_code, 'decide: null approver').to_equal(uc_ai_error.c_err_invalid_config);
  end test_decide_reserved_approver_raises;


  procedure test_decide_chat_row_not_found
  as
    l_id   number := freeze_turn(gc_session_pre || 'CHAT_ROW', uc_ai_tool_approval.c_approver_chat);
    l_res  json_object_t;
  begin
    -- the caller has a valid label, the row has another: it is not found, never shown
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, gc_user, true), 'decide').to_equal('not_found');
    ut.expect(row_status(l_id), 'the row is unchanged').to_equal('pending');

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed'), 'resume').to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('not_found');
  end test_decide_chat_row_not_found;


  procedure test_decide_other_channel_not_found
  as
    l_id number := freeze_turn(gc_session_pre || 'OTHER_CH');
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, 'other_queue', gc_user, true), 'other channel').to_equal('not_found');
    ut.expect(uc_ai_tool_approval_api.decide(l_id + 1000000, gc_approver, gc_user, true), 'unknown id').to_equal('not_found');
    ut.expect(row_status(l_id), 'still pending').to_equal('pending');
  end test_decide_other_channel_not_found;


  procedure test_decide_stores_decision
  as
    l_id         number := freeze_turn(gc_session_pre || 'DECIDE');
    l_decided_by uc_ai_tool_approvals.decided_by%type;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true), 'approve').to_be_null();
    ut.expect(committed_status(l_id), 'the decision is committed').to_equal('approved');
    select a.decided_by into l_decided_by from uc_ai_tool_approvals a where a.id = l_id;
    ut.expect(l_decided_by).to_equal('carol');
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'dave', false), 'second decision').to_equal('already_decided');
    ut.expect(row_status(l_id), 'the first decision wins').to_equal('approved');
  end test_decide_stores_decision;


  procedure test_resume_runs_call_once
  as
    l_session varchar2(255 char) := gc_session_pre || 'ONCE';
    l_id      number := freeze_turn(l_session);
    l_res     json_object_t;
    l_exec    number;
    l_req     clob;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true), 'approve').to_be_null();

    uc_ai_test_http_mock.enqueue(wire_text('The call ran.'));
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);

    ut.expect(l_res.get_boolean('resumed'), 'resumed').to_be_true();
    ut.expect(l_res.get_number('approvalId')).to_equal(l_id);
    ut.expect(l_res.get_string('approvalStatus')).to_equal('executed');
    l_exec := l_res.get_object('result').get_number('execution_id');
    ut.expect(l_exec, 'the turn has an execution').to_be_not_null();
    ut.expect(l_res.get_object('result').get_string('session_id'), 'the turn is in the session').to_equal(l_session);

    ut.expect(g_runs, 'the tool ran once').to_equal(1);
    ut.expect(committed_status(l_id), 'committed: other transactions see executed').to_equal('executed');
    ut.expect(resume_exec_of(l_id), 'the resume turn claimed it').to_equal(l_exec);

    -- requests: 1 and 2 are turn 1, 3 is the call of the resume turn
    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(3);
    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req like '%"ran":"x"%' or l_req like '%\"ran\":\"x\"%', 'the model gets the real result').to_be_true();
    ut.expect(l_req not like '%approval_pending%', 'and no placeholder').to_be_true();
    ut.expect(uc_ai_test_http_mock.pending_count, 'no response left').to_equal(0);
  end test_resume_runs_call_once;


  procedure test_resume_twice_already_resumed
  as
    l_id  number := freeze_turn(gc_session_pre || 'TWICE');
    l_res json_object_t;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();
    uc_ai_test_http_mock.enqueue(wire_text('Done.'));
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed'), 'first').to_be_true();

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed'), 'second').to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('already_resumed');
    ut.expect(g_runs, 'the call ran once').to_equal(1);
    ut.expect(uc_ai_test_http_mock.request_count, 'no second turn').to_equal(3);
  end test_resume_twice_already_resumed;


  procedure test_resume_pending_not_decided
  as
    l_id  number := freeze_turn(gc_session_pre || 'PENDING');
    l_res json_object_t;
  begin
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed')).to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('not_decided');
    ut.expect(uc_ai_test_http_mock.request_count, 'no turn ran').to_equal(2);
    ut.expect(row_status(l_id)).to_equal('pending');
  end test_resume_pending_not_decided;


  procedure test_resume_denied_patches_and_marks
  as
    l_id  number := freeze_turn(gc_session_pre || 'DENIED');
    l_res json_object_t;
    l_req clob;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', false)).to_be_null();
    uc_ai_test_http_mock.enqueue(wire_text('Understood.'));
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);

    ut.expect(l_res.get_boolean('resumed'), 'resumed').to_be_true();
    ut.expect(l_res.get_string('approvalStatus')).to_equal('denied');
    ut.expect(g_runs, 'a denied call never runs').to_equal(0);
    ut.expect(row_status(l_id)).to_equal('denied');
    ut.expect(resume_exec_of(l_id), 'the turn is marked').to_equal(l_res.get_object('result').get_number('execution_id'));

    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req not like '%approval_pending%', 'the placeholder is replaced').to_be_true();
    ut.expect(l_req like '%I declined call #' || l_id || '%', 'the model reads the denial').to_be_true();

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_string('reason'), 'a denied request is resumed once').to_equal('already_resumed');
  end test_resume_denied_patches_and_marks;


  procedure test_resume_turn_running
  as
    l_session varchar2(255 char) := gc_session_pre || 'RUNNING';
    l_id      number := freeze_turn(l_session);
    l_res     json_object_t;
    l_agent   number;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    -- a turn of another database session: its execution is committed and running
    l_agent := agent_id_of_fixture;
    insert into uc_ai_agent_executions (agent_id, session_id, status, started_at)
    values (l_agent, l_session, 'running', systimestamp);
    commit;

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed')).to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('turn_running');
    ut.expect(g_runs, 'nothing ran').to_equal(0);
    ut.expect(row_status(l_id), 'the decision stays').to_equal('approved');
    ut.expect(uc_ai_test_http_mock.request_count, 'no turn ran').to_equal(2);
  end test_resume_turn_running;


  procedure test_resume_uses_frozen_run_context
  as
    l_session varchar2(255 char) := gc_session_pre || 'CTX';
    l_id      number := freeze_turn(l_session, p_run_context => '{"document_id":"7"}');
    l_res     json_object_t;
  begin
    -- the binding of the session could give the key too: remove it, so that only the
    -- execution that froze the call has it
    update uc_ai_agent_sessions set run_context = null where session_id = l_session;
    commit;

    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();
    uc_ai_test_http_mock.enqueue(wire_text('Done.'));
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);

    ut.expect(l_res.get_string('approvalStatus')).to_equal('executed');
    ut.expect(g_runs).to_equal(1);
    ut.expect(g_seen_doc, 'the tool sees the context of the request').to_equal('7');
  end test_resume_uses_frozen_run_context;


  procedure test_resume_failed_run_closes_request
  as
    l_session varchar2(255 char) := gc_session_pre || 'FAILED';
    l_id      number := freeze_turn(l_session);
    l_res     json_object_t;
    l_raised  boolean := false;
    l_exec    number;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    -- the provider fails after the call was claimed and ran
    uc_ai_test_http_mock.enqueue('{"error":{"message":"server error"}}', 500);
    begin
      l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    exception
      when others then
        l_raised := true;
    end;

    ut.expect(l_raised, 'the error of the run is raised again').to_be_true();
    ut.expect(row_status(l_id), 'the request is closed').to_equal('failed');
    l_exec := resume_exec_of(l_id);
    ut.expect(l_exec, 'with the execution of the failed turn').to_be_not_null();

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_string('reason'), 'it is not resumed again').to_equal('already_resumed');
  end test_resume_failed_run_closes_request;


  procedure test_resume_note_in_follow_up
  as
    l_id  number := freeze_turn(gc_session_pre || 'NOTE');
    l_res json_object_t;
    l_req clob;
    l_note varchar2(100 char) := 'Reason: the amount is too high';
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', false)).to_be_null();
    uc_ai_test_http_mock.enqueue(wire_text('Noted.'));
    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver, p_note => l_note);

    ut.expect(l_res.get_boolean('resumed')).to_be_true();
    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req like '%I declined call #' || l_id || '%', 'the fixed text').to_be_true();
    ut.expect(l_req like '%' || l_note || '%', 'and the note').to_be_true();
  end test_resume_note_in_follow_up;


  procedure test_decide_and_resume_denied
  as
    l_id  number := freeze_turn(gc_session_pre || 'DAR');
    l_res json_object_t;
  begin
    uc_ai_test_http_mock.enqueue(wire_text('Understood.'));
    l_res := uc_ai_tool_approval_api.decide_and_resume(l_id, gc_approver, 'carol', false);
    ut.expect(l_res.get_boolean('resumed'), 'resumed').to_be_true();
    ut.expect(l_res.get_string('decision')).to_equal('denied');
    ut.expect(l_res.get_string('approvalStatus')).to_equal('denied');
    ut.expect(g_runs).to_equal(0);

    -- a decision that is not stored: no turn
    l_res := uc_ai_tool_approval_api.decide_and_resume(l_id, gc_approver, 'carol', true);
    ut.expect(l_res.get_boolean('resumed'), 'second').to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('already_decided');
    ut.expect(l_res.get_string('decision')).to_equal('approved');

    l_res := uc_ai_tool_approval_api.decide_and_resume(l_id + 1000000, gc_approver, 'carol', true);
    ut.expect(l_res.get_string('reason'), 'unknown id').to_equal('not_found');
  end test_decide_and_resume_denied;


  function job_exists(p_id in number) return boolean
  as
    l_name user_scheduler_jobs.job_name%type;
  begin
    select j.job_name
      into l_name
      from user_scheduler_jobs j
     where j.job_name = 'UC_AI_RESUME_' || p_id;
    return true;
  exception
    when no_data_found then
      return false;
  end job_exists;

  -- The value of an argument of the job, as the scheduler holds it
  function job_arg(p_id in number, p_position in number) return varchar2
  as
    l_value user_scheduler_job_args.value%type;
  begin
    select j.value
      into l_value
      from user_scheduler_job_args j
     where j.job_name          = 'UC_AI_RESUME_' || p_id
       and j.argument_position = p_position;
    return l_value;
  exception
    when no_data_found then
      return null;
  end job_arg;


  procedure test_submit_checks_before_job
  as
    l_session varchar2(255 char) := gc_session_pre || 'SUBMIT';
    l_id      number := freeze_turn(l_session);
    l_unknown number := l_id + 1000000;
    l_code    number := 0;
    l_res     varchar2(30 char);
    l_agent   number;
  begin
    -- each check answers with its reason and creates no job (p_start_job is true)
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_unknown, gc_approver), 'unknown').to_equal('not_found');
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, 'other_queue'), 'other channel').to_equal('not_found');
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver), 'pending').to_equal('not_decided');
    ut.expect(job_exists(l_unknown) or job_exists(l_id), 'no job so far').to_be_false();

    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    l_agent := agent_id_of_fixture;
    insert into uc_ai_agent_executions (agent_id, session_id, status, started_at)
    values (l_agent, l_session, 'running', systimestamp);
    commit;
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver), 'turn running').to_equal('turn_running');
    ut.expect(job_exists(l_id), 'no job for a running turn').to_be_false();

    update uc_ai_agent_executions set status = 'completed', completed_at = systimestamp where session_id = l_session and status = 'running';
    commit;

    -- the checks pass: p_start_job false creates the job and does not enable it
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, p_start_job => false), 'all checks pass').to_be_null();
    ut.expect(job_exists(l_id), 'the job exists').to_be_true();
    ut.expect(job_arg(l_id, 1), 'argument 1').to_equal(to_char(l_id));
    ut.expect(job_arg(l_id, 2), 'argument 2').to_equal(gc_approver);

    -- a second job of the same name is a resume that is queued
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, p_start_job => false), 'queued').to_equal('turn_running');
    sys.dbms_scheduler.drop_job('UC_AI_RESUME_' || l_id, force => true);

    -- a note that does not fit in an argument of the job: characters, then bytes
    begin
      l_res := uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, rpad('x', 4001, 'x'), p_start_job => false);
    exception
      when others then
        l_code := sqlcode;
    end;
    ut.expect(l_code, 'a note of 4001 characters').to_equal(uc_ai_error.c_err_invalid_config);

    l_code := 0;
    begin
      l_res := uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, rpad(unistr('\20AC'), 1500, unistr('\20AC')), p_start_job => false);
    exception
      when others then
        l_code := sqlcode;
    end;
    ut.expect(l_code, 'a note of 4500 bytes').to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(job_exists(l_id), 'no job for a note that is too long').to_be_false();

    -- 4000 bytes is the limit
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, rpad('x', 4000, 'x'), p_start_job => false), 'a note of 4000 bytes').to_be_null();
    ut.expect(row_status(l_id), 'submit does not touch the request').to_equal('approved');
  end test_submit_checks_before_job;


  procedure test_submit_validates_ttl
  as
    l_id   number := freeze_turn(gc_session_pre || 'TTL');
    l_code number;
    l_res  varchar2(30 char);
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    <<ttl_loop>>
    for l_ttl in (select column_value as v from table(sys.odcinumberlist(0, -1, uc_ai_tool_approval.c_max_ttl_minutes + 1))) loop
      l_code := 0;
      begin
        l_res := uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, null, l_ttl.v, p_start_job => false);
      exception
        when others then
          l_code := sqlcode;
      end;
      ut.expect(l_code, 'ttl ' || l_ttl.v).to_equal(uc_ai_error.c_err_invalid_config);
    end loop ttl_loop;
    ut.expect(job_exists(l_id), 'no job for a wrong time').to_be_false();

    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, null, uc_ai_tool_approval.c_max_ttl_minutes, p_start_job => false), 'the maximum').to_be_null();
    ut.expect(job_arg(l_id, 4), 'argument 4').to_equal(to_char(uc_ai_tool_approval.c_max_ttl_minutes));
  end test_submit_validates_ttl;


  -- The job is made by submit_resume and run with the arguments it holds. run_job in this
  -- session does what the scheduler does, with the mock transport: what is made is what runs.
  procedure test_submit_note_is_job_argument
  as
    l_notes apex_t_varchar2 := apex_t_varchar2(
              'Too expensive'
            , ''''
            , ''''''
            , 'line one' || chr(10) || 'line two'
            , 'ends with a backslash \'
            , 'q''[x]'''
            , '''quoted''; end; --'
            );
    l_session varchar2(255 char);
    l_id      number;
    l_obj     json_object_t;
    l_enc     varchar2(4000 char);
    l_req     clob;
  begin
    <<note_loop>>
    for i in 1 .. l_notes.count loop
      l_session := gc_session_pre || 'NOTE_ARG_' || i;
      l_id := freeze_turn(l_session);
      ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', false)).to_be_null();

      ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, l_notes(i), 30, p_start_job => false), 'submit ' || i).to_be_null();
      ut.expect(job_arg(l_id, 3), 'the note is the argument ' || i).to_equal(l_notes(i));
      ut.expect(job_arg(l_id, 4), 'the time').to_equal('30');

      uc_ai_test_http_mock.enqueue(wire_text('Noted.'));
      sys.dbms_scheduler.run_job('UC_AI_RESUME_' || l_id, use_current_session => true);

      ut.expect(row_status(l_id), 'resumed ' || i).to_equal('denied');
      ut.expect(resume_exec_of(l_id), 'the turn ran ' || i).to_be_not_null();

      -- the note is the last text of the follow-up message
      l_obj := json_object_t();
      l_obj.put('n', l_notes(i));
      l_enc := l_obj.to_string;
      l_enc := substr(l_enc, 7, length(l_enc) - 8);
      l_req := uc_ai_test_http_mock.request(uc_ai_test_http_mock.request_count).body;
      ut.expect(sys.dbms_lob.instr(l_req, 'ask.\n' || l_enc || '"') > 0, 'the model gets the note ' || i).to_be_true();

      uc_ai_test_http_mock.reset;
      begin
        sys.dbms_scheduler.drop_job('UC_AI_RESUME_' || l_id, force => true);
      exception
        when others then -- @dblinter ignore(G-5040): the job dropped itself after its run
          null;
      end;
    end loop note_loop;
  end test_submit_note_is_job_argument;


  procedure test_run_resume_job_never_raises
  as
    l_raised boolean := false;
  begin
    begin
      uc_ai_tool_approval_api.run_resume_job(987654321, gc_approver);
      uc_ai_tool_approval_api.run_resume_job(987654321, uc_ai_tool_approval.c_approver_chat);
      uc_ai_tool_approval_api.run_resume_job(null, null);
      uc_ai_tool_approval_api.run_resume_job(987654321, gc_approver, rpad('x', 4000, 'x'), -5);
    exception
      when others then
        l_raised := true;
    end;
    ut.expect(l_raised, 'the job body raised').to_be_false();
    ut.expect(uc_ai_test_http_mock.request_count, 'no turn ran').to_equal(0);
  end test_run_resume_job_never_raises;


  procedure test_job_resumes_decided_row
  as
    l_id  number := freeze_turn(gc_session_pre || 'JOB');
    l_req clob;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();
    uc_ai_test_http_mock.enqueue(wire_text('Done.'));

    -- the job action calls the body with literals: the note is text of the follow-up
    uc_ai_tool_approval_api.run_resume_job(l_id, gc_approver, 'Please go on.', 120);

    ut.expect(row_status(l_id)).to_equal('executed');
    ut.expect(g_runs, 'the call ran once').to_equal(1);
    l_req := uc_ai_test_http_mock.request(3).body;
    ut.expect(l_req like '%Please go on.%', 'the note').to_be_true();

    -- the second run of the job does nothing
    uc_ai_tool_approval_api.run_resume_job(l_id, gc_approver);
    ut.expect(g_runs, 'still once').to_equal(1);
    ut.expect(uc_ai_test_http_mock.request_count).to_equal(3);
  end test_job_resumes_decided_row;

  procedure test_resume_inside_run_refused
  as
    l_id   number := freeze_turn(gc_session_pre || 'INSIDE');
    l_ctx  uc_ai.t_exec_context;
    l_res  json_object_t;
  begin
    l_ctx.exec_id := 1;
    uc_ai.set_exec_context(l_ctx);

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed'), 'resume').to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('inside_run');

    -- refused before the decision is stored
    l_res := uc_ai_tool_approval_api.decide_and_resume(l_id, gc_approver, 'carol', true);
    ut.expect(l_res.get_boolean('resumed'), 'decide_and_resume').to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('inside_run');
    ut.expect(l_res.get_string('decision')).to_equal('approved');
    ut.expect(row_status(l_id), 'no decision stored').to_equal('pending');

    -- decide has no such rule, and a job is top-level
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true), 'decide').to_be_null();
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, p_start_job => false), 'submit').to_be_null();
    ut.expect(g_runs, 'nothing ran').to_equal(0);
    ut.expect(uc_ai_test_http_mock.request_count, 'no turn').to_equal(2);
  end test_resume_inside_run_refused;


  procedure test_turn_reports_reused_request
  as
    l_session varchar2(255 char) := gc_session_pre || 'REUSE';
    l_id      number := freeze_turn(l_session);
    l_result  json_object_t;
    l_list    json_array_t;
    l_new     number;
  begin
    -- turn 2: the model asks for the same call again, the request that waits is reused
    uc_ai_test_http_mock.enqueue(wire_tool_call);
    uc_ai_test_http_mock.enqueue(wire_text('It still waits.'));
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code        => gc_agent_code
    , p_follow_up_message => 'Again please'
    , p_session_id        => l_session
    , p_acting_user       => gc_user
    , p_approver          => gc_approver
    );
    commit;
    ut.expect(l_result.has('pending_approvals'), 'the turn reports it').to_be_true();
    l_list := l_result.get_array('pending_approvals');
    ut.expect(l_list.get_size, 'one request').to_equal(1);
    ut.expect(treat(l_list.get(0) as json_object_t).get_number('approvalId')).to_equal(l_id);

    -- turn 3 of the chat: another approver does not reuse the request of this one
    uc_ai_test_http_mock.enqueue(wire_tool_call);
    uc_ai_test_http_mock.enqueue(wire_text('It waits.'));
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code        => gc_agent_code
    , p_follow_up_message => 'And in the chat'
    , p_session_id        => l_session
    , p_acting_user       => gc_user
    , p_approver          => uc_ai_tool_approval.c_approver_chat
    );
    commit;
    l_list := l_result.get_array('pending_approvals');
    ut.expect(l_list.get_size, 'only its own').to_equal(1);
    l_new := treat(l_list.get(0) as json_object_t).get_number('approvalId');
    ut.expect(l_new, 'a new request').not_to_equal(l_id);
    ut.expect(row_status(l_id), 'the first one waits').to_equal('pending');
  end test_turn_reports_reused_request;


  procedure test_resume_after_other_turn_settled
  as
    l_session varchar2(255 char) := gc_session_pre || 'SETTLED';
    l_id      number := freeze_turn(l_session);
    l_result  json_object_t;
    l_res     json_object_t;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', false)).to_be_null();

    -- an ordinary turn of the session reads the history and patches the denial
    uc_ai_test_http_mock.enqueue(wire_text('Fine.'));
    l_result := uc_ai_agents_api.execute_agent(
      p_agent_code        => gc_agent_code
    , p_follow_up_message => 'Anything new?'
    , p_session_id        => l_session
    , p_acting_user       => gc_user
    , p_approver          => gc_approver
    );
    commit;
    ut.expect(resume_exec_of(l_id), 'that turn marked the request').to_equal(l_result.get_number('execution_id'));

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed')).to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('already_resumed');
    ut.expect(uc_ai_test_http_mock.request_count, 'no paid turn').to_equal(3);
  end test_resume_after_other_turn_settled;


  procedure test_resume_approved_past_deadline
  as
    l_id  number := freeze_turn(gc_session_pre || 'LATE');
    l_res json_object_t;
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();
    update uc_ai_tool_approvals
       -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
       set expires_at = cast(systimestamp as timestamp) - numtodsinterval(1, 'minute')
     where id = l_id;
    commit;

    l_res := uc_ai_tool_approval_api.resume(l_id, gc_approver);
    ut.expect(l_res.get_boolean('resumed')).to_be_false();
    ut.expect(l_res.get_string('reason')).to_equal('expired');
    ut.expect(uc_ai_tool_approval_api.submit_resume(l_id, gc_approver, p_start_job => false), 'submit').to_equal('expired');
    ut.expect(uc_ai_test_http_mock.request_count, 'no paid turn').to_equal(2);
    ut.expect(g_runs, 'the call did not run').to_equal(0);
    ut.expect(job_exists(l_id), 'no job').to_be_false();
  end test_resume_approved_past_deadline;


  -- resume in an autonomous transaction: another transaction than the one of the test
  function resume_apart(p_id in number) return varchar2
  as
    -- @dblinter ignore(G-3330): the test needs a second transaction that runs a resume
    pragma autonomous_transaction;
    l_res json_object_t;
  begin
    l_res := uc_ai_tool_approval_api.resume(p_id, gc_approver);
    rollback;
    return case when l_res.get_boolean('resumed') then 'resumed' else l_res.get_string('reason') end;
  end resume_apart;


  procedure test_resume_concurrent_turn_running
  as
    l_session varchar2(255 char) := gc_session_pre || 'LOCKED';
    l_id      number := freeze_turn(l_session);
    l_lock    number;
    l_answer  varchar2(30 char);
  begin
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    -- a resume of this session is on its way: it holds the newest execution
    select e.id
      into l_lock
      from uc_ai_agent_executions e
     where e.id = (
             select max(x.id) from uc_ai_agent_executions x
              where x.session_id = l_session and x.parent_execution_id is null
           )
       for update;

    l_answer := resume_apart(l_id);
    ut.expect(l_answer, 'the second resume gives up').to_equal('turn_running');
    ut.expect(g_runs, 'nothing ran').to_equal(0);
    ut.expect(row_status(l_id), 'the decision stays').to_equal('approved');
    ut.expect(uc_ai_test_http_mock.request_count, 'no turn').to_equal(2);

    -- the other resume is over: this one runs
    rollback;
    uc_ai_test_http_mock.enqueue(wire_text('Done.'));
    ut.expect(uc_ai_tool_approval_api.resume(l_id, gc_approver).get_string('approvalStatus'), 'now it runs').to_equal('executed');
  end test_resume_concurrent_turn_running;


  procedure test_job_attaches_apex_session
  as
    l_app    number;
    l_id     number := freeze_turn(gc_session_pre || 'APEX');
    l_exec   number;
  begin
    select min(a.application_id)
      into l_app
      from apex_applications a
     where a.workspace_display_name != 'INTERNAL';
    if l_app is null then
      return; -- no application in this database: nothing to attach to
    end if;

    select a.execution_id into l_exec from uc_ai_tool_approvals a where a.id = l_id;
    update uc_ai_agent_executions set apex_app_id = l_app where id = l_exec;
    commit;
    ut.expect(uc_ai_tool_approval_api.decide(l_id, gc_approver, 'carol', true)).to_be_null();

    -- a job starts without an APEX session: the first turn of this test made one
    if apex_application.g_instance is not null then
      apex_session.delete_session(p_session_id => apex_application.g_instance);
    end if;
    ut.expect(apex_application.g_instance, 'no session before the job').to_be_null();

    uc_ai_test_http_mock.enqueue(wire_text('Done.'));
    uc_ai_tool_approval_api.run_resume_job(l_id, gc_approver);

    ut.expect(row_status(l_id), 'resumed').to_equal('executed');
    ut.expect(g_seen_app, 'the tool saw the application of the run').to_equal(to_char(l_app));

    -- leave this database session as it was
    apex_session.delete_session(p_session_id => to_number(sys_context('APEX$SESSION', 'APP_SESSION')));
  end test_job_attaches_apex_session;

end test_uc_ai_tool_approval_api;
/
