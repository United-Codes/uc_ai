create or replace package body uc_ai_responses_api as 

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';
  c_api_generate_text_path constant varchar2(255 char) := '/responses';

  -- Per-call conversation state (previous_response_id, tool-call count, message
  -- history, final message) is kept in locals within generate_text, not package
  -- globals, so nested calls do not corrupt each other.

  -- Responses API reference: https://www.openresponses.org/reference


  function get_generate_text_url(
    p_settings in uc_ai_settings.t_settings
  ) return varchar2
  as
  begin
    -- A delegating provider's base_url wins; otherwise the responses-own base_url.
    if p_settings.base_url is not null then
      return rtrim(p_settings.base_url, '/') || c_api_generate_text_path;
    end if;

    return rtrim(p_settings.ra_base_url, '/') || c_api_generate_text_path;
  end get_generate_text_url;


  /*
   * Convert standardized Language Model messages to Responses API format
   * 
   * The Responses API uses "items" instead of "messages", with different structure:
   * - Each item has a "type" field (e.g., "message", "function_call", "function_call_output", "reasoning")
   * - Messages have role and content array
   * - Function calls and outputs are separate items linked by call_id
   * - System messages are handled via "instructions" parameter instead
   * 
   * Returns items array compatible with the Responses API input parameter
   */
  procedure convert_lm_messages_to_items(
    p_lm_messages   in json_array_t
  , po_items        out nocopy json_array_t
  , po_instructions out nocopy clob
  , p_settings      in uc_ai_settings.t_settings default null
  )
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'convert_lm_messages_to_items';
    l_items json_array_t := json_array_t();
    l_lm_message json_object_t;
    l_item json_object_t;
    l_role varchar2(255 char);
    l_content json_array_t;
    l_new_content json_array_t;
    l_content_item json_object_t;
    l_content_type varchar2(255 char);
    -- CLOB: the accumulated system prompt is not bounded by 32 KB.
    l_system_instructions clob;
    l_media_type varchar2(4000 char);
    l_store_responses     boolean;
  begin
    l_store_responses := nvl(p_settings.ra_store_responses, false);
    uc_ai_logger.log('Converting ' || p_lm_messages.get_size || ' LM messages to Responses API items', l_scope);

    <<message_loop>>
    for i in 0 .. p_lm_messages.get_size - 1
    loop
      l_lm_message := treat(p_lm_messages.get(i) as json_object_t);
      l_role := l_lm_message.get_string('role');

      case l_role
        when 'system' then
          -- System messages are handled via instructions parameter in Responses API
          if l_system_instructions is not null then
            l_system_instructions := l_system_instructions || chr(10) || chr(10);
          end if;
          l_system_instructions := l_system_instructions || l_lm_message.get_clob('content');

        when 'user' then
          -- User message item
          l_item := json_object_t();
          l_item.put('type', 'message');
          l_item.put('role', 'user');
          
          -- Convert content array to Responses API format
          l_content := l_lm_message.get_array('content');
          l_new_content := json_array_t();

          <<user_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            -- Convert to Responses API content types
            declare
              l_resp_content_item json_object_t;
            begin
              l_content_item := treat(l_content.get(j) as json_object_t);
              l_resp_content_item := json_object_t();

              case l_content_item.get_string('type')
                when 'text' then
                  l_resp_content_item.put('type', 'input_text');
                  l_resp_content_item.put('text', l_content_item.get_clob('text'));
                when 'file' then
                  l_media_type := l_content_item.get_string('mediaType');

                  if lower(l_media_type) like 'image/%' then
                    l_resp_content_item.put('type', 'input_image');
                    l_resp_content_item.put('image_url', 'data:' || l_media_type || ';base64,' || l_content_item.get_clob('data'));
                    l_resp_content_item.put('detail', 'auto');
                  elsif lower(l_media_type) = 'application/pdf' then
                    l_resp_content_item.put('type', 'input_file');
                    l_resp_content_item.put('filename', l_content_item.get_string('filename'));
                    l_resp_content_item.put('file_data', 'data:application/pdf;base64,' || l_content_item.get_clob('data'));
                  else
                    uc_ai_error.raise_error(
                      p_error_code => uc_ai_error.c_err_unhandled_format
                    , p_scope      => l_scope
                    , p0           => 'file media type'
                    , p1           => l_media_type
                    );
                  end if;

                else
                  uc_ai_error.raise_error(
                    p_error_code => uc_ai_error.c_err_unsupported_content
                  , p_scope      => l_scope
                  , p0           => l_content_item.get_string('type')
                  );
              end case;

              l_new_content.append(l_resp_content_item);
            end;
          end loop user_content_loop;

          l_item.put('content', l_new_content);
          
          l_items.append(l_item);

        when 'assistant' then
          -- Assistant message - can have text content and/or tool calls
          l_content := l_lm_message.get_array('content');
          
          <<assistant_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            l_content_item := treat(l_content.get(j) as json_object_t);
            l_content_type := l_content_item.get_string('type');
            
            case l_content_type
              when 'text' then
                -- Text message item
                declare
                  l_text_arr json_array_t := json_array_t();
                  l_text_obj json_object_t := json_object_t();
                begin
                  l_text_obj.put('type', 'output_text');
                  l_text_obj.put('text', l_content_item.get_clob('text'));
                  l_text_arr.append(l_text_obj);

                  l_item := json_object_t();
                  l_item.put('type', 'message');
                  l_item.put('role', 'assistant');
                  l_item.put('content', l_text_arr);
                  l_items.append(l_item);
                end;
                
              when 'tool_call' then
                -- Function call item (separate from message in Responses API)
                l_item := json_object_t();
                l_item.put('type', 'function_call');
                l_item.put('call_id', l_content_item.get_string('toolCallId'));
                l_item.put('name', l_content_item.get_string('toolName'));
                l_item.put('arguments', coalesce(l_content_item.get_clob('args'), '{}'));

                l_items.append(l_item);
                
              when 'reasoning' then
                -- Reasoning item, replayed on follow-up turns so the model keeps
                -- its chain of thought across calls.
                --
                -- The item shape is NOT the normalized one: the reasoning text
                -- lives in summary[].text (there is no top-level 'text' field on
                -- a Responses API reasoning item), and 'summary' is REQUIRED even
                -- when empty - omitting it fails with
                --   Missing required parameter: 'input[N].summary'.
                declare
                  l_reasoning_text    clob;
                  l_reasoning_id varchar2(4000 char);
                  l_encrypted_content clob;
                  l_summary json_array_t := json_array_t();
                  l_summary_item      json_object_t;
                begin
                  l_reasoning_text    := l_content_item.get_clob('text');
                  if l_content_item.has('providerOptions') and not l_content_item.get('providerOptions').is_null then
                    declare
                      l_provider_options json_object_t;
                    begin
                      l_provider_options := l_content_item.get_object('providerOptions');
                      if l_provider_options.has('id') and not l_provider_options.get('id').is_null then
                        l_reasoning_id := l_provider_options.get_string('id');
                      end if;

                      if l_provider_options.has('encrypted_content') and not l_provider_options.get('encrypted_content').is_null then
                        l_encrypted_content := l_provider_options.get_clob('encrypted_content');
                      end if;
                    end;
                  end if;

                  -- Only replay what the provider can actually reconstitute:
                  -- encrypted_content carries the reasoning itself, while a bare
                  -- rs_... id resolves server-side only when store=true. Sending
                  -- an unresolvable id fails with "Item with id 'rs_...' not
                  -- found. Items are not persisted when `store` is set to false."
                  -- Mirrors the raw-item filter in generate_text (add_output_items).
                  if l_encrypted_content is null and (l_reasoning_id is null or not l_store_responses) then
                    uc_ai_logger.log('Skipping unreplayable reasoning item (no encrypted_content, store=false)', l_scope);
                  else
                    l_item := json_object_t();
                    l_item.put('type', 'reasoning');

                    if l_reasoning_id is not null then
                      l_item.put('id', l_reasoning_id);
                    end if;

                    if l_reasoning_text is not null then
                      l_summary_item := json_object_t();
                      l_summary_item.put('type', 'summary_text');
                      l_summary_item.put('text', l_reasoning_text);
                      l_summary.append(l_summary_item);
                    end if;

                    -- Required key: an empty array when there is no summary text
                    -- (reasoning summaries are off, or only the encrypted blob
                    -- carries the reasoning).
                    l_item.put('summary', l_summary);

                    if l_encrypted_content is not null then
                      l_item.put('encrypted_content', l_encrypted_content);
                    end if;

                    l_items.append(l_item);
                  end if;
                end;

              else
                uc_ai_logger.log_warn('Unknown assistant content type: ' || l_content_type, l_scope);
            end case;
          end loop assistant_content_loop;

        when 'tool' then
          -- Tool result - becomes function_call_output item
          l_content := l_lm_message.get_array('content');
          
          <<tool_content_loop>>
          for j in 0 .. l_content.get_size - 1
          loop
            l_content_item := treat(l_content.get(j) as json_object_t);
            l_content_type := l_content_item.get_string('type');
            
            if l_content_type = 'tool_result' then
              l_item := json_object_t();
              l_item.put('type', 'function_call_output');
              l_item.put('call_id', l_content_item.get_string('toolCallId'));

              if l_content_item.has('result') then
                declare
                  l_result_value json_element_t;
                begin
                  l_result_value := l_content_item.get('result');
                  -- get_clob, not get_string: get_string returns a varchar2 and
                  -- raises ORA-06502 above 32767 bytes. This branch is taken for
                  -- every tool result UC AI itself produced, because
                  -- create_tool_result_content stores the result as a JSON string,
                  -- so a tool answering with more than 32 KB would break replay.
                  -- get_clob returns null for a container, hence the serialization.
                  if l_result_value.is_object or l_result_value.is_array then
                    l_item.put('output', l_result_value.to_clob);
                  else
                    l_item.put('output', l_content_item.get_clob('result'));
                  end if;
                end;
              end if;

              l_items.append(l_item);
            end if;
          end loop tool_content_loop;

        else
          uc_ai_logger.log_warn('Unknown message role: ' || l_role, l_scope);
      end case;
    end loop message_loop;

    po_items := l_items;
    po_instructions := l_system_instructions;
    uc_ai_logger.log('Converted to ' || l_items.get_size || ' Responses API items', l_scope);

  exception
    when others then
      uc_ai_logger.log_error('Error converting LM messages to Responses API items', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end convert_lm_messages_to_items;


  /*
   * Normalizes a Responses API 'reasoning' output item.
   *
   * Shared by both parse paths - the final response (convert_output_to_lm_messages)
   * and the intermediate tool-calling turns inside generate_text - so they cannot
   * drift apart.
   *
   * The reasoning text lives in summary[].text (there is no top-level 'text'
   * field); the parts are joined with newlines. 'id' and 'encrypted_content' are
   * kept in providerOptions because both are needed to replay the item on a
   * follow-up turn (see convert_lm_messages_to_items).
   */
  function build_reasoning_content(
    p_output_item in json_object_t
  ) return json_object_t
  as
    l_encrypted_content clob;
    l_summary_arr json_array_t;
    l_summary_text clob;
    l_provider_options json_object_t := json_object_t();
  begin
    if p_output_item.has('encrypted_content') and not p_output_item.get('encrypted_content').is_null then
      l_encrypted_content := p_output_item.get_clob('encrypted_content');
    end if;

    if p_output_item.has('summary') and not p_output_item.get('summary').is_null then
      l_summary_arr := p_output_item.get_array('summary');
    end if;

    if l_summary_arr is not null and l_summary_arr.get_size > 0 then
      <<summary_loop>>
      for i in 0 .. l_summary_arr.get_size - 1
      loop
        declare
          l_summary_item json_object_t;
        begin
          l_summary_item := treat(l_summary_arr.get(i) as json_object_t);
          if l_summary_text is not null then
            l_summary_text := l_summary_text || chr(10);
          end if;

          l_summary_text := l_summary_text || l_summary_item.get_clob('text');
        end;
      end loop summary_loop;
    end if;

    l_provider_options.put('encrypted_content', l_encrypted_content);

    if p_output_item.has('id') and not p_output_item.get('id').is_null then
      l_provider_options.put('id', p_output_item.get_string('id'));
    end if;

    return uc_ai_message_api.create_reasoning_content(
      p_text             => l_summary_text
    , p_provider_options => l_provider_options
    );
  end build_reasoning_content;


  /*
   * Convert Responses API output items to standardized Language Model format
   *
   * Responses API returns an "output" array containing various item types:
   * - message items (with role and content)
   * - function_call items (tool calls initiated by model)
   * - function_call_output items (tool results from execution)
   * - reasoning items (model reasoning process)
   * 
   * This converts them back to the standardized LM message format
   * 
   * p_response_id: Optional response ID to add to providerOptions for multi-turn conversations
   */
  function convert_output_to_lm_messages(
    p_output in json_array_t
  , p_response_id in varchar2 default null
  ) return json_array_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'convert_output_to_lm_messages';
    l_messages json_array_t := json_array_t();
    l_output_item json_object_t;
    l_message json_object_t;
    l_item_type varchar2(255 char);
    l_role varchar2(255 char);
    l_content json_array_t;
    l_content_item json_object_t;
    
    -- For collecting assistant message content
    l_assistant_content json_array_t;
    l_has_text boolean := false;

    -- call_id -> tool name, filled from the function_call items so a
    -- function_call_output (which carries no name) can be normalized with one
    type t_tool_names is table of varchar2(4000 char) index by varchar2(4000 char);
    l_tool_names_map t_tool_names;
  begin
    uc_ai_logger.log('Converting ' || p_output.get_size || ' output items to LM messages', l_scope);

    l_assistant_content := json_array_t();

    <<output_loop>>
    for i in 0 .. p_output.get_size - 1
    loop
      l_output_item := treat(p_output.get(i) as json_object_t);
      uc_ai_logger.log('Processing output item', l_scope, l_output_item.to_clob);
      l_item_type := l_output_item.get_string('type');
      
      case l_item_type
        when 'message' then
          l_role := l_output_item.get_string('role');
          
          if l_role = 'assistant' then
            -- Collect assistant message content
            l_content := l_output_item.get_array('content');
            
            <<message_content_loop>>
            for j in 0 .. l_content.get_size - 1
            loop
              l_content_item := treat(l_content.get(j) as json_object_t);
              uc_ai_logger.log('Processing output item content', l_scope, l_content_item.to_clob);
              
              if l_content_item.get_string('type') = 'output_text' then
                -- Convert to standardized text content (also fires assistant_text event)
                -- get_clob, not get_string: model text has no size bound on the
                -- wire and get_string raises ORA-06502 above 32767 bytes.
                l_assistant_content.append(
                  uc_ai_message_api.create_text_content(
                    p_text => l_content_item.get_clob('text')
                  )
                );
                l_has_text := true;
              end if;
            end loop message_content_loop;
          else
            -- Non-assistant message - convert directly
            l_message := json_object_t();
            l_message.put('role', l_role);
            l_message.put('content', l_output_item.get_array('content'));
            l_messages.append(l_message);
          end if;
          
        when 'function_call' then
          -- Build the SHARED tool_call content, not a hand-rolled Anthropic-style
          -- {"type":"tool_use","id":...} block. Only the shared shape replays:
          -- convert_lm_messages_to_items above understands 'tool_call' and logs
          -- "Unknown assistant content type" for anything else, and only the
          -- builder fires uc_ai.c_event_tool_call. The in-run tool loop of this
          -- same package already does it this way.
          declare
            l_call_id varchar2(4000 char);
            l_tool_name varchar2(4000 char);
          begin
            l_call_id := l_output_item.get_string('call_id');
            l_tool_name := l_output_item.get_string('name');

            -- A function_call_output item carries no tool name, so remember the
            -- name of the call it answers.
            if l_call_id is not null then
              l_tool_names_map(l_call_id) := l_tool_name;
            end if;

            l_assistant_content.append(
              uc_ai_message_api.create_tool_call_content(
                p_tool_call_id => l_call_id
              , p_tool_name    => l_tool_name
              , p_args         => coalesce(l_output_item.get_clob('arguments'), '{}')
              )
            );
          end;
        when 'function_call_output' then
          -- Convert to tool result message, again with the shared builder so the
          -- item replays and uc_ai.c_event_tool_result fires.
          declare
            l_call_id varchar2(4000 char);
            l_tool_name varchar2(4000 char);
            l_tool_content json_array_t := json_array_t();
          begin
            l_call_id := l_output_item.get_string('call_id');

            if l_call_id is not null and l_tool_names_map.exists(l_call_id) then
              l_tool_name := l_tool_names_map(l_call_id);
            end if;

            l_tool_content.append(
              uc_ai_message_api.create_tool_result_content(
                p_tool_call_id => l_call_id
              , p_tool_name    => l_tool_name
              , p_result       => l_output_item.get_clob('output')
              )
            );

            l_message := json_object_t();
            l_message.put('role', 'tool');
            l_message.put('content', l_tool_content);
            
            -- Flush any pending assistant message before tool result
            if l_assistant_content.get_size > 0 then
              declare
                l_assistant_msg json_object_t := json_object_t();
              begin
                l_assistant_msg.put('role', 'assistant');
                l_assistant_msg.put('content', l_assistant_content);
                l_messages.append(l_assistant_msg);
                
                -- Reset for next assistant message
                l_assistant_content := json_array_t();
                l_has_text := false;
              end;
            end if;
            
            l_messages.append(l_message);
          end;
          
        when 'reasoning' then
          l_assistant_content.append(build_reasoning_content(l_output_item));

        else
          uc_ai_logger.log_warn('Unknown output item type: ' || l_item_type, l_scope);
      end case;
    end loop output_loop;
    
    -- Flush any remaining assistant content
    if l_assistant_content.get_size > 0 then
      l_message := json_object_t();
      l_message.put('role', 'assistant');
      l_message.put('content', l_assistant_content);

      -- Add response_id to assistant message if provided
      if p_response_id is not null then
        l_message.put('response_id', p_response_id);
      end if;

      l_messages.append(l_message);
    end if;
    
    uc_ai_logger.log('Converted to ' || l_messages.get_size || ' LM messages', l_scope);
    return l_messages;

  exception
    when others then
      uc_ai_logger.log_error('Error converting output items to LM messages', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end convert_output_to_lm_messages;


  /*
   * Extract text content from Responses API output
   * Helper function to get the simple text response for easy usage
   */
  function extract_output_text(
    p_output in json_array_t
  ) return clob
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'extract_output_text';
    l_output_item json_object_t;
    l_item_type varchar2(255 char);
    l_content json_array_t;
    l_content_item json_object_t;
    l_text clob;
  begin
    <<output_loop>>
    for i in 0 .. p_output.get_size - 1
    loop
      l_output_item := treat(p_output.get(i) as json_object_t);
      l_item_type := l_output_item.get_string('type');
      
      if l_item_type = 'message' and l_output_item.get_string('role') = 'assistant' then
        l_content := l_output_item.get_array('content');
        
        <<content_loop>>
        for j in 0 .. l_content.get_size - 1
        loop
          l_content_item := treat(l_content.get(j) as json_object_t);
          
          if l_content_item.get_string('type') = 'output_text' then
            if l_text is not null then
              l_text := l_text || chr(10);
            end if;
            -- get_clob, not get_string: the answer is returned as a CLOB and a
            -- long one would otherwise raise ORA-06502 at 32767 bytes.
            l_text := l_text || l_content_item.get_clob('text');
          end if;
        end loop content_loop;
      end if;
    end loop output_loop;
    
    return l_text;
  exception
    when others then
      uc_ai_logger.log_error('Error extracting output text', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end extract_output_text;


  /*
   * Process a single Responses API request
   * Handles tool calling loop internally within the API
   */
  function internal_generate_text (
    p_input_obj      in json_object_t
  , p_settings       in uc_ai_settings.t_settings
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'internal_generate_text';
    l_url          varchar2(4000 char);
    l_resp         clob;
    l_resp_json    json_object_t;
    l_temp_obj     json_object_t;
    l_web_credential varchar2(255 char);
    l_input_copy json_object_t;
  begin

    l_input_copy := p_input_obj.clone();

    -- Currently don't use previous_response_id.
    -- We handle our state internally and when we would use it we are not allowed to send history
    -- This can be quite tricky for multi-provider conversations as 
    -- they can't handle the same response_id across different providers

    -- Add previous_response_id for multi-turn conversations
    -- if g_previous_response_id is not null then
    --   l_input_copy.put('previous_response_id', g_previous_response_id);
    -- end if;

    uc_ai_logger.log('Request body', l_scope, l_input_copy.to_clob);

    apex_web_service.clear_request_headers;
    apex_web_service.g_request_headers(1).name := 'Content-Type';
    apex_web_service.g_request_headers(1).value := 'application/json';

    l_web_credential := coalesce(p_settings.ra_apex_web_credential, p_settings.apex_web_credential);

    if l_web_credential is null and not nvl(p_settings.ra_skip_auth, false) then
      apex_web_service.g_request_headers(2).name := 'Authorization';
      apex_web_service.g_request_headers(2).value := 'Bearer '||uc_ai_get_key(p_settings.provider_override);
    end if;

    uc_ai_settings.apply_extra_headers(p_settings);

    l_url := get_generate_text_url(p_settings);
    uc_ai_logger.log('Calling Responses API at ' || l_url || '. Web Credential: ' || nvl(l_web_credential, 'null'), l_scope);

    l_resp := uc_ai_http.post(
      p_url => l_url,
      p_body => l_input_copy.to_clob,
      p_credential_static_id => l_web_credential,
      p_transfer_timeout => p_settings.transfer_timeout
    );

    uc_ai_logger.log('Response', l_scope, l_resp);

    l_resp_json := uc_ai_error.parse_json_response(l_resp, 'Responses API', l_scope);

    if l_resp_json.has('error') and not l_resp_json.get('error').is_null then
      if l_resp_json.get('error').is_object then
        l_temp_obj := l_resp_json.get_object('error');
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'Responses API'
        , p1           => l_temp_obj.get_string('message')
        , p_extra      => l_temp_obj.to_clob
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_provider_response
        , p_scope      => l_scope
        , p0           => 'Responses API'
        , p1           => l_resp_json.get_string('error')
        );
      end if;
    end if;

    return l_resp_json;

  exception
    when others then
      uc_ai_logger.log_error('Error in internal_generate_text', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end internal_generate_text;


  /*
   * Add one response's token usage to the running totals of a generate_text call.
   * A tool loop makes several requests, and the result has to report all of them,
   * the way the Chat Completions path does, not only the last one.
   */
  procedure accumulate_usage(
    p_response    in json_object_t
  , pio_input     in out nocopy number
  , pio_output    in out nocopy number
  , pio_total     in out nocopy number
  , pio_reasoning in out nocopy number
  )
  as
    l_usage  json_object_t;
    l_input  number;
    l_output number;
  begin
    if p_response is null or not p_response.has('usage') or p_response.get('usage').is_null then
      return;
    end if;

    l_usage  := p_response.get_object('usage');
    l_input  := nvl(l_usage.get_number('input_tokens'), 0);
    l_output := nvl(l_usage.get_number('output_tokens'), 0);

    pio_input  := pio_input + l_input;
    pio_output := pio_output + l_output;
    pio_total  := pio_total + nvl(l_usage.get_number('total_tokens'), l_input + l_output);

    if l_usage.has('output_tokens_details') and not l_usage.get('output_tokens_details').is_null then
      pio_reasoning := nvl(pio_reasoning, 0)
        + nvl(l_usage.get_object('output_tokens_details').get_number('reasoning_tokens'), 0);
    end if;
  end accumulate_usage;


  /*
   * The reason a Responses API response did not finish, or null when it did.
   *
   * The Responses API has no 'stop_reason' key - none of the recorded responses
   * under test/samples/openai/responses carries one. It reports the outcome with
   * 'status' plus, when the status is not 'completed', 'incomplete_details.reason'
   * ('max_output_tokens', 'content_filter'). Both keys can be present and JSON
   * null on a completed response, so every level is guarded.
   */
  function get_incomplete_reason(
    p_response in json_object_t
  ) return varchar2
  as
    l_details json_object_t;
  begin
    if p_response is null
       or not p_response.has('incomplete_details')
       or p_response.get('incomplete_details').is_null
       or not p_response.get('incomplete_details').is_object
    then
      return null;
    end if;

    l_details := treat(p_response.get('incomplete_details') as json_object_t);

    if not l_details.has('reason') or l_details.get('reason').is_null then
      return null;
    end if;

    return l_details.get_string('reason');
  end get_incomplete_reason;


  /*
   * Responses API implementation for text generation
   *
   * The Responses API is a unified, agentic interface that:
   * - Accepts standardized LM message arrays
   * - Handles multi-turn conversations via previous_response_id in providerOptions
   * - Manages tool calling loops internally (unlike Chat Completions)
   * - Returns structured output with items array
   * - Supports encrypted reasoning for ZDR compliance
   * 
   * Key advantages:
   * - Better performance (3% improvement on SWE-bench)
   * - Lower costs (40-80% better cache utilization)
   * - Stateful context with store parameter
   * - Native tool support (web_search, file_search, code_interpreter, etc.)
   */
  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := c_scope_prefix || 'generate_text';
    l_settings         uc_ai_settings.t_settings;
    l_input_obj        json_object_t := json_object_t();
    l_items            json_array_t;
    l_tools            json_array_t;
    l_result           json_object_t;
    l_api_response     json_object_t;
    -- token usage summed over every response of this call, tool-loop follow-ups included
    l_usage_input      number := 0;
    l_usage_output     number := 0;
    l_usage_total      number := 0;
    l_usage_reasoning  number;
    l_response_format  json_object_t;
    l_text_config      json_object_t;
    l_reasoning_config json_object_t;
    l_include_array    json_array_t;
    l_instructions     clob;
    l_message          json_object_t;
    l_output           json_array_t;
    l_output_text      clob;
    l_normalized_messages json_array_t;
    l_curr_response_id varchar2(4000 char);
    -- Per-call conversation state (formerly package globals)
    l_conversation_msgs json_array_t := json_array_t();
    l_final_message     clob;
    l_prev_response_id  varchar2(4000 char);
    -- finish reason inputs, see the mapping at the end of this function
    l_finish_reason       uc_ai.finish_reason_type;
    l_incomplete_reason   varchar2(255 char);
    l_max_calls_exceeded  boolean := false;
    l_ends_with_tool_call boolean := false;
  begin
    uc_ai_logger.log('Starting generate_text with Responses API', l_scope);

    -- Resolve settings: use the supplied record, else snapshot the globals.
    if nvl(p_settings.initialized, false) then
      l_settings := p_settings;
    else
      l_settings := uc_ai_settings.build_from_globals;
    end if;

    -- Copy input messages to the per-call conversation history
    <<copy_messages_loop>>
    for i in 0 .. p_messages.get_size - 1
    loop
      l_message := treat(p_messages.get(i) as json_object_t);
      l_conversation_msgs.append(l_message);
    end loop copy_messages_loop;
    
    l_input_obj.put('model', p_model);

    -- Extract previous response_id from assistant message if present
    <<extract_provider_options_loop>>
    for i in 0 .. p_messages.get_size - 1
    loop
      l_message := treat(p_messages.get(i) as json_object_t);

      continue when l_message.has('role') and l_message.get_string('role') != 'assistant';

      if l_message.has('response_id') then
        l_prev_response_id := l_message.get_string('response_id');
        uc_ai_logger.log('Found previous_response_id in assistant message', l_scope, l_prev_response_id);
        exit extract_provider_options_loop;
      end if;

      -- exit when we found an assistant message but no response_id
      -- @dblinter ignore (g-4365): safe to exit here unconditionally
      exit extract_provider_options_loop;
    end loop extract_provider_options_loop;

    -- Convert LM messages to Responses items (extracts system messages as instructions)
    convert_lm_messages_to_items(p_messages.clone, l_items, l_instructions, l_settings);
    l_input_obj.put('input', l_items);

    -- Add instructions (extracted from system messages)
    if l_instructions is not null then
      l_input_obj.put('instructions', l_instructions);
    end if;

    -- Configure structured output via text.format (not response_format)
    if p_schema is not null then
      l_text_config := json_object_t();
      
      l_response_format := uc_ai_structured_output.to_responses_api_format(
        p_schema => p_schema,
        p_strict => true
      );
      
      l_text_config.put('format', l_response_format);

      -- Add verbosity if configured
      if l_settings.ra_text_verbosity is not null then
        l_text_config.put('verbosity', l_settings.ra_text_verbosity);
      end if;

      l_input_obj.put('text', l_text_config);
    elsif l_settings.ra_text_verbosity is not null then
      -- Just verbosity, no format
      l_text_config := json_object_t();
      l_text_config.put('verbosity', l_settings.ra_text_verbosity);
      l_input_obj.put('text', l_text_config);
    end if;

    -- Get all available tools formatted for Responses API. Fetch when local tools
    -- are enabled OR when provider (server-side) tools were supplied.
    if l_settings.enable_tools
       or (l_settings.provider_tools is not null and l_settings.provider_tools.get_size > 0) then
      l_tools := uc_ai_tools_api.get_tools_array(uc_ai.c_provider_responses_api, p_tool_tags => l_settings.tool_tags, p_enable_tools => l_settings.enable_tools, p_provider_tools => l_settings.provider_tools, p_programmatic_tools => l_settings.enable_programmatic_tools, p_run_context => l_settings.ctx_run_context);
      if l_tools.get_size > 0 then
        l_input_obj.put('tools', l_tools);
      end if;
    end if;

    -- Configure reasoning
    if l_settings.enable_reasoning then
      l_reasoning_config := json_object_t();

      -- Set reasoning effort
      l_reasoning_config.put('effort', coalesce(l_settings.ra_reasoning_effort, l_settings.reasoning_level, 'medium'));

      -- Set reasoning summary verbosity
      if l_settings.ra_reasoning_summary is not null then
        l_reasoning_config.put('summary', coalesce(l_settings.ra_reasoning_summary, 'auto'));
      end if;

      l_input_obj.put('reasoning', l_reasoning_config);
    end if;

    -- Set max tool calls
    if p_max_tool_calls is not null then
      l_input_obj.put('max_tool_calls', p_max_tool_calls);
    end if;

    -- Configure storage and encrypted reasoning
    l_input_obj.put('store', coalesce(l_settings.ra_store_responses, false));

    -- With store=false the provider persists nothing, so a reasoning item can only
    -- be replayed on the next tool turn when the response carries its encrypted
    -- blob. Ask for the blob whenever reasoning is on and storage is off, not only
    -- when the caller set the flag - otherwise the chain of thought is dropped on
    -- every tool turn of a reasoning run.
    if l_settings.ra_include_encrypted_reasoning
       or (l_settings.enable_reasoning and not coalesce(l_settings.ra_store_responses, false))
    then
      l_include_array := json_array_t();
      l_include_array.append('reasoning.encrypted_content');
      l_input_obj.put('include', l_include_array);
    end if;

    -- Merge user-supplied extra body properties (reserved keys like input/model
    -- are protected inside apply_extra_body)
    uc_ai_settings.apply_extra_body(l_input_obj, l_settings);

    -- Make the API call
    l_api_response := internal_generate_text(l_input_obj, l_settings);
    accumulate_usage(l_api_response, l_usage_input, l_usage_output, l_usage_total, l_usage_reasoning);

    -- Initialize unified result object
    l_result := json_object_t();
    l_result.put('tool_calls_count', 0);
    
    -- Convert output to normalized LM messages (with response_id embedded)
    if l_api_response.has('output') and not l_api_response.get('output').is_null then
      l_output := l_api_response.get_array('output');
      
      -- Check if output contains function calls that need execution
      declare
        l_has_function_calls boolean := false;
        l_output_item json_object_t;
        l_tool_calls_count pls_integer := 0;
        l_current_items json_array_t := l_items.clone;
        l_current_response json_object_t := l_api_response;
        l_current_output json_array_t;
      begin
        -- Loop to handle tool calling
        <<tool_execution_loop>>
        loop
          l_has_function_calls := false;
          l_current_output := l_current_response.get_array('output');
          l_curr_response_id := l_api_response.get_string('id');
          l_prev_response_id := l_curr_response_id;
          
          -- Check for function calls in output
          <<check_function_calls>>
          for i in 0 .. l_current_output.get_size - 1
          loop
            l_output_item := treat(l_current_output.get(i) as json_object_t);
            if l_output_item.get_string('type') = 'function_call' then
              l_has_function_calls := true;
              exit check_function_calls;
            end if;
          end loop check_function_calls;
          
          -- The loop ends for one of two reasons and they are not the same answer:
          -- the model stopped asking for tools, or the caller's tool budget is
          -- used up with a tool call still outstanding. Record the second so the
          -- result reports 'max_tool_calls_exceeded', as every other provider does.
          if not l_has_function_calls then
            exit tool_execution_loop;
          elsif l_tool_calls_count >= p_max_tool_calls then
            l_max_calls_exceeded := true;
            uc_ai_logger.log_warn('Stopping at max_tool_calls (' || p_max_tool_calls || ') with tool calls outstanding', l_scope);
            exit tool_execution_loop;
          end if;
          
          uc_ai_logger.log('Found function calls in output, executing tools', l_scope, 'Previous response_id: ' || l_prev_response_id);

          -- Convert function calls to normalized assistant message and add to global array
          declare
            l_assistant_content json_array_t := json_array_t();
            l_assistant_message json_object_t;
            l_tool_use_content json_object_t;
            l_has_tool_calls boolean := false;
          begin
            <<convert_function_calls>>
            for i in 0 .. l_current_output.get_size - 1
            loop
              l_output_item := treat(l_current_output.get(i) as json_object_t);

              case l_output_item.get_string('type')
                when 'function_call' then
                  l_has_tool_calls := true;

                  -- Create tool_use content item
                  l_tool_use_content := uc_ai_message_api.create_tool_call_content(
                    p_tool_call_id => l_output_item.get_string('call_id'),
                    p_tool_name    => l_output_item.get_string('name'),
                    p_args         => l_output_item.get_clob('arguments')
                  );

                  l_assistant_content.append(l_tool_use_content);

                when 'reasoning' then
                  l_assistant_content.append(build_reasoning_content(l_output_item));

                else
                  null;
              end case;
            end loop convert_function_calls;
            
            -- Add assistant message with tool_use content to normalized messages
            if l_has_tool_calls then
              l_assistant_message := uc_ai_message_api.create_assistant_message(
                p_content => l_assistant_content
              );
              l_conversation_msgs.append(l_assistant_message);
            end if;
          end;
          
          -- Add current output items to the items array.
          -- Skip reasoning items that have no encrypted_content when store=false — OpenAI
          -- rejects their ids because nothing is persisted server-side to reconstitute them.
          <<add_output_items>>
          for i in 0 .. l_current_output.get_size - 1
          loop
            declare
              l_item json_object_t;
              l_skip boolean := false;
            begin
              l_item := treat(l_current_output.get(i) as json_object_t);
              if l_item.get_string('type') = 'reasoning'
                 and not nvl(l_settings.ra_store_responses, false)
                 and (not l_item.has('encrypted_content')
                      or l_item.get('encrypted_content').is_null) then
                l_skip := true;
              end if;

              if not l_skip then
                l_current_items.append(l_item);
              end if;
            end;
          end loop add_output_items;
          
          -- Execute each function call and add results
          declare
            l_tool_content json_array_t := json_array_t();
            l_tool_message json_object_t;
          begin
            <<execute_function_calls>>
            for i in 0 .. l_current_output.get_size - 1
            loop
              l_output_item := treat(l_current_output.get(i) as json_object_t);
              
              if l_output_item.get_string('type') = 'function_call' then
                declare
                  l_call_id varchar2(4000 char);
                  l_tool_name varchar2(4000 char);
                  l_arguments_str clob;
                  l_arguments_obj json_object_t;
                  l_tool_result clob;
                  l_function_output_item json_object_t;
                  l_tool_result_content json_object_t;
                begin
                  l_call_id := l_output_item.get_string('call_id');
                  l_tool_name := l_output_item.get_string('name');
                  l_arguments_str := l_output_item.get_clob('arguments');

                  if l_arguments_str is null or l_arguments_str = '{}' then
                    l_arguments_obj := json_object_t();
                  else
                    l_arguments_obj := json_object_t.parse(l_arguments_str);

                    -- Some models wrap the arguments in a "parameters" object.
                    -- Unwrap only when that key really holds an object: a tool may
                    -- declare a scalar property named "parameters", and the
                    -- unconditional unwrap turned those arguments into NULL, which
                    -- uc_ai_tools_api then replaces with an empty object - the
                    -- handler runs with nothing. Same guard as the Mistral branch
                    -- in uc_ai_openai.
                    if l_arguments_obj.has('parameters')
                       and l_arguments_obj.get('parameters').is_object
                    then
                      l_arguments_obj := treat(l_arguments_obj.get('parameters') as json_object_t);
                    end if;
                  end if;
                  
                  uc_ai_logger.log('Executing tool: ' || l_tool_name, l_scope, 'Arguments: ' || l_arguments_str);

                  -- Fire the per-tool-call hook (may veto by raising, stopping the run)
                  uc_ai_tools_api.before_tool_call(p_tool_code => l_tool_name, p_settings => l_settings);

                  -- Execute the tool (or run the code-mode program in the sandbox)
                  l_tool_result := uc_ai_tools_api.execute_agent_tool(
                    p_tool_code => l_tool_name,
                    p_arguments => l_arguments_obj,
                    p_settings  => l_settings
                  );
                  
                  uc_ai_logger.log('Tool result for ' || l_tool_name, l_scope, l_tool_result);
                  
                  -- Create function_call_output item for API
                  l_function_output_item := json_object_t();
                  l_function_output_item.put('type', 'function_call_output');
                  l_function_output_item.put('call_id', l_call_id);
                  l_function_output_item.put('output', l_tool_result);
                  
                  -- Add to items array
                  l_current_items.append(l_function_output_item);
                  
                  -- Create tool_result content for normalized message
                  l_tool_result_content := uc_ai_message_api.create_tool_result_content(
                    p_tool_call_id => l_call_id,
                    p_tool_name    => l_tool_name,
                    p_result       => l_tool_result
                  );
                  l_tool_content.append(l_tool_result_content);
                  
                  l_tool_calls_count := l_tool_calls_count + 1;
                exception
                  when others then
                    uc_ai_logger.log_error('Error executing tool: ' || l_tool_name, l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
                    raise;
                end;
              end if;
            end loop execute_function_calls;
            
            -- Add user message with tool results to normalized messages
            if l_tool_content.get_size > 0 then
              l_tool_message := uc_ai_message_api.create_tool_message(
                p_content => l_tool_content
              );
              l_conversation_msgs.append(l_tool_message);
            end if;
          end;

          -- Make another API call with updated items
          l_input_obj.put('input', l_current_items);
          l_current_response := internal_generate_text(l_input_obj, l_settings);
          accumulate_usage(l_current_response, l_usage_input, l_usage_output, l_usage_total, l_usage_reasoning);
          
          uc_ai_logger.log('Made follow-up API call after tool execution', l_scope);
        end loop tool_execution_loop;
        
        -- Store final tool calls count
        l_result.put('tool_calls_count', l_tool_calls_count);

        -- The last response still asked for a tool: the run ends on tool calls,
        -- not on a completed answer (hasFunctionCall in the AI SDK mapping).
        l_ends_with_tool_call := l_has_function_calls;
        
        -- Use the final response output for conversion
        l_output := l_current_response.get_array('output');
        l_api_response := l_current_response;
      end;
      
      -- Convert final output to normalized messages and add to global array
      if l_curr_response_id is not null then
        l_normalized_messages := convert_output_to_lm_messages(l_output, l_curr_response_id);
      else
        l_normalized_messages := convert_output_to_lm_messages(l_output);
      end if;
      
      -- Add final output messages to the per-call conversation history
      <<add_final_messages>>
      for i in 0 .. l_normalized_messages.get_size - 1
      loop
        l_conversation_msgs.append(l_normalized_messages.get(i));
      end loop add_final_messages;

      -- Extract output text for simple usage
      l_output_text := extract_output_text(l_output);
      l_final_message := l_output_text;
    else
      -- A 200 with no 'output' array is not an answer. Returning a null
      -- final_message here hid the real cause - almost always
      -- incomplete_details.reason - behind a result that looked successful.
      -- The AI SDK raises on the same condition.
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_provider_response
      , p_scope      => l_scope
      , p0           => 'Responses API'
      , p1           => 'response contains no output'
                        || case
                             when get_incomplete_reason(l_api_response) is not null
                             then ' (' || get_incomplete_reason(l_api_response) || ')'
                           end
      , p_extra      => l_api_response.to_clob
      );
    end if;

    -- Always set final_message so the result contract matches other providers
    -- (anthropic/google/openai-chat/ollama/oci all include the key, even if null).
    -- Models can return only reasoning with no output_text, in which case this is null.
    l_result.put('final_message', l_final_message);

    -- Use the per-call conversation history (already contains full history)
    l_result.put('messages', l_conversation_msgs);
    
    -- Finish reason. The Responses API never sends a 'stop_reason' key; reading it
    -- pinned every run to 'stop' and made 'length' and 'content_filter'
    -- unreachable. The outcome lives in 'status' plus 'incomplete_details.reason'.
    -- Mapping follows map-openai-responses-finish-reason.ts of the AI SDK.
    l_incomplete_reason := get_incomplete_reason(l_api_response);

    l_finish_reason :=
      case
        when l_max_calls_exceeded                      then 'max_tool_calls_exceeded'
        when l_incomplete_reason = 'max_output_tokens' then uc_ai.c_finish_reason_length
        when l_incomplete_reason = 'content_filter'    then uc_ai.c_finish_reason_content_filter
        when l_ends_with_tool_call                     then uc_ai.c_finish_reason_tool_calls
        else uc_ai.c_finish_reason_stop
      end;

    -- An incomplete response whose reason the mapping does not know still reports
    -- 'stop', because there is no constant for it, so say what was lost.
    if l_api_response.get_string('status') = 'incomplete'
       and l_finish_reason = uc_ai.c_finish_reason_stop
    then
      uc_ai_logger.log_warn('Unmapped incomplete_details.reason: ' || nvl(l_incomplete_reason, 'null'), l_scope);
    end if;

    l_result.put('finish_reason', l_finish_reason);
    
    -- Add normalized usage information, summed over every request of this call
    declare
      l_usage_obj json_object_t := json_object_t();
    begin
      l_usage_obj.put('prompt_tokens', l_usage_input);
      l_usage_obj.put('completion_tokens', l_usage_output);
      l_usage_obj.put('reasoning_tokens', l_usage_reasoning);
      l_usage_obj.put('total_tokens', l_usage_total);
      l_result.put('usage', l_usage_obj);
    end;
    
    -- Add model information
    if l_api_response.has('model') then
      l_result.put('model', l_api_response.get_string('model'));
    end if;
    
    -- Add provider info
    l_result.put('provider', coalesce(l_settings.provider_override, uc_ai.c_provider_openai));
    
    uc_ai_logger.log('Completed generate_text with Responses API', l_scope);
    
    return l_result;

  exception
    when others then
      uc_ai_logger.log_error('Error in generate_text', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end generate_text;

end uc_ai_responses_api;
/
