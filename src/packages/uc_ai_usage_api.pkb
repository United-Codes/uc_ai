create or replace package body uc_ai_usage_api
as

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- number at p_key of p_obj, or null when the key is missing, null or not a number
  function number_of(
    p_obj in json_object_t
  , p_key in varchar2
  ) return number
  as
  begin
    if p_obj is null or not p_obj.has(p_key) or not p_obj.get(p_key).is_number then
      return null;
    end if;

    return p_obj.get_number(p_key);
  end number_of;

  -- The run context of the call without the reserved entry that tools receive.
  -- Null when there is none, when it is not a JSON object or when nothing is left.
  function clean_run_context(
    p_run_context in clob
  ) return clob
  as
    l_obj json_object_t;
  begin
    if p_run_context is null then
      return null;
    end if;

    begin
      l_obj := json_object_t.parse(p_run_context);
    exception
      when others then -- @dblinter ignore(g-5030, g-5040): a run context that is no JSON object only means there is nothing to attribute
        return null;
    end;

    if l_obj is null then
      return null;
    end if;

    l_obj.remove(uc_ai.c_run_context_key);

    if l_obj.get_size = 0 then
      return null;
    end if;

    return l_obj.to_clob;
  end clean_run_context;

  function duration_ms(
    p_started in timestamp with time zone
  ) return number
  as
    l_diff interval day(9) to second(6) := systimestamp - p_started;
  begin
    return round(
      ( extract(day from l_diff) * 86400
      + extract(hour from l_diff) * 3600
      + extract(minute from l_diff) * 60
      + extract(second from l_diff)
      ) * 1000
    );
  end duration_ms;

  procedure insert_row(
    p_row in uc_ai_usage_log%rowtype
  )
  as
  begin
    insert into uc_ai_usage_log (
      call_type
    , provider
    , model
    , input_tokens
    , output_tokens
    , reasoning_tokens
    , total_tokens
    , pages
    , audio_seconds
    , finish_reason
    , duration_ms
    , status
    , error_code
    , agent_code
    , agent_execution_id
    , session_id
    , request_id
    , run_context
    ) values (
      p_row.call_type
    , p_row.provider
    , p_row.model
    , p_row.input_tokens
    , p_row.output_tokens
    , p_row.reasoning_tokens
    , p_row.total_tokens
    , p_row.pages
    , p_row.audio_seconds
    , p_row.finish_reason
    , p_row.duration_ms
    , p_row.status
    , p_row.error_code
    , p_row.agent_code
    , p_row.agent_execution_id
    , p_row.session_id
    , p_row.request_id
    , p_row.run_context
    );
  end insert_row;

  procedure insert_row_autonomous(
    p_row in uc_ai_usage_log%rowtype
  )
  as
    -- @dblinter ignore(g-3330): the autonomous transaction is the feature: the row of a call the provider charged for must survive a rollback of the caller
    pragma autonomous_transaction;
  begin
    insert_row(p_row);
    commit;
  exception
    when others then
      rollback;
      raise;
  end insert_row_autonomous;

  procedure log_call(
    p_settings   in uc_ai_settings.t_settings
  , p_call_type  in varchar2
  , p_provider   in varchar2
  , p_model      in varchar2
  , p_started    in timestamp with time zone
  , p_result     in json_object_t default null
  , p_error_code in number default null
  , p_request_id in varchar2 default null
  )
  as
    c_scope constant uc_ai_logger.scope := c_scope_prefix || 'log_call';
    l_mode  varchar2(20 char);
    l_row   uc_ai_usage_log%rowtype;
    l_usage json_object_t;
  begin
    -- null (nothing configured) means autonomous; only 'off' turns the log off
    l_mode := coalesce(lower(p_settings.usage_log), uc_ai.c_usage_log_autonomous);
    if l_mode not in (uc_ai.c_usage_log_autonomous, uc_ai.c_usage_log_transaction) then
      return;
    end if;

    l_row.call_type          := p_call_type;
    l_row.provider           := p_provider;
    l_row.model              := p_model;
    l_row.duration_ms        := duration_ms(p_started);
    l_row.status             := case when p_error_code is null then 'success' else 'error' end;
    l_row.error_code         := p_error_code;
    l_row.agent_code         := p_settings.ctx_agent_code;
    l_row.agent_execution_id := p_settings.ctx_exec_id;
    l_row.session_id         := p_settings.ctx_session_id;
    l_row.request_id         := p_request_id;
    l_row.run_context        := clean_run_context(p_settings.usage_run_context);

    if p_result is not null then
      -- ocr, decide and transcribe report the model they used when the caller passed none
      if l_row.model is null and p_result.has('model') and p_result.get('model').is_string then
        l_row.model := p_result.get_string('model');
      end if;

      if p_result.has('finish_reason') and p_result.get('finish_reason').is_string then
        l_row.finish_reason := p_result.get_string('finish_reason');
      end if;

      if p_result.has('usage') and p_result.get('usage').is_object then
        l_usage := p_result.get_object('usage');
        -- the JSON usage of generate_text and embed says prompt_tokens, ocr and decide input_tokens
        l_row.input_tokens      := coalesce(number_of(l_usage, 'prompt_tokens'), number_of(l_usage, 'input_tokens'));
        l_row.output_tokens     := coalesce(number_of(l_usage, 'completion_tokens'), number_of(l_usage, 'output_tokens'));
        l_row.reasoning_tokens  := number_of(l_usage, 'reasoning_tokens');
        l_row.pages             := number_of(l_usage, 'pages');
        l_row.audio_seconds     := number_of(l_usage, 'audio_seconds');
        l_row.total_tokens      := coalesce(
                                     number_of(l_usage, 'total_tokens')
                                   , case
                                       when l_row.input_tokens is not null and l_row.output_tokens is not null
                                       then l_row.input_tokens + l_row.output_tokens
                                     end
                                   );
      end if;
    end if;

    if l_mode = uc_ai.c_usage_log_autonomous then
      insert_row_autonomous(l_row);
    else
      insert_row(l_row);
    end if;
  exception
    when others then -- @dblinter ignore(g-5030): a failed log row must never break the provider call it describes
      begin
        uc_ai_logger.log_error(
          'Could not write the usage log row'
        , c_scope
        , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );
      exception
        when others then -- @dblinter ignore(G-5040): Logger can fail for the same reason (full tablespace); the call still returns
          null;
      end;
  end log_call;

  procedure purge(
    p_older_than in timestamp
  )
  as
  begin
    delete from uc_ai_usage_log
     where created_at < p_older_than;
  end purge;

end uc_ai_usage_api;
/
