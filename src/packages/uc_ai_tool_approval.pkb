create or replace package body uc_ai_tool_approval as

  gc_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- Text of the placeholder: the model reads it as the result of the tool
  gc_pending_message constant varchar2(500 char) :=
    'This call needs the user''s approval. It did not run. Do not call it again. '
    || 'Tell the user it waits for approval and end your answer.';

  gc_refused_message constant varchar2(500 char) :=
    'This tool needs user approval, which this run cannot ask for. It did not run.';


  function request(
    p_tool_code       in uc_ai_tools.code%type
  , p_arguments       in clob
  , p_settings        in uc_ai_settings.t_settings
  , p_tool_updated_at in timestamp
  ) return clob
  as
    l_scope       uc_ai_logger.scope := gc_scope_prefix || 'request';
    l_id          uc_ai_tool_approvals.id%type;
    l_arguments   clob;
    l_placeholder json_object_t := json_object_t();
    l_ttl         pls_integer;
  begin
    l_arguments := coalesce(p_arguments, to_clob('{}'));

    -- the time of the run, else the default
    l_ttl := coalesce(p_settings.ctx_approval_ttl_minutes, c_ttl_minutes);
    if l_ttl not between 1 and c_max_ttl_minutes then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'approval_ttl_minutes'
      , p1           => 'must be between 1 and ' || c_max_ttl_minutes
      );
    end if;

    if p_settings.ctx_session_id is null
       or p_settings.ctx_exec_id is null
       or p_settings.ctx_acting_user is null
       or p_settings.ctx_approver is null
    then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_missing_config
      , p_scope      => l_scope
      , p0           => 'tool approval request'
      , p_message    => 'A tool approval needs a run with a session, an execution, an acting user and an approver.'
      );
    end if;

    -- a call that waits already: same session, tool, user and arguments
    begin
      select a.id
        into l_id
        from uc_ai_tool_approvals a
       where a.session_id  = p_settings.ctx_session_id
         and a.tool_code   = p_tool_code
         and a.acting_user = p_settings.ctx_acting_user
         and a.approver    = p_settings.ctx_approver
         and a.status      = 'pending'
         -- cast: expires_at is a timestamp that was filled from systimestamp, so both
         -- sides keep the wall clock of the database whatever the session time zone is
         and a.expires_at  > cast(systimestamp as timestamp) -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
         and sys.dbms_lob.compare(a.arguments, l_arguments) = 0
       order by a.id
       fetch first 1 row only;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row means there is no call to reuse
        l_id := null;
    end;

    if l_id is null then
      insert into uc_ai_tool_approvals (
        session_id
      , execution_id
      , tool_code
      , tool_updated_at
      , arguments
      , acting_user
      , approver
      , status
      , expires_at
      ) values (
        p_settings.ctx_session_id
      , p_settings.ctx_exec_id
      , p_tool_code
      , p_tool_updated_at
      , l_arguments
      , p_settings.ctx_acting_user
      , p_settings.ctx_approver
      , 'pending'
      -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
      , cast(systimestamp as timestamp) + numtodsinterval(l_ttl, 'minute')
      ) returning id into l_id;

      uc_ai_logger.log('Tool call frozen for approval', l_scope, 'Tool: ' || p_tool_code || ', approval: ' || l_id);
    else
      uc_ai_logger.log('Tool call already waits for approval', l_scope, 'Tool: ' || p_tool_code || ', approval: ' || l_id);
    end if;

    l_placeholder.put('status', 'approval_pending');
    l_placeholder.put('approval_id', l_id);
    l_placeholder.put('message', gc_pending_message);
    return l_placeholder.to_clob;
  end request;


  function refusal return clob
  as
    l_result json_object_t := json_object_t();
  begin
    l_result.put('status', 'refused');
    l_result.put('message', gc_refused_message);
    return l_result.to_clob;
  end refusal;


  function has_prior_use(
    p_session_id  in varchar2
  , p_tool_code   in varchar2
  , p_acting_user in varchar2
  ) return boolean
  as
    l_found number;
  begin
    -- null never matches: a call without a session or a user has no prior use
    select 1
      into l_found
      from uc_ai_tool_approvals a
     where a.session_id  = p_session_id
       and a.tool_code   = p_tool_code
       and a.acting_user = p_acting_user
       and a.status      = 'executed'
     fetch first 1 row only;
    return true;
