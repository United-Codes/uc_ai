create or replace package body uc_ai_chat_client as

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  c_err_policy constant pls_integer := -20910;

  c_letters constant varchar2(52 char) := 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  c_digits  constant varchar2(10 char) := '0123456789';

  c_max_name_length constant pls_integer := 255;

  c_type_success constant varchar2(10 char) := 'success';
  c_type_error   constant varchar2(10 char) := 'error';

  -- The same words end every built-in tool description: the model must know the
  -- limits of a client tool before it calls one.
  c_client_note constant varchar2(1000 char) :=
       ' The action runs in the browser of the user after your answer. You get no result.'
    || ' Only the allowed values work. A rejection lists them. Never pass a URL.';

  -- ============================================================================
  -- Small helpers
  -- ============================================================================

  function is_builtin(
    p_tool_code in varchar2
  ) return boolean
  as
  begin
    -- an IN test with a null left side is null, not false
    if p_tool_code in (c_tool_refresh_region, c_tool_navigate, c_tool_set_item, c_tool_show_message) then
      return true;
    end if;
    return false;
  end is_builtin;

  -- True when every character of the text is in p_allowed. Locale independent:
  -- no regular expression, because a "$" can match before a trailing line break
  -- and a "[A-Z]" range can follow the collation. The sentinel '~' maps to itself,
  -- so a '~' in the text is not removed and the text fails the test.
  function only_chars(
    p_text    in varchar2,
    p_allowed in varchar2
  ) return boolean
  as
  begin
    return translate(p_text, '~' || p_allowed, '~') is null;
  end only_chars;

  function clean_message_text(
    p_text in varchar2
  ) return varchar2
  as
  begin
    return regexp_replace(p_text, '[[:cntrl:]]', null);
  end clean_message_text;

  -- Each *_problem function returns null for a good value, else the reason.
  -- They judge the RAW text: upper() comes only after they said yes.
  function region_problem(
    p_value in varchar2
  ) return varchar2
  as
  begin
    if p_value is null
       or length(p_value) > c_max_name_length
       or not only_chars(substr(p_value, 1, 1), c_letters)
       or not only_chars(p_value, c_letters || c_digits || '_-')
    then
      return 'A region static id starts with a letter, has at most 255 characters and uses only letters, digits, _ and -.';
    end if;
    return null;
  end region_problem;

  function page_problem(
    p_value in varchar2
  ) return varchar2
  as
  begin
    if p_value is null
       or length(p_value) > c_max_name_length
       or not only_chars(p_value, c_letters || c_digits || '_-')
    then
      return 'A page is a page id or a page alias with letters, digits, _ and - only. A URL is never allowed.';
    end if;
    return null;
  end page_problem;

  function item_problem(
    p_value in varchar2
  ) return varchar2
  as
  begin
    if p_value is null
       or length(p_value) > c_max_name_length
       or not only_chars(p_value, c_letters || c_digits || '_')
    then
      return 'An item name has at most 255 characters and uses only letters, digits and _.';
    end if;
    return null;
  end item_problem;

  -- Is the value one of the strings of the array?
  function in_list(
    p_list        in json_array_t,
    p_value       in varchar2,
    p_ignore_case in boolean
  ) return boolean
  as
    l_el   json_element_t;
    l_text varchar2(4000 char);
  begin
    if p_list is null or p_value is null then
      return false;
    end if;
    <<element_loop>>
    for i in 0 .. p_list.get_size - 1 loop
      l_el := p_list.get(i);
      if l_el.is_string then
        l_text := p_list.get_string(i);
        if (p_ignore_case and upper(l_text) = upper(p_value))
           or (not p_ignore_case and l_text = p_value)
        then
          return true;
        end if;
      end if;
    end loop element_loop;
    return false;
  end in_list;

  -- "Allowed values: a, b, c" (at most c_max_listed_values), or a sentence that
  -- says that nothing is allowed.
  function allowed_text(
    p_what in varchar2,
    p_list in json_array_t
  ) return varchar2
  as
    l_text  varchar2(32000 char);
    l_size  pls_integer := 0;
    l_shown pls_integer;
  begin
    if p_list is not null then
      l_size := p_list.get_size;
    end if;
    l_shown := least(l_size, c_max_listed_values);
    if l_size = 0 then
      return 'No ' || p_what || ' is allowed in this chat.';
    end if;
    <<value_loop>>
    for i in 0 .. l_shown - 1 loop
      l_text := l_text || case when i > 0 then ', ' end || p_list.get_string(i);
    end loop value_loop;
    if l_size > l_shown then
      l_text := l_text || ' and ' || (l_size - l_shown) || ' more';
    end if;
    return substr('This ' || p_what || ' is not allowed. Allowed: ' || l_text || '.', 1, 4000);
  end allowed_text;

  -- A string or number member as text. A missing member (and, when p_required,
  -- a JSON null) gives the reason; so does any other type.
  procedure get_text(
    p_obj      in  json_object_t,
    p_key      in  varchar2,
    p_required in  boolean,
    po_text    out nocopy varchar2,
    po_reason  out nocopy varchar2
  )
  as
    l_el json_element_t;
  begin
    po_text   := null;
    po_reason := null;
    l_el := p_obj.get(p_key);

    if l_el is null or l_el.is_null then
      if p_required then
        po_reason := 'The argument ' || p_key || ' is required.';
      end if;
    elsif l_el.is_string then
      po_text := p_obj.get_string(p_key);
    elsif l_el.is_number then
      po_text := trim(to_char(p_obj.get_number(p_key), 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''));
    else
      po_reason := 'The argument ' || p_key || ' must be a string or a number.';
    end if;
  end get_text;

  -- ============================================================================
  -- Policy API
  -- ============================================================================

  -- Raises -20910 unless the tool is a client tool, and for a value that does not
  -- fit the tool. Returns the value in the form that is stored.
  function checked_value(
    p_tool_code in varchar2,
    p_value     in varchar2,
    p_for_allow in boolean
  ) return varchar2
  as
    l_problem varchar2(4000 char);
  begin
    if p_value is not null and length(p_value) > c_max_name_length then
      raise_application_error(c_err_policy, 'The value is longer than 255 characters');
    end if;

    if p_tool_code = c_tool_show_message then
      if p_value is not null then
        raise_application_error(c_err_policy, c_tool_show_message || ' takes no value');
      end if;
      return null;
    elsif not is_builtin(p_tool_code) then
      -- custom client tool: its own validator body decides what a value means
      return p_value;
    end if;

    -- A built-in tool that needs a value is on but can never succeed without one.
    -- Revoking without a value removes every value of the tool.
    if p_value is null then
      if p_for_allow then
        raise_application_error(c_err_policy, p_tool_code || ' needs a value');
      end if;
      return null;
    end if;

    l_problem := case p_tool_code
                   when c_tool_refresh_region then region_problem(p_value)
                   when c_tool_navigate       then page_problem(p_value)
                   else                            item_problem(p_value)
                 end;
    if l_problem is not null then
      raise_application_error(
        c_err_policy,
        case when p_for_allow then 'Wrong value for ' else 'Cannot revoke a wrong value of ' end
        || p_tool_code || ': ' || l_problem
      );
    end if;

    return case when p_tool_code = c_tool_refresh_region then p_value else upper(p_value) end;
  end checked_value;

  procedure allow_tool(
    p_app_id    in number,
    p_tool_code in varchar2,
    p_value     in varchar2 default null,
    p_page_id   in number   default null
  )
  as
    l_value  uc_ai_chat_client_policy.allowed_value%type;
    l_exists boolean;
    l_found  pls_integer;
  begin
    if p_app_id is null then
      raise_application_error(c_err_policy, 'The application id is required');
    end if;

    -- @dblinter ignore(G-8110): count(*) over dual with exists is the existence probe itself, it reads at most one row
    select count(*)
      into l_found
      from dual
     where exists (
       select 1
         from uc_ai_tools t
        where t.code = p_tool_code
          and t.execution_target = 'client'
     );
    l_exists := l_found = 1;
    if not l_exists then
      raise_application_error(c_err_policy, 'There is no client tool with the code ' || substr(p_tool_code, 1, 100));
    end if;

    l_value := checked_value(p_tool_code, p_value, true);

    merge into uc_ai_chat_client_policy p
    using (select p_app_id as app_id, p_page_id as page_id, p_tool_code as tool_code, l_value as allowed_value
             from dual) s
       on (    p.app_id    = s.app_id
           and p.tool_code = s.tool_code
           and (p.page_id = s.page_id or (p.page_id is null and s.page_id is null))
           and (p.allowed_value = s.allowed_value or (p.allowed_value is null and s.allowed_value is null)))
     when not matched then
       insert (app_id, page_id, tool_code, allowed_value)
       values (s.app_id, s.page_id, s.tool_code, s.allowed_value);
  end allow_tool;

  procedure revoke_tool(
    p_app_id    in number,
    p_tool_code in varchar2,
    p_value     in varchar2 default null,
    p_page_id   in number   default null
  )
  as
    l_value uc_ai_chat_client_policy.allowed_value%type;
  begin
    l_value := checked_value(p_tool_code, p_value, false);

    delete from uc_ai_chat_client_policy p
     where p.app_id    = p_app_id
       and p.tool_code = p_tool_code
       and (p.page_id = p_page_id or (p.page_id is null and p_page_id is null))
       and (l_value is null or p.allowed_value = l_value);
  end revoke_tool;

  function policy_snapshot(
    p_app_id  in number,
    p_page_id in number
  ) return clob
  as
    l_policy json_object_t := json_object_t();
    l_values json_array_t;
  begin
    if p_app_id is null then
      return null;
    end if;

    <<policy_rows>>
    for rec in (
      select p.tool_code, p.allowed_value
        from uc_ai_chat_client_policy p
        join uc_ai_tools t
          on t.code = p.tool_code
       where p.app_id = p_app_id
         and (p.page_id is null or p.page_id = p_page_id)
         and t.active = 1
         and t.execution_target = 'client'
       group by p.tool_code, p.allowed_value
       order by p.tool_code, p.allowed_value
    ) loop
      if not l_policy.has(rec.tool_code) then
        l_policy.put(rec.tool_code, json_array_t());
      end if;
      if rec.allowed_value is not null then
        -- @dblinter ignore(G-2135): append changes the array inside l_policy in place, the DOM type is a reference
        l_values := l_policy.get_array(rec.tool_code);
        l_values.append(rec.allowed_value);
      end if;
    end loop policy_rows;

    if l_policy.get_size = 0 then
      return null;
    end if;
    return l_policy.to_clob;
  end policy_snapshot;

  -- ============================================================================
  -- The gate
  -- ============================================================================

  -- The snapshot of the turn that runs now, or null. Null whenever one condition
  -- of the gate fails or anything goes wrong.
  function current_policy
    return clob
  as
    c_scope      constant varchar2(61 char) := c_scope_prefix || 'current_policy';
    l_ctx        uc_ai.t_exec_context;
    l_rows       pls_integer;
    l_parent     number;
    l_policy     clob;
  begin
    l_ctx := uc_ai.get_exec_context;
    if l_ctx.session_id is null or l_ctx.exec_id is null then
      return null;
    end if;

    -- Only a top-level execution: the one of the turn itself
    begin
      select e.parent_execution_id
        into l_parent
        from uc_ai_agent_executions e
       where e.id = l_ctx.exec_id;
    exception
      when no_data_found then
        return null;
    end;
    if l_parent is not null then
      return null;
    end if;

    -- Exactly one processing turn: with two the call cannot be tied to a snapshot
    -- @dblinter ignore(G-8110): the number of rows IS the check (exactly one), not an existence probe
    select count(*)
      into l_rows
      from uc_ai_chat_messages m
     where m.session_id = l_ctx.session_id
       and m.role = 'user'
       and m.turn_status = 'processing';
    if l_rows <> 1 then
      return null;
    end if;

    begin
      select m.client_tools
        into l_policy
        from uc_ai_chat_messages m
       where m.session_id = l_ctx.session_id
         and m.role = 'user'
         and m.turn_status = 'processing';
    exception
      when no_data_found or too_many_rows then -- the turn changed between the two reads
        return null;
    end;
    return l_policy;
  exception
    when others then -- @dblinter ignore(G-5040): the gate fails closed, an error must never open it or reach the tool call
      uc_ai_logger.log_error(
        'Could not read the client tool policy of the turn, the tool stays disabled',
        c_scope,
        sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      return null;
  end current_policy;

  function is_tool_enabled(
    p_tool_code in varchar2
  ) return boolean
  as
    l_policy json_object_t;
    l_text   clob;
  begin
    l_text := current_policy;
    if l_text is null or p_tool_code is null then
      return false;
    end if;
    l_policy := treat(json_element_t.parse(l_text) as json_object_t);
    return l_policy.has(p_tool_code);
  exception
    when others then -- @dblinter ignore(G-5040): fail closed, never raises (see current_policy)
      return false;
  end is_tool_enabled;

  -- ============================================================================
  -- Validation
  -- ============================================================================

  function validate_call(
    p_tool_code in varchar2,
    p_arguments in clob,
    p_policy    in clob
  ) return varchar2
  as
    l_el      json_element_t;
    l_args    json_object_t;
    l_policy  json_object_t;
    l_allowed json_array_t;
    l_text    varchar2(32767 char);
    l_clean   varchar2(32767 char);
    l_reason  varchar2(4000 char);
  begin
    if not is_builtin(p_tool_code) then
      return null;
    end if;

    -- The policy: the tool must be on
    begin
      l_el := json_element_t.parse(p_policy);
      if l_el is null or not l_el.is_object then
        return 'The tool ' || p_tool_code || ' is not enabled in this chat.';
      end if;
      l_policy := treat(l_el as json_object_t);
    exception
      when others then -- @dblinter ignore(G-5040): a policy that does not parse means "not enabled"
        return 'The tool ' || p_tool_code || ' is not enabled in this chat.';
    end;
    if not l_policy.has(p_tool_code) then
      return 'The tool ' || p_tool_code || ' is not enabled in this chat.';
    end if;
    l_el := l_policy.get(p_tool_code);
    if l_el.is_array then
      l_allowed := treat(l_el as json_array_t);
    else
      l_allowed := json_array_t();
    end if;

    -- The arguments: a JSON object
    begin
      l_el := json_element_t.parse(p_arguments);
      if l_el is null or not l_el.is_object then
        return 'The arguments must be a valid JSON object.';
      end if;
      l_args := treat(l_el as json_object_t);
    exception
      when others then -- @dblinter ignore(G-5040): arguments that do not parse are a rejection, not an error
        return 'The arguments must be a valid JSON object.';
    end;

    case p_tool_code
      when c_tool_refresh_region then
        get_text(l_args, 'region', true, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        l_reason := region_problem(l_text);
        if l_reason is not null then
          return l_reason;
        end if;
        if not in_list(l_allowed, l_text, false) then
          return allowed_text('region', l_allowed);
        end if;

      when c_tool_navigate then
        get_text(l_args, 'page', true, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        l_reason := page_problem(l_text);
        if l_reason is not null then
          return l_reason;
        end if;
        if not in_list(l_allowed, l_text, true) then
          return allowed_text('page', l_allowed);
        end if;

      when c_tool_set_item then
        get_text(l_args, 'item', true, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        l_reason := item_problem(l_text);
        if l_reason is not null then
          return l_reason;
        end if;
        if not in_list(l_allowed, l_text, true) then
          return allowed_text('item', l_allowed);
        end if;
        get_text(l_args, 'value', true, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        if length(l_text) > c_max_item_value then
          return 'The argument value has more than ' || c_max_item_value || ' characters.';
        end if;

      when c_tool_show_message then
        get_text(l_args, 'text', true, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        l_clean := clean_message_text(l_text);
        if trim(l_clean) is null then
          return 'The argument text is empty.';
        end if;
        if length(l_clean) > c_max_message_length then
          return 'The argument text has more than ' || c_max_message_length || ' characters.';
        end if;
        get_text(l_args, 'type', false, l_text, l_reason);
        if l_reason is not null then
          return l_reason;
        end if;
        if l_text is not null and l_text not in (c_type_success, c_type_error) then
          return 'The argument type must be ' || c_type_success || ' or ' || c_type_error || '.';
        end if;
    end case;

    return null;
  exception
    when others then -- @dblinter ignore(G-5040): validate_call never raises, a call that cannot be checked is rejected
      return 'The call could not be checked, so it was rejected.';
  end validate_call;

  function validate_call(
    p_tool_code in varchar2,
    p_arguments in clob
  ) return varchar2
  as
  begin
    if not is_builtin(p_tool_code) then
      return null;
    end if;
    return validate_call(p_tool_code, p_arguments, current_policy);
  end validate_call;

  -- ============================================================================
  -- Registration of the built-in tools
  -- ============================================================================

  procedure merge_builtin(
    p_tool_code   in varchar2,
    p_description in varchar2,
    p_json_schema in varchar2
  )
  as
    -- @dblinter ignore(g-2135): merge_tool_from_schema is a function; the tool id it
    -- returns is of no use to the registration
    l_id uc_ai_tools.id%type;
  begin
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code        => p_tool_code,
      p_description      => p_description || c_client_note,
      p_function_call    => 'return uc_ai_chat_client.validate_call(''' || p_tool_code || ''', :ARGUMENTS);',
      p_json_schema      => json_object_t.parse(p_json_schema),
      p_tags             => apex_t_varchar2('apex_client'),
      p_code_mode_access => 'direct',
      p_execution_target => 'client'
    );
  end merge_builtin;

  procedure register_builtin_tools
  as
  begin
    merge_builtin(
      c_tool_refresh_region,
      'Refreshes one region of the APEX page the user looks at. Pass the static id of the region.',
      q'[{
        "type": "object",
        "properties": {
          "region": {
            "type": "string",
            "description": "Static id of the region to refresh, for example orders."
          }
        },
        "required": ["region"]
      }]'
    );

    merge_builtin(
      c_tool_navigate,
      'Opens another page of the APEX application. Pass the page id or the page alias.',
      q'[{
        "type": "object",
        "properties": {
          "page": {
            "type": "string",
            "description": "Page id or page alias, for example 10 or ORDERS. Not a URL."
          }
        },
        "required": ["page"]
      }]'
    );

    merge_builtin(
      c_tool_set_item,
      'Sets the value of one page item on the APEX page the user looks at.',
      q'[{
        "type": "object",
        "properties": {
          "item": {
            "type": "string",
            "description": "Name of the page item, for example P10_CUSTOMER."
          },
          "value": {
            "type": "string",
            "description": "The new value of the item."
          }
        },
        "required": ["item", "value"]
      }]'
    );

    merge_builtin(
      c_tool_show_message,
      'Shows a short message to the user on the APEX page.',
      q'[{
        "type": "object",
        "properties": {
          "text": {
            "type": "string",
            "maxLength": 500,
            "description": "The message as plain text, at most 500 characters."
          },
          "type": {
            "type": "string",
            "enum": ["success", "error"],
            "description": "Kind of message. The default is success."
          }
        },
        "required": ["text"]
      }]'
    );
  end register_builtin_tools;

end uc_ai_chat_client;
/
