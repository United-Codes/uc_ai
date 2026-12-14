create or replace package body uc_ai_openai as 

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';
  c_api_url constant varchar2(255 char) := 'https://api.openai.com/v1';
  c_api_generate_text_path constant varchar2(255 char) := '/chat/completions';
  c_api_generate_embeddings_path constant varchar2(255 char) := '/embeddings';

  -- Per-call conversation state (tool-call count, message history, final message,
  -- token counters) is threaded as run-state/message parameters, not package
  -- globals, so nested calls do not corrupt each other.

  -- Chat API reference: https://platform.openai.com/docs/api-reference/chat/create


  function get_generate_text_url(
    p_settings in uc_ai_settings.t_settings
  ) return varchar2
  as
  begin
    if p_settings.base_url is not null then
      return rtrim(p_settings.base_url, '/') || c_api_generate_text_path;
    end if;

    return c_api_url || c_api_generate_text_path;
  end get_generate_text_url;

  function get_generate_embeddings_url(
    p_settings in uc_ai_settings.t_settings
  ) return varchar2
  as
  begin
    if p_settings.base_url is not null then
      return rtrim(p_settings.base_url, '/') || c_api_generate_embeddings_path;
    end if;

    return c_api_url || c_api_generate_embeddings_path;
  end get_generate_embeddings_url;

  /*
   * Reads the text of an assistant message into po_text. Most OpenAI-compatible
   * providers send "content" as a string, which is passed on unchanged. Mistral
   * reasoning models (mistral-large-4) send an array of chunks instead:
   *   [{"type":"thinking","thinking":[{"type":"text","text":"..."}],"closed":true}
   *   ,{"type":"text","text":"..."}]
   * get_clob('content') returns NULL for an array, so the answer was lost. The
   * text chunks are joined into po_text; the thinking text goes to
   * po_reasoning. Other chunk types (references, images) carry no answer text
   * and are skipped.
   */
  procedure read_message_content(
    p_message      in json_object_t
  , po_text        out nocopy clob
  , po_reasoning   out nocopy clob
  )
  as
    l_chunks   json_array_t;
    l_chunk    json_object_t;
    l_inner    json_array_t;
    l_item     json_object_t;

    -- get_clob on a JSON null returns the literal string 'null', so only a
    -- string value counts as text
    function string_member(
      p_object in json_object_t
    , p_key    in varchar2
    ) return clob
    as
    begin
      if p_object.has(p_key) and p_object.get(p_key).is_string then
        return p_object.get_clob(p_key);
      end if;
      return null;
    end string_member;
  begin
    po_text := null;
    -- Z.ai (GLM) sends its thinking in a separate reasoning_content string
    po_reasoning := string_member(p_message, 'reasoning_content');
    if not p_message.has('content') or p_message.get('content').is_null then
      return;
    end if;
    if not p_message.get('content').is_array then
      po_text := p_message.get_clob('content');
      return;
    end if;

    l_chunks := p_message.get_array('content');
    <<chunks_loop>>
    for i in 0 .. l_chunks.get_size - 1 loop
      if l_chunks.get(i).is_object then
        l_chunk := treat(l_chunks.get(i) as json_object_t);
        case l_chunk.get_string('type')
          when 'text' then
            po_text := po_text || string_member(l_chunk, 'text');
          when 'thinking' then
            if l_chunk.has('thinking') and l_chunk.get('thinking').is_array then
              l_inner := l_chunk.get_array('thinking');
              <<thinking_loop>>
              for j in 0 .. l_inner.get_size - 1 loop
                if l_inner.get(j).is_object then
                  l_item := treat(l_inner.get(j) as json_object_t);
                  po_reasoning := po_reasoning || string_member(l_item, 'text');
                end if;
              end loop thinking_loop;
            else
              po_reasoning := po_reasoning || string_member(l_chunk, 'thinking');
            end if;
          else
            null;
        end case;
      end if;
    end loop chunks_loop;
  end read_message_content;

  procedure process_text_message(
    p_message         in json_object_t
  -- @dblinter ignore(g-7170): in out kept for a uniform signature across the state-accumulator helper family
  , pio_state         in out nocopy uc_ai_settings.t_run_state
  , pio_norm_messages in out nocopy json_array_t
  )
  as
    l_content clob;
    l_provider_options json_object_t;
    l_lm_text_content  json_object_t;
    l_assistant_message json_object_t;
    l_arr json_array_t;
    l_reasoning clob;
  begin
    read_message_content(p_message, l_content, l_reasoning);

    -- Reasoning first, as the model produced it. create_reasoning_content and
    -- create_text_content fire their events on creation, so building the text part
    -- first would report the answer before the thinking that led to it.
    l_arr := json_array_t();
    if l_reasoning is not null then
      l_arr.append(uc_ai_message_api.create_reasoning_content(p_text => l_reasoning));
    end if;

    -- Must clone: the message object is already referenced by the raw conversation
    -- history sent to the provider, so stripping keys from it in place would
    -- mutate what gets sent on the next turn.
    l_provider_options := p_message.clone();
    l_provider_options.remove('role');
    l_provider_options.remove('content');

    l_lm_text_content := uc_ai_message_api.create_text_content(
      p_text             => l_content
    , p_provider_options => l_provider_options
    );

    l_arr.append(l_lm_text_content);
    l_assistant_message := uc_ai_message_api.create_assistant_message(
      p_content => l_arr
    );

    pio_state.final_message := l_content;
    pio_norm_messages.append(l_assistant_message);
  end process_text_message;



  /*
   * Convert standardized Language Model messages to OpenAI format
   * Returns OpenAI-compatible messages array that can be sent directly to OpenAI API
   */
  function convert_lm_messages_to_openai(
    p_lm_messages       in json_array_t
  , p_provider_override in uc_ai.provider_type default null
  ) return json_array_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'convert_lm_messages_to_openai';
    l_openai_messages json_array_t := json_array_t();
    l_lm_message json_object_t;
    l_openai_message json_object_t;
    l_role varchar2(255 char);
    l_content json_array_t;
    l_new_content json_array_t;
    l_content_item json_object_t;
    l_new_content_item json_object_t;
    l_temp_obj json_object_t;
    l_content_type varchar2(255 char);
    l_tool_calls json_array_t;
    l_tool_call json_object_t;
    l_function json_object_t;
    l_text_content clob;
  begin
    uc_ai_logger.log('Converting ' || p_lm_messages.get_size || ' LM messages to OpenAI format', l_scope);

    <<message_loop>>
    for i in 0 .. p_lm_messages.get_size - 1
    loop
      l_lm_message := treat(p_lm_messages.get(i) as json_object_t);
      l_role := l_lm_message.get_string('role');
      l_openai_message := json_object_t();
      l_openai_message.put('role', l_role);

      case l_role
        when 'system' then
          -- System message: content is directly a string
          l_openai_message.put('content', l_lm_message.get_clob('content'));

        when 'user' then
          -- User message: extract text from content array
          l_content := l_lm_message.get_array('content');
          l_text_content := null;

          l_new_content := json_array_t();

          <<user_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            l_content_item := treat(l_content.get(j) as json_object_t);
            l_content_type := l_content_item.get_string('type');
            
            case l_content_type
              when 'text' then
                if l_text_content is null then
                  l_text_content := l_content_item.get_clob('text');
                else
                  l_text_content := l_text_content || l_content_item.get_clob('text');
                end if;

                l_new_content_item := json_object_t();
                l_new_content_item.put('type', 'text');
                l_new_content_item.put('text', l_content_item.get_clob('text'));
                l_new_content.append(l_new_content_item);
              when 'file' then
                 declare
                  l_data      clob;
                  l_mime_type varchar2(4000 char);
                  l_filename  varchar2(4000 char);
                  l_image_url json_object_t;
                begin
                  l_data := l_content_item.get_clob('data');
                  l_mime_type := l_content_item.get_string('mediaType');
                  l_filename := l_content_item.get_string('filename');
                  l_new_content_item := json_object_t();

                  -- PDF doc: https://platform.openai.com/docs/guides/pdf-files?api-mode=responses#base64-encoded-files
                  if l_mime_type = 'application/pdf' and p_provider_override = uc_ai.c_provider_mistral then
                    -- Mistral has no OpenAI-style file part; PDFs are document_url parts
                    -- https://docs.mistral.ai/capabilities/document_ai/basic_ocr/
                    l_new_content_item.put('type', 'document_url');
                    l_new_content_item.put('document_url', 'data:application/pdf;base64,' || l_data);
                  elsif l_mime_type = 'application/pdf' then
                    l_new_content_item.put('type', 'file');

                    l_temp_obj := json_object_t();
                    l_temp_obj.put('filename', l_filename);
                    l_temp_obj.put('file_data', 'data:application/pdf;base64,' ||  l_data);
                    l_new_content_item.put('file', l_temp_obj);

                  -- img doc: https://platform.openai.com/docs/guides/images-vision?api-mode=responses&format=base64-encoded#analyze-images
                  elsif l_mime_type in ('image/jpeg', 'image/png', 'image/gif', 'image/webp') then
                    l_new_content_item.put('type', 'image_url');
                    l_image_url := json_object_t();
                    l_image_url.put('url', 'data:' || l_mime_type || ';base64,' || l_data);
                    l_new_content_item.put('image_url', l_image_url);
                  else
                    uc_ai_error.raise_error(
                      p_error_code => uc_ai_error.c_err_unhandled_format
                    , p_scope      => l_scope
                    , p0           => 'file type'
                    , p1           => l_mime_type
                    , p_extra      => l_content_item.stringify
                    );
                  end if;

                  l_new_content.append(l_new_content_item);
                end;
              else
                uc_ai_error.raise_error(
                  p_error_code => uc_ai_error.c_err_unsupported_content
                , p_scope      => l_scope
                , p0           => l_content_type
                , p_extra      => l_content_item.stringify
                );
            end case;
          end loop user_content_loop;
          
          l_openai_message.put('content', l_new_content);

        when 'assistant' then
          -- Assistant message: can have text content and/or tool calls
          l_content := l_lm_message.get_array('content');
          l_tool_calls := json_array_t();
          l_text_content := null;
          
          <<assistant_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            l_content_item := treat(l_content.get(j) as json_object_t);
            l_content_type := l_content_item.get_string('type');
            
            case l_content_type
              when 'text' then
                if l_text_content is null then
                  l_text_content := l_content_item.get_clob('text');
                else
                  l_text_content := l_text_content || l_content_item.get_clob('text');
                end if;
              when 'tool_call' then
                -- Convert tool call to OpenAI format
                l_tool_call := json_object_t();
                l_tool_call.put('id', l_content_item.get_string('toolCallId'));
                l_tool_call.put('type', 'function');
                
                l_function := json_object_t();
                l_function.put('name', l_content_item.get_string('toolName'));
                l_function.put('arguments', l_content_item.get_clob('args'));
                
                l_tool_call.put('function', l_function);
                l_tool_calls.append(l_tool_call);
              else
                null; -- Skip unknown content types
            end case;
          end loop assistant_content_loop;
          
          l_openai_message.put('content', l_text_content);
          
          -- Add tool calls if any
          if l_tool_calls.get_size > 0 then
            l_openai_message.put('tool_calls', l_tool_calls);
          end if;

        when 'tool' then
          -- Tool message: convert tool results to OpenAI tool message format
          l_content := l_lm_message.get_array('content');
          
          <<tool_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            l_content_item := treat(l_content.get(j) as json_object_t);
            l_content_type := l_content_item.get_string('type');
            
            if l_content_type = 'tool_result' then
              -- Create separate OpenAI tool message for each result
              declare
                l_tool_message json_object_t := json_object_t();
              begin
                l_tool_message.put('role', 'tool');
                l_tool_message.put('content', l_content_item.get_clob('result'));
                l_tool_message.put('tool_call_id', l_content_item.get_string('toolCallId'));
                
                -- For OpenAI, we add each tool result as a separate message
                l_openai_messages.append(l_tool_message);
              end;
            end if;
          end loop tool_content_loop;

        else
          uc_ai_logger.log_warn('Unknown message role: ' || l_role, l_scope);
          -- Add the message as-is for unknown types
          l_openai_messages.append(l_openai_message);
      end case;

      -- Add the converted message to the result array (except for tool messages which are handled separately)
      if l_role != 'tool' then
        l_openai_messages.append(l_openai_message);
      end if;
    end loop message_loop;

    uc_ai_logger.log('Converted to ' || l_openai_messages.get_size || ' OpenAI messages', l_scope);
    return l_openai_messages;

  exception
    when others then
      uc_ai_logger.log_error('Error converting LM messages to OpenAI format', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end convert_lm_messages_to_openai;



  procedure internal_generate_text (
    pio_messages      in out nocopy json_array_t
  , p_max_tool_calls  in pls_integer
  , p_input_obj       in json_object_t
  , pio_result        in out nocopy json_object_t
  , p_settings        in uc_ai_settings.t_settings
  , pio_state         in out nocopy uc_ai_settings.t_run_state
  , pio_norm_messages in out nocopy json_array_t
  )
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'internal_generate_text';
    l_message      json_object_t;
    l_input_obj    json_object_t;
    l_url          varchar2(4000 char);

    l_resp      clob;
    l_resp_json json_object_t;
    l_temp_obj  json_object_t;
    l_choices   json_array_t;
    l_choice    json_object_t;
    l_finish_reason varchar2(255 char);
    l_usage     json_object_t;
    l_model     varchar2(255 char);
    l_web_credential varchar2(255 char);
  begin
    if pio_state.tool_calls >= p_max_tool_calls then
      pio_result.put('finish_reason', 'max_tool_calls_exceeded');
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_max_calls_exceeded
      , p_scope      => l_scope
      , p0           => to_char(p_max_tool_calls)
      );
    end if;

    l_input_obj := p_input_obj.clone();
    l_input_obj.put('messages', pio_messages);

    uc_ai_logger.log('Request body', l_scope, l_input_obj.to_clob);

    apex_web_service.clear_request_headers;
    apex_web_service.g_request_headers(1).name := 'Content-Type';
    apex_web_service.g_request_headers(1).value := 'application/json';

    case p_settings.provider_override
      when uc_ai.c_provider_xai then
         l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.xa_apex_web_credential);
      when uc_ai.c_provider_openrouter then
         l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.or_apex_web_credential);
      when uc_ai.c_provider_mistral then
         l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.ms_apex_web_credential);
      when uc_ai.c_provider_zai then
         l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.za_apex_web_credential);
      else
         l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.oa_apex_web_credential);
    end case;

    if l_web_credential is null then
      apex_web_service.g_request_headers(2).name := 'Authorization';
      apex_web_service.g_request_headers(2).value := 'Bearer '||uc_ai_get_key(coalesce(p_settings.provider_override, uc_ai.c_provider_openai));
    end if;

    uc_ai_settings.apply_extra_headers(p_settings);

    l_url := get_generate_text_url(p_settings);
    uc_ai_logger.log('Calling OpenAI API at ' || l_url || '. Web Credential: ' || nvl(l_web_credential, 'null'), l_scope);

    l_resp := uc_ai_http.post(
      p_url => l_url,
      p_body => l_input_obj.to_clob,
      p_credential_static_id => l_web_credential,
      p_transfer_timeout => p_settings.transfer_timeout
    );

    uc_ai_logger.log('Response', l_scope, l_resp);

    l_resp_json := uc_ai_error.parse_json_response(l_resp, 'OpenAI', l_scope);

    if l_resp_json.has('error') then
      if l_resp_json.get('error').is_object then
        l_temp_obj := l_resp_json.get_object('error');
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'openai'
        , p1           => l_temp_obj.get_string('message')
        , p_extra      => l_temp_obj.to_clob
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'openai'
        , p1           => l_resp_json.get_string('error')
        );
      end if;
    end if;

    -- Extract and accumulate usage information in global counters.
    -- has() is also true for a JSON null, so a gateway that answers
    -- "usage": null would make get_object return NULL and every read below
    -- raise ORA-30625. Check the value, not just the key.
    if l_resp_json.has('usage') and not l_resp_json.get('usage').is_null then
      l_usage := l_resp_json.get_object('usage');
      pio_state.input_tokens := pio_state.input_tokens + nvl(l_usage.get_number('prompt_tokens'), 0);
      pio_state.output_tokens := pio_state.output_tokens + nvl(l_usage.get_number('completion_tokens'), 0);
      pio_state.total_tokens := pio_state.total_tokens + nvl(l_usage.get_number('total_tokens'), 0);

      -- Extract reasoning tokens from completion_tokens_details if available
      if l_usage.has('completion_tokens_details') and not l_usage.get('completion_tokens_details').is_null then
        declare
          l_completion_details json_object_t;
        begin
          l_completion_details := l_usage.get_object('completion_tokens_details');
          pio_state.reasoning_tokens := pio_state.reasoning_tokens + nvl(l_completion_details.get_number('reasoning_tokens'), 0);
        end;
      end if;
    end if;

    -- Extract model information
    if l_resp_json.has('model') then
      l_model := l_resp_json.get_string('model');
      pio_result.put('model', l_model);
    end if;

    -- A missing, null or non-array "choices" leaves l_choices NULL and the loop
    -- header below raises ORA-30625. Report it as what it is: a response the
    -- provider should never have sent.
    if not l_resp_json.has('choices') or not l_resp_json.get('choices').is_array then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_provider_response
      , p_scope      => l_scope
      , p0           => 'openai'
      , p1           => 'response has no choices array'
      , p_extra      => l_resp_json.to_clob
      );
    end if;

    l_choices := l_resp_json.get_array('choices');

    <<choices_loop>>
    for i in 0 .. l_choices.get_size - 1
    loop
      l_choice := treat( l_choices.get(i) as json_object_t );
      uc_ai_logger.log('Choice (' || i || ')', l_scope, l_choice.to_clob);
      l_finish_reason := l_choice.get_string('finish_reason');
      
      -- Store finish reason in result object
      pio_result.put('finish_reason', l_finish_reason);

      case l_finish_reason
        when uc_ai.c_finish_reason_tool_calls then
          declare
            l_resp_message   json_object_t;
            l_tool_calls      json_array_t;
            l_function        json_object_t;
            l_curr_call       json_object_t;
            l_call_id         varchar2(255 char);
            l_tool_id         varchar2(255 char);
            l_arguments       clob;
            l_args_json       json_object_t;
            l_tool_result     clob;
            l_new_msg         json_object_t;
   
            l_preamble        clob;
            l_preamble_reasoning clob;
            l_lm_content      json_array_t;
            l_lm_tool_results json_array_t;
          begin
            l_lm_content      := json_array_t();
            l_lm_tool_results := json_array_t();
   
            -- Add AI's message with tool_calls to conversation history
            l_resp_message := l_choice.get_object('message');
            pio_messages.append(l_resp_message);
            l_tool_calls := l_resp_message.get_array('tool_calls');

            -- The model may put text next to its tool calls. The raw history keeps
            -- it (l_resp_message is appended whole above), but the normalized
            -- history is rebuilt from the tool calls alone, so without this the
            -- preamble is lost for good - and result.messages is what
            -- uc_ai_agent_exec_api reloads as agent history on the next run.
            -- Text part first, then the tool calls, in the order the model sent them.
            -- A Mistral reasoning model sends its thinking as content chunks here
            -- too (see read_message_content); it goes first, as in process_text_message.
            read_message_content(l_resp_message, l_preamble, l_preamble_reasoning);
            if l_preamble_reasoning is not null then
              l_lm_content.append(uc_ai_message_api.create_reasoning_content(p_text => l_preamble_reasoning));
            end if;
            if length(l_preamble) > 0 then
              l_lm_content.append(uc_ai_message_api.create_text_content(p_text => l_preamble));
            end if;
   
            -- Execute each tool call and add results as tool messages
            <<tool_call_loop>>
            for j in 0 .. l_tool_calls.get_size - 1
            loop
              pio_state.tool_calls := pio_state.tool_calls + 1;
   
              l_curr_call := treat( l_tool_calls.get(j) as json_object_t );
              l_call_id := l_curr_call.get_string('id');
              l_function := l_curr_call.get_object('function');
              l_tool_id := l_function.get_string('name');
              -- get_clob, not get_string: get_string returns a varchar2 and raises
              -- ORA-06502 as soon as the model emits more than 32 KB of arguments
              l_arguments := l_function.get_clob('arguments');
   
              l_lm_content.append(
                uc_ai_message_api.create_tool_call_content(
                  p_tool_call_id => l_call_id
                , p_tool_name    => l_tool_id
                , p_args         => l_arguments
                )
              );
   
   
              -- Arguments belong in p_extra: p_text is a varchar2, so concatenating a
              -- large argument payload into it would raise ORA-06502 while logging
              uc_ai_logger.log('Tool call - Tool ID: ' || l_tool_id || ', Call ID: ' || l_call_id, l_scope, l_arguments);
              l_args_json := json_object_t.parse(coalesce(l_arguments, '{}'));

              -- xAI wraps arguments in a "parameters" object; Mistral models do the
              -- same but not reliably, so only unwrap when the wrapper is present.
              -- The guard has to cover xAI as well: unwrapping unconditionally turns
              -- flat arguments into a NULL json_object_t, and the tool then runs with
              -- an empty argument object (uc_ai_tools_api substitutes one) or, in code
              -- mode, dereferences NULL with ORA-30625.
              if p_settings.provider_override in (uc_ai.c_provider_xai, uc_ai.c_provider_mistral)
                and l_args_json.has('parameters')
                and l_args_json.get('parameters').is_object
              then
                l_args_json := treat( l_args_json.get('parameters') as json_object_t );
              end if;
   
              -- Fire the per-tool-call hook (may veto by raising, stopping the run)
              uc_ai_tools_api.before_tool_call(p_tool_code => l_tool_id, p_settings => p_settings);

              -- Execute the tool (or run the code-mode program in the sandbox)
              l_tool_result := uc_ai_tools_api.execute_agent_tool(
                p_tool_code => l_tool_id
              , p_arguments => l_args_json
              , p_settings  => p_settings
              );
   
              -- Add tool result as new message in conversation
              l_new_msg := json_object_t();
              l_new_msg.put('role', 'tool');
              l_new_msg.put('content', l_tool_result);
              l_new_msg.put('tool_call_id', l_call_id);
              pio_messages.append(l_new_msg);
   
              l_lm_tool_results.append(
                uc_ai_message_api.create_tool_result_content(
                  p_tool_call_id => l_call_id
                , p_tool_name    => l_tool_id
                , p_result       => l_tool_result
                )
              );
            end loop tool_call_loop;
   
            pio_norm_messages.append(uc_ai_message_api.create_assistant_message(l_lm_content));
            pio_norm_messages.append(uc_ai_message_api.create_tool_message(l_lm_tool_results));


            pio_result.put('tool_calls_count', pio_state.tool_calls);

            -- Continue conversation with tool results - recursive call
            internal_generate_text(
              pio_messages      => pio_messages
            , p_max_tool_calls  => p_max_tool_calls
            , p_input_obj       => p_input_obj
            , pio_result        => pio_result
            , p_settings        => p_settings
            , pio_state         => pio_state
            , pio_norm_messages => pio_norm_messages
            );
          end;
        when uc_ai.c_finish_reason_stop then
          uc_ai_logger.log('Stop received', l_scope);
          l_message := l_choice.get_object('message');
          pio_messages.append(l_message);
   
          process_text_message(l_message, pio_state, pio_norm_messages);
        when uc_ai.c_finish_reason_length then
          uc_ai_logger.log_warn('Response truncated due to length', l_scope);
          l_message := l_choice.get_object('message');
          pio_messages.append(l_message);
   
          process_text_message(l_message, pio_state, pio_norm_messages);
        when uc_ai.c_finish_reason_content_filter then
          uc_ai_logger.log_warn('Content filter triggered', l_scope);
          pio_messages.append(l_choice.get_object('message'));
        else
          -- Unexpected finish reason - log and continue
          uc_ai_logger.log_warn('Unexpected finish reason: ' || l_finish_reason, l_scope);
          l_message := l_choice.get_object('message');
          pio_messages.append(l_message);
   
          process_text_message(l_message, pio_state, pio_norm_messages);
      end case;
    end loop choices_loop;

    uc_ai_logger.log('End internal_generate_text - final messages count: ' || pio_messages.get_size, l_scope);

  end internal_generate_text;


  /*
   * Core conversation handler with OpenAI API
   * 
   * Critical workflow for AI function calling:
   * 1. Sends messages + available tools to OpenAI API  
   * 2. If finish_reason = 'tool_calls': extracts tool calls, executes each tool,
   *    adds tool results as new messages, recursively calls itself
   * 3. Continues until finish_reason != 'tool_calls' (conversation complete)
   * 4. g_tool_calls counter prevents infinite loops
   * 
   * Tool execution flow:
   * - AI returns tool_calls array with [id, function.name, function.arguments]
   * - We execute each tool via uc_ai_tools_api.execute_tool()
   * - Add tool results as messages with role='tool', tool_call_id=id
   * - Send updated conversation back to API
   * 
   * Returns comprehensive result object with:
   * - messages: full conversation history
   * - final_message: last message in conversation for simple usage. With a response
   *   schema this holds the JSON as TEXT; nothing parses it here
   * - finish_reason: completion reason (stop, tool_calls, length, etc.)
   * - usage: token usage statistics
   * - tool_calls_count: total number of tool calls executed
   * - model: OpenAI model used
   */
  function generate_text_chat_api (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'generate_text_chat_api';
    l_settings         uc_ai_settings.t_settings := p_settings;
    l_state            uc_ai_settings.t_run_state := uc_ai_settings.new_run_state;
    l_norm_messages    json_array_t := json_array_t();
    l_input_obj        json_object_t := json_object_t();
    l_openai_messages  json_array_t;
    l_tools            json_array_t;
    l_result           json_object_t;
    l_message          json_object_t;
    l_response_format  json_object_t;
  begin
    l_result := json_object_t();
    uc_ai_logger.log('Starting generate_text_chat_api with ' || p_messages.get_size || ' input messages', l_scope);

    -- Copy input messages to the per-call conversation history
    <<copy_messages_loop>>
    for i in 0 .. p_messages.get_size - 1
    loop
      l_message := treat(p_messages.get(i) as json_object_t);
      l_norm_messages.append(l_message);
    end loop copy_messages_loop;

    -- Initialize result object with default values
    l_result.put('tool_calls_count', 0);
    l_result.put('finish_reason', 'unknown');
    
    -- Convert standardized messages to OpenAI format
    l_openai_messages := convert_lm_messages_to_openai(p_messages, l_settings.provider_override);
    
    uc_ai_logger.log('Converted to ' || l_openai_messages.get_size || ' OpenAI messages', l_scope);

    l_input_obj.put('model', p_model);

    -- Add structured output format if schema is provided
    if p_schema is not null then
      l_response_format := uc_ai_structured_output.to_openai_format(
        p_schema => p_schema,
        p_strict => true
      );
      l_input_obj.put('response_format', l_response_format);
    end if;

    -- Get all available tools formatted for OpenAI. Fetch when local tools are
    -- enabled OR when provider (server-side) tools were supplied, then attach the
    -- array only if it is non-empty.
    if l_settings.enable_tools
       or (l_settings.provider_tools is not null and l_settings.provider_tools.get_size > 0) then
      l_tools := uc_ai_tools_api.get_tools_array(uc_ai.c_provider_openai, l_settings.provider_override, p_tool_tags => l_settings.tool_tags, p_enable_tools => l_settings.enable_tools, p_provider_tools => l_settings.provider_tools, p_programmatic_tools => l_settings.enable_programmatic_tools, p_run_context => l_settings.ctx_run_context);
      if l_tools.get_size > 0 then
        l_input_obj.put('tools', l_tools);
      end if;
    end if;

    if l_settings.provider_override = uc_ai.c_provider_zai and not l_settings.enable_reasoning then
      -- Not honoured by models that force thinking (glm-5.3, glm-4.7)
      l_input_obj.put('thinking', json_object_t('{"type":"disabled"}'));
    end if;

    if l_settings.enable_reasoning then
      case l_settings.provider_override
        when uc_ai.c_provider_xai then
          declare
            l_reasoning_effort varchar2(32 char);
            l_model varchar2(255 char);
          begin
            l_reasoning_effort := coalesce(l_settings.xa_reasoning_effort, l_settings.reasoning_level);
            if l_reasoning_effort = uc_ai.c_reasoning_level_medium then
              l_reasoning_effort := uc_ai.c_reasoning_level_low; -- xAI does not have medium, map to low
              uc_ai_logger.log('Mapping reasoning_effort "medium" to "low" for xAI provider', l_scope);
            end if;

            l_model := l_input_obj.get_string('model');
            if l_model like '%non-reasoning%' then
              l_model := replace(l_model, 'non-reasoning', 'reasoning');
              l_input_obj.put('model', l_model);
              uc_ai_logger.log('Switching model to reasoning variant for xAI provider: ' || l_model, l_scope);
            end if;

            -- reasoning_effort, not reasoning_level: xAI has no reasoning_level and
            -- drops it like any unknown body key, so the setting had no effect at
            -- all. Measured live on grok-4.3: reasoning_effort "none" bills 0
            -- reasoning tokens and a bogus value is rejected with HTTP 400
            -- "Invalid reasoning effort", while reasoning_level "none" still bills
            -- 400-500 reasoning tokens and a bogus value is accepted with HTTP 200.
            l_input_obj.put('reasoning_effort', l_reasoning_effort);
          end;
        when uc_ai.c_provider_openrouter then
          declare
            l_reasoning_obj json_object_t;
          begin
            l_reasoning_obj := json_object_t();
            l_reasoning_obj.put('level', coalesce(l_settings.or_reasoning_effort, l_settings.reasoning_level));
            l_input_obj.put('reasoning', l_reasoning_obj);
            uc_ai_logger.log('Setting reasoning level for OpenRouter provider: ' || l_reasoning_obj.to_clob, l_scope);
          end;
        when uc_ai.c_provider_mistral then
          -- Mistral has no reasoning effort parameter; the magistral models reason
          -- by default and unknown body parameters are rejected by the API.
          uc_ai_logger.log('Ignoring reasoning settings for Mistral provider; magistral models reason by default', l_scope);
        when uc_ai.c_provider_zai then
          -- Z.ai: thinking is on by default. reasoning_effort only takes effect on
          -- glm-5.2 and above (max/high/low; glm-5.2 also none/minimal/medium).
          -- Only send a value the user set explicitly through g_reasoning_effort;
          -- the generic reasoning_level (e.g. "medium") would be rejected by some models.
          l_input_obj.put('thinking', json_object_t('{"type":"enabled"}'));
          if l_settings.za_reasoning_effort is not null then
            l_input_obj.put('reasoning_effort', l_settings.za_reasoning_effort);
          end if;
        else
          l_input_obj.put('reasoning_effort', coalesce(l_settings.oa_reasoning_effort, l_settings.reasoning_level));
      end case;
    end if;

    -- Merge user-supplied extra body properties (before messages are added)
    uc_ai_settings.apply_extra_body(l_input_obj, l_settings);

    internal_generate_text(
      pio_messages      => l_openai_messages
    , p_max_tool_calls  => p_max_tool_calls
    , p_input_obj       => l_input_obj
    , pio_result        => l_result
    , p_settings        => l_settings
    , pio_state         => l_state
    , pio_norm_messages => l_norm_messages
    );

    -- Add final messages to result (per-call conversation history)
    l_result.put('messages', l_norm_messages);

    -- Add final message (only the text)
    l_result.put('final_message', l_state.final_message);

    -- Add usage information from the per-call run state
    declare
      l_usage_obj json_object_t := json_object_t();
    begin
      l_usage_obj.put('prompt_tokens', l_state.input_tokens);
      l_usage_obj.put('completion_tokens', l_state.output_tokens);
      l_usage_obj.put('reasoning_tokens', l_state.reasoning_tokens);
      l_usage_obj.put('total_tokens', l_state.total_tokens);
      l_result.put('usage', l_usage_obj);
    end;

    -- Add provider info to the result
    l_result.put('provider', uc_ai.c_provider_openai);

    uc_ai_logger.log('Completed generate_text_chat_api with final message count: ' || l_norm_messages.get_size, l_scope);

    return l_result;
  end generate_text_chat_api;


  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t
  as
    l_settings uc_ai_settings.t_settings;
    l_resp     uc_ai_settings.t_settings;
  begin
    -- Resolve settings: use the supplied record, else snapshot the globals.
    if nvl(p_settings.initialized, false) then
      l_settings := p_settings;
    else
      l_settings := uc_ai_settings.build_from_globals;
    end if;

    -- Mistral and Z.ai offer no Responses API, so they always use the Chat Completions API
    if l_settings.oa_use_responses_api
      and coalesce(l_settings.provider_override, uc_ai.c_provider_openai) not in (uc_ai.c_provider_mistral, uc_ai.c_provider_zai)
    then
      -- Build a settings copy for the Responses API delegate. No package globals
      -- are mutated, so a nested call cannot corrupt this caller.
      l_resp := l_settings;

      -- Base URL fallback for direct OpenAI calls. A base URL set by a delegating
      -- provider (e.g. OpenRouter) takes precedence via base_url in get_generate_text_url.
      l_resp.ra_base_url := coalesce(l_settings.base_url, 'https://api.openai.com/v1');

      -- Resolve the web credential for the active provider, so OpenRouter / xAI use
      -- their own credential instead of the OpenAI package's.
      case l_settings.provider_override
        when uc_ai.c_provider_openrouter then
          l_resp.ra_apex_web_credential := coalesce(l_settings.or_apex_web_credential, l_settings.oa_apex_web_credential);
        when uc_ai.c_provider_xai then
          l_resp.ra_apex_web_credential := coalesce(l_settings.xa_apex_web_credential, l_settings.oa_apex_web_credential);
        else
          l_resp.ra_apex_web_credential := l_settings.oa_apex_web_credential;
      end case;

      -- Preserve an override already set by a delegating provider so the Responses API
      -- key/auth lookup targets that provider; default to OpenAI for direct calls.
      l_resp.provider_override := coalesce(l_settings.provider_override, uc_ai.c_provider_openai);

      -- Pass messages directly - Responses API will convert them
      return uc_ai_responses_api.generate_text(
        p_messages       => p_messages
      , p_model          => p_model
      , p_max_tool_calls => p_max_tool_calls
      , p_schema         => p_schema
      , p_settings       => l_resp
      );
    else
      return generate_text_chat_api(
        p_messages       => p_messages
      , p_model          => p_model
      , p_max_tool_calls => p_max_tool_calls
      , p_schema         => p_schema
      , p_settings       => l_settings
      );
    end if;

  end generate_text;


  /*
   * Generate embeddings using OpenAI API
   * 
   * API reference: https://platform.openai.com/docs/api-reference/embeddings
   */
  function generate_embeddings (
    p_input in json_array_t
  , p_model in uc_ai.model_type
  , p_settings in uc_ai_settings.t_settings default null
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'generate_embeddings';
    l_settings       uc_ai_settings.t_settings;
    l_url            varchar2(4000 char);
    l_resp           clob;
    l_resp_json      json_object_t;
    l_temp_obj       json_object_t;
    l_data           json_array_t;
    l_embeddings     json_array_t;
    l_embedding_obj  json_object_t;
    l_input_obj      json_object_t := json_object_t();
    l_web_credential varchar2(255 char);
    l_result_out    json_object_t := json_object_t();
    l_usage_out     json_object_t := json_object_t();
  begin
    uc_ai_logger.log('Starting generate_embeddings with ' || p_input.get_size || ' input items', l_scope);

    if nvl(p_settings.initialized, false) then
      l_settings := p_settings;
    else
      l_settings := uc_ai_settings.build_from_globals;
    end if;

    l_input_obj.put('model', p_model);
    l_input_obj.put('input', p_input);

    apex_web_service.clear_request_headers;
    apex_web_service.g_request_headers(1).name := 'Content-Type';
    apex_web_service.g_request_headers(1).value := 'application/json';

    case l_settings.provider_override
      when uc_ai.c_provider_openrouter then
         l_web_credential := coalesce(l_settings.apex_web_credential, l_settings.or_apex_web_credential);
      when uc_ai.c_provider_mistral then
         l_web_credential := coalesce(l_settings.apex_web_credential, l_settings.ms_apex_web_credential);
      else
         l_web_credential := coalesce(l_settings.apex_web_credential, l_settings.oa_apex_web_credential);
    end case;


    if l_web_credential is null then
      apex_web_service.g_request_headers(2).name := 'Authorization';
      apex_web_service.g_request_headers(2).value := 'Bearer ' || uc_ai_get_key(coalesce(l_settings.provider_override, uc_ai.c_provider_openai));
    end if;

    uc_ai_settings.apply_extra_headers(l_settings);

    uc_ai_logger.log('Request body', l_scope, l_input_obj.to_clob);

    l_url := get_generate_embeddings_url(l_settings);
    uc_ai_logger.log('Request URL: ' || l_url, l_scope);

    l_resp := uc_ai_http.post(
      p_url => l_url,
      p_body => l_input_obj.to_clob,
      p_credential_static_id => l_web_credential,
      p_transfer_timeout => l_settings.transfer_timeout
    );

    uc_ai_logger.log('Response', l_scope, l_resp);

    l_resp_json := uc_ai_error.parse_json_response(l_resp, 'OpenAI', l_scope);

    if l_resp_json.has('error') then
      if l_resp_json.get('error').is_object then
        l_temp_obj := l_resp_json.get_object('error');
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'openai'
        , p1           => l_temp_obj.get_string('message')
        , p_extra      => l_temp_obj.to_clob
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'openai'
        , p1           => l_resp_json.get_string('error')
        );
      end if;
    end if;

    -- OpenAI returns embeddings in "data" array, each item has "embedding" array
    l_data := l_resp_json.get_array('data');
    l_embeddings := json_array_t();

    <<embeddings_loop>>
    for i in 0 .. l_data.get_size - 1
    loop
      l_embedding_obj := treat(l_data.get(i) as json_object_t);
      l_embeddings.append(l_embedding_obj.get_array('embedding'));
    end loop embeddings_loop;

    uc_ai_logger.log('Returning ' || l_embeddings.get_size || ' embeddings', l_scope);

    -- "usage": null or a missing usage object leaves the counts null
    if l_resp_json.has('usage') and l_resp_json.get('usage').is_object then
      l_temp_obj := l_resp_json.get_object('usage');
    else
      l_temp_obj := json_object_t();
    end if;

    l_usage_out.put('prompt_tokens', l_temp_obj.get_number('prompt_tokens'));
    l_usage_out.put('total_tokens', l_temp_obj.get_number('total_tokens'));
    l_result_out.put('embeddings', l_embeddings);
    l_result_out.put('usage', l_usage_out);

    return l_result_out;
  end generate_embeddings;

end uc_ai_openai;
/