exception
  when no_data_found then -- @dblinter ignore(G-5040): no row is the answer
    return false;
  end has_prior_use;


  -- ---- Decide and resume --------------------------------------------------------

  -- The database wall clock as a timestamp. expires_at and decided_at are timestamps
  -- that were filled from systimestamp, so every comparison uses the same clock
  -- whatever the time zone of the session is.
  function now_ts return timestamp
  as
  begin
    -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp takes no format model
    return cast(systimestamp as timestamp);
  end now_ts;


  function decide(
    p_approval_id in number
  , p_session_id  in varchar2
  , p_user        in varchar2
  , p_approve     in boolean
  ) return varchar2
  as
    -- @dblinter ignore(G-3330): the decision must be visible to the job that starts the resume turn, whatever the caller's transaction does
    pragma autonomous_transaction;
    l_now     timestamp := now_ts;
    l_new     uc_ai_tool_approvals.status%type;
    l_deadline timestamp;
    l_status  uc_ai_tool_approvals.status%type;
    l_expires uc_ai_tool_approvals.expires_at%type;
  begin
    -- a decision that is not a clear yes is a no
    l_new := case when coalesce(p_approve, false) then 'approved' else 'denied' end;

    -- An approval gets a fresh deadline for the claim of the call: a slow job queue
    -- must not let a decision expire. A denial keeps the old one.
    if l_new = 'approved' then
      l_deadline := l_now + numtodsinterval(c_ttl_minutes, 'minute');
    end if;

    -- the whole decision is this one statement: the first one wins, a second one
    -- finds no pending row
    update uc_ai_tool_approvals a
       set a.status     = l_new
         , a.decided_by = p_user
         , a.decided_at = l_now
         , a.expires_at = coalesce(l_deadline, a.expires_at)
     where a.id          = p_approval_id
       and a.session_id  = p_session_id
       and a.acting_user = p_user
       and a.status      = 'pending'
       and a.expires_at  > l_now;

    if sql%rowcount = 1 then
      commit; -- @dblinter ignore(G-6040): the decision commits on its own, so the job that starts the resume turn sees it
      return null;
    end if;

    rollback; -- @dblinter ignore(G-6040): ends the autonomous transaction, the lookup below only reads

    -- why nothing changed. Only the rows of this session and this user count:
    -- a row of somebody else is "not_found", the answer never shows it.
    begin
      select a.status, a.expires_at
        into l_status, l_expires
        from uc_ai_tool_approvals a
       where a.id          = p_approval_id
         and a.session_id  = p_session_id
         and a.acting_user = p_user;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row for this session and user is the answer
        return 'not_found';
    end;

    if l_status = 'expired' or (l_status = 'pending' and l_expires <= l_now) then
      return 'expired';
    end if;

    if l_status = 'pending' then
      return 'not_found'; -- not reachable: the statement above takes a pending row that is not expired
    end if;

    return 'already_decided';
  end decide;


  function decide_for_approver(
    p_approval_id in number
  , p_approver    in varchar2
  , p_decided_by  in varchar2
  , p_approve     in boolean
  ) return varchar2
  accessible by (package uc_ai_tool_approval_api, package test_uc_ai_tool_approval)
  as
    -- @dblinter ignore(G-3330): the decision must be visible to the code that resumes the run, whatever the caller's transaction does
    pragma autonomous_transaction;
    l_now      timestamp := now_ts;
    l_new      uc_ai_tool_approvals.status%type;
    l_deadline timestamp;
    l_status   uc_ai_tool_approvals.status%type;
    l_expires  uc_ai_tool_approvals.expires_at%type;
  begin
    -- a decision that is not a clear yes is a no
    l_new := case when coalesce(p_approve, false) then 'approved' else 'denied' end;

    -- an approval gets a fresh deadline for the claim of the call, a denial keeps the old one
    if l_new = 'approved' then
      l_deadline := l_now + numtodsinterval(c_ttl_minutes, 'minute');
    end if;

    -- the whole decision is this one statement: the first one wins, a second one
    -- finds no pending row
    update uc_ai_tool_approvals a
       set a.status     = l_new
         , a.decided_by = p_decided_by
         , a.decided_at = l_now
         , a.expires_at = coalesce(l_deadline, a.expires_at)
     where a.id        = p_approval_id
       and a.approver  = p_approver
       and a.status    = 'pending'
       and a.expires_at > l_now;

    if sql%rowcount = 1 then
      commit; -- @dblinter ignore(G-6040): the decision commits on its own, so the code that resumes the run sees it
      return null;
    end if;

    rollback; -- @dblinter ignore(G-6040): ends the autonomous transaction, the lookup below only reads

    -- why nothing changed. Only the rows of this approver count: a row of another
    -- approver is "not_found", the answer never shows it.
    begin
      select a.status, a.expires_at
        into l_status, l_expires
        from uc_ai_tool_approvals a
       where a.id       = p_approval_id
         and a.approver = p_approver;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row for this approver is the answer
        return 'not_found';
    end;

    if l_status = 'expired' or (l_status = 'pending' and l_expires <= l_now) then
      return 'expired';
    end if;

    if l_status = 'pending' then
      return 'not_found'; -- not reachable: the statement above takes a pending row that is not expired
    end if;

    return 'already_decided';
  end decide_for_approver;


  function resume_message(
    p_approve     in boolean
  , p_approval_id in number
  , p_tool_code   in varchar2
  ) return varchar2
  as
  begin
    if coalesce(p_approve, false) then
      return 'I approved call #' || to_char(p_approval_id, 'TM9') || ' of tool ' || p_tool_code
        || '. Its real result is now in that call''s tool result. Continue.';
    end if;
    return 'I declined call #' || to_char(p_approval_id, 'TM9') || ' of tool ' || p_tool_code
      || '. Do not run it again unless I ask.';
  end resume_message;


  -- A run that patched a denied or expired request marks it with its execution, so
  -- that nobody pays for a second turn that only tells the model the same thing.
  procedure mark_settled(
    p_approval_id  in number
  , p_execution_id in number
  )
  as
    -- @dblinter ignore(G-3330): the mark must stay when the calling transaction is rolled back, so a second resume finds it
    pragma autonomous_transaction;
    l_id uc_ai_tool_approvals.id%type;
  begin
    if p_approval_id is null or p_execution_id is null then
      return;
    end if;

    -- a row that another transaction holds is skipped, the autonomous transaction must not wait
    select a.id
      into l_id
      from uc_ai_tool_approvals a
     where a.id                  = p_approval_id
       and a.status              in ('denied', 'expired')
       and a.resume_execution_id is null
       for update skip locked;

    update uc_ai_tool_approvals a
       set a.resume_execution_id = p_execution_id
     where a.id = l_id;

    commit; -- @dblinter ignore(G-6040): the mark commits on its own
  exception
    when no_data_found then -- @dblinter ignore(G-5040): no such row, or it is locked: nothing to mark
      rollback; -- @dblinter ignore(G-6040): ends the autonomous transaction
  end mark_settled;


  function is_resuming(
    p_approval_id in number
  , p_tool_code   in varchar2
  , p_exec_id     in number
  , p_arguments   in clob
  ) return boolean
  as
    l_found     number;
    l_arguments clob;
  begin
    if p_approval_id is null or p_tool_code is null or p_exec_id is null then
      return false;
    end if;

    -- no arguments are the empty object, as for a request
    l_arguments := coalesce(p_arguments, to_clob('{}'));

    select 1
      into l_found
      from uc_ai_tool_approvals a
     where a.id                  = p_approval_id
       and a.status              = 'running'
       and lower(a.tool_code)    = lower(p_tool_code)
       and a.resume_execution_id = p_exec_id
       -- the call that runs is the call that was approved (the order of keys does not matter)
       and json_equal(a.arguments, l_arguments)
       and exists (
             select 1
               from uc_ai_agent_executions e
              where e.id         = p_exec_id
                and e.session_id = a.session_id
           );
    return true;
  exception
    when no_data_found then -- @dblinter ignore(G-5040): no row that this run claimed is the answer
      return false;
  end is_resuming;


  -- The result a model reads for a call that did not give a result.
  function status_result(
    p_status  in varchar2
  , p_message in varchar2
  ) return clob
  as
    l_result json_object_t := json_object_t();
  begin
    l_result.put('status', p_status);
    l_result.put('message', p_message);
    return l_result.to_clob;
  end status_result;

  function denied_result return clob
  as
  begin
    return status_result('denied', 'The user declined this call. It did not run.');
  end denied_result;

  function expired_result return clob
  as
  begin
    return status_result('expired', 'The approval request expired. The call did not run.');
  end expired_result;

  function failed_result return clob
  as
  begin
    return status_result('failed', 'The approved call failed.');
  end failed_result;

  function changed_result return clob
  as
  begin
    return status_result('failed', 'The tool changed after the request. The call did not run.');
  end changed_result;

  function unavailable_result return clob
  as
  begin
    return status_result('failed', 'The tool is not available. The call did not run.');
  end unavailable_result;

  function unfinished_result return clob
  as
  begin
    return status_result('failed', 'The approved call did not complete. It may not have run. Ask for it again.');
  end unfinished_result;

  function not_available_result return clob
  as
  begin
    return status_result('not_available', 'The approval request is not available. The call did not run.');
  end not_available_result;

  -- The text of an error for a result: no error code, the first line, not long.
  function error_text(
    p_sqlerrm in varchar2
  ) return varchar2
  as
    l_text varchar2(4000 char) := p_sqlerrm;
  begin
    if regexp_like(l_text, '^ORA-[0-9]{5}: ') then
      l_text := substr(l_text, 12);
    end if;
    l_text := substr(l_text, 1, instr(l_text || chr(10), chr(10)) - 1);
    return substr(l_text, 1, 400);
  end error_text;

  -- The tool name of a tool result: a model of one provider may write a prefix
  -- ("functions.send_invoice"), and the case may differ.
  function same_tool(
    p_name in varchar2
  , p_code in varchar2
  ) return boolean
  as
  begin
    if p_name is null or p_code is null then
      return false;
    end if;
    return lower(p_name) = lower(p_code)
           or lower(substr(p_name, instr(p_name, '.', -1) + 1)) = lower(p_code);
  end same_tool;

  -- Every change of a row below commits on its own: the row has to survive a
  -- rollback of the turn (the tool of the call may have changed data that is rolled
  -- back, the decision about the call must not be forgotten), and a second run must
  -- see the claim.

  -- approved to running, once. 0 rows: another run claimed it, or it expired.
  function claim_row(
    p_id           in number
  , p_exec_id      in number
  , p_tool_call_id in varchar2
  ) return boolean
  as
    -- @dblinter ignore(G-3330): the claim must be visible to every other run at once, and a second run must find it, whatever the caller's transaction does
    pragma autonomous_transaction;
    l_hit boolean;
    l_now timestamp := now_ts;
  begin
    update uc_ai_tool_approvals a
       set a.status              = 'running'
         , a.resume_execution_id = p_exec_id
         , a.tool_call_id        = coalesce(p_tool_call_id, a.tool_call_id)
     where a.id         = p_id
       and a.status     = 'approved'
       and a.expires_at > l_now;
    l_hit := sql%rowcount = 1;
    commit; -- @dblinter ignore(G-6040): the claim commits on its own, see the note above
    return l_hit;
  end claim_row;

  -- pending or approved to expired, when the time is over
  function expire_row(
    p_id in number
  ) return boolean
  as
    -- @dblinter ignore(G-3330): the state change must be visible to every other run at once, whatever the caller's transaction does
    pragma autonomous_transaction;
    l_hit    boolean;
    l_now    timestamp := now_ts;
    l_result clob      := expired_result;
  begin
    update uc_ai_tool_approvals a
       set a.status = 'expired'
         , a.result = l_result
     where a.id         = p_id
       and a.status     in ('pending', 'approved')
       and a.expires_at <= l_now;
    l_hit := sql%rowcount = 1;
    commit; -- @dblinter ignore(G-6040): commits on its own, see the note above
    return l_hit;
  end expire_row;

  -- one status to another, with the result of the call
  function change_status(
    p_id           in number
  , p_from         in varchar2
  , p_to           in varchar2
  , p_result       in clob
  , p_exec_id      in number   default null
  , p_tool_call_id in varchar2 default null
  ) return boolean
  as
    -- @dblinter ignore(G-3330): the state change must be visible to every other run at once, whatever the caller's transaction does
    pragma autonomous_transaction;
    l_hit boolean;
  begin
    update uc_ai_tool_approvals a
       set a.status              = p_to
         , a.result              = p_result
         , a.resume_execution_id = coalesce(p_exec_id, a.resume_execution_id)
         , a.tool_call_id        = coalesce(p_tool_call_id, a.tool_call_id)
     where a.id     = p_id
       and a.status = p_from;
    l_hit := sql%rowcount = 1;
    commit; -- @dblinter ignore(G-6040): commits on its own, see the note above
    return l_hit;
  end change_status;

  procedure finish_row(
    p_id           in number
  , p_from         in varchar2
  , p_to           in varchar2
  , p_result       in clob
  , p_exec_id      in number   default null
  , p_tool_call_id in varchar2 default null
  )
  as
    l_hit boolean;
  begin
    l_hit := change_status(p_id, p_from, p_to, p_result, p_exec_id, p_tool_call_id);
    if not l_hit then
      uc_ai_logger.log_warn('Approval changed while the resume was running', gc_scope_prefix || 'finish_row', 'Approval: ' || p_id || ', ' || p_from || ' to ' || p_to);
    end if;
  end finish_row;

  -- The end of a call that RAN, in the transaction of the turn (no autonomous
  -- transaction): the row changes together with what the tool wrote. When the turn
  -- is rolled back, the row stays "running" and the next apply_decisions or
  -- close_unresumed fails it, so a result that does not exist any more is never
  -- replayed and does not count as a prior use.
  procedure settle_row(
    p_id     in number
  , p_to     in varchar2
  , p_result in clob
  )
  as
  begin
    update uc_ai_tool_approvals a
       set a.status = p_to
         , a.result = p_result
     where a.id     = p_id
       and a.status = 'running';
    if sql%rowcount = 0 then
      uc_ai_logger.log_warn('Approval changed while the resume was running', gc_scope_prefix || 'settle_row', 'Approval: ' || p_id || ', to ' || p_to);
    end if;
  end settle_row;

  -- True when the result of a tool is no success: an error member, or a status that
  -- says the call did not run. The one place for that list.
  function is_failure_result(
    p_result in clob
  ) return boolean
  as
    l_obj    json_object_t;
    l_status varchar2(100 char);
  begin
    if p_result is null then
      return false;
    end if;
    l_obj := json_object_t.parse(p_result);
    if l_obj.has('error') then
      return true;
    end if;
    l_status := l_obj.get_string('status');
    return l_status in ('rejected', 'unavailable', 'refused', 'approval_pending');
  exception
    when others then -- @dblinter ignore(G-5040): a result that is no JSON object is the result of a tool, not a failure
      return false;
  end is_failure_result;

  -- The row of a placeholder: the id, the session and the acting user of the run
  function read_row(
    p_id       in  number
  , p_settings in  uc_ai_settings.t_settings
  -- @dblinter ignore(G-7440): the row is the result next to the found flag; a function cannot return both
  , po_row     out nocopy uc_ai_tool_approvals%rowtype
  ) return boolean
  as
  begin
    select a.*
      into po_row
      from uc_ai_tool_approvals a
     where a.id          = p_id
       and a.session_id  = p_settings.ctx_session_id
       and a.acting_user = p_settings.ctx_acting_user;
    return true;
  exception
    when no_data_found then -- @dblinter ignore(G-5040): no row for this session and user is the answer
      return false;
  end read_row;

  -- The placeholder replaces the result of the item. The item is a reference into
  -- the conversation, so the caller sees the change.
  procedure patch(
    p_item   in json_object_t
  , p_result in clob
  )
  as
    -- put changes the object, so it needs a variable; the variable holds a handle to
    -- the same item, not a copy of it
    l_item json_object_t := p_item; -- @dblinter ignore(G-1030): put changes the object behind the handle, which the caller sees
  begin
    l_item.put('result', p_result);
  end patch;

  -- The approval id when the result of the item is the placeholder of a request
  function placeholder_id(
    p_item in json_object_t
  ) return number
  as
    l_el   json_element_t;
    l_text clob;
    l_obj  json_object_t;
  begin
    l_el := p_item.get('result');
    if l_el is null then
      return null;
    elsif l_el.is_string then
      l_text := p_item.get_clob('result');
    elsif l_el.is_object then
      l_text := l_el.to_clob;
    else
      return null;
    end if;

    -- cheap test first: the usual result is no placeholder and is not parsed
    if l_text is null or sys.dbms_lob.instr(l_text, 'approval_pending') = 0 then
      return null;
    end if;

    l_obj := json_object_t.parse(l_text);
    if l_obj.get_string('status') = 'approval_pending'
       and l_obj.has('approval_id')
       and l_obj.get('approval_id').is_number
    then
      return l_obj.get_number('approval_id');
    end if;
    return null;
  exception
    when others then -- @dblinter ignore(G-5040): a result that is no JSON object is no placeholder
      return null;
  end placeholder_id;

  -- Runs a call that this run claimed, stores the result and patches the item
  procedure run_claimed(
    p_row          in uc_ai_tool_approvals%rowtype
  , p_item         in json_object_t
  , p_tool_call_id in varchar2
  , p_settings     in uc_ai_settings.t_settings
  )
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'run_claimed';
    l_args   json_object_t;
    l_result clob;
    l_text   clob;
  begin
    -- the hook runs again, as for every call that runs. Its veto stops this call:
    -- the model gets a failed result and the run goes on (the request is no longer
    -- the request of this user)
    begin
      uc_ai_tools_api.before_tool_call(p_tool_code => p_row.tool_code, p_settings => p_settings);
    exception
      when others then -- @dblinter ignore(G-5040): the veto becomes the result of this call
        uc_ai_logger.log_warn(
          'Approved call vetoed by the before_tool_call hook'
        , l_scope
        , 'Tool: ' || p_row.tool_code || ', approval: ' || p_row.id || ', ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
        );
        l_text := status_result('failed', 'The call was blocked. It did not run. Reason: ' || error_text(sqlerrm));
        finish_row(p_row.id, 'running', 'failed', l_text, p_settings.ctx_exec_id, p_tool_call_id);
        patch(p_item, l_text);
        return;
    end;

    begin
      l_args   := json_object_t.parse(p_row.arguments);
      l_result := uc_ai_tools_api.execute_agent_tool(
                    p_tool_code   => p_row.tool_code
                  , p_arguments   => l_args
                  , p_settings    => p_settings
                  , p_approval_id => p_row.id
                  );
    exception
      when others then -- @dblinter ignore(G-5040): a tool error becomes a failed result; the text is logged and never given to the model
        uc_ai_logger.log_error(
          'Approved call failed, tool ' || p_row.tool_code || ', approval ' || p_row.id
        , l_scope
        , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
        );
        l_text := failed_result;
        settle_row(p_row.id, 'failed', l_text);
        patch(p_item, l_text);
        return;
    end;

    -- a tool that returns nothing gives an empty object, so a stored result is
    -- never null: the replay needs the result as it was
    l_result := coalesce(l_result, to_clob('{}'));

    -- "executed" means the tool ran and did not fail. A rejection (a client validator),
    -- an error result or a gate that closed give the model the result as it is, and
    -- the row is "failed": it unlocks no first use and is not replayed as a success.
    -- Both changes belong to the transaction of the turn, see settle_row.
    begin
      settle_row(p_row.id, case when is_failure_result(l_result) then 'failed' else 'executed' end, l_result);
    exception
      when others then -- @dblinter ignore(G-5040): the call ran; the model must get the result even when the row could not be stored
        uc_ai_logger.log_error(
          'The result of an approved call was not stored, approval ' || p_row.id
        , l_scope
        , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
        );
    end;
    patch(p_item, l_result);
  end run_claimed;

  -- Applies the decision of one request to one placeholder
  procedure resolve_item(
    p_item        in json_object_t
  , p_approval_id in number
  , p_tool_name   in varchar2
  , p_settings    in uc_ai_settings.t_settings
  )
  as
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'resolve_item';
    l_row          uc_ai_tool_approvals%rowtype;
    l_tool_call_id varchar2(255 char);
    l_tool_updated uc_ai_tools.updated_at%type;
    l_exec_status  uc_ai_agent_executions.status%type;
    l_now          timestamp;
  begin
    l_tool_call_id := p_item.get_string('toolCallId');

    -- A second pass is for a race only: another run changed the row between the read
    -- and the change. The loop ends after two reads.
    <<attempt_loop>>
    -- @dblinter ignore(G-4395): the number of reads is part of the design, see the note above
    for l_attempt in 1 .. 2 loop
      if not read_row(p_approval_id, p_settings, l_row) or not same_tool(p_tool_name, l_row.tool_code) then
        patch(p_item, not_available_result);
        return;
      end if;

      l_now := now_ts;

      case l_row.status
        when 'pending' then
          if l_row.expires_at > l_now then
            return; -- the user did not decide yet: the placeholder stays
          end if;
          if expire_row(l_row.id) then
            patch(p_item, expired_result);
            return;
          end if;
        when 'denied' then
          mark_settled(l_row.id, p_settings.ctx_exec_id);
          patch(p_item, denied_result);
          return;
        when 'expired' then
          mark_settled(l_row.id, p_settings.ctx_exec_id);
          patch(p_item, expired_result);
          return;
        when 'executed' then
          -- the call ran before: it never runs a second time, the stored result is used again
          patch(p_item, coalesce(l_row.result, failed_result));
          return;
        when 'failed' then
          patch(p_item, coalesce(l_row.result, failed_result));
          return;
        when 'running' then
          -- claimed by a run that is still going: leave it. A run that is over
          -- left the row behind: the call did not finish.
          begin
            select e.status
              into l_exec_status
              from uc_ai_agent_executions e
             where e.id = l_row.resume_execution_id;
          exception
            when no_data_found then -- @dblinter ignore(G-5040): no execution is the answer: nothing runs this call
              l_exec_status := null;
          end;
          if l_exec_status = uc_ai_agents_api.c_exec_running then
            return;
          end if;
          if change_status(l_row.id, 'running', 'failed', unfinished_result) then
            patch(p_item, unfinished_result);
            return;
          end if;
        when 'approved' then
          -- the run of a resume is an execution: without one the call cannot be claimed
          if p_settings.ctx_exec_id is null then
            uc_ai_logger.log_warn('Approved call not run, the run has no execution', l_scope, 'Approval: ' || p_approval_id);
            return;
          end if;

          -- the run must be one that could have asked: the approver of the request
          if p_settings.ctx_approver is null or p_settings.ctx_approver <> l_row.approver then
            uc_ai_logger.log_warn('Approved call not run, the run is not one that could have asked', l_scope, 'Approval: ' || p_approval_id);
            return;
          end if;

          if l_row.expires_at <= l_now then
            -- an approved call that nobody ran in time does not run any more
            if expire_row(l_row.id) then
              mark_settled(l_row.id, p_settings.ctx_exec_id);
              patch(p_item, expired_result);
              return;
            end if;
            continue attempt_loop;
          end if;

          begin
            select t.updated_at
              into l_tool_updated
              from uc_ai_tools t
             where t.code = l_row.tool_code;
          exception
            when no_data_found then -- @dblinter ignore(G-5040): no tool: the offered check below answers
              l_tool_updated := null;
          end;

          if l_tool_updated is not null and l_tool_updated > l_row.tool_updated_at then
            -- the user approved the tool as it was: it is another tool now
            if change_status(l_row.id, 'approved', 'failed', changed_result) then
              patch(p_item, changed_result);
              return;
            end if;
          elsif not uc_ai_tools_api.is_tool_offered(l_row.tool_code, p_settings) then
            -- the run does not offer the tool now (a gate closed, tools are off)
            if change_status(l_row.id, 'approved', 'failed', unavailable_result) then
              patch(p_item, unavailable_result);
              return;
            end if;
          elsif claim_row(l_row.id, p_settings.ctx_exec_id, l_tool_call_id) then
            run_claimed(l_row, p_item, l_tool_call_id, p_settings);
            return;
          end if;
        else
          return; -- a status this code does not know: the placeholder stays
      end case;
    end loop attempt_loop;

    uc_ai_logger.log_warn('Approval changed again and again, the placeholder stays', l_scope, 'Approval: ' || p_approval_id);
  end resolve_item;


  procedure apply_decisions(
    p_messages in json_array_t
  , p_settings in uc_ai_settings.t_settings
  )
  as
    l_scope   uc_ai_logger.scope := gc_scope_prefix || 'apply_decisions';
    l_el      json_element_t;
    l_msg     json_object_t;
    l_content json_array_t;
    l_item    json_object_t;
    l_id      number;
  begin
    -- Without a session and an acting user no row can be matched
    if p_messages is null or p_settings.ctx_session_id is null or p_settings.ctx_acting_user is null then
      return;
    end if;

    <<message_loop>>
    for i in 0 .. p_messages.get_size - 1 loop
      l_el := p_messages.get(i);
      continue message_loop when l_el is null or not l_el.is_object;
      l_msg := treat(l_el as json_object_t);
      continue message_loop when coalesce(l_msg.get_string('role'), chr(0)) <> 'tool';

      l_el := l_msg.get('content');
      continue message_loop when l_el is null or not l_el.is_array;
      l_content := treat(l_el as json_array_t);

      <<content_loop>>
      for j in 0 .. l_content.get_size - 1 loop
        l_el := l_content.get(j);
        continue content_loop when l_el is null or not l_el.is_object;
        l_item := treat(l_el as json_object_t);
        continue content_loop when coalesce(l_item.get_string('type'), chr(0)) <> 'tool_result';

        l_id := placeholder_id(l_item);
        continue content_loop when l_id is null;

        begin
          resolve_item(l_item, l_id, l_item.get_string('toolName'), p_settings);
        exception
          when others then -- @dblinter ignore(G-5040): one placeholder must not stop the others or the request; it stays as it was
            uc_ai_logger.log_error(
              'Could not apply the decision of approval ' || l_id
            , l_scope
            , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
            );
        end;
      end loop content_loop;
    end loop message_loop;
  exception
    when others then -- @dblinter ignore(G-5030): the hook of the dispatch must never break a request that has no approval to apply; the history stays as it was
      uc_ai_logger.log_error(
        'Could not apply the decisions of tool approvals'
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
  end apply_decisions;


  procedure close_unresumed(
    p_approval_id  in number
  , p_execution_id in number
  )
  as
    -- @dblinter ignore(G-3330): the closing must stay when the turn of the caller is rolled back
    pragma autonomous_transaction;
    l_exec_status uc_ai_agent_executions.status%type;
    l_not_found   clob;
    l_unfinished  clob;
  begin
    -- Without the execution of the resume turn nothing is closed: a run that raised
    -- before it had an execution (a guardrail veto, a failed session init, a context
    -- conflict) never looked at the request, and a decided request stays decided: the
    -- next turn applies the decision.
    if p_approval_id is null or p_execution_id is null then
      return;
    end if;

    -- The execution must exist and be over. A request that a run that is still going
    -- has claimed, or may still claim, is not unfinished.
    begin
      select e.status
        into l_exec_status
        from uc_ai_agent_executions e
       where e.id = p_execution_id;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no execution is the answer: nothing is closed
        return;
    end;
    if l_exec_status = uc_ai_agents_api.c_exec_running then
      return;
    end if;

    l_not_found  := status_result('failed', 'The approved call was not found in the conversation. It did not run.');
    l_unfinished := unfinished_result;

    -- SKIP LOCKED: a row that the turn of the caller changed and did not commit yet is
    -- locked by that transaction. Waiting for it would wait for the caller itself
    -- (a deadlock of the transaction with its own autonomous transaction). Such a row
    -- is not unfinished: the turn settled it, and its fate is the fate of the turn.
    <<row_loop>>
    for rec in (
      select a.id, a.status
        from uc_ai_tool_approvals a
       where a.id = p_approval_id
         and (
               a.status = 'approved'
            or (a.status = 'running' and a.resume_execution_id = p_execution_id)
             )
         for update skip locked
    ) loop
      if rec.status = 'approved' then
        -- approved, but no run claimed it: the placeholder was not in the history
        -- @dblinter ignore(G-3210): the loop holds the one row of the request, found by its primary key
        update uc_ai_tool_approvals a
           set a.status              = 'failed'
             , a.result              = l_not_found
             , a.resume_execution_id = coalesce(a.resume_execution_id, p_execution_id)
         where a.id = rec.id;
      else
        -- claimed by this run, and the run ended without a result
        -- @dblinter ignore(G-3210): the loop holds the one row of the request, found by its primary key
        update uc_ai_tool_approvals a
           set a.status = 'failed'
             , a.result = l_unfinished
         where a.id = rec.id;
      end if;
    end loop row_loop;

    commit; -- @dblinter ignore(G-6040): commits on its own, the closing must survive a rollback of the turn
  end close_unresumed;


  procedure cancel_approval(
    p_approval_id in number
  )
  accessible by (package uc_ai_chat, package test_uc_ai_tool_approval, package test_uc_ai_chat_client)
  as
    -- @dblinter ignore(G-3330): the cancel must stay whatever the transaction of the caller does, and the next run must see it
    pragma autonomous_transaction;
    l_scope     uc_ai_logger.scope := gc_scope_prefix || 'cancel_approval';
    l_cancelled clob;
  begin
    if p_approval_id is null then
      return;
    end if;

    l_cancelled := status_result('failed', 'The turn was cancelled. The call did not run. Ask for it again.');

    -- SKIP LOCKED: never wait for another transaction. A row that is locked is being
    -- changed by a run, so it is not "approved and untouched" any more.
    <<row_loop>>
    for rec in (
      select a.id
        from uc_ai_tool_approvals a
       where a.id     = p_approval_id
         and a.status = 'approved'
         for update skip locked
    ) loop
      -- @dblinter ignore(G-3210): the loop holds the one row of the request, found by its primary key
      update uc_ai_tool_approvals a
         set a.status = 'failed'
           , a.result = l_cancelled
       where a.id = rec.id;
    end loop row_loop;

    commit; -- @dblinter ignore(G-6040): commits on its own, see the note above
  exception
    when others then -- @dblinter ignore(G-5040): the cancel of a turn must never fail, the row stays as it was
      rollback; -- @dblinter ignore(G-6040): ends the autonomous transaction
      uc_ai_logger.log_error(
        'Could not cancel the approval ' || p_approval_id
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
  end cancel_approval;


  function executed_calls(
    p_execution_id in number
  ) return json_array_t
  as
    l_calls json_array_t := json_array_t();
    l_call  json_object_t;
    l_el    json_element_t;
  begin
    <<call_loop>>
    for rec in (
      select a.tool_code, a.arguments, a.result, a.tool_call_id
        from uc_ai_tool_approvals a
       where a.resume_execution_id = p_execution_id
         and a.status              = 'executed'
       order by a.id
    ) loop
      l_call := json_object_t();
      l_call.put('name', rec.tool_code);
      if rec.tool_call_id is not null then
        l_call.put('toolCallId', rec.tool_call_id);
      end if;

      begin
        l_call.put('args', json_object_t.parse(rec.arguments));
      exception
        when others then -- @dblinter ignore(G-5040): arguments that are not JSON are kept as text, like turn_tool_calls
          l_call.put('args', rec.arguments);
      end;

      if rec.result is not null then
        begin
          l_el := json_element_t.parse(rec.result);
          l_call.put('output', l_el);
        exception
          when others then -- @dblinter ignore(G-5040): a result that is not JSON has no usable rows; the call stays without 'output', like turn_tool_calls
            null;
        end;
      end if;

      l_calls.append(l_call);
    end loop call_loop;

    return l_calls;
  end executed_calls;


  function pending_approvals(
    p_session_id in varchar2
  , p_user       in varchar2
  , p_approver   in varchar2 default null
  ) return json_array_t
  accessible by (package uc_ai_chat_client, package test_uc_ai_tool_approval, package test_uc_ai_chat_client)
  as
    l_scope   uc_ai_logger.scope := gc_scope_prefix || 'pending_approvals';
    l_list    json_array_t := json_array_t();
    l_item    json_object_t;
    l_now     timestamp;
    l_offset  varchar2(10 char);
  begin
    if p_session_id is null or p_user is null then
      return l_list;
    end if;

    l_now := now_ts;
    -- the stored timestamps hold the wall clock of the database host
    l_offset := to_char(systimestamp, 'TZH:TZM');

    <<row_loop>>
    for rec in (
      select a.id
           , a.tool_code
           , t.description as tool_description
           , a.arguments
           , to_char(a.created_at, 'YYYY-MM-DD"T"HH24:MI:SS') || l_offset as created_at
           , to_char(a.expires_at, 'YYYY-MM-DD"T"HH24:MI:SS') || l_offset as expires_at
        from uc_ai_tool_approvals a
        left join uc_ai_tools t
          on t.code = a.tool_code
       where a.session_id  = p_session_id
         and a.acting_user = p_user
         and a.status      = 'pending'
         and a.expires_at  > l_now
         and (p_approver is null or a.approver = p_approver)
       order by a.id
    ) loop
      l_item := json_object_t();
      l_item.put('approvalId', rec.id);
      l_item.put('toolCode', rec.tool_code);
      if rec.tool_description is not null then
        l_item.put('toolDescription', rec.tool_description);
      end if;
      l_item.put('arguments', rec.arguments);
      l_item.put('createdAt', rec.created_at);
      l_item.put('expiresAt', rec.expires_at);
      l_list.append(l_item);
    end loop row_loop;

    return l_list;
  exception
    when others then -- @dblinter ignore(G-5040): no card is the safe answer, the fetch of the messages must not fail
      uc_ai_logger.log_error(
        'Could not read the pending approvals'
      , l_scope
      , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      return json_array_t();
  end pending_approvals;


  function pending_for_execution(
    p_session_id  in varchar2
  , p_approver    in varchar2
  , p_acting_user in varchar2
  ) return json_array_t
  accessible by (package uc_ai_agents_api, package uc_ai_tool_approval_api, package test_uc_ai_tool_approval, package test_uc_ai_tool_approval_api)
  as
    l_list   json_array_t := json_array_t();
    l_item   json_object_t;
    l_now    timestamp := now_ts;
    l_offset varchar2(10 char);
  begin
    if p_session_id is null or p_approver is null or p_acting_user is null then
      return l_list;
    end if;

    -- the stored timestamps hold the wall clock of the database host
    l_offset := to_char(systimestamp, 'TZH:TZM');

    <<row_loop>>
    for rec in (
      select a.id
           , a.tool_code
           , to_char(a.expires_at, 'YYYY-MM-DD"T"HH24:MI:SS') || l_offset as expires_at
        from uc_ai_tool_approvals a
       where a.session_id  = p_session_id
         and a.approver    = p_approver
         and a.acting_user = p_acting_user
         and a.status      = 'pending'
         and a.expires_at  > l_now
       order by a.id
    ) loop
      l_item := json_object_t();
      l_item.put('approvalId', rec.id);
      l_item.put('toolCode', rec.tool_code);
      l_item.put('expiresAt', rec.expires_at);
      l_list.append(l_item);
    end loop row_loop;

    return l_list;
  end pending_for_execution;

end uc_ai_tool_approval;
/
