create or replace package body uc_ai_chat_client as

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  c_err_policy constant pls_integer := -20910;

  c_letters constant varchar2(52 char) := 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  c_digits  constant varchar2(10 char) := '0123456789';

  c_max_name_length constant pls_integer := 255;

  c_param_ctx         constant varchar2(10 char) := '_ctx';
  c_param_data_source constant varchar2(20 char) := 'data_source';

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
    if p_tool_code in (c_tool_refresh_region, c_tool_navigate, c_tool_set_item, c_tool_show_message, c_tool_ask_user) then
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

  -- The code of the active tool that a value names (case-insensitive, a provider
  -- prefix like "functions." is ignored), else null. When only the case tells two
  -- tools apart, the exact spelling wins.
  function source_tool_code(
    p_value in varchar2
  ) return varchar2
  as
    l_base  varchar2(255 char);
    l_codes apex_t_varchar2;
  begin
    l_base := substr(p_value, instr(p_value, '.', -1) + 1);

    select t.code
      bulk collect into l_codes
      from uc_ai_tools t
     where t.active = 1
       and lower(t.code) = lower(l_base)
     order by case when t.code = l_base then 0 else 1 end, t.code;
    return case when l_codes.count > 0 then l_codes(1) end;
  end source_tool_code;

  -- Raises -20910 unless the tool is a client tool, and for a value that does not
  -- fit the tool. Returns the value in the form that is stored.
  function checked_value(
    p_tool_code in varchar2,
    p_value     in varchar2,
    p_for_allow in boolean
  ) return varchar2
  as
    l_problem varchar2(4000 char);
    l_source  uc_ai_tools.code%type;
  begin
    if p_value is not null and length(p_value) > c_max_name_length then
      raise_application_error(c_err_policy, 'The value is longer than 255 characters');
    end if;

    if p_tool_code in (c_tool_show_message, c_tool_ask_user) then
      if p_value is not null then
        raise_application_error(c_err_policy, p_tool_code || ' takes no value');
      end if;
      return null;
    elsif not is_builtin(p_tool_code) then
      -- Custom client tool: the values are the codes of the tools whose output
      -- its data_source may use (see THE POLICY in the spec). A value must name an
      -- active tool, so a typo fails here and not silently at run time. The code
      -- is stored as the tool table spells it. A revoke of a name that matches no
      -- tool is not an error: it only matches no row.
      if p_value is null then
        return null;
      end if;
      l_source := source_tool_code(p_value);
      if l_source is null then
        if p_for_allow then
          raise_application_error(
            c_err_policy,
            'There is no active tool with the code ' || substr(p_value, 1, 100)
            || '. The values of a custom client tool are the tools its data_source may read.'
          );
        end if;
        return p_value;
      end if;
      return l_source;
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

  -- The questions of ask_user, checked and in canonical form:
  -- [{"question": text, "options": [text, ...], "allowOther": boolean}].
  -- po_reason is the rejection for the model; then po_questions is null.
  procedure check_questions(
    p_args       in  json_object_t,
    po_questions out nocopy json_array_t,
    po_reason    out nocopy varchar2
  )
  as
    l_el      json_element_t;
    l_list    json_array_t;
    l_q       json_object_t;
    l_opts    json_array_t;
    l_clean   json_array_t;
    l_out     json_object_t;
    l_text    varchar2(32767 char);
    l_nr      varchar2(20 char);
  begin
    po_questions := null;
    po_reason    := null;

    l_el := p_args.get('questions');
    if l_el is null or not l_el.is_array then
      po_reason := 'The argument questions must be an array.';
      return;
    end if;
    l_list := treat(l_el as json_array_t);
    if l_list.get_size < 1 or l_list.get_size > c_max_questions then
      po_reason := 'Ask 1 to ' || c_max_questions || ' questions in one call.';
      return;
    end if;

    po_questions := json_array_t();
    <<question_loop>>
    for i in 0 .. l_list.get_size - 1 loop
      l_nr := 'Question ' || (i + 1);
      l_el := l_list.get(i);
      if l_el is null or not l_el.is_object then
        po_reason := l_nr || ' must be an object.';
        exit question_loop;
      end if;
      l_q := treat(l_el as json_object_t);

      get_text(l_q, 'question', true, l_text, po_reason);
      exit question_loop when po_reason is not null;
      l_text := trim(clean_message_text(l_text));
      if l_text is null then
        po_reason := 'The text of ' || lower(l_nr) || ' is empty.';
        exit question_loop;
      end if;
      if length(l_text) > c_max_question_length then
        po_reason := 'The text of ' || lower(l_nr) || ' has more than ' || c_max_question_length || ' characters.';
        exit question_loop;
      end if;
      l_out := json_object_t();
      l_out.put('question', l_text);

      l_el := l_q.get('options');
      if l_el is null or not l_el.is_array then
        po_reason := l_nr || ' needs an array options.';
        exit question_loop;
      end if;
      l_opts := treat(l_el as json_array_t);
      if l_opts.get_size < c_min_options or l_opts.get_size > c_max_options then
        po_reason := l_nr || ' needs ' || c_min_options || ' to ' || c_max_options || ' options.';
        exit question_loop;
      end if;
      l_clean := json_array_t();
      <<option_loop>>
      for j in 0 .. l_opts.get_size - 1 loop
        l_el := l_opts.get(j);
        if l_el is null or not l_el.is_string then
          po_reason := 'Every option of ' || lower(l_nr) || ' must be a string.';
          exit option_loop;
        end if;
        l_text := trim(clean_message_text(l_opts.get_string(j)));
        if l_text is null or length(l_text) > c_max_option_length then
          po_reason := 'Every option of ' || lower(l_nr) || ' must have 1 to ' || c_max_option_length || ' characters.';
          exit option_loop;
        end if;
        l_clean.append(l_text);
      end loop option_loop;
      exit question_loop when po_reason is not null;
      l_out.put('options', l_clean);

      l_el := l_q.get('allow_other');
      if l_el is not null and not l_el.is_null and not l_el.is_boolean then
        po_reason := 'The argument allow_other of ' || lower(l_nr) || ' must be true or false.';
        exit question_loop;
      end if;
      l_out.put('allowOther', l_el is null or l_el.is_null or l_q.get_boolean('allow_other'));

      po_questions.append(l_out);
    end loop question_loop;

    if po_reason is not null then
      po_questions := null;
    end if;
  end check_questions;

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
    l_qs      json_array_t;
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

      when c_tool_ask_user then
        check_questions(l_args, l_qs, l_reason);
        if l_reason is not null then
          return l_reason;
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
  -- The actions of a turn
  -- ============================================================================

  -- The tool name without a provider prefix: a model of one provider writes
  -- "functions.apex_navigate" for the tool apex_navigate.
  function base_name(
    p_name in varchar2
  ) return varchar2
  as
  begin
    return substr(p_name, instr(p_name, '.', -1) + 1);
  end base_name;

  -- The client tool a call names: its stored code and id. The name is matched
  -- case-insensitive. When only the upper/lower case tells two tools apart and
  -- none equals the name exactly, the call is ambiguous and names no tool.
  procedure find_client_tool(
    p_name    in  varchar2,
    po_code   out nocopy varchar2,
    po_tool_id out nocopy number
  )
  as
    l_base  varchar2(255 char);
    l_codes apex_t_varchar2;
    l_ids   apex_t_number;
  begin
    po_code    := null;
    po_tool_id := null;
    l_base := base_name(p_name);
    if l_base is null then
      return;
    end if;

    select t.code, t.id
      bulk collect into l_codes, l_ids
      from uc_ai_tools t
     where t.execution_target = 'client'
       and t.active = 1
       and lower(t.code) = lower(l_base)
     order by case when t.code = l_base then 0 else 1 end;

    if l_codes.count > 0 and (l_codes.count = 1 or l_codes(1) = l_base) then
      po_code    := l_codes(1);
      po_tool_id := l_ids(1);
    end if;
  end find_client_tool;

  -- The arguments of a recorded call as an object, else null.
  function call_args(
    p_call in json_object_t
  ) return json_object_t
  as
    l_el json_element_t;
  begin
    l_el := p_call.get('args');
    if l_el is null or l_el.is_null then
      return null;
    end if;
    if l_el.is_object then
      return treat(l_el as json_object_t);
    end if;
    if l_el.is_string then
      begin
        l_el := json_element_t.parse(p_call.get_clob('args'));
        if l_el.is_object then
          return treat(l_el as json_object_t);
        end if;
      exception
        when others then -- @dblinter ignore(G-5040): arguments that are no JSON object give no action
          return null;
      end;
    end if;
    return null;
  end call_args;

  -- Did the validator of the tool answer "queued"?
  function is_queued(
    p_call in json_object_t
  ) return boolean
  as
    l_el json_element_t;
  begin
    l_el := p_call.get('output');
    if l_el is null or not l_el.is_object then
      return false;
    end if;
    l_el := treat(l_el as json_object_t).get('status');
    return l_el is not null and l_el.is_string and l_el.to_string = '"queued"';
  exception
    when others then -- @dblinter ignore(G-5040): an output that cannot be read is not "queued"
      return false;
  end is_queued;

  -- The payload of a built-in tool: the canonical keys, built from the values
  -- that validate_call has accepted. Nothing else of the model's arguments is
  -- passed on.
  function builtin_args(
    p_tool_code in varchar2,
    p_args      in json_object_t
  ) return json_object_t
  as
    l_out    json_object_t := json_object_t();
    l_text   varchar2(32767 char);
    l_reason varchar2(4000 char);
    l_qs     json_array_t;
  begin
    case p_tool_code
      when c_tool_refresh_region then
        get_text(p_args, 'region', true, l_text, l_reason);
        l_out.put('region', l_text);

      when c_tool_navigate then
        get_text(p_args, 'page', true, l_text, l_reason);
        l_out.put('page', upper(l_text));

      when c_tool_set_item then
        get_text(p_args, 'item', true, l_text, l_reason);
        l_out.put('item', upper(l_text));
        get_text(p_args, 'value', true, l_text, l_reason);
        l_out.put('value', l_text);

      when c_tool_show_message then
        get_text(p_args, 'text', true, l_text, l_reason);
        l_out.put('text', clean_message_text(l_text));
        get_text(p_args, 'type', false, l_text, l_reason);
        l_out.put('type', coalesce(l_text, c_type_success));

      when c_tool_ask_user then
        check_questions(p_args, l_qs, l_reason);
        l_out.put('questions', l_qs);
    end case;
    return l_out;
  end builtin_args;

  -- The rows of a data source as a clean array: at most c_max_data_rows objects
  -- with scalar cells (string, number, boolean, null). Raises when a row or cell
  -- does not fit.
  function clean_rows(
    p_rows in json_array_t
  ) return json_array_t
  as
    l_out  json_array_t := json_array_t();
    l_row  json_object_t;
    l_new  json_object_t;
    l_keys json_key_list;
    l_el   json_element_t;
  begin
    if p_rows.get_size > c_max_data_rows then
      raise_application_error(-20000, 'the data source has more than ' || c_max_data_rows || ' rows');
    end if;

    <<row_loop>>
    for i in 0 .. p_rows.get_size - 1 loop
      l_el := p_rows.get(i);
      if l_el is null or not l_el.is_object then
        raise_application_error(-20000, 'row ' || (i + 1) || ' of the data source is not an object');
      end if;
      l_row  := treat(l_el as json_object_t);
      l_new  := json_object_t();
      l_keys := l_row.get_keys;
      <<cell_loop>>
      for k in 1 .. l_keys.count loop
        l_el := l_row.get(l_keys(k));
        if l_el is null or l_el.is_null then
          l_new.put_null(l_keys(k));
        elsif l_el.is_string then
          l_new.put(l_keys(k), l_row.get_string(l_keys(k)));
        elsif l_el.is_number then
          l_new.put(l_keys(k), l_row.get_number(l_keys(k)));
        elsif l_el.is_boolean then
          l_new.put(l_keys(k), l_row.get_boolean(l_keys(k)));
        else
          raise_application_error(-20000, 'a cell in column ' || substr(l_keys(k), 1, 60) || ' is not a scalar');
        end if;
      end loop cell_loop;
      l_out.append(l_new);
    end loop row_loop;
    return l_out;
  end clean_rows;

  -- Is the tool name one of the values of the policy of the custom tool? Both
  -- sides are compared in lower case without a provider prefix.
  function source_allowed(
    p_name    in varchar2,
    p_allowed in json_array_t
  ) return boolean
  as
    l_name varchar2(255 char);
    l_el   json_element_t;
  begin
    l_name := lower(base_name(trim(p_name)));

    if p_allowed is null or l_name is null then
      return false;
    end if;
    <<value_loop>>
    for i in 0 .. p_allowed.get_size - 1 loop
      l_el := p_allowed.get(i);
      if l_el is not null and l_el.is_string
         and lower(base_name(p_allowed.get_string(i))) = l_name
      then
        return true;
      end if;
    end loop value_loop;
    return false;
  end source_allowed;

  -- The payload of a custom client tool: only the parameters that the tool
  -- declares at the top level, copied from the call. "_ctx" never. A declared
  -- data_source "tool:<name>" is resolved into po_data and not copied. Raises
  -- when the data source cannot be used.
  procedure custom_args(
    p_tool_id  in  number,
    p_args     in  json_object_t,
    p_calls    in  json_array_t,
    p_allowed  in  json_array_t,
    po_args    out nocopy json_object_t,
    po_data    out nocopy json_array_t
  )
  as
    l_names apex_t_varchar2;
    l_types apex_t_varchar2;
    l_req   apex_t_number;
    l_args  json_object_t := p_args;
    l_el    json_element_t;
    l_name  varchar2(255 char);
    l_src   varchar2(4000 char);
  begin
    po_args := json_object_t();
    po_data := null;

    select p.name, p.data_type, p.required
      bulk collect into l_names, l_types, l_req
      from uc_ai_tool_parameters p
     where p.tool_id = p_tool_id
       and p.parent_param_id is null
     order by p.id;

    -- A tool with one object parameter: Anthropic and Google record the members
    -- of that object, not the object (the dispatch unwraps it). Wrap them again.
    -- An empty object of an optional parameter can mean that the model left it
    -- out: it stays out. A required parameter is always there.
    if l_names.count = 1 and l_types(1) = 'object' and not l_args.has(l_names(1))
       and (l_args.get_size > 0 or l_req(1) = 1)
    then
      l_args := json_object_t();
      l_args.put(l_names(1), p_args);
    end if;

    <<param_loop>>
    for i in 1 .. l_names.count loop
      l_name := l_names(i);
      continue param_loop when lower(l_name) = c_param_ctx or not l_args.has(l_name);

      l_el := l_args.get(l_name);
      if l_name = c_param_data_source then
        if l_el is not null and not l_el.is_null then
          if not l_el.is_string then
            raise_application_error(-20000, 'data_source must be a text like tool:<tool_name>');
          end if;
          l_src := trim(l_args.get_string(l_name));
          if lower(substr(l_src, 1, 5)) <> 'tool:' then
            raise_application_error(-20000, 'data_source must look like tool:<tool_name>');
          end if;
          -- Only a tool that the policy names for this tool may be read: the
          -- model must not be able to send the output of any tool to the browser.
          if not source_allowed(substr(l_src, 6), p_allowed) then
            raise_application_error(-20000, 'the policy does not allow the data source ' || substr(l_src, 1, 100));
          end if;
          po_data := clean_rows(uc_ai_chat_widgets.resolve_source(l_src, p_calls));
        end if;
      else
        -- a copy, so the action never shares a node with the recorded call
        -- (the parser of this DOM does not take a bare scalar, so those are
        -- copied by type)
        if l_el is null or l_el.is_null then
          po_args.put_null(l_name);
        elsif l_el.is_string then
          po_args.put(l_name, l_args.get_clob(l_name));
        elsif l_el.is_number then
          po_args.put(l_name, l_args.get_number(l_name));
        elsif l_el.is_boolean then
          po_args.put(l_name, l_args.get_boolean(l_name));
        else
          po_args.put(l_name, json_element_t.parse(l_el.to_clob));
        end if;
      end if;
    end loop param_loop;
  end custom_args;

  -- The size of the JSON text in bytes
  function json_bytes(
    p_obj in json_object_t
  ) return number
  as
    l_blob blob;
    l_size number;
  begin
    l_blob := p_obj.to_blob;
    l_size := sys.dbms_lob.getlength(l_blob);
    sys.dbms_lob.freetemporary(l_blob);
    return l_size;
  end json_bytes;

  -- One action for one call, or null when the call gives none. Logs a call that
  -- was dropped although the model got "queued". Never raises.
  function build_action(
    p_call        in json_object_t,
    p_calls       in json_array_t,
    p_policy_text in clob,
    p_policy      in json_object_t
  ) return json_object_t
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'build_action';
    l_code    uc_ai_tools.code%type;
    l_tool_id uc_ai_tools.id%type;
    l_args    json_object_t;
    l_payload json_object_t;
    l_data    json_array_t;
    l_action  json_object_t;
    l_reason  varchar2(4000 char);
    l_el      json_element_t;
  begin
    l_el := p_call.get('name');
    if l_el is null or not l_el.is_string then
      return null;
    end if;
    find_client_tool(p_call.get_string('name'), l_code, l_tool_id);
    if l_code is null or not is_queued(p_call) then
      return null;
    end if;

    l_args := call_args(p_call);
    if l_args is null then
      uc_ai_logger.log_warn('Client action dropped: the arguments are no JSON object', c_scope, 'tool ' || l_code);
      return null;
    end if;

    -- The snapshot decides again, with the same rules as the tool body.
    if is_builtin(l_code) then
      l_reason := validate_call(l_code, l_args.to_clob, p_policy_text);
      if l_reason is not null then
        uc_ai_logger.log_warn('Client action dropped: the policy does not allow the call', c_scope, 'tool ' || l_code || ': ' || l_reason);
        return null;
      end if;
      l_payload := builtin_args(l_code, l_args);
    else
      if not p_policy.has(l_code) then
        uc_ai_logger.log_warn('Client action dropped: the policy of the turn does not enable the tool', c_scope, 'tool ' || l_code);
        return null;
      end if;
      l_el := p_policy.get(l_code);
      custom_args(
        l_tool_id, l_args, p_calls,
        case when l_el is not null and l_el.is_array then treat(l_el as json_array_t) end,
        l_payload, l_data
      );
    end if;

    l_action := json_object_t();
    l_action.put('name', l_code);
    l_el := p_call.get('toolCallId');
    if l_el is not null and l_el.is_string then
      l_action.put('toolCallId', p_call.get_string('toolCallId'));
    end if;
    l_action.put('args', l_payload);
    if l_data is not null then
      l_action.put('data', l_data);
    end if;

    if json_bytes(l_action) > c_max_payload_bytes then
      uc_ai_logger.log_warn('Client action dropped: the payload is larger than ' || c_max_payload_bytes || ' bytes', c_scope, 'tool ' || l_code);
      return null;
    end if;
    return l_action;
  exception
    when others then -- @dblinter ignore(G-5040): a call that cannot be turned into an action is dropped, it never fails the turn
      uc_ai_logger.log_warn(
        'Client action dropped: the payload could not be built',
        c_scope,
        'tool ' || l_code || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      return null;
  end build_action;

  function build_action_list(
    p_tool_calls in json_array_t,
    p_policy     in clob
  ) return json_array_t
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'build_action_list';
    l_result json_array_t := json_array_t();
    l_policy json_object_t;
    l_el     json_element_t;
    l_action json_object_t;
    l_nav    json_object_t;
    l_capped boolean := false;
  begin
    if p_tool_calls is null or p_policy is null then
      return l_result;
    end if;

    begin
      l_el := json_element_t.parse(p_policy);
      if l_el is null or not l_el.is_object then
        return l_result;
      end if;
      l_policy := treat(l_el as json_object_t);
    exception
      when others then -- @dblinter ignore(G-5040): a policy that does not parse allows nothing
        return l_result;
    end;

    <<call_loop>>
    for i in 0 .. p_tool_calls.get_size - 1 loop
      l_el := p_tool_calls.get(i);
      continue call_loop when l_el is null or not l_el.is_object;

      -- A full list takes no more calls, but a navigation still can replace the
      -- one that is held back. The test is made before any work is done.
      if l_result.get_size >= c_max_actions
         and lower(base_name(treat(l_el as json_object_t).get_string('name'))) <> c_tool_navigate
      then
        l_capped := true;
        continue call_loop;
      end if;

      l_action := build_action(treat(l_el as json_object_t), p_tool_calls, p_policy, l_policy);
      continue call_loop when l_action is null;

      if l_action.get_string('name') = c_tool_navigate then
        if l_nav is not null then
          uc_ai_logger.log_warn('Client action dropped: a later apex_navigate call replaces it', c_scope);
        end if;
        l_nav := l_action;
      else
        l_result.append(l_action);
      end if;
    end loop call_loop;

    if l_capped then
      uc_ai_logger.log_warn('Client actions dropped: a turn has at most ' || c_max_actions || ' actions', c_scope);
    end if;

    -- The navigation leaves the page, so it comes last. It takes the place of the
    -- last other action when the list is full.
    if l_nav is not null then
      if l_result.get_size >= c_max_actions then
        l_result.remove(l_result.get_size - 1);
        uc_ai_logger.log_warn('Client action dropped: the last action made room for apex_navigate', c_scope);
      end if;
      l_result.append(l_nav);
    end if;

    return l_result;
  exception
    when others then -- @dblinter ignore(G-5040): building the list must never fail the turn, no action is the safe result
      uc_ai_logger.log_error(
        'Could not build the client actions of the turn',
        c_scope,
        sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      return json_array_t();
  end build_action_list;

  procedure store_actions(
    p_user_msg_id  in number,
    p_session_id   in varchar2,
    p_execution_id in number,
    p_policy       in clob,
    p_created_by   in varchar2
  )
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'store_actions';
    l_found   pls_integer;
    l_calls   json_array_t;
    l_turn_calls json_array_t;
    l_actions json_array_t;
    l_action  json_object_t;
    l_call_id uc_ai_chat_client_actions.tool_call_id%type;
    l_code    uc_ai_chat_client_actions.tool_code%type;
    l_payload clob;
  begin
    if p_policy is null or p_execution_id is null or p_user_msg_id is null then
      return;
    end if;

    savepoint before_client_actions;

    -- A turn runs once. A second call must not add or replace anything.
    -- @dblinter ignore(G-8110): count(*) over dual with exists is the existence probe itself
    select count(*)
      into l_found
      from dual
     where exists (
       select 1
         from uc_ai_chat_client_actions a
        where a.user_msg_id = p_user_msg_id
     );
    if l_found > 0 then
      uc_ai_logger.log_info('The user message has client actions already, nothing was added', c_scope, 'user message ' || p_user_msg_id);
      return;
    end if;

    -- The calls of the turn. A call that an approval resumed in THIS turn ran
    -- before the model call (the history patch), so it comes first. Its row is in
    -- uc_ai_tool_approvals, not in the message log of the turn.
    l_calls := uc_ai_tool_approval.executed_calls(p_execution_id);
    l_turn_calls := uc_ai_chat_widgets.turn_tool_calls(p_execution_id);
    <<turn_call_loop>>
    for i in 0 .. l_turn_calls.get_size - 1 loop
      l_calls.append(l_turn_calls.get(i));
    end loop turn_call_loop;

    l_actions := build_action_list(l_calls, p_policy);

    <<action_loop>>
    for i in 0 .. l_actions.get_size - 1 loop
      l_action  := treat(l_actions.get(i) as json_object_t);
      l_call_id := case when l_action.has('toolCallId') then l_action.get_string('toolCallId') end;
      l_code    := l_action.get_string('name');
      l_payload := l_action.to_clob;

      -- @dblinter ignore(G-3210): at most c_max_actions rows, each one built from the DOM element above
      insert into uc_ai_chat_client_actions (
        user_msg_id, session_id, execution_id, seq, tool_code, tool_call_id, payload, created_by
      ) values (
        p_user_msg_id, p_session_id, p_execution_id, i + 1, l_code,
        l_call_id, l_payload, p_created_by
      );
    end loop action_loop;
  exception
    when others then -- @dblinter ignore(G-5040): storing actions must never fail the turn, the rows of this call are removed again
      uc_ai_logger.log_error(
        'Could not store the client actions of the turn, the turn goes on without them',
        c_scope,
        'user message ' || p_user_msg_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      begin
        rollback to savepoint before_client_actions;
      exception
        when others then -- @dblinter ignore(G-5040): no savepoint means nothing was written
          null;
      end;
  end store_actions;

  -- ============================================================================
  -- Fetch and claim
  -- ============================================================================

  -- Actions created at or before this moment are expired. created_at is a plain
  -- TIMESTAMP written from systimestamp, so it holds the wall clock of the
  -- database host. Assigning systimestamp to a TIMESTAMP variable keeps that wall
  -- clock and drops the zone. A comparison of created_at with systimestamp itself
  -- would read created_at in the SESSION time zone instead (see c_action_ttl_seconds).
  function expiry_cutoff return timestamp
  as
    l_cutoff timestamp;
  begin
    l_cutoff := systimestamp - numtodsinterval(c_action_ttl_seconds, 'second');
    return l_cutoff;
  end expiry_cutoff;

  -- Writes a JSON element into the open apex_json output, member by member, so
  -- the output is valid JSON by construction. Text goes through get_clob: a
  -- custom tool may send a text longer than a varchar2. A name of null writes an
  -- array element. pio_open holds one letter for each object ('o') or array ('a')
  -- that is open at the moment, so the caller can close them again after an error.
  procedure write_array(
    p_name  in     varchar2,
    p_arr   in     json_array_t,
    pio_open in out nocopy varchar2
  );

  procedure write_object(
    p_name   in     varchar2,
    p_obj    in     json_object_t,
    pio_open in out nocopy varchar2
  )
  as
    l_keys json_key_list := p_obj.get_keys;
    l_el   json_element_t;
  begin
    apex_json.open_object(p_name);
    pio_open := pio_open || 'o';
    <<key_loop>>
    for i in 1 .. l_keys.count loop
      l_el := p_obj.get(l_keys(i));
      if l_el is null or l_el.is_null then
        apex_json.write(l_keys(i), cast(null as varchar2), p_write_null => true);
      elsif l_el.is_object then
        write_object(l_keys(i), treat(l_el as json_object_t), pio_open);
      elsif l_el.is_array then
        write_array(l_keys(i), treat(l_el as json_array_t), pio_open);
      elsif l_el.is_string then
        apex_json.write(l_keys(i), p_obj.get_clob(l_keys(i)));
      elsif l_el.is_number then
        apex_json.write(l_keys(i), p_obj.get_number(l_keys(i)));
      elsif l_el.is_boolean then
        apex_json.write(l_keys(i), p_obj.get_boolean(l_keys(i)));
      else
        apex_json.write(l_keys(i), cast(null as varchar2), p_write_null => true);
      end if;
    end loop key_loop;
    apex_json.close_object;
    pio_open := substr(pio_open, 1, length(pio_open) - 1);
  end write_object;

  procedure write_array(
    p_name   in     varchar2,
    p_arr    in     json_array_t,
    pio_open in out nocopy varchar2
  )
  as
    l_el json_element_t;
  begin
    apex_json.open_array(p_name);
    pio_open := pio_open || 'a';
    <<item_loop>>
    for i in 0 .. p_arr.get_size - 1 loop
      l_el := p_arr.get(i);
      if l_el is null or l_el.is_null then
        apex_json.write(cast(null as varchar2));
      elsif l_el.is_object then
        write_object(null, treat(l_el as json_object_t), pio_open);
      elsif l_el.is_array then
        write_array(null, treat(l_el as json_array_t), pio_open);
      elsif l_el.is_string then
        apex_json.write(p_arr.get_clob(i));
      elsif l_el.is_number then
        apex_json.write(p_arr.get_number(i));
      elsif l_el.is_boolean then
        apex_json.write(p_arr.get_boolean(i));
      else
        apex_json.write(cast(null as varchar2));
      end if;
    end loop item_loop;
    apex_json.close_array;
    pio_open := substr(pio_open, 1, length(pio_open) - 1);
  end write_array;

  procedure write_actions(
    p_user_msg_id in number,
    p_user        in varchar2
  )
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'write_actions';
    l_actions json_array_t := json_array_t();
    l_payload json_object_t;
    l_action  json_object_t;
    l_el      json_element_t;
    l_page    varchar2(255 char);
    l_url     varchar2(4000 char);
    l_found   pls_integer;
    l_cutoff  timestamp := expiry_cutoff;
    l_open    varchar2(4000 char);
  begin
    <<action_loop>>
    for rec in (
      select a.id, a.seq, a.tool_code, a.payload
        from uc_ai_chat_client_actions a
       where a.user_msg_id = p_user_msg_id
         and a.created_by  = p_user
         and a.tool_code  <> c_tool_ask_user
         and a.claimed_at is null
         and a.created_at > l_cutoff
         and exists (
           select 1
             from uc_ai_chat_messages m
            where m.id = a.user_msg_id
              and m.role = 'user'
              and m.turn_status = 'done'
              and m.id = (
                select max(n.id)
                  from uc_ai_chat_messages n
                 where n.session_id = a.session_id
                   and n.role = 'user'
              )
         )
       order by a.seq
    ) loop
      begin
        l_payload := treat(json_element_t.parse(rec.payload) as json_object_t);
        l_el := l_payload.get('args');
        if l_el is null or not l_el.is_object then
          raise_application_error(-20000, 'the payload has no args object');
        end if;

        l_action := json_object_t();
        l_action.put('actionId', rec.id);
        l_action.put('seq', rec.seq);
        l_action.put('name', rec.tool_code);
        l_action.put('args', treat(l_el as json_object_t));

        l_el := l_payload.get('data');
        if l_el is not null and l_el.is_array then
          l_action.put('data', treat(l_el as json_array_t));
        end if;

        -- The url comes from the page value that validate_call accepted when the
        -- action was built, and it is judged again here. No other text of the
        -- model reaches it.
        if rec.tool_code = c_tool_navigate then
          l_page := treat(l_action.get('args') as json_object_t).get_string('page');
          if page_problem(l_page) is not null then
            raise_application_error(-20000, 'the page value is not a page id or alias');
          end if;
          -- Outside an APEX session get_url does not raise: it gives a url without
          -- application and session ("f?p=:PAGE::::::"), which would be wrong.
          if apex_application.g_instance is null then
            raise_application_error(-20000, 'no APEX session, so no url');
          end if;
          -- The page must exist in the application, as an id or an alias. A
          -- missing page would send the user to an error page.
          -- @dblinter ignore(G-8110): count(*) over dual with exists is the existence probe itself
          select count(*)
            into l_found
            from dual
           where exists (
             select 1
               from apex_application_pages p
              where p.application_id = apex_application.g_flow_id
                and (to_char(p.page_id) = l_page or upper(p.page_alias) = upper(l_page))
           );
          if l_found = 0 then
            raise_application_error(-20000, 'the page does not exist in the application');
          end if;
          l_url := apex_page.get_url(p_page => l_page);
          if l_url is null then
            raise_application_error(-20000, 'no url for the page');
          end if;
          l_action.put('url', l_url);
        end if;

        l_actions.append(l_action);
      exception
        when others then -- @dblinter ignore(G-5040): one action that cannot be written is left out, the fetch of the messages must not fail
          uc_ai_logger.log_warn(
            'A client action was left out of the fetch',
            c_scope,
            'action ' || rec.id || ' (' || rec.tool_code || '): ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
          );
      end;
    end loop action_loop;

    if l_actions.get_size = 0 then
      return;
    end if;

    -- Everything that can be wrong with the DATA is found before the first
    -- apex_json call: the rows are read and parsed and every element is built. The
    -- writer below only copies the finished elements. When it still fails (for
    -- example out of memory) the objects and arrays that are open are closed in
    -- reverse order, so the "turn" object of the caller stays valid. The member
    -- then holds the elements that were written complete.
    apex_json.open_array('clientActions');
    begin
      <<write_loop>>
      for i in 0 .. l_actions.get_size - 1 loop
        l_open := null;
        write_object(null, treat(l_actions.get(i) as json_object_t), l_open);
      end loop write_loop;
    exception
      when others then -- @dblinter ignore(G-5040): everything that is open is closed below, the turn object stays valid
        uc_ai_logger.log_error(
          'Could not write the client actions',
          c_scope,
          'user message ' || p_user_msg_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );
        <<close_loop>>
        for k in reverse 1 .. nvl(length(l_open), 0) loop
          if substr(l_open, k, 1) = 'o' then
            apex_json.close_object;
          else
            apex_json.close_array;
          end if;
        end loop close_loop;
    end;
    apex_json.close_array;
  exception
    when others then -- @dblinter ignore(G-5040): a failure while the actions are read must not fail the fetch of the messages. Nothing was written to apex_json yet
      uc_ai_logger.log_error(
        'Could not read the client actions',
        c_scope,
        'user message ' || p_user_msg_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end write_actions;

  procedure write_approvals(
    p_session_id in varchar2,
    p_user       in varchar2
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client)
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'write_approvals';
    l_approvals json_array_t;
    l_open      varchar2(4000 char);
  begin
    -- Built completely in memory before the first apex_json call, like the actions.
    -- pending_approvals never raises.
    l_approvals := uc_ai_tool_approval.pending_approvals(
                     p_session_id => p_session_id,
                     p_user       => p_user,
                     p_approver   => c_approver
                   );

    if l_approvals is null or l_approvals.get_size = 0 then
      return;
    end if;

    apex_json.open_array('approvals');
    begin
      <<write_loop>>
      for i in 0 .. l_approvals.get_size - 1 loop
        l_open := null;
        write_object(null, treat(l_approvals.get(i) as json_object_t), l_open);
      end loop write_loop;
    exception
      when others then -- @dblinter ignore(G-5040): everything that is open is closed below, the response stays valid JSON
        uc_ai_logger.log_error(
          'Could not write the pending approvals',
          c_scope,
          'session ' || p_session_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );
        <<close_loop>>
        for k in reverse 1 .. nvl(length(l_open), 0) loop
          if substr(l_open, k, 1) = 'o' then
            apex_json.close_object;
          else
            apex_json.close_array;
          end if;
        end loop close_loop;
    end;
    apex_json.close_array;
  exception
    when others then -- @dblinter ignore(G-5040): a failure must not fail the fetch of the messages. The array is open only inside the block above, which closes it
      uc_ai_logger.log_error(
        'Could not write the pending approvals',
        c_scope,
        'session ' || p_session_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end write_approvals;

  procedure write_questions(
    p_session_id in varchar2,
    p_user       in varchar2
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client)
  as
    c_scope constant varchar2(61 char) := c_scope_prefix || 'write_questions';
    l_items   json_array_t := json_array_t();
    l_payload json_object_t;
    l_qs      json_array_t;
    l_msg_id  number;
    l_open    varchar2(4000 char);
  begin
    -- The ask_user calls of the newest turn, when it is done and of this user. A
    -- new user message (the answer) makes another turn the newest, so the card goes.
    -- @dblinter ignore(G-4387): a turn can hold several ask_user calls, each one a row
    <<action_loop>>
    for rec in (
      select a.user_msg_id, a.payload
        from uc_ai_chat_client_actions a
        join uc_ai_chat_messages m
          on m.id = a.user_msg_id
       where a.session_id = p_session_id
         and a.created_by = p_user
         and a.tool_code  = c_tool_ask_user
         and m.role        = 'user'
         and m.turn_status = 'done'
         and m.id = (select max(n.id)
                       from uc_ai_chat_messages n
                      where n.session_id = p_session_id
                        and n.role = 'user')
       order by a.seq
    ) loop
      begin
        l_payload := treat(json_element_t.parse(rec.payload) as json_object_t);
        l_qs := treat(l_payload.get_object('args').get('questions') as json_array_t);
        <<question_loop>>
        for i in 0 .. l_qs.get_size - 1 loop
          exit action_loop when l_items.get_size >= c_max_questions;
          l_items.append(l_qs.get(i));
        end loop question_loop;
        l_msg_id := rec.user_msg_id;
      exception
        when others then -- @dblinter ignore(G-5040): a payload that cannot be read is left out, the others are shown
          uc_ai_logger.log_warn(
            'ask_user payload could not be read',
            c_scope,
            'user message ' || rec.user_msg_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
          );
      end;
    end loop action_loop;

    if l_items.get_size = 0 then
      return;
    end if;

    apex_json.open_object('questions');
    begin
      apex_json.write('userMessageId', l_msg_id);
      write_array('items', l_items, l_open);
    exception
      when others then -- @dblinter ignore(G-5040): everything that is open is closed below, the response stays valid JSON
        uc_ai_logger.log_error(
          'Could not write the questions',
          c_scope,
          'session ' || p_session_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );
        <<close_loop>>
        for k in reverse 1 .. nvl(length(l_open), 0) loop
          if substr(l_open, k, 1) = 'o' then
            apex_json.close_object;
          else
            apex_json.close_array;
          end if;
        end loop close_loop;
    end;
    apex_json.close_object;
  exception
    when others then -- @dblinter ignore(G-5040): a failure must not fail the fetch of the messages
      uc_ai_logger.log_error(
        'Could not write the questions',
        c_scope,
        'session ' || p_session_id || ': ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end write_questions;

  function claim_action(
    p_action_id  in number,
    p_session_id in varchar2,
    p_user       in varchar2
  ) return varchar2
  as
    -- @dblinter ignore(G-3330) Autonomous: the claim must be committed at once, whatever the caller does
    pragma autonomous_transaction;
    l_rows       pls_integer;
    l_claimed_at uc_ai_chat_client_actions.claimed_at%type;
    l_created_at uc_ai_chat_client_actions.created_at%type;
    l_reason     varchar2(20 char);
    l_cutoff     timestamp := expiry_cutoff;
  begin
    update uc_ai_chat_client_actions a
       set a.claimed_at = systimestamp
     where a.id = p_action_id
       and a.session_id = p_session_id
       and a.created_by = p_user
       and a.claimed_at is null
       and a.created_at > l_cutoff
       and exists (
         select 1
           from uc_ai_chat_messages m
          where m.id = a.user_msg_id
            and m.turn_status = 'done'
            and m.id = (
              select max(n.id)
                from uc_ai_chat_messages n
               where n.session_id = a.session_id
                 and n.role = 'user'
            )
       );
    l_rows := sql%rowcount;
    commit;

    if l_rows > 0 then
      return null;
    end if;

    -- Nothing changed: tell why. Only rows of this user and session are looked
    -- at, so the answer never tells that an action of someone else exists. A turn
    -- that is not done, and a turn that is not the newest one of the session, is
    -- answered as not_found: the status of a turn is not told.
    begin
      select a.claimed_at, a.created_at
        into l_claimed_at, l_created_at
        from uc_ai_chat_client_actions a
       where a.id = p_action_id
         and a.session_id = p_session_id
         and a.created_by = p_user;

      if l_claimed_at is not null then
        l_reason := c_claim_already_claimed;
      elsif l_created_at <= l_cutoff then
        l_reason := c_claim_expired;
      else
        l_reason := c_claim_not_found;
      end if;
    exception
      when no_data_found then
        l_reason := c_claim_not_found;
    end;
    return l_reason;
  end claim_action;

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
    -- @dblinter ignore(g-2135): the tool id that merge_tool_from_schema returns is of no use here
    l_id uc_ai_tools.id%type;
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

    -- Not an action: the browser shows the questions as a card until the user
    -- answers, so the description of this tool has its own ending.
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code        => c_tool_ask_user,
      p_description      => 'Asks the user 1 to 4 questions. Each question has 2 to 6 short options,'
                         || ' and the user can also type an own answer unless allow_other is false.'
                         || ' Use it when you need a decision or a missing detail from the user.'
                         || ' After the call, end your answer at once with one short sentence. Do not answer'
                         || ' the questions yourself. The answers come in the next message of the user.',
      p_function_call    => 'return uc_ai_chat_client.validate_call(''' || c_tool_ask_user || ''', :ARGUMENTS);',
      p_json_schema      => json_object_t.parse(q'[{
        "type": "object",
        "properties": {
          "questions": {
            "type": "array",
            "minItems": 1,
            "maxItems": 4,
            "items": {
              "type": "object",
              "properties": {
                "question": {
                  "type": "string",
                  "maxLength": 300,
                  "description": "The question as plain text."
                },
                "options": {
                  "type": "array",
                  "minItems": 2,
                  "maxItems": 6,
                  "items": { "type": "string", "maxLength": 100 },
                  "description": "The answers the user can select, as short plain text."
                },
                "allow_other": {
                  "type": "boolean",
                  "description": "False when the user must select one of the options. The default is true."
                }
              },
              "required": ["question", "options"]
            }
          }
        },
        "required": ["questions"]
      }]'),
      p_tags             => apex_t_varchar2('apex_client'),
      p_code_mode_access => 'direct',
      p_execution_target => 'client'
    );
  end register_builtin_tools;

end uc_ai_chat_client;
/
