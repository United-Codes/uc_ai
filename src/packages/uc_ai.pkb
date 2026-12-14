create or replace package body uc_ai as

  c_scope_prefix           constant varchar2(31 char) := lower($$plsql_unit) || '.';
  c_default_max_tool_calls constant pls_integer := 10;

  -- Current execution context (see uc_ai.t_exec_context). Session-scoped and set
  -- by the agent layer around a run; null outside an agent execution.
  -- @dblinter ignore(g-7230): allow use of global variables
  g_exec_context t_exec_context;

  -- Shared dispatch for all generate_text overloads. The caller builds the
  -- settings record (from globals or from a JSON config) and hands it in; this
  -- routes to the provider, threading the record so a nested call cannot corrupt
  -- this call's in-flight configuration.
  function dispatch_generate_text (
    p_messages              in json_array_t
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_max_tool_calls        in pls_integer
  , p_response_json_schema  in json_object_t
  -- @dblinter ignore(g-7440): the settings record must round-trip through this dispatch, so in out is intentional
  -- @dblinter ignore(g-9110): kept as p_settings for consistency with the providers, where the same record is passed in
  , p_settings              in out nocopy uc_ai_settings.t_settings
  ) return json_object_t
  as
    l_result     json_object_t;
    l_started    timestamp with time zone := systimestamp;
    l_request_id varchar2(32 char);
  begin
    -- assign a fresh correlation id for this AI call; used by fire_event to gate emission
    g_request_id := rawtohex(sys_guid());
    l_request_id := g_request_id;

    -- Tool approval: a history can hold the placeholder of a call that waited for the
    -- decision of the user. Every provider gets its messages from here, so this is the
    -- one place that patches the placeholders (in place) before a provider converts
    -- the history. A run without a session has no request to apply. When the history
    -- holds no placeholder this only reads the messages.
    if p_settings.ctx_session_id is not null and p_messages is not null and p_messages.get_size > 0 then
      uc_ai_tool_approval.apply_decisions(
        p_messages => p_messages
      , p_settings => p_settings
      );
    end if;

    case p_provider
      when c_provider_openai then
        l_result := uc_ai_openai.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_anthropic then
        l_result := uc_ai_anthropic.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_google then
        l_result := uc_ai_google.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_ollama then
        l_result := uc_ai_ollama.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_oci then
        if p_response_json_schema is not null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_structured_unsupported
          , p_scope      => c_scope_prefix || 'generate_text'
          , p0           => p_provider
          );
        else
          l_result := uc_ai_oci.generate_text(
            p_messages       => p_messages
          , p_model          => p_model
          , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
          , p_settings       => p_settings
          );
        end if;
      when c_provider_xai then
        -- xAI delegates to the OpenAI implementation with its own endpoint/provider.
        -- Set them on the settings record instead of mutating globals.
        p_settings.base_url          := 'https://api.x.ai/v1';
        p_settings.provider_override := c_provider_xai;
        l_result := uc_ai_openai.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_openrouter then
        p_settings.base_url          := 'https://openrouter.ai/api/v1';
        p_settings.provider_override := c_provider_openrouter;
        l_result := uc_ai_openai.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_zai then
        -- Z.ai only supports response_format json_object, not json_schema
        if p_response_json_schema is not null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_structured_unsupported
          , p_scope      => c_scope_prefix || 'generate_text'
          , p0           => p_provider
          );
        end if;
        -- Z.ai (GLM) delegates to the OpenAI implementation (Chat Completions API).
        p_settings.base_url          := 'https://api.z.ai/api/paas/v4';
        p_settings.provider_override := c_provider_zai;
        l_result := uc_ai_openai.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      when c_provider_mistral then
        p_settings.base_url          := 'https://api.mistral.ai/v1';
        p_settings.provider_override := c_provider_mistral;
        l_result := uc_ai_openai.generate_text(
          p_messages       => p_messages
        , p_model          => p_model
        , p_max_tool_calls => coalesce(p_max_tool_calls, p_settings.max_tool_calls, c_default_max_tool_calls)
        , p_schema         => p_response_json_schema
        , p_settings       => p_settings
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_unknown_provider
        , p_scope      => c_scope_prefix || 'generate_text'
        , p0           => p_provider
        );
    end case;

    fire_event(c_event_response_complete, l_result);
    g_request_id := null;

    -- one usage row per call, with the usage summed over all tool-loop round trips
    uc_ai_usage_api.log_call(
      p_settings   => p_settings
    , p_call_type  => 'generate_text'
    , p_provider   => p_provider
    , p_model      => p_model
    , p_started    => l_started
    , p_result     => l_result
    , p_request_id => l_request_id
    );

    return l_result;
  exception
    when others then
      -- the provider may have charged for the call, so an error is logged too.
      -- sqlcode is read first: nothing between here and the re-raise may change it.
      uc_ai_usage_api.log_call(
        p_settings   => p_settings
      , p_call_type  => 'generate_text'
      , p_provider   => p_provider
      , p_model      => p_model
      , p_started    => l_started
      , p_error_code => sqlcode
      , p_request_id => l_request_id
      );
      raise;
  end dispatch_generate_text;

  function generate_text (
    p_messages              in json_array_t
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t
  as
    -- Snapshot the config globals once; thread the record to the provider so a
    -- nested agent execution cannot corrupt this call's in-flight configuration.
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings := uc_ai_settings.build_from_globals(
                    p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    return dispatch_generate_text(
      p_messages             => p_messages
    , p_provider             => p_provider
    , p_model                => p_model
    , p_max_tool_calls       => p_max_tool_calls
    , p_response_json_schema => p_response_json_schema
    , p_settings             => l_settings
    );
  end generate_text;

  function generate_text (
    p_messages              in json_array_t
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_config                in json_object_t
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t
  as
    -- Derive this call's configuration straight from the JSON config, without
    -- reading or mutating any global.
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings := uc_ai_settings.build_from_config(
                    p_config      => p_config
                  , p_provider    => p_provider
                  , p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    return dispatch_generate_text(
      p_messages             => p_messages
    , p_provider             => p_provider
    , p_model                => p_model
    , p_max_tool_calls       => p_max_tool_calls
    , p_response_json_schema => p_response_json_schema
    , p_settings             => l_settings
    );
  end generate_text;

  function generate_text (
    p_user_prompt           in clob
  , p_system_prompt         in clob default null
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t
  as
    l_messages json_array_t;
  begin
    -- Build message array
    l_messages := json_array_t();
    
    -- Add system message if provided
    if p_system_prompt is not null then
      l_messages.append(uc_ai_message_api.create_system_message(p_system_prompt));
    end if;
    
    -- Add user message
    l_messages.append(uc_ai_message_api.create_simple_user_message(p_user_prompt));
    
    -- Call the main generate_text function with the message array
    return generate_text(
      p_messages              => l_messages
    , p_provider              => p_provider
    , p_model                 => p_model
    , p_max_tool_calls        => p_max_tool_calls
    , p_response_json_schema  => p_response_json_schema
    , p_run_context           => p_run_context
    );
  end generate_text;

  function generate_text (
    p_user_prompt           in clob
  , p_system_prompt         in clob default null
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_config                in json_object_t
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t
  as
    l_messages json_array_t;
  begin
    -- Build message array
    l_messages := json_array_t();

    if p_system_prompt is not null then
      l_messages.append(uc_ai_message_api.create_system_message(p_system_prompt));
    end if;

    l_messages.append(uc_ai_message_api.create_simple_user_message(p_user_prompt));

    -- Route through the config-driven message overload.
    return generate_text(
      p_messages              => l_messages
    , p_provider              => p_provider
    , p_model                 => p_model
    , p_config                => p_config
    , p_max_tool_calls        => p_max_tool_calls
    , p_response_json_schema  => p_response_json_schema
    , p_run_context           => p_run_context
    );
  end generate_text;

  -- Shared dispatch for the embed and generate_embeddings overloads. The caller builds the
  -- settings record (from globals or from a JSON config) and hands it in.
  function dispatch_embed (
    p_input    in json_array_t
  , p_provider in provider_type
  , p_model    in model_type
  -- @dblinter ignore(g-7440): the settings record must round-trip through this dispatch, so in out is intentional
  -- @dblinter ignore(g-9110): kept as p_settings for consistency with the providers, where the same record is passed in
  , p_settings in out nocopy uc_ai_settings.t_settings
  ) return json_object_t
  as
    l_result  json_object_t;
    l_started timestamp with time zone := systimestamp;
  begin
    case p_provider
      when c_provider_openai then
        l_result := uc_ai_openai.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      when c_provider_google then
        l_result := uc_ai_google.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      when c_provider_oci then
        l_result := uc_ai_oci.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      when c_provider_ollama then
        l_result := uc_ai_ollama.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      when c_provider_openrouter then
        p_settings.base_url          := 'https://openrouter.ai/api/v1';
        p_settings.provider_override := c_provider_openrouter;
        l_result := uc_ai_openai.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      when c_provider_mistral then
        p_settings.base_url          := 'https://api.mistral.ai/v1';
        p_settings.provider_override := c_provider_mistral;
        l_result := uc_ai_openai.generate_embeddings(
          p_input => p_input
        , p_model => p_model
        , p_settings => p_settings
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_unknown_provider
        , p_scope      => c_scope_prefix || 'embed'
        , p0           => p_provider
        );

    end case;

    l_result.put('provider', p_provider);
    l_result.put('model', p_model);

    uc_ai_usage_api.log_call(
      p_settings  => p_settings
    , p_call_type => 'embed'
    , p_provider  => p_provider
    , p_model     => p_model
    , p_started   => l_started
    , p_result    => l_result
    );

    return l_result;
  exception
    when others then
      uc_ai_usage_api.log_call(
        p_settings   => p_settings
      , p_call_type  => 'embed'
      , p_provider   => p_provider
      , p_model      => p_model
      , p_started    => l_started
      , p_error_code => sqlcode
      );
      raise;
  end dispatch_embed;

  function embed (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings := uc_ai_settings.build_from_globals;
  begin
    return dispatch_embed(
      p_input    => p_input
    , p_provider => p_provider
    , p_model    => p_model
    , p_settings => l_settings
    );
  end embed;

  function embed (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  , p_config in json_object_t
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings := uc_ai_settings.build_from_config(
                    p_config      => p_config
                  , p_provider    => p_provider
                  , p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    return dispatch_embed(
      p_input    => p_input
    , p_provider => p_provider
    , p_model    => p_model
    , p_settings => l_settings
    );
  end embed;

  function generate_embeddings (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  ) return json_array_t
  as
  begin
    return embed(
      p_input    => p_input
    , p_provider => p_provider
    , p_model    => p_model
    ).get_array('embeddings');
  end generate_embeddings;

  function generate_embeddings (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  , p_config in json_object_t
  , p_run_context in json_object_t default null
  ) return json_array_t
  as
  begin
    return embed(
      p_input       => p_input
    , p_provider    => p_provider
    , p_model       => p_model
    , p_config      => p_config
    , p_run_context => p_run_context
    ).get_array('embeddings');
  end generate_embeddings;

  -- Shared by both ocr overloads: runs the OCR call and writes the usage row.
  function run_ocr (
    p_document   in blob
  , p_url        in varchar2
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type
  , p_options    in json_object_t
  , p_run_context in json_object_t
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings;
    l_started  timestamp with time zone := systimestamp;
    l_result   json_object_t;
  begin
    l_settings := uc_ai_settings.build_from_globals(
                    p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    l_result := uc_ai_ocr.ocr(
      p_document   => p_document
    , p_url        => p_url
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_settings   => l_settings
    );

    uc_ai_usage_api.log_call(
      p_settings  => l_settings
    , p_call_type => 'ocr'
    , p_provider  => p_provider
    , p_model     => p_model
    , p_started   => l_started
    , p_result    => l_result
    );

    return l_result;
  exception
    when others then
      uc_ai_usage_api.log_call(
        p_settings   => l_settings
      , p_call_type  => 'ocr'
      , p_provider   => p_provider
      , p_model      => p_model
      , p_started    => l_started
      , p_error_code => sqlcode
      );
      raise;
  end run_ocr;

  function ocr (
    p_document   in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
  begin
    return run_ocr(
      p_document   => p_document
    , p_url        => null
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_run_context => p_run_context
    );
  end ocr;

  function ocr (
    p_url        in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
  begin
    return run_ocr(
      p_document   => null
    , p_url        => p_url
    , p_media_type => null
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_run_context => p_run_context
    );
  end ocr;

  function ocr_text (
    p_document   in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return clob
  as
  begin
    return ocr(
      p_document   => p_document
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_run_context => p_run_context
    ).get_clob('markdown');
  end ocr_text;

  function transcribe (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings;
    l_started  timestamp with time zone := systimestamp;
    l_result   json_object_t;
  begin
    l_settings := uc_ai_settings.build_from_globals(
                    p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    l_result := uc_ai_transcription.transcribe(
      p_audio      => p_audio
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_settings   => l_settings
    );

    uc_ai_usage_api.log_call(
      p_settings  => l_settings
    , p_call_type => 'transcribe'
    , p_provider  => p_provider
    , p_model     => p_model
    , p_started   => l_started
    , p_result    => l_result
    );

    return l_result;
  exception
    when others then
      uc_ai_usage_api.log_call(
        p_settings   => l_settings
      , p_call_type  => 'transcribe'
      , p_provider   => p_provider
      , p_model      => p_model
      , p_started    => l_started
      , p_error_code => sqlcode
      );
      raise;
  end transcribe;

  function transcribe_text (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return clob
  as
  begin
    return transcribe(
      p_audio      => p_audio
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_run_context => p_run_context
    ).get_clob('text');
  end transcribe_text;

  function decide (
    p_state     in clob
  , p_questions in json_object_t
  , p_provider  in provider_type
  , p_model     in model_type default null
  , p_files     in json_array_t default null
  , p_options   in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings;
    l_started  timestamp with time zone := systimestamp;
    l_result   json_object_t;
  begin
    l_settings := uc_ai_settings.build_from_globals(
                    p_run_context => case
                                       when p_run_context is not null
                                       then p_run_context.to_clob
                                     end
                  );
    l_result := uc_ai_decisions.decide(
      p_state     => p_state
    , p_questions => p_questions
    , p_provider  => p_provider
    , p_model     => p_model
    , p_files     => p_files
    , p_options   => p_options
    , p_settings  => l_settings
    );

    uc_ai_usage_api.log_call(
      p_settings  => l_settings
    , p_call_type => 'decide'
    , p_provider  => p_provider
    , p_model     => p_model
    , p_started   => l_started
    , p_result    => l_result
    );

    return l_result;
  exception
    when others then
      uc_ai_usage_api.log_call(
        p_settings   => l_settings
      , p_call_type  => 'decide'
      , p_provider   => p_provider
      , p_model      => p_model
      , p_started    => l_started
      , p_error_code => sqlcode
      );
      raise;
  end decide;

  procedure reset_globals
  as
  begin
    -- @dblinter ignore(g-2135)

    -- Reset uc_ai global variables
    g_base_url := null;
    g_enable_reasoning := false;
    g_reasoning_level := null;
    g_enable_tools := false;
    g_enable_programmatic_tools := false;
    g_tool_tags := apex_t_varchar2();
    g_apex_web_credential := null;
    g_provider_override := null;
    g_max_tool_calls := null;
    g_transfer_timeout := null;
    g_usage_log := null;
    g_extra_headers.delete();
    g_extra_body := null;
    g_provider_tools := null;
    g_request_id := null;
    g_callback_fatal := false;
    -- g_event_callback intentionally preserved (long-lived registration)

    -- Reset OpenAI global variables
    uc_ai_openai.g_reasoning_effort := 'low';
    uc_ai_openai.g_apex_web_credential := null;
    uc_ai_openai.g_use_responses_api := true;

    -- Reset shared Responses API global variables
    uc_ai_responses_api.g_base_url := null;
    uc_ai_responses_api.g_reasoning_effort := null;
    uc_ai_responses_api.g_reasoning_summary := null;
    uc_ai_responses_api.g_text_verbosity := 'medium';
    uc_ai_responses_api.g_store_responses := false;
    uc_ai_responses_api.g_include_encrypted_reasoning := false;
    uc_ai_responses_api.g_apex_web_credential := null;
    uc_ai_responses_api.g_skip_auth := false;

    -- Reset Anthropic global variables
    uc_ai_anthropic.g_max_tokens := 8192;
    uc_ai_anthropic.g_reasoning_budget_tokens := null;
    uc_ai_anthropic.g_apex_web_credential := null;

    -- Reset Google global variables
    uc_ai_google.g_reasoning_budget := null;
    uc_ai_google.g_apex_web_credential := null;
    uc_ai_google.g_embedding_task_type := 'SEMANTIC_SIMILARITY';
    uc_ai_google.g_embedding_output_dimensions := 1536;

    -- Reset Ollama global variables
    uc_ai_ollama.g_apex_web_credential := null;
    uc_ai_ollama.g_use_responses_api := true;

    -- Reset OCI global variables
    uc_ai_oci.g_compartment_id := null;
    uc_ai_oci.g_serving_type := 'ON_DEMAND';
    uc_ai_oci.g_endpoint_id := null;
    uc_ai_oci.g_region := 'us-ashburn-1';
    uc_ai_oci.g_apex_web_credential := null;
    uc_ai_oci.g_use_responses_api := true;
    uc_ai_oci.g_max_tokens := 4096;

    -- Reset xAI global variables
    uc_ai_xai.g_reasoning_effort := 'low';
    uc_ai_xai.g_apex_web_credential := null;

    -- Reset OpenRouter global variables
    uc_ai_openrouter.g_reasoning_effort := 'low';
    uc_ai_openrouter.g_apex_web_credential := null;

    -- Reset Mistral global variables
    uc_ai_mistral.g_apex_web_credential := null;

    -- Reset Z.ai global variables
    uc_ai_zai.g_reasoning_effort := null;
    uc_ai_zai.g_apex_web_credential := null;

    -- Reset TypeSafe global variables
    uc_ai_typesafe.g_apex_web_credential := null;
  end reset_globals;

  procedure set_event_callback(p_proc_name in varchar2)
  as
  begin
    if p_proc_name is null then
      g_event_callback := null;
    else
      -- validates SCHEMA.PACKAGE.PROCEDURE syntax; raises ORA-44003 on bad input
      g_event_callback := sys.dbms_assert.qualified_sql_name(p_proc_name);
    end if;
  end set_event_callback;

  procedure clear_event_callback
  as
  begin
    g_event_callback := null;
  end clear_event_callback;

  function run_context_value(
    p_run_context in clob
  , p_key         in varchar2
  ) return varchar2
  as
    c_scope constant varchar2(60 char) := c_scope_prefix || 'run_context_value';
    l_obj json_object_t;
    l_el  json_element_t;
    l_val clob;
  begin
    if p_run_context is null or p_key is null then
      return null;
    end if;

    begin
      l_obj := json_object_t.parse(p_run_context);
    exception
      when others then -- @dblinter ignore(g-5030): a malformed bag must not break a tool call or a memory read
        uc_ai_logger.log_warn('Run context is not a JSON object, ignoring it', c_scope,
          sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
        return null;
    end;

    if l_obj is null or not l_obj.has(p_key) then
      return null;
    end if;

    l_el := l_obj.get(p_key);
    if l_el is null or l_el.is_null then
      return null;
    end if;

    -- to_clob, not to_string: to_string puts a string element back in its JSON
    -- quotes and raises once a value passes the varchar2 limit, while to_clob
    -- gives the plain text of a scalar and the serialization of an object or an
    -- array. The result is capped at 4000 characters, the width every consumer
    -- holds it in (the conflict check in uc_ai_agents_api, the memory store key
    -- in the Pro layer). A run context identifies something; it is not a place
    -- to carry a document.
    l_val := l_el.to_clob;
    return sys.dbms_lob.substr(l_val, 4000, 1);
  end run_context_value;

  function get_exec_context return t_exec_context
  as
  begin
    return g_exec_context;
  end get_exec_context;

  procedure set_exec_context(p_context in t_exec_context)
  as
  begin
    g_exec_context := p_context;
  end set_exec_context;

  procedure clear_exec_context
  as
    l_empty t_exec_context;
  begin
    g_exec_context := l_empty;
  end clear_exec_context;

  procedure fire_event(
    p_event_type in varchar2
  , p_event_data in json_object_t
  )
  as
    c_scope constant varchar2(60 char) := c_scope_prefix || 'fire_event';
    l_payload clob;
    l_stmt    varchar2(32767 char);
  begin
    if g_request_id is null or g_event_callback is null then
      return;
    end if;

    -- serialize to CLOB: json_object_t is a PL/SQL type and cannot be bound via execute immediate.
    -- The CLOB is also safe for the callback to persist or forward (no lifecycle concern).
    l_payload := p_event_data.to_clob();

    l_stmt := 'begin ' || g_event_callback || '(:1, :2, :3); end;';
    execute immediate l_stmt
      using in g_request_id, in p_event_type, in l_payload;
  exception
    when others then
      uc_ai_logger.log_error(
        p_text  => 'Event callback failed: ' || sqlerrm
      , p_scope => c_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      if g_callback_fatal then
        raise;
      end if;
  end fire_event;

end uc_ai;
/
