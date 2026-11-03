create or replace package body uc_ai_tool_approval_api as

  gc_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- A scheduler job action holds at most 4000 bytes
  gc_max_action_bytes constant pls_integer := 4000;

  -- ORA-27477: the scheduler job exists already
  e_job_exists exception;
  pragma exception_init(e_job_exists, -27477);

  gc_lower_chars constant varchar2(30 char) := 'abcdefghijklmnopqrstuvwxyz';
  gc_digits      constant varchar2(30 char) := '0123456789_';

  -- What resume needs to know about a request. reason is null when it can be resumed.
  type t_state is record (
    reason              varchar2(20 char)
  , id                  uc_ai_tool_approvals.id%type
  , session_id          uc_ai_tool_approvals.session_id%type
  , status              uc_ai_tool_approvals.status%type
  , tool_code           uc_ai_tool_approvals.tool_code%type
  , acting_user         uc_ai_tool_approvals.acting_user%type
  , approver            uc_ai_tool_approvals.approver%type
  , agent_id            uc_ai_agent_executions.agent_id%type
  , run_context         uc_ai_agent_executions.run_context%type
  );


  -- A label of a channel: 2 to 30 lower case letters, digits or underscores, a letter
  -- first. The prefix uc_ai_ is reserved for the components of UC AI. translate, not a
  -- regular expression: "$" also matches before a final line break.
  procedure assert_approver(
    p_approver in varchar2
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'assert_approver';
  begin
    if p_approver is null
       or length(p_approver) not between 2 and 30
       or translate(substr(p_approver, 1, 1), '!' || gc_lower_chars, '!') is not null
       or translate(p_approver, '!' || gc_lower_chars || gc_digits, '!') is not null
       or p_approver like 'uc\_ai\_%' escape '\'
    then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'approver'
      , p1           => 'must start with a lower case letter and have 2 to 30 lower case letters, digits or underscores; the prefix uc_ai_ is reserved for the UC AI components'
      );
    end if;
  end assert_approver;


  function not_resumed(
    p_reason in varchar2
  ) return json_object_t
  as
    l_out json_object_t := json_object_t();
  begin
    l_out.put('resumed', false);
    l_out.put('reason', p_reason);
    return l_out;
  end not_resumed;


  -- Reads the request and decides whether it can be resumed now
  function load_state(
    p_approval_id in number
  , p_approver    in varchar2
  ) return t_state
  as
    l_state       t_state;
    l_decided_at  uc_ai_tool_approvals.decided_at%type;
    l_resumed_by  uc_ai_tool_approvals.resume_execution_id%type;
    l_exec_id     uc_ai_tool_approvals.execution_id%type;
    l_running     number;
  begin
    begin
      select a.id, a.session_id, a.status, a.tool_code, a.acting_user, a.approver
           , a.decided_at, a.resume_execution_id, a.execution_id
        into l_state.id, l_state.session_id, l_state.status, l_state.tool_code, l_state.acting_user, l_state.approver
           , l_decided_at, l_resumed_by, l_exec_id
        from uc_ai_tool_approvals a
       where a.id       = p_approval_id
         and a.approver = p_approver;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row of this channel is the answer
        l_state.reason := 'not_found';
        return l_state;
    end;

    -- a request that expired before anybody decided has no decided_at
    if l_state.status = 'pending' or (l_state.status = 'expired' and l_decided_at is null) then
      l_state.reason := 'not_decided';
      return l_state;
    end if;

    -- a turn covered it, or it is closed (executed, failed): nothing is left to resume
    if l_resumed_by is not null or l_state.status not in ('approved', 'denied', 'expired') then
      l_state.reason := 'already_resumed';
      return l_state;
    end if;

    -- one turn at a time in a session. Executions are created autonomously, so a run
    -- of another database session is visible here.
    select count(*)
      into l_running
      from uc_ai_agent_executions e
     where e.session_id          = l_state.session_id
       and e.parent_execution_id is null
       and e.status              = uc_ai_agents_api.c_exec_running
       and rownum                = 1;
    if l_running > 0 then
      l_state.reason := 'turn_running';
      return l_state;
    end if;

    -- the agent (the exact version) and the run context of the run that froze the call
    select e.agent_id, e.run_context
      into l_state.agent_id, l_state.run_context
      from uc_ai_agent_executions e
     where e.id = l_exec_id;

    return l_state;
  end load_state;


  function decide(
    p_approval_id in number
  , p_approver    in varchar2
  , p_decided_by  in varchar2
  , p_approve     in boolean
  ) return varchar2
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'decide';
  begin
    assert_approver(p_approver);
    if p_decided_by is null then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'decided_by'
      , p1           => 'must not be null'
      );
    end if;

    return uc_ai_tool_approval.decide_for_approver(
      p_approval_id => p_approval_id
    , p_approver    => p_approver
    , p_decided_by  => p_decided_by
    , p_approve     => p_approve
    );
  end decide;


  function resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t
  as
    l_state      t_state;
    l_before     number;
    l_text       clob;
    l_context    json_object_t;
    l_result     json_object_t;
    l_exec_id    number;
    l_exec_after number;
    l_status     uc_ai_tool_approvals.status%type;
    l_out        json_object_t := json_object_t();
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'resume';
  begin
    assert_approver(p_approver);

    l_state := load_state(p_approval_id, p_approver);
    if l_state.reason is not null then
      return not_resumed(l_state.reason);
    end if;

    -- the turn is the first top-level execution of the session after this one
    select nvl(max(e.id), 0)
      into l_before
      from uc_ai_agent_executions e
     where e.session_id          = l_state.session_id
       and e.parent_execution_id is null;

    l_text := uc_ai_tool_approval.resume_message(l_state.status = 'approved', l_state.id, l_state.tool_code);
    if p_note is not null then
      l_text := l_text || chr(10) || p_note;
    end if;

    if l_state.run_context is not null then
      l_context := json_object_t.parse(l_state.run_context);
    end if;

    begin
      savepoint uc_ai_tool_approval_resume;

      -- apply_decisions (called by every provider dispatch) finds the placeholder
      -- in the history, claims the row and runs the frozen call once
      l_result := uc_ai_agents_api.execute_agent(
        p_agent_id             => l_state.agent_id
      , p_follow_up_message    => l_text
      , p_session_id           => l_state.session_id
      , p_run_context          => l_context
      , p_acting_user          => l_state.acting_user
      , p_approver             => l_state.approver
      , p_approval_ttl_minutes => p_approval_ttl_minutes
      );
      commit;

      l_exec_id := l_result.get_number('execution_id');
    exception
      when others then -- @dblinter ignore(G-5040): the request is closed, then the error is raised again
        uc_ai_logger.log_error(
          'Resume of approval ' || p_approval_id || ' failed'
        , l_scope
        , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );

        -- undo the writes of the failed run. The savepoint is gone when something in
        -- the run committed: then nothing is left to undo here.
        begin
          rollback to savepoint uc_ai_tool_approval_resume;
        exception
          when others then -- @dblinter ignore(G-5040): ORA-01086 (savepoint gone) only means the run committed itself
            uc_ai_logger.log_warn(
              'Resume of approval ' || p_approval_id || ': no savepoint to roll back to (' || sqlerrm || ')'
            , l_scope
            , sys.dbms_utility.format_error_backtrace
            );
        end;

        -- the run did not return its id: it is the newest turn of the session
        select max(e.id)
          into l_exec_after
          from uc_ai_agent_executions e
         where e.session_id          = l_state.session_id
           and e.parent_execution_id is null
           and e.id                  > l_before;

        -- without an execution nothing is closed: the run never looked at the request
        uc_ai_tool_approval.close_unresumed(p_approval_id, l_exec_after);
        raise;
    end;

    -- after the commit: close_unresumed skips a row that this transaction holds locked
    uc_ai_tool_approval.close_unresumed(p_approval_id, l_exec_id);
    uc_ai_tool_approval.mark_resumed(p_approval_id, l_exec_id);

    select a.status
      into l_status
      from uc_ai_tool_approvals a
     where a.id = p_approval_id;

    l_out.put('resumed', true);
    l_out.put('approvalId', p_approval_id);
    l_out.put('approvalStatus', l_status);
    l_out.put('result', l_result);
    return l_out;
  end resume;


  function decide_and_resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_decided_by           in varchar2
  , p_approve              in boolean
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t
  as
    l_reason   varchar2(20 char);
    l_decision varchar2(10 char);
    l_out      json_object_t;
  begin
    l_decision := case when coalesce(p_approve, false) then 'approved' else 'denied' end;
    l_reason   := decide(p_approval_id, p_approver, p_decided_by, p_approve);

    if l_reason is not null then
      l_out := not_resumed(l_reason);
    else
      l_out := resume(p_approval_id, p_approver, p_note, p_approval_ttl_minutes);
    end if;

    l_out.put('decision', l_decision);
    return l_out;
  end decide_and_resume;


  -- The scheduler commits in the transaction that calls it: this transaction is its own
  procedure create_job(
    p_job_name   in varchar2
  , p_job_action in varchar2
  )
  as
    -- @dblinter ignore(G-3330): create_job commits, and the transaction of the caller must stay as it is
    pragma autonomous_transaction;
  begin
    sys.dbms_scheduler.create_job(
      job_name   => p_job_name
    , job_type   => 'PLSQL_BLOCK'
    , job_action => p_job_action
    , start_date => systimestamp
    , enabled    => true
    , auto_drop  => true
    );
    commit; -- @dblinter ignore(G-6040): ends the autonomous transaction, the job is created
  end create_job;


  function submit_resume(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in clob default null
  , p_approval_ttl_minutes in pls_integer default null
  , p_start_job            in boolean default true
  ) return varchar2
  as
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'submit_resume';
    l_state      t_state;
    l_job_name   varchar2(128 char);
    l_note       varchar2(4000 char);
    l_job_action varchar2(32767 char);
  begin
    assert_approver(p_approver);
    l_job_name := 'UC_AI_RESUME_' || to_char(p_approval_id, 'TM9');

    -- the note is part of the text of the job: its limit is the limit of the text
    if p_note is not null and sys.dbms_lob.getlength(p_note) > gc_max_action_bytes then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'note'
      , p1           => 'is too long for a background resume'
      );
    end if;
    l_note := to_char(p_note);

    l_state := load_state(p_approval_id, p_approver);
    if l_state.reason is not null then
      return l_state.reason;
    end if;

    -- single quotes are doubled, so the note can never leave the string literal
    l_job_action := 'begin uc_ai_tool_approval_api.run_resume_job('
      || 'p_approval_id => ' || to_char(p_approval_id, 'TM9')
      || ', p_approver => ' || sys.dbms_assert.enquote_literal(p_approver)
      || case when l_note is not null
           then ', p_note => ' || sys.dbms_assert.enquote_literal(replace(l_note, '''', ''''''))
         end
      || case when p_approval_ttl_minutes is not null
           then ', p_approval_ttl_minutes => ' || to_char(p_approval_ttl_minutes, 'TM9')
         end
      || '); end;';

    if lengthb(l_job_action) > gc_max_action_bytes then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'note'
      , p1           => 'is too long for a background resume'
      );
    end if;

    -- p_start_job is false only for the tests: they run the job body by hand
    if p_start_job then
      begin
        create_job(l_job_name, l_job_action);
      exception
        when e_job_exists then -- a job of this name that still exists is a resume that is queued
          return 'turn_running';
      end;
    end if;

    return null;
  end submit_resume;


  procedure run_resume_job(
    p_approval_id          in number
  , p_approver             in varchar2
  , p_note                 in varchar2 default null
  , p_approval_ttl_minutes in number   default null
  )
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'run_resume_job';
    l_result json_object_t;
  begin
    l_result := resume(
      p_approval_id          => p_approval_id
    , p_approver             => p_approver
    , p_note                 => p_note
    , p_approval_ttl_minutes => p_approval_ttl_minutes
    );

    if not l_result.get_boolean('resumed') then
      uc_ai_logger.log_warn(
        'Resume job of approval ' || p_approval_id || ' did nothing: ' || l_result.get_string('reason')
      , l_scope
      );
    end if;
  exception
    when others then -- @dblinter ignore(G-5040): a job has nobody to raise to, the error is logged
      uc_ai_logger.log_error(
        'Resume job of approval ' || p_approval_id || ' failed'
      , l_scope
      , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end run_resume_job;

end uc_ai_tool_approval_api;
/
