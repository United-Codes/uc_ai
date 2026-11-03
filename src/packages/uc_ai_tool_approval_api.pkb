create or replace package body uc_ai_tool_approval_api as

  gc_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- An argument of a scheduler job holds at most 4000 bytes
  gc_max_note_bytes constant pls_integer := 4000;

  -- ORA-27477: the scheduler job exists already
  e_job_exists exception;
  pragma exception_init(e_job_exists, -27477);

  -- ORA-00054: the row is locked
  e_resource_busy exception;
  pragma exception_init(e_resource_busy, -54);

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
    l_expires_at  uc_ai_tool_approvals.expires_at%type;
    l_running     number;
  begin
    begin
      select a.id, a.session_id, a.status, a.tool_code, a.acting_user, a.approver
           , a.decided_at, a.resume_execution_id, a.execution_id, a.expires_at
        into l_state.id, l_state.session_id, l_state.status, l_state.tool_code, l_state.acting_user, l_state.approver
           , l_decided_at, l_resumed_by, l_exec_id, l_expires_at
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

    -- an approval that nobody ran in time (the stored status lags: it is "approved" until
    -- a run reads it), or one that a run expired and that no turn covered. The call does
    -- not run any more, so no turn is paid for. A later turn of the session patches the
    -- placeholder: the stale row is not changed here.
    if l_state.status = 'expired'
       or (l_state.status = 'approved'
           and l_expires_at <= cast(systimestamp as timestamp)) -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
    then
      l_state.reason := 'expired';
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
    l_lock_id    number;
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

    -- A nested run has no approver, ignores the acting user of the request, would give
    -- the run context of another session to the call and commits the turn of the caller
    if uc_ai.get_exec_context().exec_id is not null then
      return not_resumed('inside_run');
    end if;

    l_state := load_state(p_approval_id, p_approver);
    if l_state.reason is not null then
      return not_resumed(l_state.reason);
    end if;

    l_text := uc_ai_tool_approval.resume_message(l_state.status = 'approved', l_state.id, l_state.tool_code);
    if p_note is not null then
      l_text := l_text || chr(10) || p_note;
    end if;

    if l_state.run_context is not null then
      l_context := json_object_t.parse(l_state.run_context);
    end if;

    begin
      savepoint uc_ai_tool_approval_resume;

      -- Two resumes in a session at the same moment would both pass the check above.
      -- The newest execution of the session is the lock they share: the second one
      -- finds it locked and gives up. The lock is released by the commit below or by
      -- the rollback to the savepoint.
      begin
        select e.id
          into l_lock_id
          from uc_ai_agent_executions e
         where e.id = (
                 select max(x.id)
                   from uc_ai_agent_executions x
                  where x.session_id          = l_state.session_id
                    and x.parent_execution_id is null
               )
           for update nowait;
      exception
        when e_resource_busy then -- @dblinter ignore(G-5040): another resume of the session is on its way
          rollback to savepoint uc_ai_tool_approval_resume;
          return not_resumed('turn_running');
      end;

      -- the checks again: the other resume may have finished since the first look
      l_state := load_state(p_approval_id, p_approver);
      if l_state.reason is not null then
        rollback to savepoint uc_ai_tool_approval_resume;
        return not_resumed(l_state.reason);
      end if;

      -- the turn is the first top-level execution of the session after this one
      l_before := l_lock_id;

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

    -- refuse before the decision is stored: resume would refuse and leave it half done
    assert_approver(p_approver);
    if uc_ai.get_exec_context().exec_id is not null then
      l_out := not_resumed('inside_run');
      l_out.put('decision', l_decision);
      return l_out;
    end if;

    l_reason   := decide(p_approval_id, p_approver, p_decided_by, p_approve);

    if l_reason is not null then
      l_out := not_resumed(l_reason);
    else
      l_out := resume(p_approval_id, p_approver, p_note, p_approval_ttl_minutes);
    end if;

    l_out.put('decision', l_decision);
    return l_out;
  end decide_and_resume;


  -- The scheduler commits in the transaction that calls it: this transaction is its own.
  -- The values are arguments of a stored procedure job, not text of a block: no value can
  -- change the code of the job.
  procedure create_job(
    p_job_name    in varchar2
  , p_approval_id in number
  , p_approver    in varchar2
  , p_note        in varchar2
  , p_ttl         in number
  , p_enable      in boolean
  )
  as
    -- @dblinter ignore(G-3330): create_job commits, and the transaction of the caller must stay as it is
    pragma autonomous_transaction;
  begin
    sys.dbms_scheduler.create_job(
      job_name            => p_job_name
    , job_type            => 'STORED_PROCEDURE'
    , job_action          => 'uc_ai_tool_approval_api.run_resume_job'
    , number_of_arguments => 4
    , start_date          => systimestamp
    , enabled             => false
    , auto_drop           => true
    );

    begin
      sys.dbms_scheduler.set_job_argument_value(p_job_name, 1, to_char(p_approval_id, 'TM9'));
      sys.dbms_scheduler.set_job_argument_value(p_job_name, 2, p_approver);
      sys.dbms_scheduler.set_job_argument_value(p_job_name, 3, p_note);
      sys.dbms_scheduler.set_job_argument_value(p_job_name, 4, to_char(p_ttl, 'TM9'));
    exception
      when others then -- @dblinter ignore(G-5040): no half made job stays behind
        sys.dbms_scheduler.drop_job(p_job_name, force => true);
        raise;
    end;

    if p_enable then
      sys.dbms_scheduler.enable(p_job_name);
    end if;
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
    l_scope    uc_ai_logger.scope := gc_scope_prefix || 'submit_resume';
    l_state    t_state;
    l_note     varchar2(4000 char);
  begin
    assert_approver(p_approver);

    if p_approval_ttl_minutes is not null
       and p_approval_ttl_minutes not between 1 and uc_ai_tool_approval.c_max_ttl_minutes
    then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'approval_ttl_minutes'
      , p1           => 'must be between 1 and ' || uc_ai_tool_approval.c_max_ttl_minutes
      );
    end if;

    -- the note is an argument of the job: a value of a job holds at most 4000 bytes
    if p_note is not null then
      if sys.dbms_lob.getlength(p_note) > gc_max_note_bytes then
        l_note := null;
      else
        l_note := to_char(p_note);
      end if;
      if l_note is null or lengthb(l_note) > gc_max_note_bytes then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'note'
        , p1           => 'is too long for a background resume (4000 bytes)'
        );
      end if;
    end if;

    l_state := load_state(p_approval_id, p_approver);
    if l_state.reason is not null then
      return l_state.reason;
    end if;

    begin
      create_job(
        p_job_name    => 'UC_AI_RESUME_' || to_char(p_approval_id, 'TM9')
      , p_approval_id => p_approval_id
      , p_approver    => p_approver
      , p_note        => l_note
      , p_ttl         => p_approval_ttl_minutes
      , p_enable      => p_start_job
      );
    exception
      when e_job_exists then -- a job of this name that still exists is a resume that is queued
        return 'turn_running';
    end;

    return null;
  end submit_resume;


  -- The job has no APEX session. A tool that reads APP_USER, APP_ID or item values needs
  -- one: make it for the application of the run that froze the call. A failure is logged,
  -- the resume goes on without a session.
  procedure attach_apex_session(
    p_approval_id in number
  , p_approver    in varchar2
  )
  as
    l_scope     uc_ai_logger.scope := gc_scope_prefix || 'attach_apex_session';
    l_app_id    uc_ai_agent_executions.apex_app_id%type;
    l_page_id   uc_ai_agent_executions.apex_page_id%type;
    l_user      uc_ai_tool_approvals.acting_user%type;
    l_workspace apex_applications.workspace%type;
  begin
    if apex_application.g_instance is not null then
      return;
    end if;

    select e.apex_app_id, e.apex_page_id, a.acting_user
      into l_app_id, l_page_id, l_user
      from uc_ai_tool_approvals a
      join uc_ai_agent_executions e on e.id = a.execution_id
     where a.id       = p_approval_id
       and a.approver = p_approver;

    if l_app_id is null then
      return;
    end if;

    select p.workspace
      into l_workspace
      from apex_applications p
     where p.application_id = l_app_id;

    apex_util.set_security_group_id(apex_util.find_security_group_id(p_workspace => l_workspace));
    begin
      apex_session.create_session(p_app_id => l_app_id, p_page_id => coalesce(l_page_id, 0), p_username => l_user);
    exception
      when others then -- @dblinter ignore(G-5040): the page may refuse a new session: the start page of the application does not
        apex_session.create_session(p_app_id => l_app_id, p_page_id => 0, p_username => l_user);
    end;
  exception
    when others then -- @dblinter ignore(G-5040): a missing session must not stop the resume
      uc_ai_logger.log_warn(
        'No APEX session for the resume job of approval ' || p_approval_id
      , l_scope
      , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end attach_apex_session;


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
    attach_apex_session(p_approval_id, p_approver);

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
