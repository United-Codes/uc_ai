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
  begin
    l_arguments := coalesce(p_arguments, to_clob('{}'));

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
      , cast(systimestamp as timestamp) + numtodsinterval(c_ttl_minutes, 'minute')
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

end uc_ai_tool_approval;
/
