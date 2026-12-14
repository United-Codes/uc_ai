create or replace package body uc_ai_tools_api as
  -- @dblinter ignore(G-7210): the tools API is the shared spine every provider calls; splitting it would need a new public package, which is a spec change

  gc_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- ORA-01006: a bind variable that the statement text does not have
  e_bind_not_found exception;
  pragma exception_init(e_bind_not_found, -1006);

  -- Client tools: the validator block returns this marker in front of the validator
  -- result, so the block never returns null (exec_function_call raises on null)
  gc_client_ok_marker constant varchar2(10 char) := 'UCAIOK';
  -- What the model reads when a validator fails: no error text, it could name tables or code
  gc_client_check_failed constant varchar2(200 char) :=
    'The call could not be checked. Do not repeat it.';

  -- Programmatic tool-calling (code mode) run context. Set by execute_agent_tool
  -- around a sandboxed run and read by the uc_ai_ptc_api gateway (same session,
  -- same package instantiation) to enforce the allow-list + inner-call budget.
  gc_ptc_max_inner_calls constant pls_integer := 100;
  g_ptc_active     boolean := false;
  g_ptc_enable     boolean := false;
  g_ptc_tag_filter number(1) := 0;  -- @dblinter ignore(G-2410): used in a SQL predicate (member-of filter), so kept numeric like l_enable_tool_filter
  g_ptc_tags       apex_t_varchar2 := apex_t_varchar2();
  g_ptc_calls      pls_integer := 0;
  g_ptc_max_calls  pls_integer := gc_ptc_max_inner_calls;
  -- settings of the active run, so inner callTool()s can fire the per-tool-call hook
  g_ptc_settings   uc_ai_settings.t_settings;
  -- message of a hook veto raised for an inner call; re-raised after the run so a
  -- veto aborts the whole request instead of being swallowed into an error result
  g_ptc_veto_msg   varchar2(4000 char);
  g_ptc_runner_ok  pls_integer;  -- null = not yet checked, 1 = present, 0 = absent

  -- Fixed part of the code-mode meta-tool's `code` parameter description (see
  -- build_code_mode_tool). Held in a constant so get_tools_array can derive exactly
  -- how many bytes are left for the tool catalog that gets appended to it.
  gc_code_mode_preamble constant varchar2(4000 char) :=
    'JavaScript source executed in the database. Your code runs as the body of an '
    || 'async function, so you can use await at the top level. Call the tools listed '
    || 'below with `await callTool("TOOL_CODE", { ...args })` - ALWAYS await it - which '
    || 'returns the tool''s parsed JSON result (an object or array). ONLY the exact tool '
    || 'codes listed here are callable - there is no discovery/list function, so never '
    || 'invent tool names. Loop, filter and aggregate locally, then assign your final '
    || 'answer to a top-level variable named `result` (an object or a string). Only '
    || '`result` is returned to you - intermediate tool outputs stay in the sandbox. '
    || 'Use plain JavaScript only: there is no SQL, network, file or module access, '
    || 'and callTool is the only way to reach data. You may use console.log() while '
    || 'developing: its output is returned to you if the program fails or sets no '
    || '`result`.' || chr(10) || chr(10)
    || 'Callable tools (await callTool code -> arguments):' || chr(10);

  -- Byte budget for the catalog: preamble + catalog share one PL/SQL varchar2, whose
  -- hard limit is 32767 bytes no matter how the variable is declared. Byte-based (not
  -- char-based) because a varchar2(4000 char) description can be up to 16000 bytes.
  gc_catalog_max_bytes constant pls_integer := 32767 - lengthb(gc_code_mode_preamble);

  -- Fixed characters a catalog line adds around name/params/description, i.e.
  -- '  await callTool("' || '", { ' || ' })  // ' || chr(10)
  gc_catalog_line_overhead constant pls_integer := 32;

  -- Snapshot of the run context, so a nested code-mode run (e.g. a program that
  -- calls an agent-as-tool whose agent itself uses code mode) restores the outer
  -- run instead of deactivating it.
  type t_ptc_ctx is record (
    active     boolean
  , enable     boolean
  , tag_filter number(1)
  , tags       apex_t_varchar2
  , calls      pls_integer
  , max_calls  pls_integer
  , settings   uc_ai_settings.t_settings
  , veto_msg   varchar2(4000 char)
  );


  /*
   * Converts an input schema to Cohere format
   *
   * CohereTool.parameterDefinitions is a FLAT map of parameter name ->
   * {type, description, isRequired} (see the OCI SDK's CohereTool /
   * CohereParameterDefinition), so the root `properties` of the tool schema is
   * already the parameter map. This used to read the FIRST root property as a
   * wrapper object and look for `properties` inside it; a flat schema has none,
   * so every flat tool went to the model with an empty parameterDefinitions -
   * the model was told the tool takes no arguments at all. get_tool_schema never
   * wraps several top-level parameters, so flat is the normal shape, not the
   * exception.
   *
   * The legacy wrapper shape is still supported, because a tool may declare a
   * single object parameter that carries the real arguments. It is only used when
   * there is exactly ONE root property AND that property is an object that itself
   * has `properties` - and we then descend exactly one level. Anything else is
   * read flat.
   *
   * Flat input (the normal case):
   * {
   *   "type": "object",
   *   "properties": {
   *     "city": {"type": "string", "description": "City name"},
   *     "unit": {"type": "string", "description": "c or f"}
   *   },
   *   "required": ["city"]
   * }
   *
   * Wrapper input (legacy, e.g. TT_CLOCK_IN):
   * {
   *   "type": "object",
   *   "properties": {
   *     "parameters": {
   *       "type": "object",
   *       "description": "JSON object containing parameters",
   *       "properties": {
   *         "user_email": {"type": "string", "description": "Email of the user"},
   *         "project_name": {"type": "string", "description": "Name of the project"},
   *         "notes": {"type": "string", "description": "Optional description"}
   *       },
   *       "required": ["user_email", "project_name"]
   *     }
   *   },
   *   "required": ["parameters"]
   * }
   *
   * Output example:
   * {
   *   "user_email": {"type": "string", "description": "Email of the user", "isRequired": true},
   *   "project_name": {"type": "string", "description": "Name of the project", "isRequired": true},
   *   "notes": {"type": "string", "description": "Optional description", "isRequired": false}
   * }
   */
  function convert_input_schema_to_cohere (
    p_input_schema in json_object_t
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'convert_input_schema_to_cohere';

    l_result_obj        json_object_t := json_object_t();
    l_properties        json_object_t;
    l_wrapper_obj       json_object_t;
    l_wrapper_props     json_object_t;
    l_param_props       json_object_t;
    l_required_arr      json_array_t;
    l_param_obj         json_object_t;
    l_keys_arr          json_key_list;
    l_required_keys_arr json_key_list;
    l_prop_name         varchar2(255 char);
    l_is_required       boolean;

  begin
    -- Get the properties object from the input schema
    l_properties := treat(p_input_schema.get('properties') as json_object_t);

    if l_properties is null then
      uc_ai_logger.log_error('No properties found in input schema', l_scope);
      return l_result_obj;
    end if;

    l_keys_arr := l_properties.get_keys;

    if l_keys_arr is null or l_keys_arr.count = 0 then
      -- A tool without parameters is a normal, supported case (get_tool_schema
      -- emits an empty `properties` for it), so this is not an error: Cohere is
      -- correctly told the tool takes no arguments.
      uc_ai_logger.log('Tool has no parameters, sending an empty parameterDefinitions', l_scope);
      return l_result_obj;
    end if;

    -- Default: the root properties ARE the parameters.
    l_param_props  := l_properties;
    l_required_arr := treat(p_input_schema.get('required') as json_array_t);

    -- Legacy wrapper shape: exactly one root property, and it is an object schema
    -- that carries the real parameters. Only then descend, and only one level.
    if l_keys_arr.count = 1 then
      l_wrapper_obj := treat(l_properties.get(l_keys_arr(1)) as json_object_t);
      if l_wrapper_obj is not null then
        l_wrapper_props := treat(l_wrapper_obj.get('properties') as json_object_t);
        if l_wrapper_props is not null then
          l_param_props  := l_wrapper_props;
          l_required_arr := treat(l_wrapper_obj.get('required') as json_array_t);
        end if;
      end if;
    end if;

    -- Convert required array to a list for easier lookup
    l_required_keys_arr := json_key_list();
    if l_required_arr is not null then
      <<required_loop>>
      for i in 0 .. l_required_arr.get_size - 1 loop
        l_required_keys_arr.extend;
        l_required_keys_arr(l_required_keys_arr.count) := l_required_arr.get_string(i);
      end loop required_loop;
    end if;
    
    -- Process each property in the parameters
    l_keys_arr := l_param_props.get_keys;
    
    <<property_loop>>
    for i in 1 .. l_keys_arr.count loop
      l_prop_name := l_keys_arr(i);
      l_param_obj := treat(l_param_props.get(l_prop_name) as json_object_t);
      
      if l_param_obj is not null then
        -- Clone the parameter object to avoid modifying the original
        l_param_obj := l_param_obj.clone();
        
        -- Check if this property is required
        l_is_required := false;
        if l_required_keys_arr is not null then
          <<check_required>>
          for j in 1 .. l_required_keys_arr.count loop
            if l_required_keys_arr(j) = l_prop_name then
              l_is_required := true;
              exit;
            end if;
          end loop check_required;
        end if;
        
        -- Add the isRequired attribute
        l_param_obj.put('isRequired', l_is_required);
        
        -- Add the modified parameter to the result
        l_result_obj.put(l_prop_name, l_param_obj);
      end if;
    end loop property_loop;
    
    uc_ai_logger.log('Converted schema to Cohere format', l_scope, l_result_obj.to_clob());
    
    return l_result_obj;
    
  exception
    when others then
      uc_ai_logger.log_error('Error in convert_input_schema_to_cohere: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end convert_input_schema_to_cohere;

  /*
   * Wraps a parameter definition as an array type
   * Used when is_array=1 in tool parameter definition
   * Takes the base parameter schema and wraps it in array structure with min/max items
   */
  procedure wrap_as_array (
    p_row         in uc_ai_tool_parameters%rowtype
  , pio_param_obj in out nocopy json_object_t
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'wrap_as_array';
    l_param_copy json_object_t := pio_param_obj;
  begin
    pio_param_obj := json_object_t();

    pio_param_obj.put('type', 'array');
    pio_param_obj.put('items', l_param_copy);

    if p_row.array_min_items is not null then
      pio_param_obj.put('minItems', p_row.array_min_items);
    end if;

    if p_row.array_max_items is not null then
      pio_param_obj.put('maxItems', p_row.array_max_items);
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error in wrap_as_array: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end wrap_as_array;

  /*
   * Converts a database parameter row into proper JSON schema parameter object
   * Handles all data types, validation rules, nested objects, arrays, enums, defaults
   * 
   * Key logic:
   * - Processes data_type (string/number/integer/boolean/object) with type-specific constraints
   * - Builds nested object schemas recursively for parent_param_id relationships  
   * - Handles array wrapping when is_array=1
   * - Adds parameter to required array if required=1
   */
  procedure prepare_single_parameter (
    p_row          in uc_ai_tool_parameters%rowtype
  , pio_required   in out nocopy json_array_t
  , po_param_obj   out nocopy json_object_t
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'prepare_single_parameter';
    e_unhandled_type exception;

    l_obj_attrs     json_object_t;
    l_obj_required  json_array_t;

    l_new_required json_array_t;
  begin
    po_param_obj := json_object_t();
    po_param_obj.put('type', p_row.data_type);
    po_param_obj.put('description', p_row.description);

    l_new_required := pio_required;
    
    -- Add type-specific constraints
    CASE p_row.data_type
      WHEN 'string' THEN
        IF p_row.min_length IS NOT NULL THEN
          po_param_obj.put('minLength', p_row.min_length);
        END IF;
        
        IF p_row.max_length IS NOT NULL THEN
          po_param_obj.put('maxLength', p_row.max_length);
        END IF;
        
        IF p_row.pattern IS NOT NULL THEN
          po_param_obj.put('pattern', p_row.pattern);
        END IF;
        
        IF p_row.format IS NOT NULL THEN
          po_param_obj.put('format', p_row.format);
        END IF;
      
      WHEN 'number' THEN
        IF p_row.min_num_val IS NOT NULL THEN
          po_param_obj.put('minimum', p_row.min_num_val);
        END IF;
        
        IF p_row.max_num_val IS NOT NULL THEN
          po_param_obj.put('maximum', p_row.max_num_val);
        END IF;
      
      WHEN 'integer' THEN
        IF p_row.min_num_val IS NOT NULL THEN
          po_param_obj.put('minimum', FLOOR(p_row.min_num_val));
        END IF;
        
        IF p_row.max_num_val IS NOT NULL THEN
          po_param_obj.put('maximum', FLOOR(p_row.max_num_val));
        END IF;
      WHEN 'boolean' THEN
        null;
      WHEN 'object' THEN
        l_obj_attrs    := json_object_t();
        l_obj_required := json_array_t();
        <<nested_parameters>>
        for sub_param in (
          -- @dblinter ignore(G-3145): the loop record is passed to a uc_ai_tool_parameters%rowtype parameter, so the full row is required
          select *
            from uc_ai_tool_parameters
           where parent_param_id = p_row.id
        )
        loop
          declare
            l_sub_param_obj json_object_t := json_object_t();
          begin
            -- Prepare the sub-parameter
            prepare_single_parameter(sub_param, l_obj_required, l_sub_param_obj);
            
            -- Add to object attributes
            l_obj_attrs.put(sub_param.name, l_sub_param_obj);
          end;
        end loop nested_parameters;
        po_param_obj.put('properties', l_obj_attrs);
        po_param_obj.put('required', l_obj_required);
      ELSE
        uc_ai_logger.log_error('Unhandled data type: %s', l_scope, p_row.data_type);
        raise e_unhandled_type;
    END CASE;
    
    -- Add enum values for scalar types
    IF p_row.data_type IN ('string', 'number', 'integer') AND p_row.enum_values IS NOT NULL THEN
      declare
        l_enum_values apex_t_varchar2;
        l_enum_arr    json_array_t := json_array_t();
      begin
        l_enum_values := apex_string.split(p_row.enum_values, ':');
        <<enum_values>>
        for i in 1 .. l_enum_values.count loop
          l_enum_arr.append(l_enum_values(i));
        end loop enum_values;
        -- Parse the JSON array from enum_values CLOB
        po_param_obj.put('enum', l_enum_arr);
      end;
    END IF;
 
    -- Add default value if specified
    IF p_row.default_value IS NOT NULL THEN
      -- Handle different types of default values
      IF p_row.data_type = 'string' THEN
        po_param_obj.put('default', p_row.default_value);
      ELSIF p_row.data_type = 'boolean' THEN
        -- Convert string representation to boolean
        IF LOWER(p_row.default_value) IN ('true', '1') THEN
          po_param_obj.put('default', TRUE);
        ELSE
          po_param_obj.put('default', FALSE);
        END IF;
      ELSIF p_row.data_type = 'number' THEN
        po_param_obj.put('default', TO_NUMBER(p_row.default_value default null on conversion error));
      ELSIF p_row.data_type = 'integer' THEN
        po_param_obj.put('default', FLOOR(TO_NUMBER(p_row.default_value default null on conversion error)));
      ELSIF p_row.data_type = 'array' AND p_row.default_value LIKE '[%]' THEN
        -- Parse JSON array from default_value
        po_param_obj.put('default', JSON_ARRAY_T.parse(p_row.default_value));
      END IF;
    END IF;

      -- Handle array type
    if p_row.is_array = 1 then
      wrap_as_array(p_row, po_param_obj);
    end if;

    apex_debug.trace('Is parameter required: ' || p_row.name || ', required: ' ||  p_row.required);
    -- Add to required array if needed
    IF p_row.required = 1 THEN
      l_new_required.append(p_row.name);
      apex_debug.trace('Added to l_new_required: ' || pio_required.stringify);
    END IF;


    pio_required := l_new_required;
  exception
    when others then
      uc_ai_logger.log_error('Error in prepare_single_parameter: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end prepare_single_parameter;


  /*
   * Name of the key a provider expects the tool's JSON schema under.
   *
   * Anthropic is the ONLY provider that reads it as "input_schema". Everybody else
   * calls it "parameters": Google functionDeclarations, and the `function` envelope
   * of Ollama and of every OpenAI-compatible endpoint (openai, xai, openrouter,
   * mistral). The Responses API and OCI re-key the schema in
   * format_tool_for_provider, so for them this is only the internal handover name.
   *
   * Plain OpenAI Chat Completions used to land in the "input_schema" branch,
   * because only the xai/openrouter/mistral overrides were listed. Its tools then
   * reached the model as {"type":"function","function":{"input_schema":{...}}} - a
   * function with no parameter schema at all - and gpt-4o-mini answered by calling
   * them with `arguments: {}`.
   *
   * Single source of truth: every builder (get_tool_schema, build_code_mode_tool)
   * and every reader (format_tool_for_provider, tool_param_names) must derive the
   * key from here, otherwise a tool definition is silently emitted under a key the
   * provider ignores.
   */
  function input_schema_key (
    p_provider        in uc_ai.provider_type
    -- kept so an endpoint variant can override the key later without touching
    -- every call site; no variant needs an override today
  , p_additional_info in varchar2 default null -- @dblinter ignore(G-2130): reserved for endpoint-specific overrides
  ) return varchar2
  as
  begin
    if p_provider = uc_ai.c_provider_anthropic then
      return 'input_schema';
    else
      return 'parameters';
    end if;
  end input_schema_key;


  /*
   * Whether a provider accepts the extra JSON Schema keywords UC AI adds to a tool
   * schema (additionalProperties, $schema).
   *
   * Google's functionDeclarations take a closed OpenAPI subset and answer HTTP 400
   * "Unknown name" for anything outside it. OCI is in the same position, because
   * its GENERIC chat route forwards `parameters` verbatim to the model's own
   * vendor: with a google.* model, $schema produced
   *   400 ... Unknown name "$schema" at 'tools[0].function_declarations[0].parameters'
   * (reproduced live on the dev tenancy). Neither keyword tells a model anything it
   * needs, so OCI leaves both out for every model instead of guessing from the
   * model id, which this package never sees.
   */
  function accepts_schema_keywords (
    p_provider in uc_ai.provider_type
  ) return boolean
  as
  begin
    return p_provider not in (uc_ai.c_provider_google, uc_ai.c_provider_oci);
  end accepts_schema_keywords;


  /*
   * Main function to build complete JSON schema for a tool
   *
   * Workflow:
   * 1. Gets tool info (code, description) from uc_ai_tools
   * 2. Processes all top-level parameters (parent_param_id IS NULL)
   * 3. Each parameter recursively processes its children via prepare_single_parameter
   * 4. Builds final JSON schema with properties, required array, additionalProperties: false
   * 5. Returns format: {name, description, input_schema: {type: "object", properties: {...}}}
   */
  function get_tool_schema(
    p_tool_id         in uc_ai_tools.id%type
  , p_provider        in uc_ai.provider_type
  , p_additional_info in varchar2 default null
  ) 
    return json_object_t 
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'get_tool_schema';

    l_tool_code        uc_ai_tools.code%type;
    l_tool_description uc_ai_tools.description%type;

    l_param_count pls_integer;
    
    -- JSON objects
    l_function     json_object_t := json_object_t();
    l_input_schema json_object_t := json_object_t();
    l_properties   json_object_t := json_object_t();
    l_required     json_array_t  := json_array_t();

    l_param_rec uc_ai_tool_parameters%rowtype;
    l_param_obj JSON_OBJECT_T := JSON_OBJECT_T();

    l_input_schema_name varchar2(255 char);
    
  BEGIN
    -- Get tool information
    SELECT code, description
    INTO l_tool_code, l_tool_description
    FROM uc_ai_tools
    WHERE id = p_tool_id;

    
    select count(*) -- @dblinter ignore(G-8110) we distinct between 1 and >1
      into l_param_count
      from uc_ai_tool_parameters
     where tool_id = p_tool_id
       and parent_param_id is null;

    if l_param_count = 1 then
      SELECT *
        INTO l_param_rec
        FROM uc_ai_tool_parameters
       WHERE tool_id = p_tool_id
         AND parent_param_id IS NULL
      ;

      prepare_single_parameter(l_param_rec, l_required, l_param_obj);
      l_properties.put(l_param_rec.name, l_param_obj);
    
      -- Build the complete JSON structure
      l_input_schema.put('type', 'object');
      l_input_schema.put('properties', l_properties);
      l_input_schema.put('required', l_required);
      if accepts_schema_keywords(p_provider) then
        l_input_schema.put('additionalProperties', FALSE);
        l_input_schema.put('$schema', 'http://json-schema.org/draft-07/schema#');
      end if;
    
    elsif l_param_count > 1 then
      -- Multiple top-level parameters: wrap them into a "parameters" object
      <<multiple_params>>
      for param_rec in (
        -- @dblinter ignore(G-3145): the loop record is passed to a uc_ai_tool_parameters%rowtype parameter, so the full row is required
        SELECT *
        FROM uc_ai_tool_parameters
        WHERE tool_id = p_tool_id
          AND parent_param_id IS NULL
      )
      loop
        prepare_single_parameter(param_rec, l_required, l_param_obj);
        l_properties.put(param_rec.name, l_param_obj);
        l_param_obj := json_object_t(); -- Reset for next iteration
      end loop multiple_params;
      
      -- Build the complete JSON structure with wrapped parameters
      l_input_schema.put('type', 'object');
      l_input_schema.put('properties', l_properties);
      l_input_schema.put('required', l_required);
      if accepts_schema_keywords(p_provider) then
        l_input_schema.put('additionalProperties', FALSE);
        l_input_schema.put('$schema', 'http://json-schema.org/draft-07/schema#');
      end if;
    else
      -- when no parameters are defined, use an empty object schema
      l_input_schema.put('type', 'object');
      l_input_schema.put('properties', json_object_t());
      l_input_schema.put('required', json_array_t());
      if accepts_schema_keywords(p_provider) then
        l_input_schema.put('$schema', 'http://json-schema.org/draft-07/schema#');
      end if;
    end if;

    l_input_schema_name := input_schema_key(p_provider, p_additional_info);

    l_function.put(l_input_schema_name, l_input_schema);
    l_function.put('name', l_tool_code);
    l_function.put('description', l_tool_description);
  
    return l_function;
  exception
    when others then
      uc_ai_logger.log_error('Error in get_tool_schema: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  END get_tool_schema;


  -- Wrap a base tool definition ({name, description, <schema key>}) into the
  -- shape a given provider expects. Anthropic/google/xai/openrouter/mistral use
  -- the base form directly; openai/ollama/responses/oci need their own envelope.
  function format_tool_for_provider (
    p_tool_base       in json_object_t
  , p_provider        in uc_ai.provider_type
  , p_additional_info in varchar2 default null
  ) return json_object_t
  as
    l_base       json_object_t := p_tool_base;
    l_out        json_object_t;
    l_schema_key varchar2(30 char);
  begin
    l_schema_key := input_schema_key(p_provider, p_additional_info);

    if p_provider in (uc_ai.c_provider_openai, uc_ai.c_provider_ollama) then
      l_out := json_object_t();
      l_out.put('type', 'function');
      l_out.put('function', l_base.clone());
    elsif p_provider = uc_ai.c_provider_responses_api then
      l_out := json_object_t();
      l_out.put('type', 'function');
      l_out.put('name', l_base.get_string('name'));
      l_out.put('description', l_base.get_string('description'));
      l_out.put('parameters', l_base.get_object(l_schema_key));
    elsif p_provider = uc_ai.c_provider_oci then
      l_out := json_object_t();
      if p_additional_info != gc_cohere then
        l_out.put('type', 'FUNCTION');
      end if;
      l_out.put('description', l_base.get_string('description'));
      l_out.put('name', l_base.get_string('name'));
      if p_additional_info != gc_cohere then
        l_out.put('parameters', l_base.get_object(l_schema_key));
      else
        l_out.put('parameterDefinitions', convert_input_schema_to_cohere(l_base.get_object(l_schema_key)));
      end if;
    else
      l_out := l_base;
    end if;

    return l_out;
  end format_tool_for_provider;


  -- Build the base definition of the code-mode meta-tool. The tool takes a single
  -- `code` string; the model authors JavaScript that calls the other tools via
  -- callTool(name, args) and returns only its final `result`.
  -- The schema goes under the same key the provider's regular tools use, so the
  -- `code` parameter is actually declared for every provider.
  function build_code_mode_tool(
    p_catalog         in varchar2
  , p_provider        in uc_ai.provider_type
  , p_additional_info in varchar2 default null
  ) return json_object_t
  as
    l_tool         json_object_t := json_object_t();
    l_input_schema json_object_t := json_object_t();
    l_props        json_object_t := json_object_t();
    l_code_prop    json_object_t := json_object_t();
    l_required     json_array_t  := json_array_t();
    l_code_desc    varchar2(32767 char);
  begin
    l_code_desc := gc_code_mode_preamble || p_catalog;

    l_code_prop.put('type', 'string');
    l_code_prop.put('description', l_code_desc);
    l_props.put('code', l_code_prop);
    l_required.append('code');

    l_input_schema.put('type', 'object');
    l_input_schema.put('properties', l_props);
    l_input_schema.put('required', l_required);
    -- Google (and OCI, which forwards to Google-hosted models) reject the request
    -- outright for unknown schema keys, so the meta-tool follows the same rule as
    -- get_tool_schema and omits them there.
    if accepts_schema_keywords(p_provider) then
      l_input_schema.put('additionalProperties', false);
    end if;

    l_tool.put('name', c_code_mode_tool_code);
    l_tool.put('description',
      'Programmatically orchestrate the other available tools by writing a short '
      || 'JavaScript program that calls them and returns only the final result. Prefer '
      || 'this when a task needs many tool calls or would pull large intermediate data '
      || 'into the conversation. The exact callable tool codes are documented in the '
      || '`code` parameter description.');
    l_tool.put(input_schema_key(p_provider, p_additional_info), l_input_schema);

    return l_tool;
  end build_code_mode_tool;


  -- Comma-separated parameter names of a base tool definition, for the code-mode
  -- catalog line (e.g. "employee_id, quarter"). Empty string for a no-arg tool.
  -- p_schema_key is the provider's schema key (input_schema_key), because the base
  -- definition already carries the provider-specific name.
  function tool_param_names(
    p_tool_base  in json_object_t
  , p_schema_key in varchar2
  ) return varchar2
  as
    l_props json_object_t;
    l_keys  json_key_list;
    l_out   varchar2(4000 char);
  begin
    if not p_tool_base.has(p_schema_key) then
      return null;
    end if;
    l_props := p_tool_base.get_object(p_schema_key);
    if l_props is null or not l_props.has('properties') then
      return null;
    end if;
    l_keys := l_props.get_object('properties').get_keys();
    <<param_names_loop>>
    for i in 1 .. l_keys.count loop
      l_out := l_out || case when i > 1 then ', ' end || l_keys(i);
    end loop param_names_loop;
    return l_out;
  end tool_param_names;


  -- ---- Tool gates: authorization scheme and server condition ------------------
  --
  -- A tool is offered to the model, and may be executed, only when every gate that
  -- is set on its row lets it through:
  --   authorization_schema  an APEX authorization scheme of the running application
  --   server_condition      a PL/SQL function body that returns a boolean
  -- Both fail closed: an error, a null result or a missing APEX session hides the
  -- tool. The error is logged, so a wrong gate is visible there and not in the
  -- model's tool list.

  -- defined further down; the condition needs the run context as a JSON object
  function run_context_object(
    p_run_context in clob
  ) return json_object_t;

  -- The user's function body, wrapped so that the block returns 1 for true and 0
  -- for everything else (false and null). With p_tri_state the block tells null
  -- apart: 1 for true, 0 for false and -1 for null. The function runs once.
  function condition_block(
    p_condition in clob
  , p_tri_state in boolean default false
  ) return clob
  as
  begin
    if p_tri_state then
      return '
        DECLARE
          function user_condition
          return boolean
          as
          begin
            ' || p_condition || '
          end user_condition;
        BEGIN
          declare
            l_value boolean := user_condition;
          begin
            if l_value then
              :uc_ai_result := 1;
            elsif not l_value then
              :uc_ai_result := 0;
            else
              :uc_ai_result := -1;
            end if;
          end;
        END;';
    end if;

    return '
        DECLARE
          function user_condition
          return boolean
          as
          begin
            ' || p_condition || '
          end user_condition;
        BEGIN
          if user_condition then
            :uc_ai_result := 1;
          else
            :uc_ai_result := 0;
          end if;
        END;';
  end condition_block;

  /*
   * The bind variable names a condition text uses, as written. Literals and
   * comments are removed first, so 'HH24:MI' names no bind variable. Returns an
   * empty collection when there is none.
   */
  function condition_binds(
    p_text in clob
  ) return apex_t_varchar2
  as
    l_binds apex_t_varchar2;
    l_names apex_t_varchar2 := apex_t_varchar2();
  begin
    l_binds := apex_string.grep(
      p_str           => regexp_replace(
                           regexp_replace(
                             -- q-quoted literals: bracket pairs, then any other delimiter (a closing bracket is its own pair)
                             regexp_replace(
                               regexp_replace(
                                 regexp_replace(
                                   regexp_replace(
                                     regexp_replace(p_text, q'~q'\[.*?\]'~', null, 1, 0, 'in')
                                   , q'~q'\(.*?\)'~', null, 1, 0, 'in')
                                 , q'~q'\{.*?\}'~', null, 1, 0, 'in')
                               , q'~q'<.*?>'~', null, 1, 0, 'in')
                             , q'~q'([^[({<[:space:]]).*?\1'~', null, 1, 0, 'in')
                           , '''([^'']|'''')*''', null, 1, 0, 'n')
                         , '(--[^' || chr(10) || ']*|/\*.*?\*/)', null, 1, 0, 'n')
    , p_pattern       => ':([a-zA-Z_][a-zA-Z0-9_$#]*)'
    , p_modifier      => 'i'
    , p_subexpression => '1'
    );
    -- grep returns an uninitialized collection when nothing matches
    if l_binds is not null then
      <<name_loop>>
      for i in 1 .. l_binds.count loop
        l_names.extend;
        l_names(l_names.count) := l_binds(i);
      end loop name_loop;
    end if;
    return l_names;
  end condition_binds;

  /*
   * Checks the text of a condition at registration: every bind variable must be
   * one of p_allowed (upper case), and the block must parse. p_what names the
   * condition in the message ("server condition", "approval condition"),
   * p_binds_text says which bind variables exist.
   */
  procedure validate_condition(
    p_tool_code  in uc_ai_tools.code%type
  , p_condition  in clob
  , p_what       in varchar2
  , p_binds_text in varchar2
  , p_allowed    in apex_t_varchar2
  , p_tri_state  in boolean
  )
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'validate_condition';
    l_cursor pls_integer;
    l_binds  apex_t_varchar2;
  begin
    if p_condition is null or sys.dbms_lob.getlength(p_condition) = 0 then
      return;
    end if;

    -- Only the bind variables the evaluator supplies are allowed. A text that
    -- names another one (:APP_USER, :P1_ITEM) parses, then fails at every
    -- evaluation. Literals and comments are removed first, so 'HH24:MI' is fine.
    l_binds := condition_binds(p_condition);
    <<bind_check>>
    for i in 1 .. l_binds.count loop
      if upper(l_binds(i)) not member of p_allowed then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => p_what || ' of tool ' || p_tool_code
        , p1           => p_binds_text || ', found :' || l_binds(i)
                          || '. Use v() or sys_context() to read an APEX value.'
        );
      end if;
    end loop bind_check;

    l_cursor := sys.dbms_sql.open_cursor;
    begin
      -- parsing an anonymous block checks its syntax, so a syntax error surfaces here
      sys.dbms_sql.parse(l_cursor, condition_block(p_condition, p_tri_state), sys.dbms_sql.native);
    exception
      -- @dblinter ignore(G-5080): the compile error text is the message; a backtrace of this wrapper would add nothing
      when others then
        sys.dbms_sql.close_cursor(l_cursor);
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => p_what || ' of tool ' || p_tool_code
        , p1           => sqlerrm
        );
    end;
    sys.dbms_sql.close_cursor(l_cursor);
  end validate_condition;

  procedure validate_server_condition(
    p_tool_code in uc_ai_tools.code%type
  , p_condition in clob
  )
  as
  begin
    validate_condition(
      p_tool_code  => p_tool_code
    , p_condition  => p_condition
    , p_what       => 'server condition'
    , p_binds_text => 'The only bind variable is :CTX'
    , p_allowed    => apex_t_varchar2('CTX')
    , p_tri_state  => false
    );
  end validate_server_condition;

  procedure validate_approval_condition(
    p_tool_code in uc_ai_tools.code%type
  , p_condition in clob
  )
  as
  begin
    validate_condition(
      p_tool_code  => p_tool_code
    , p_condition  => p_condition
    , p_what       => 'approval condition'
    , p_binds_text => 'The bind variables are :ARGS, :USER and :CTX'
    , p_allowed    => apex_t_varchar2('ARGS', 'USER', 'CTX')
    , p_tri_state  => true
    );
  end validate_approval_condition;

  -- True when the text names the bind variable (not followed by more name characters)
  function uses_bind(
    p_text in clob
  , p_name in varchar2
  ) return boolean
  as
  begin
    return regexp_instr(p_text, ':' || p_name || '($|[^a-z0-9_$#])', 1, 1, 0, 'i') > 0;
  end uses_bind;

  /*
   * Runs a condition and returns its result: 1 for true, 0 for false, and (with
   * p_tri_state) -1 for null. Without p_tri_state null counts as 0. Raises when the
   * condition fails; the callers decide what a failure means.
   *
   * The bind variables are bound only when the text uses them: :CTX (the run
   * context, a JSON object, "{}" when the run has no context), :ARGS (p_args, JSON
   * text) and :USER (p_user). A text that names one only inside a string literal
   * makes the bind fail with ORA-01006, which is harmless.
   */
  function run_condition(
    p_condition   in clob
  , p_run_context in clob
  , p_args        in clob default null
  , p_user        in varchar2 default null
  , p_tri_state   in boolean default false
  ) return number
  as
    l_cursor pls_integer;
    l_ctx    clob;
    l_args   clob;
    l_result number;
    l_rows   pls_integer; -- @dblinter ignore(G-2135): dbms_sql.execute is a function; the value carries no information for an anonymous block
  begin
    l_cursor := sys.dbms_sql.open_cursor;
    sys.dbms_sql.parse(l_cursor, condition_block(p_condition, p_tri_state), sys.dbms_sql.native);

    if uses_bind(p_condition, 'ctx') then
      l_ctx := run_context_object(p_run_context).to_clob;
      begin
        sys.dbms_sql.bind_variable(l_cursor, ':ctx', l_ctx);
      exception
        when e_bind_not_found then
          null; -- the text names :ctx only inside a literal
      end;
    end if;

    if uses_bind(p_condition, 'args') then
      l_args := coalesce(p_args, to_clob('{}'));
      begin
        sys.dbms_sql.bind_variable(l_cursor, ':args', l_args);
      exception
        when e_bind_not_found then
          null; -- the text names :args only inside a literal
      end;
    end if;

    if uses_bind(p_condition, 'user') then
      begin
        sys.dbms_sql.bind_variable(l_cursor, ':user', p_user);
      exception
        when e_bind_not_found then
          null; -- the text names :user only inside a literal
      end;
    end if;

    sys.dbms_sql.bind_variable(l_cursor, ':uc_ai_result', l_result);
    l_rows := sys.dbms_sql.execute(l_cursor);
    sys.dbms_sql.variable_value(l_cursor, ':uc_ai_result', l_result);
    sys.dbms_sql.close_cursor(l_cursor);

    return l_result;
  exception
    when others then
      if l_cursor is not null and sys.dbms_sql.is_open(l_cursor) then
        sys.dbms_sql.close_cursor(l_cursor);
      end if;
      raise;
  end run_condition;

  /*
   * Runs the server condition of one tool. The run context of the run is the only
   * bind variable (:CTX, a JSON object, "{}" when the run has no context).
   * Returns false when the condition does not return true, and when it fails.
   */
  function evaluate_condition(
    p_tool_code   in uc_ai_tools.code%type
  , p_condition   in clob
  , p_run_context in clob
  ) return boolean
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'evaluate_condition';
  begin
    return run_condition(
             p_condition   => p_condition
           , p_run_context => p_run_context
           ) = 1;
  exception
    when others then -- @dblinter ignore(G-5030): a failing condition hides the tool and is logged; it must not break the run
      uc_ai_logger.log_error(
        'Server condition of tool ' || p_tool_code || ' failed, the tool is hidden'
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
      return false;
  end evaluate_condition;

  /*
   * Runs the approval condition of one tool. True (the call needs approval) when the
   * condition returns true, returns null, or fails: only false lets the call run.
   * A failure is logged and never raised.
   */
  function approval_required(
    p_tool_code   in uc_ai_tools.code%type
  , p_condition   in clob
  , p_run_context in clob
  , p_args        in clob
  , p_user        in varchar2
  ) return boolean
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'approval_required';
    l_result number;
  begin
    l_result := run_condition(
                  p_condition   => p_condition
                , p_run_context => p_run_context
                , p_args        => p_args
                , p_user        => p_user
                , p_tri_state   => true
                );
    if l_result = 0 then
      return false;
    end if;
    if l_result = -1 then
      uc_ai_logger.log_warn(
        'Approval condition of tool ' || p_tool_code || ' returned null, the call needs approval'
      , l_scope
      );
    end if;
    return true;
  exception
    when others then -- @dblinter ignore(G-5030): a failing condition means the call needs approval and is logged; it must not break the run
      uc_ai_logger.log_error(
        'Approval condition of tool ' || p_tool_code || ' failed, the call needs approval'
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
      return true;
  end approval_required;

  /*
   * True when the APEX authorization scheme grants access in the running
   * application. Outside an APEX session the check returns false.
   */
  function is_scheme_authorized(
    p_tool_code in uc_ai_tools.code%type
  , p_scheme    in uc_ai_tools.authorization_schema%type
  ) return boolean
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'is_scheme_authorized';
  begin
    -- Agent runs that start without an APEX session (the chat plug-in job, A2A,
    -- scheduler jobs) get a technical session: the user UC_AI_AGENT_EXEC in the
    -- first application the workspace query returns. That session does not
    -- identify the real user or the real application, so a scheme result is
    -- meaningless there. Deny access; a server condition on the run context is
    -- the way to restrict a tool in such runs.
    if apex_application.g_user = uc_ai_agent_exec_api.c_synthetic_apex_user then
      uc_ai_logger.log_warn(
        'Authorization scheme ' || p_scheme || ' of tool ' || p_tool_code
        || ' cannot be checked in a technical APEX session, the tool is hidden'
      , l_scope
      );
      return false;
    end if;

    return apex_authorization.is_authorized(p_scheme);
  exception
    when others then -- @dblinter ignore(G-5030): a failing scheme check hides the tool and is logged
      uc_ai_logger.log_error(
        'Authorization scheme ' || p_scheme || ' of tool ' || p_tool_code || ' failed, the tool is hidden'
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
      return false;
  end is_scheme_authorized;

  /*
   * The gates of one tool. A client tool (p_execution_target = 'client') needs
   * a chat turn that enables it now (uc_ai_chat_client.is_tool_enabled), so it is
   * hidden outside a chat turn. That check runs first: it decides if the tool
   * exists for this turn at all. An unknown execution target hides the tool.
   * Then the two gates of the row: the scheme runs first, because it is cheaper,
   * and a condition does not run for a user who has no access to the tool.
   */
  function passes_gates(
    p_tool_code        in uc_ai_tools.code%type
  , p_scheme           in uc_ai_tools.authorization_schema%type
  , p_condition        in clob
  , p_run_context      in clob
  , p_execution_target in uc_ai_tools.execution_target%type
  ) return boolean
  as
  begin
    if p_execution_target = 'client' then
      if not uc_ai_chat_client.is_tool_enabled(p_tool_code) then
        return false;
      end if;
    elsif p_execution_target is null or p_execution_target <> 'server' then
      return false;
    end if;

    if p_scheme is not null and not is_scheme_authorized(p_tool_code, p_scheme) then
      return false;
    end if;

    if p_condition is not null
       and sys.dbms_lob.getlength(p_condition) > 0
       and not evaluate_condition(p_tool_code, p_condition, p_run_context)
    then
      return false;
    end if;

    return true;
  end passes_gates;


  function get_tools_array (
    p_provider        in uc_ai.provider_type
  , p_additional_info in varchar2 default null
  , p_tool_tags       in apex_t_varchar2 default null
  , p_enable_tools    in boolean default null
  , p_provider_tools  in json_array_t default null
  , p_programmatic_tools       in boolean default false
  , p_run_context     in clob default null
  ) return json_array_t
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'get_tools_array';

    l_tools_array  json_array_t := json_array_t();
    l_tool_obj     json_object_t;
    l_tool_base    json_object_t;
    l_catalog      varchar2(32767 char);
    l_schema_key   varchar2(30 char);
    l_skipped_cat  pls_integer := 0;
    -- pieces of one catalog line, sized separately so the line length can be checked
    -- against the remaining budget *before* concatenating (a concatenation over 32767
    -- bytes raises ORA-06502, so it must never be built speculatively)
    l_cat_name     varchar2(32767 char);
    l_cat_params   varchar2(32767 char);
    l_cat_desc     varchar2(32767 char);
    l_cat_bytes    pls_integer;
    l_enable_tool_filter number(1) := 0; -- @dbLinter ignore(G-2410) used in SQL
    l_found_tools number := 0;
    -- Prefer explicitly threaded values (from the per-call settings record); fall
    -- back to the globals for direct callers that still rely on them. coalesce does
    -- not work on collection types, so branch explicitly.
    l_tool_tags    apex_t_varchar2; -- @dbLinter ignore(G-2410) used in SQL
    l_enable_tools boolean;
  begin
    l_schema_key := input_schema_key(p_provider, p_additional_info);

    if p_tool_tags is not null then
      l_tool_tags := p_tool_tags;
    else
      l_tool_tags := uc_ai.g_tool_tags;
    end if;

    if p_enable_tools is not null then
      l_enable_tools := p_enable_tools;
    else
      l_enable_tools := uc_ai.g_enable_tools;
    end if;

    uc_ai_logger.log('Building tools array for provider: ' || p_provider, l_scope, 'enable_tools=' || case when l_enable_tools then 'true' else 'false' end || ', tool_tags=' || apex_string.join(l_tool_tags, ', '));

    -- Local function tools are only fetched when tools are enabled. Provider
    -- tools (appended below) are sent regardless, so we do NOT early-return here.
    if l_enable_tools then

    if l_tool_tags is not null and l_tool_tags.count > 0 then
      l_enable_tool_filter := 1;
    end if;

    <<fetch_tools>>
    for rec in (
      select id, code, code_mode_access, execution_target, authorization_schema, server_condition
        from uc_ai_tools
       where (
              l_enable_tool_filter = 0
               or id in (
                 select tt.tool_id
                   from uc_ai_tool_tags tt
                  where tt.tag_name member of l_tool_tags
                  group by tt.tool_id
               )
             )
         and active = 1
    )
    loop
      -- authorization scheme and server condition: a tool that fails a gate is
      -- not offered, and not counted
      continue fetch_tools when not passes_gates(
        p_tool_code   => rec.code
      , p_scheme      => rec.authorization_schema
      , p_condition   => rec.server_condition
      , p_run_context => p_run_context
      , p_execution_target => rec.execution_target
      );

      l_found_tools := l_found_tools + 1;
      l_tool_base := get_tool_schema(rec.id, p_provider, p_additional_info);

      -- In code mode, a tool's code_mode_access decides where it shows up:
      --   'direct' -> normal tool only, 'code' -> catalog only, 'both' -> both.
      -- (When code mode is off, code_mode_access is ignored and every tool is a
      -- normal tool, exactly as before.)

      -- A client tool never gets a catalog entry: a program must not start an
      -- action in the user's browser (the table check also forces 'direct').
      -- Catalog entry (callable via callTool) for code/both tools. One line per
      -- tool, so newlines in a description are folded to keep the line intact.
      -- The description is carried in full: it is the only documentation a code-only
      -- tool gets (the catalog lists parameter names, not the JSON schema), so it is
      -- never shortened. A tool is left out entirely - and logged - if it no longer
      -- fits, which is visible, unlike a silently cut description.
      if p_programmatic_tools
         and rec.code_mode_access in ('code', 'both')
         and rec.execution_target = 'server'
      then
        l_cat_name   := l_tool_base.get_string('name');
        l_cat_params := tool_param_names(l_tool_base, l_schema_key);
        l_cat_desc   := translate(l_tool_base.get_string('description'), chr(10) || chr(13) || chr(9), '   ');

        l_cat_bytes := gc_catalog_line_overhead
                       + lengthb(l_cat_name)
                       + nvl(lengthb(l_cat_params), 0)
                       + nvl(lengthb(l_cat_desc), 0);

        if nvl(lengthb(l_catalog), 0) + l_cat_bytes <= gc_catalog_max_bytes then
          l_catalog := l_catalog
            || '  await callTool("' || l_cat_name || '", { '
            || l_cat_params || ' })  // '
            || l_cat_desc || chr(10);
        else
          l_skipped_cat := l_skipped_cat + 1;
        end if;
      end if;

      -- Direct (normal) tool for direct/both tools - and always when code mode is off.
      if not p_programmatic_tools or rec.code_mode_access in ('direct', 'both') then
        -- Providers expect different envelopes (openai/ollama/responses/oci);
        -- anthropic/google/xai/openrouter/mistral use the base form directly.
        l_tool_obj := format_tool_for_provider(l_tool_base, p_provider, p_additional_info);
        l_tools_array.append(l_tool_obj);
      end if;
    end loop fetch_tools;

    uc_ai_logger.log('Total tools found: ' || l_found_tools, l_scope);

    -- Programmatic tool calling: append the code-mode meta-tool, but only if at
    -- least one tool is actually code-callable (otherwise there is nothing to run).
    if p_programmatic_tools and l_catalog is not null then
      l_tools_array.append(
        format_tool_for_provider(
          build_code_mode_tool(l_catalog, p_provider, p_additional_info)
        , p_provider
        , p_additional_info
        )
      );
      uc_ai_logger.log('Appended code-mode meta-tool ' || c_code_mode_tool_code, l_scope);

      -- never drop tools from the catalog silently
      if l_skipped_cat > 0 then
        uc_ai_logger.log_warning(
          'Code-mode catalog size limit (' || gc_catalog_max_bytes || ' bytes) reached: '
          || l_skipped_cat || ' tool(s) left out and NOT callable from a program.'
          || ' Shorten the descriptions of code-mode tools to fit more of them in.'
        , l_scope
        );
      end if;
    end if;

    end if; -- l_enable_tools

    -- Append raw provider/server-side tool definitions verbatim (executed by the
    -- provider, not locally). Sent independently of enable_tools.
    if p_provider_tools is not null then
      <<provider_tools_loop>>
      for i in 0 .. p_provider_tools.get_size - 1 loop
        l_tools_array.append(p_provider_tools.get(i));
      end loop provider_tools_loop;
      uc_ai_logger.log('Appended ' || p_provider_tools.get_size || ' provider tool(s)', l_scope);
    end if;

    return l_tools_array;
  exception
    when others then
      uc_ai_logger.log_error('Error in get_tools_array: %s', sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace, l_scope);
      raise;
  end get_tools_array;


  /*
   * True when the tool belongs to the set this run offered to the model: tools
   * enabled, tool active, tag filter, code mode access, and the authorization
   * scheme and server condition. A model can name a tool it was never offered, or
   * one that a gate has hidden since (a time window that closed, a name from an
   * earlier turn); the tool list alone is not a permission.
   *
   * A client tool also needs a chat turn that enables it now
   * (uc_ai_chat_client.is_tool_enabled, see passes_gates). That gate can close in
   * the middle of a turn (the user sends a second message), so a client tool that
   * was in the tool list can be "not offered" for a later call of the same run.
   *
   * The code-mode meta-tool is offered only to a run with tools and code mode on.
   *
   * The providers always pass the per-call settings of the run. A caller that
   * passes none (or a record that is not initialized) does not tell which tools
   * the run offered, so only the gates of the tool itself apply: active, scheme
   * and condition. The condition still sees the run context of the record.
   */
  function is_tool_offered(
    p_tool_code in uc_ai_tools.code%type
  , p_settings  in uc_ai_settings.t_settings
  ) return boolean
  as
    l_known_run    boolean;
    l_tool_tags    apex_t_varchar2; -- @dbLinter ignore(G-2410) used in SQL
    l_tag_filter   number(1) := 0;  -- @dbLinter ignore(G-2410) used in SQL
    l_programmatic number(1) := 0;  -- @dbLinter ignore(G-2410) used in SQL
    l_scheme       uc_ai_tools.authorization_schema%type;
    l_condition    uc_ai_tools.server_condition%type;
    l_target       uc_ai_tools.execution_target%type;
  begin
    l_known_run := nvl(p_settings.initialized, false);

    if p_tool_code = c_code_mode_tool_code then
      -- the meta-tool is not a row; a run that did not turn code mode on never offered it
      return not l_known_run
             or (nvl(p_settings.enable_tools, false) and nvl(p_settings.enable_programmatic_tools, false));
    end if;

    if l_known_run and not nvl(p_settings.enable_tools, false) then
      return false; -- tools are switched off for the run: nothing was offered
    end if;

    if l_known_run then
      l_tool_tags := p_settings.tool_tags;
      if l_tool_tags is not null and l_tool_tags.count > 0 then
        l_tag_filter := 1;
      end if;
      if nvl(p_settings.enable_programmatic_tools, false) then
        l_programmatic := 1;
      end if;
    end if;

    begin
      select t.authorization_schema, t.server_condition, t.execution_target
        into l_scheme, l_condition, l_target
        from uc_ai_tools t
       where t.code = p_tool_code
         and t.active = 1
         -- with code mode on, a 'code' tool is reachable only through callTool
         and (l_programmatic = 0 or t.code_mode_access in ('direct', 'both'))
         and (
              l_tag_filter = 0
               or t.id in (
                 select tt.tool_id
                   from uc_ai_tool_tags tt
                  where tt.tag_name member of l_tool_tags
               )
             );
    exception
      when no_data_found then -- @dblinter ignore(G-5040): no row means the tool was not offered, which is the answer
        return false;
    end;

    return passes_gates(
             p_tool_code        => p_tool_code
           , p_scheme           => l_scheme
           , p_condition        => l_condition
           , p_run_context      => p_settings.ctx_run_context
           , p_execution_target => l_target
           );
  end is_tool_offered;

  /*
   * The result the model gets for a call to a tool that is not available. It names
   * the tool and nothing else: the reason (a scheme, a condition) is not for the model.
   */
  function tool_unavailable_result(
    p_tool_code in varchar2
  ) return clob
  as
    l_result json_object_t := json_object_t();
  begin
    l_result.put(
      'error'
    , 'The tool ' || coalesce(substr(p_tool_code, 1, 255), '(no name)')
      || ' is not available anymore. Do not call it again.'
    );
    return l_result.to_clob;
  end tool_unavailable_result;


  /*
   * Executes a tool by calling its stored PL/SQL function with JSON arguments
   * 
   * Critical workflow for AI tool execution:
   * 1. Looks up function_call PL/SQL code from uc_ai_tools by tool code
   * 2. Scans for bind variables (:PARAM_NAME) - only allows ONE for security
   * 3. Binds the entire p_arguments JSON object to that variable
   * 4. Executes PL/SQL function using apex_plugin_util.get_plsql_func_result_clob
   * 5. Returns result to AI for further processing
   * 
   * Security: Only one bind variable allowed to prevent SQL injection
   * The PL/SQL function should parse the JSON and extract needed values
   */
  procedure before_tool_call(
    p_tool_code           in uc_ai_tools.code%type
  , p_settings            in uc_ai_settings.t_settings default null
  , p_skip_offered_check  in boolean default false
  )
  as
  begin
    -- The hook sees only a call that will run. A tool the run did not offer gets an
    -- error result from execute_agent_tool, so the hook must not count, audit or
    -- rate-limit it. A record that is not initialized does not describe a run
    -- (it is what a test passes to drive the hook), so the check needs an
    -- initialized one.
    if not p_skip_offered_check
       and nvl(p_settings.initialized, false)
       and not is_tool_offered(p_tool_code, p_settings)
    then
      return;
    end if;

    uc_ai_agents_api.fire_before_tool_hook(
      p_tool_code   => p_tool_code
    , p_agent_id    => p_settings.ctx_agent_id
    , p_agent_code  => p_settings.ctx_agent_code
      -- attribute standalone (non-agent) tool calls to the DB session user
    , p_created_by  => coalesce(
                         p_settings.ctx_created_by
                       , sys_context('APEX$SESSION', 'app_user')
                       , sys_context('userenv', 'session_user')
                       )
    , p_session_id  => p_settings.ctx_session_id
    , p_apex_app_id => p_settings.ctx_apex_app_id
    );
  end before_tool_call;


  /*
   * The run context as an object, ready to be put into a tool's arguments.
   * Always returns an object: a tool can read uc_ai.c_run_context_key without a
   * null check, and finds it empty when the run carries no context.
   */
  function run_context_object(
    p_run_context in clob
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'run_context_object';
  begin
    if p_run_context is null or sys.dbms_lob.getlength(p_run_context) = 0 then
      return json_object_t();
    end if;

    return json_object_t.parse(p_run_context);
  exception
    when others then -- @dblinter ignore(g-5030): a malformed bag must not break a tool call
      uc_ai_logger.log_warn('Run context is not a JSON object, passing an empty one', l_scope,
        sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      return json_object_t();
  end run_context_object;

  /*
   * Normalizes the arguments a model produced into the ONE shape every tool handler
   * is documented to read: the tool's own parameters at the top level
   * (docs/guides/tools.mdx - "Read the arguments by name").
   *
   * A tool that declares a single top-level OBJECT parameter is offered to the
   * model as {"properties":{"<name>":{...}}}, so the model answers with that
   * wrapper: {"<name>":{"city":"Paris"}}. Anthropic and Google strip the wrapper in
   * their own response parsers; OpenAI Chat Completions, Ollama and OCI GENERIC do
   * not, and the Responses API strips it only when the key is literally
   * "parameters". The same handler therefore saw two different shapes depending on
   * which provider ran it, and read NULLs on half of them. Normalizing here - the
   * one place every provider funnels through - gives every handler one shape.
   *
   * Idempotent: a payload a provider already unwrapped no longer carries the
   * wrapper key, so the guard does not fire a second time.
   */
  function unwrap_object_parameter(
    p_tool_code in uc_ai_tools.code%type
  , p_arguments in json_object_t
  ) return json_object_t
  as
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'unwrap_object_parameter';
    l_param_name uc_ai_tool_parameters.name%type;
  begin
    if p_arguments is null then
      return p_arguments;
    end if;

    -- null for a flat tool (the normal shape) and for anything this package does
    -- not own, e.g. the code-mode meta-tool: nothing to unwrap then.
    l_param_name := get_tools_object_param_name(p_tool_code);

    if l_param_name is null then
      return p_arguments;
    end if;

    -- is_object, not has() alone: a model that answered flat may still carry a
    -- scalar property of that name, and treat(...) would turn it into NULL - the
    -- handler would run with no arguments at all.
    if not p_arguments.has(l_param_name)
       or not p_arguments.get(l_param_name).is_object
    then
      return p_arguments;
    end if;

    uc_ai_logger.log('Unwrapping declared object parameter ' || l_param_name, l_scope, p_tool_code);

    return treat(p_arguments.get(l_param_name) as json_object_t);
  end unwrap_object_parameter;


  /*
   * The stored body of a client tool is a validator: it returns null when the
   * call is valid and a reason when it is not. exec_function_call raises when a
   * body returns null, so the block returns the marker 'UCAIOK' followed by the
   * validator result: always a text, never null.
   *
   * The wrapper text has no colon: exec_function_call counts the bind variables
   * of the whole text, and only the one of the validator (:ARGUMENTS) may be there.
   */
  function client_validator_block(
    p_validator in clob
  ) return clob
  as
  begin
    return '
        DECLARE
          function client_validator
          return clob
          as
          begin
            ' || p_validator || '
          end client_validator;
        BEGIN
          return ''' || gc_client_ok_marker || ''' || client_validator;
        END;';
  end client_validator_block;

  -- {"status": ..., "reason": ...} built with the JSON API: a reason with quotes,
  -- line breaks or control characters is escaped, never concatenated
  function client_result(
    p_queued in boolean
  , p_reason in varchar2 default null
  ) return clob
  as
    l_result json_object_t := json_object_t();
  begin
    if p_queued then
      l_result.put('status', 'queued');
      l_result.put('message', 'Queued. It runs in the user''s browser after your answer. You get no result.');
    else
      l_result.put('status', 'rejected');
      l_result.put('reason', p_reason);
    end if;
    return l_result.to_clob;
  end client_result;

  /*
   * Runs the validator of a client tool and turns the outcome into the result
   * the model gets. Never raises: several providers stop the whole run when a
   * tool raises. The error text of a failure goes to the log, not to the model:
   * it can name tables, columns or code. The result does not echo the arguments
   * (the validator sees them, with the run context, but only it).
   */
  function execute_client_tool(
    p_tool_code in uc_ai_tools.code%type
  , p_validator in clob
  , p_arguments in json_object_t
  ) return clob
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'execute_client_tool';
    l_raw    clob;
    l_reason varchar2(4000 char);
    l_error  varchar2(32767 char);
  begin
    l_raw := exec_function_call(
               p_function_call => client_validator_block(p_validator)
             , p_arguments     => p_arguments
             );

    if l_raw is null
       or sys.dbms_lob.substr(l_raw, length(gc_client_ok_marker), 1) <> gc_client_ok_marker
    then
      uc_ai_logger.log_error('Validator of client tool ' || p_tool_code || ' gave no result, the call is rejected', l_scope);
      return client_result(false, gc_client_check_failed);
    end if;

    -- everything after the marker is the reason; a null validator result is "valid"
    l_reason := sys.dbms_lob.substr(l_raw, 4000, length(gc_client_ok_marker) + 1);
    if l_reason is null then
      return client_result(true);
    end if;
    return client_result(false, l_reason);
  exception
    when others then -- @dblinter ignore(G-5030): a failing validator rejects the call and is logged; it must never raise into the run
      l_error := sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace;
      begin
        uc_ai_logger.log_error(
          'Validator of client tool ' || p_tool_code || ' failed, the call is rejected'
        , l_scope
        , l_error
        );
      exception
        -- logging needs a cursor: with no cursor left (ORA-01000) it would raise here
        -- @dblinter ignore(G-5040): the only handler of this block; the rejected result below must still reach the model
        when others then -- @dblinter ignore(G-5030): same reason
          null;
      end;
      return client_result(false, gc_client_check_failed);
  end execute_client_tool;


  function execute_tool(
    p_tool_code   in uc_ai_tools.code%type
  , p_arguments   in json_object_t
  , p_run_context in clob default null
  ) return clob
  as
    l_scope   uc_ai_logger.scope := gc_scope_prefix || 'execute_tool';
    l_fc_code clob;
    l_target  uc_ai_tools.execution_target%type;
    l_args    json_object_t;
    l_prev    uc_ai.t_exec_context;
    l_inner   uc_ai.t_exec_context;
    l_result  clob;
  begin
    begin
      select function_call, execution_target
        into l_fc_code, l_target
        from uc_ai_tools
       where code = p_tool_code;
    exception
      when no_data_found then -- @dblinter ignore(g-5040): error is handled in raise_error
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_tool_not_found
        , p_scope      => l_scope
        , p0           => p_tool_code
        );
    end;

    -- Hand the run context to the tool under a reserved key the model can never
    -- set: a handler reads its scope (document_id, tenant_id, ...) from there
    -- instead of trusting an argument the model chose. Work on a copy - the
    -- provider still holds p_arguments and has already written it to the
    -- transcript, so mutating it here would be an invisible side effect.
    -- A tool without parameters may be called with no arguments at all.
    if p_arguments is null then
      l_args := json_object_t();
    else
      l_args := json_object_t.parse(p_arguments.to_clob);
    end if;

    -- Same argument shape for every provider (see unwrap_object_parameter). Done
    -- on the copy and BEFORE the run context is added, so the context always ends
    -- up at the top level of what the handler reads.
    l_args := unwrap_object_parameter(p_tool_code, l_args);

    l_args.put(uc_ai.c_run_context_key, run_context_object(p_run_context));

    -- The code of the tool is not the code of the run: it can start a run of its own
    -- (uc_ai.generate_text). That run must not inherit the approver, or it could
    -- approve calls nobody asked the user about. The acting user stays. The
    -- context of the caller is back after the body, also when the body raises.
    l_prev  := uc_ai.get_exec_context;
    l_inner := l_prev;
    l_inner.approver := null;
    uc_ai.set_exec_context(l_inner);

    begin
      -- A client tool only validates here. The browser runs the action after the
      -- turn, from the model's own arguments (never from this copy, which holds the
      -- run context).
      if l_target = 'client' then
        l_result := execute_client_tool(
                      p_tool_code => p_tool_code
                    , p_validator => l_fc_code
                    , p_arguments => l_args
                    );
      else
        l_result := exec_function_call(
                      p_function_call => l_fc_code
                    , p_arguments     => l_args
                    );
      end if;
    exception
      when others then
        uc_ai.set_exec_context(l_prev);
        raise;
    end;
    uc_ai.set_exec_context(l_prev);

    return l_result;
  exception
    when others then
      uc_ai_logger.log_error('Error in execute_tool: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end execute_tool;


  -- ---- Code mode (programmatic tool calling) --------------------------------

  -- Save the current run context so a nested run can restore it (a program may
  -- call an agent-as-tool whose agent itself runs in code mode).
  function save_ptc_ctx return t_ptc_ctx
  as
    l_ctx t_ptc_ctx;
  begin
    l_ctx.active     := g_ptc_active;
    l_ctx.enable     := g_ptc_enable;
    l_ctx.tag_filter := g_ptc_tag_filter;
    l_ctx.tags       := g_ptc_tags;
    l_ctx.calls      := g_ptc_calls;
    l_ctx.max_calls  := g_ptc_max_calls;
    l_ctx.settings   := g_ptc_settings;
    l_ctx.veto_msg   := g_ptc_veto_msg;
    return l_ctx;
  end save_ptc_ctx;

  procedure restore_ptc_ctx(p_ctx in t_ptc_ctx)
  as
  begin
    g_ptc_active     := p_ctx.active;
    g_ptc_enable     := p_ctx.enable;
    g_ptc_tag_filter := p_ctx.tag_filter;
    g_ptc_tags       := p_ctx.tags;
    g_ptc_calls      := p_ctx.calls;
    g_ptc_max_calls  := p_ctx.max_calls;
    g_ptc_settings   := p_ctx.settings;
    g_ptc_veto_msg   := p_ctx.veto_msg;
  end restore_ptc_ctx;

  procedure begin_ptc_run(
    p_settings  in uc_ai_settings.t_settings
  , p_max_calls in pls_integer
  )
  as
    l_tool_tags apex_t_varchar2;
  begin
    -- Prefer the explicitly threaded per-call settings; fall back to the globals
    -- for direct callers that still rely on them (same rule as get_tools_array).
    if nvl(p_settings.initialized, false) then
      g_ptc_settings := p_settings;
      g_ptc_enable   := nvl(p_settings.enable_tools, false);
      l_tool_tags    := p_settings.tool_tags;
    else
      g_ptc_settings := uc_ai_settings.build_from_globals;
      g_ptc_enable   := nvl(uc_ai.g_enable_tools, false);
      l_tool_tags    := uc_ai.g_tool_tags;
    end if;

    if l_tool_tags is not null and l_tool_tags.count > 0 then
      g_ptc_tags       := l_tool_tags;
      g_ptc_tag_filter := 1;
    else
      g_ptc_tags       := apex_t_varchar2();
      g_ptc_tag_filter := 0;
    end if;
    g_ptc_calls     := 0;
    g_ptc_max_calls := nvl(p_max_calls, gc_ptc_max_inner_calls);
    g_ptc_veto_msg  := null;
    g_ptc_active    := true;
  end begin_ptc_run;

  procedure check_ptc_tool_allowed(
    p_tool_code    in  uc_ai_tools.code%type
  , po_run_context out nocopy clob
  )
  as
    l_scope     uc_ai_logger.scope := gc_scope_prefix || 'check_ptc_tool_allowed';
    l_allowed   boolean := false;
    l_scheme    uc_ai_tools.authorization_schema%type;
    l_condition uc_ai_tools.server_condition%type;
    l_target    uc_ai_tools.execution_target%type;
  begin
    if not g_ptc_active then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'code mode'
      , p1           => 'callTool used outside an active code-mode run'
      );
    end if;

    g_ptc_calls := g_ptc_calls + 1;
    if g_ptc_calls > g_ptc_max_calls then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'code mode call budget'
      , p1           => 'Exceeded the maximum of ' || g_ptc_max_calls || ' tool calls in one program'
      );
    end if;

    -- The tool must belong to THIS run's exposed set: active, and matching the
    -- run's tag filter (same predicate get_tools_array uses). This stops a
    -- program from reaching tools that were never offered for the run.
    if g_ptc_enable then
      begin
        select t.authorization_schema, t.server_condition, t.execution_target
          into l_scheme, l_condition, l_target
          from uc_ai_tools t
         where t.code = p_tool_code
           and t.active = 1
           and t.code_mode_access in ('code', 'both')
           -- a client tool is never callable from a program (same answer as for an unknown tool)
           and t.execution_target = 'server'
           and (
                g_ptc_tag_filter = 0
                 or t.id in (
                   select tt.tool_id
                     from uc_ai_tool_tags tt
                    where tt.tag_name member of g_ptc_tags
                 )
               );
        l_allowed := true;
      exception
        when no_data_found then -- @dblinter ignore(G-5040): "not offered" is the answer, raised as tool-not-found below
          l_allowed := false;
      end;
    end if;

    -- the same gates get_tools_array applies: a tool the program was never told
    -- about must not be reachable either
    if l_allowed
       and not passes_gates(
                 p_tool_code   => p_tool_code
               , p_scheme      => l_scheme
               , p_condition   => l_condition
               , p_run_context => g_ptc_settings.ctx_run_context
               , p_execution_target => l_target
               )
    then
      l_allowed := false;
    end if;

    if not l_allowed then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_tool_not_found
      , p_scope      => l_scope
      , p0           => p_tool_code
      );
    end if;

    -- Inner calls go through the same per-tool-call hook as direct calls, so
    -- hook-based authorization and auditing cover tools called from a program too.
    -- A veto (the hook raising) blocks this call and is remembered: execute_agent_tool
    -- re-raises it after the run, so a veto still aborts the request rather than
    -- being swallowed into an error result the model may retry.
    begin
      before_tool_call(p_tool_code => p_tool_code, p_settings => g_ptc_settings, p_skip_offered_check => true);
    exception
      -- @dblinter ignore(G-5040): the veto is re-raised immediately; it is only recorded on the way out
      -- @dblinter ignore(G-5080): the hook's own error is re-raised unchanged; adding a backtrace here would hide the veto message the caller asserts on
      when others then
        g_ptc_veto_msg := substr(sqlerrm, 1, 4000);
        raise;
    end;

    -- Only now, past the allow-list, the budget and the hook: the gateway needs
    -- the run context to pass into execute_tool. The program itself never sees it.
    po_run_context := g_ptc_settings.ctx_run_context;
  end check_ptc_tool_allowed;

  /*
   * Is the code-mode sandbox installed for THIS schema?
   *
   * The sandbox installer creates a private synonym (c_ptc_runner_synonym) here that
   * points at the runner in the sandbox schema it created, so both schema names stay
   * the DBA's choice and two UC AI installs never share a sandbox. Resolving the
   * synonym also tells us the sandbox schema for log and error messages.
   */
  function ptc_runner_available return boolean
  as
    l_cnt pls_integer;
  begin
    -- Only a positive result is cached: sessions are long-lived in ORDS/APEX pools,
    -- so caching "absent" would keep code mode disabled in pooled sessions that
    -- existed before the sandbox was installed.
    if g_ptc_runner_ok = 1 then
      return true;
    end if;

    -- Checks the package SPEC, not the body: ALL_OBJECTS is privilege-filtered, and
    -- an EXECUTE grant only ever exposes the spec to the grantee. A least-privilege
    -- UC AI schema therefore never sees the sandbox's PACKAGE BODY row, so matching
    -- on it would report "not installed" on every correct installation. (Dev schemas
    -- with DB_DEVELOPER_ROLE do see the body, which masks the difference.) A valid
    -- spec plus the private synonym is exactly what makes the runner callable; if the
    -- body were missing or invalid, the dynamic call raises a clear ORA-04063 anyway.
    -- @dblinter ignore(G-8110): presence check for the sandbox runner; a scalar count is the clearest form here
    select count(*)
      into l_cnt
      from all_synonyms syn
      join all_objects obj
        on obj.owner = syn.table_owner
       and obj.object_name = syn.table_name
     where syn.owner = $$plsql_unit_owner
       and syn.synonym_name = c_ptc_runner_synonym
       and obj.object_type = 'PACKAGE'
       and obj.status = 'VALID';

    if l_cnt > 0 then
      g_ptc_runner_ok := 1;
    end if;

    return l_cnt > 0;
  end ptc_runner_available;

  /*
   * Hands the model-authored program to the sandbox runner.
   *
   * Called dynamically only to avoid a compile-time dependency on the optional
   * sandbox package. The runner evaluates the program in a PURE MLE context, which
   * has no SQL access at all, so the generated JavaScript cannot commit or roll
   * back the caller's transaction; the tools it calls run in the caller's
   * transaction exactly like a direct tool call.
   */
  function run_in_sandbox(p_code in clob) return clob
  as
    l_result clob;
    -- @dblinter ignore(G-6010): statement built from a compile-time constant (no user input) with both binds bound
    l_stmt   varchar2(200 char) := 'begin :r := ' || c_ptc_runner_synonym || '.run_code(:c); end;';
  begin
    execute immediate l_stmt using out l_result, in p_code;
    return l_result;
  end run_in_sandbox;

  /*
   * The approval gate of one call. Returns null when the call may run, otherwise
   * the result for the model: the placeholder of a stored request
   * (uc_ai_tool_approval.request), or the refusal when the run has nobody who can
   * approve. Never raises: it fails closed, so an unexpected failure refuses the
   * call and the tool does not run.
   *
   * The tool needs approval when its mode is not 'never' and its condition is null,
   * returns true, returns null or fails. A condition that returns false lets the call
   * run. With the mode 'first_use_per_session', a call also runs when a call of the
   * same user in the same session already ran, but ONLY for a tool without a
   * condition and in a run that has an approver (the run could have asked). With a
   * condition, the condition alone decides: false runs the call, anything else needs
   * approval each time, whatever ran before.
   *
   * The condition sees the arguments in the shape the tool handler reads
   * (unwrap_object_parameter) without the run context. The stored request holds
   * them as the model sent them.
   */
  function approval_gate(
    p_tool_code in uc_ai_tools.code%type
  , p_arguments in json_object_t
  , p_settings  in uc_ai_settings.t_settings
  ) return clob
  as
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'approval_gate';
    l_mode       uc_ai_tools.approval_mode%type;
    l_condition  uc_ai_tools.approval_condition%type;
    l_updated_at uc_ai_tools.updated_at%type;
    l_frozen     json_object_t;
    l_visible    json_object_t;
  begin
    begin
      select t.approval_mode, t.approval_condition, t.updated_at
        into l_mode, l_condition, l_updated_at
        from uc_ai_tools t
       where t.code = p_tool_code;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): the offered check ran before; execute_tool reports a missing tool
        return null;
    end;

    if l_mode = 'never' then
      return null;
    end if;

    -- the arguments as the model sent them, never with the run context
    if p_arguments is null then
      l_frozen := json_object_t();
    else
      l_frozen := json_object_t.parse(p_arguments.to_clob);
    end if;
    if l_frozen.has(uc_ai.c_run_context_key) then
      l_frozen.remove(uc_ai.c_run_context_key);
    end if;

    if l_condition is not null and sys.dbms_lob.getlength(l_condition) > 0 then
      l_visible := unwrap_object_parameter(p_tool_code, json_object_t.parse(l_frozen.to_clob));
      if not approval_required(
               p_tool_code   => p_tool_code
             , p_condition   => l_condition
             , p_run_context => p_settings.ctx_run_context
             , p_args        => l_visible.to_clob
             , p_user        => p_settings.ctx_acting_user
             )
      then
        return null;
      end if;
    end if;

    -- the prior use skips the approval only for a tool without a condition (a condition
    -- that says "approval" is not overridden by an earlier call) and only in a run
    -- that has an approver (a run that could not have asked gets no skip)
    if l_mode = 'first_use_per_session'
       and (l_condition is null or sys.dbms_lob.getlength(l_condition) = 0)
       and p_settings.ctx_approver is not null
       and uc_ai_tool_approval.has_prior_use(
             p_session_id  => p_settings.ctx_session_id
           , p_tool_code   => p_tool_code
           , p_acting_user => p_settings.ctx_acting_user
           )
    then
      return null;
    end if;

    -- nobody can approve here (a nested agent, a job, A2A, PL/SQL), or the run lacks
    -- what a stored request needs
    if p_settings.ctx_approver is null
       or p_settings.ctx_session_id is null
       or p_settings.ctx_exec_id is null
       or p_settings.ctx_acting_user is null
    then
      uc_ai_logger.log_warn('Tool call refused, it needs approval and the run has no approver', l_scope, p_tool_code);
      return uc_ai_tool_approval.refusal;
    end if;

    return uc_ai_tool_approval.request(
             p_tool_code       => p_tool_code
           , p_arguments       => l_frozen.to_clob
           , p_settings        => p_settings
           , p_tool_updated_at => l_updated_at
           );
  exception
    when others then -- @dblinter ignore(G-5030): the gate fails closed: the call does not run, and the failure is logged
      uc_ai_logger.log_error(
        'Approval gate of tool ' || p_tool_code || ' failed, the call is refused'
      , l_scope
      , sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace
      );
      return uc_ai_tool_approval.refusal;
  end approval_gate;


  /*
   * The arguments of a call as the model sent them: never with the run context. This
   * is the form that a request stores and that the resume compares.
   */
  function frozen_arguments(
    p_arguments in json_object_t
  ) return clob
  as
    l_frozen json_object_t;
  begin
    if p_arguments is null then
      return to_clob('{}');
    end if;
    l_frozen := json_object_t.parse(p_arguments.to_clob);
    if l_frozen.has(uc_ai.c_run_context_key) then
      l_frozen.remove(uc_ai.c_run_context_key);
    end if;
    return l_frozen.to_clob;
  end frozen_arguments;


  function execute_agent_tool(
    p_tool_code   in uc_ai_tools.code%type
  , p_arguments   in json_object_t
  , p_settings    in uc_ai_settings.t_settings default null
  , p_approval_id in number default null
  ) return clob
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'execute_agent_tool';
    l_result clob;
    l_code   clob;
    l_outer  t_ptc_ctx;
    l_veto   varchar2(4000 char);
  begin
    -- Only a tool this run offered to the model may run. The model gets an error
    -- result for any other, and the run goes on: the model can answer without the
    -- tool. A null code is never the meta-tool.
    if not is_tool_offered(p_tool_code, p_settings) then
      uc_ai_logger.log_warn('Tool call refused, the tool was not offered to the model', l_scope, p_tool_code);
      return tool_unavailable_result(p_tool_code);
    end if;

    -- A call with an approval id is the resume of a frozen call. It gets no gate
    -- bypass unless the id names a row that THIS run claimed for THIS tool
    -- (status running, same session). Any other call with an id looks like a forged
    -- or stale one and gets the result of an unavailable tool.
    if p_approval_id is not null
       and not uc_ai_tool_approval.is_resuming(
                 p_approval_id => p_approval_id
               , p_tool_code   => p_tool_code
               , p_exec_id     => p_settings.ctx_exec_id
               , p_arguments   => frozen_arguments(p_arguments)
               )
    then
      uc_ai_logger.log_warn('Tool call refused, the approval id does not name a call that this run resumes', l_scope, p_tool_code);
      return tool_unavailable_result(p_tool_code);
    end if;

    if coalesce(p_tool_code, chr(0)) <> c_code_mode_tool_code then
      -- a tool that needs the approval of the user does not run: the model gets a
      -- placeholder (or a refusal), and the call is stored frozen
      if p_approval_id is null then
        l_result := approval_gate(
                      p_tool_code => p_tool_code
                    , p_arguments => p_arguments
                    , p_settings  => p_settings
                    );
        if l_result is not null then
          return l_result;
        end if;
      end if;

      return execute_tool(
               p_tool_code   => p_tool_code
             , p_arguments   => p_arguments
             , p_run_context => p_settings.ctx_run_context
             );
    end if;

    -- Code mode is mandatory-sandboxed: run the model-authored program in the
    -- dedicated low-privilege schema, or fail clearly. There is no in-schema path.
    if not ptc_runner_available then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_missing_config
      , p_scope      => l_scope
      , p0           => c_ptc_runner_synonym
      , p_message    => 'Code mode requires the MLE sandbox, which is not installed for this schema (no valid %0 synonym). Run scripts/install_ptc_sandbox.sql as a DBA to enable code mode.'
      );
    end if;

    -- get_clob, not get_string: generated programs can exceed the 32 KB varchar2 limit
    l_code := p_arguments.get_clob('code');

    -- Publish this run's allow-list + budget for the gateway, invoke the sandbox,
    -- and always restore the previous context afterwards (a nested code-mode run
    -- must not deactivate the outer one).
    l_outer := save_ptc_ctx;
    begin_ptc_run(
      p_settings  => p_settings
    , p_max_calls => gc_ptc_max_inner_calls
    );

    begin
      l_result := run_in_sandbox(l_code);
      l_veto   := g_ptc_veto_msg;
      restore_ptc_ctx(l_outer);
    exception
      when others then
        restore_ptc_ctx(l_outer);
        raise;
    end;

    -- A per-tool-call hook veto for an inner call must abort the request, not come
    -- back as an error result the model can retry (the runner turns every failure
    -- inside the program into data, which would otherwise swallow the veto).
    if l_veto is not null then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'code mode tool call'
      , p1           => 'vetoed by the before_tool_call hook: ' || l_veto
      );
    end if;

    return l_result;
  exception
    when others then
      uc_ai_logger.log_error('Error in execute_agent_tool: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end execute_agent_tool;


  /*
   * True when a CLOB still fits into the varchar2(32767) that
   * apex_plugin_util.t_bind.value is declared as.
   *
   * Asked by assignment rather than by length: LENGTHB is not defined for a CLOB
   * in a multi-byte character set, and a character count of 32767 can still be
   * four times that many bytes.
   */
  function fits_in_bind_varchar2(
    p_value in clob
  ) return boolean
  as
    -- same declaration as apex_plugin_util.t_bind.value, so it overflows on
    -- exactly the same input
    -- @dblinter ignore(G-2135): the assignment IS the test; the value itself is never needed
    l_value varchar2(32767 byte);
  begin
    l_value := p_value;
    return true;
  exception
    when value_error then -- @dblinter ignore(g-5030): the overflow IS the answer
      return false;
  end fits_in_bind_varchar2;


  /*
   * Runs a tool's function_call snippet through DBMS_SQL.
   *
   * This is the CLOB-safe path: DBMS_SQL.bind_variable takes a CLOB, so an
   * argument payload of any size reaches the handler. apex_plugin_util cannot do
   * that - its t_bind.value is a varchar2(32767) - so exec_function_call falls
   * back to here when the payload does not fit, even inside an APEX session.
   *
   * p_bind_name null means the snippet has no bind variable.
   */
  function exec_via_dbms_sql(
    p_fc_code    in clob
  , p_bind_name  in varchar2
  , p_bind_value in clob
  ) return clob
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'exec_via_dbms_sql';

    -- a CLOB, not a varchar2(32767): uc_ai_tools.function_call is a CLOB, so a
    -- long handler snippet would otherwise blow the block up before it is parsed
    l_plsql_block clob;
    l_cursor_id   pls_integer;
    l_rows        pls_integer;
    l_clob        clob;
  begin
    l_plsql_block := '
        DECLARE
          function user_function
          return clob
          as
          begin
            ' || p_fc_code || '
          end user_function;
        BEGIN
          :return_val := user_function;
        END;';

    uc_ai_logger.log('l_plsql_block', l_scope, l_plsql_block);

    l_cursor_id := sys.dbms_sql.open_cursor;
    sys.dbms_sql.parse(l_cursor_id, l_plsql_block, sys.dbms_sql.native);

    if p_bind_name is not null then
      -- CLOB bind: this is the only place a >32 KB tool argument survives
      sys.dbms_sql.bind_variable(l_cursor_id, ':' || p_bind_name, p_bind_value);
    end if;

    -- Bind the OUT CLOB variable for the function's result
    sys.dbms_sql.bind_variable(l_cursor_id, ':return_val', l_clob);

    -- @dblinter ignore(G-2135): dbms_sql.execute is a function, so its result has to be taken somewhere; for an anonymous block it carries no information
    l_rows := sys.dbms_sql.execute(l_cursor_id);
    sys.dbms_sql.variable_value(l_cursor_id, ':return_val', l_clob);
    sys.dbms_sql.close_cursor(l_cursor_id);

    return l_clob;
  exception
    when others then
      -- a failing tool must not leak the cursor: a client tool validator may fail
      -- again and again (the failure is turned into a rejected result), and a long
      -- session would run into ORA-01000
      if l_cursor_id is not null and sys.dbms_sql.is_open(l_cursor_id) then
        sys.dbms_sql.close_cursor(l_cursor_id);
      end if;
      raise;
  end exec_via_dbms_sql;


  function exec_function_call(
    p_function_call in clob
  , p_arguments     in json_object_t
  ) return clob
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'exec_function_call';

    l_fc_code      clob := p_function_call;
    l_found_binds  apex_t_varchar2 := apex_t_varchar2();
    l_bind_list    apex_plugin_util.t_bind_list := apex_plugin_util.c_empty_bind_list;
    l_bind         apex_plugin_util.t_bind;
    l_return       clob;

    l_bind_name    varchar2(255 char);
    l_bind_value   clob;
  begin

    -- Extract bind variables from the PL/SQL function call
    -- Security: Only allow ONE bind variable to prevent complex injection attacks
    -- The entire JSON arguments object gets bound to this single parameter
    l_found_binds := apex_string.grep ( 
      p_str           => l_fc_code
    , p_pattern       => ':([a-zA-Z0-9:\_]+)'
    , p_modifier      => 'i'
    , p_subexpression => '1'
    );

    if l_found_binds is not null and l_found_binds.count > 1 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'tool function call'
      , p1           => 'Multiple bind variables found: ' || apex_string.join(l_found_binds, ', ') || '. Only one parameter bind is allowed.'
      );
    end if;

    if l_found_binds is not null and l_found_binds.count = 1 then
      -- Bind the entire JSON arguments object to the single parameter
      -- Tool function must parse JSON to extract individual values
      l_bind_name  := upper(l_found_binds(1));
      l_bind_value := p_arguments.to_clob;
      -- The payload belongs in p_extra: p_text is a varchar2, so a large argument
      -- object concatenated into it would raise ORA-06502 while logging
      uc_ai_logger.log('Bind variable found: ' || l_bind_name, l_scope, l_bind_value);
    end if;

    -- use apex_plugin_util.get_plsql_func_result_clob if apex_session is available
    -- - unless the arguments do not fit into its varchar2(32767) bind value, in
    -- which case only the DBMS_SQL path can carry them (see fits_in_bind_varchar2)
    if apex_application.g_instance is not null then

      uc_ai_logger.log('Executing tool with apex_plugin_util.get_plsql_func_result_clob', l_scope, l_fc_code);

      if l_bind_name is not null and not fits_in_bind_varchar2(l_bind_value) then
        uc_ai_logger.log(
          'Tool arguments exceed the 32 KB apex_plugin_util bind limit, running the tool through DBMS_SQL instead'
        , l_scope
        );
        l_return := exec_via_dbms_sql(l_fc_code, l_bind_name, l_bind_value);
      else
        if l_bind_name is not null then
          l_bind.name    := l_bind_name;
          l_bind.value   := l_bind_value;
          l_bind_list(1) := l_bind;
        end if;

        uc_ai_logger.log('Executing tool', l_scope, l_fc_code);

        -- Execute the tool's PL/SQL function with bound arguments
        -- Function should return CLOB result that gets sent back to AI
        l_return := apex_plugin_util.get_plsql_func_result_clob (
          p_plsql_function   => l_fc_code
        , p_auto_bind_items  => false
        , p_bind_list        => l_bind_list
        );
      end if;
    
      uc_ai_logger.log('Tool execution result', l_scope, l_return);

      if l_return is null then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'tool execution'
        , p1           => 'Function call execution returned NULL'
        );
      end if;

      return l_return;

    else
      uc_ai_logger.log('Executing tool with dbms_sql', l_scope, l_fc_code);

      l_return := exec_via_dbms_sql(l_fc_code, l_bind_name, l_bind_value);
    end if;

    return l_return;
  exception
    when others then
      uc_ai_logger.log_error('Error in exec_function_call: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;

  end exec_function_call;


  function get_tools_object_param_name (
    p_tool_code in uc_ai_tools.code%type
  ) return uc_ai_tool_parameters.name%type result_cache
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'get_tools_object_param_name';
    l_count pls_integer;
    l_param_name uc_ai_tool_parameters.name%type;
  begin
    -- Count ALL top-level parameters, not just the object-typed ones. Counting
    -- only the object rows and then selecting every top-level row raised
    -- TOO_MANY_ROWS for a tool with two top-level parameters of which one is an
    -- object - swallowed and re-raised by the WHEN OTHERS below, in the middle of
    -- a tool call. Counting all of them is also the right rule: {a: object,
    -- b: string} is a flat two-parameter tool, and unwrapping `a` would silently
    -- drop `b`.
    select count(*)  -- @dblinter ignore(G-8110) we check for exactly 1
      into l_count
      from uc_ai_tool_parameters tp
      join uc_ai_tools t
        on tp.tool_id = t.id
      where t.code = p_tool_code
        and parent_param_id is null;

    if l_count != 1 then
      return null; -- Not exactly one top-level parameter, return null
    end if;

    -- Get the parameter name for the tool's input object. NO_DATA_FOUND below
    -- returns null, which is what a single non-object parameter must yield.
    select tp.name
      into l_param_name
      from uc_ai_tool_parameters tp
      join uc_ai_tools t
        on tp.tool_id = t.id
     where t.code = p_tool_code
       and parent_param_id is null
       and data_type = 'object'
       and tp.is_array = 0 -- an array of objects is no wrapper
    ;

    return l_param_name;
  exception
    when no_data_found then
      return null; -- No parameter found, return null
    when others then
      uc_ai_logger.log_error('Error in get_tools_object_param_name: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end get_tools_object_param_name;

  /*
   * Recursive procedure to create parameters from JSON schema properties
   */
  procedure create_parameters_recursive(
    p_properties in json_object_t,
    p_required_keys in json_key_list,
    p_parent_param_id in uc_ai_tool_parameters.id%type default null,
    p_created_by in varchar2,
    p_tool_id in uc_ai_tools.id%type
  ) 
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'create_parameters_recursive';

    l_prop_keys_arr json_key_list;
    l_prop_name varchar2(255 char);
    l_prop_obj json_object_t;
    l_current_param_id uc_ai_tool_parameters.id%type;
    l_is_required number(1);
    l_data_type varchar2(255 char);
    l_description varchar2(4000 char);
    l_min_num_val number;
    l_max_num_val number;
    l_enum_values varchar2(4000 char);
    l_default_value varchar2(4000 char);
    l_is_array boolean := false;
    l_is_array_num number(1);
    l_nested_src json_object_t;
    l_array_min_items number;
    l_array_max_items number;
    l_pattern varchar2(4000 char);
    l_format varchar2(255 char);
    l_min_length number;
    l_max_length number;
    l_enum_arr json_array_t;
    l_enum_str_arr apex_t_varchar2 := apex_t_varchar2();
    l_nested_properties json_object_t;
    l_nested_required json_array_t;
    l_nested_required_keys_arr json_key_list := json_key_list();
  begin
    if p_properties is null then
      return;
    end if;
    
    l_prop_keys_arr := p_properties.get_keys;
    
    if l_prop_keys_arr is null or l_prop_keys_arr.count = 0 then
      return;
    end if;
    
    <<property_loop>>
    for i in 1 .. l_prop_keys_arr.count loop
      l_prop_name := l_prop_keys_arr(i);

      -- Reserved: execute_tool puts the run context under this key, so a tool
      -- parameter of the same name would be silently overwritten at call time.
      if lower(l_prop_name) = lower(uc_ai.c_run_context_key) then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'tool parameter ' || l_prop_name
        , p1           => 'the name "' || uc_ai.c_run_context_key
                          || '" is reserved for the run context UC AI passes to every tool'
        );
      end if;

      l_prop_obj := treat(p_properties.get(l_prop_name) as json_object_t);
      
      if l_prop_obj is null then
        uc_ai_logger.log_warn('Property object is null for: ' || l_prop_name, l_scope);
        continue;
      end if;
      
      -- Reset variables for each property
      l_data_type := null;
      l_description := null;
      l_min_num_val := null;
      l_max_num_val := null;
      l_enum_values := null;
      l_default_value := null;
      l_is_array := false;
      l_array_min_items := null;
      l_array_max_items := null;
      l_pattern := null;
      l_format := null;
      l_min_length := null;
      l_max_length := null;
      
      -- Extract basic properties
      l_data_type := l_prop_obj.get_string('type');
      l_description := l_prop_obj.get_string('description');
      
      -- Check if this property is required
      l_is_required := 0;
      if p_required_keys is not null then
        <<check_required>>
        for j in 1 .. p_required_keys.count loop
          if p_required_keys(j) = l_prop_name then
            l_is_required := 1;
            exit;
          end if;
        end loop check_required;
      end if;
      
      -- Handle array type
      if l_data_type = 'array' then
        l_is_array := true;
        l_array_min_items := l_prop_obj.get_number('minItems');
        l_array_max_items := l_prop_obj.get_number('maxItems');
        
        -- Get the items schema for array element type
        declare
          l_items_obj json_object_t;
        begin
          l_items_obj := treat(l_prop_obj.get('items') as json_object_t);
          if l_items_obj is not null then
            l_data_type := l_items_obj.get_string('type');
            -- Copy other properties from items schema
            if l_data_type = 'string' then
              l_min_length := l_items_obj.get_number('minLength');
              l_max_length := l_items_obj.get_number('maxLength');
              l_pattern := l_items_obj.get_string('pattern');
              l_format := l_items_obj.get_string('format');
            elsif l_data_type in ('number', 'integer') then
              l_min_num_val := l_items_obj.get_number('minimum');
              l_max_num_val := l_items_obj.get_number('maximum');
            end if;
            
            -- Handle enum in items
            l_enum_arr := treat(l_items_obj.get('enum') as json_array_t);
          end if;
        end;
      else
        -- Handle non-array types
        if l_data_type = 'string' then
          l_min_length := l_prop_obj.get_number('minLength');
          l_max_length := l_prop_obj.get_number('maxLength');
          l_pattern := l_prop_obj.get_string('pattern');
          l_format := l_prop_obj.get_string('format');
        elsif l_data_type in ('number', 'integer') then
          l_min_num_val := l_prop_obj.get_number('minimum');
          l_max_num_val := l_prop_obj.get_number('maximum');
        end if;
        
        -- Handle enum
        l_enum_arr := treat(l_prop_obj.get('enum') as json_array_t);
      end if;
      
      -- Process enum values
      if l_enum_arr is not null and l_enum_arr.get_size > 0 then
        l_enum_str_arr := apex_t_varchar2();
        <<enum_loop>>
        for j in 0 .. l_enum_arr.get_size - 1 loop
          l_enum_str_arr.extend;
          l_enum_str_arr(l_enum_str_arr.count) := l_enum_arr.get_string(j);
        end loop enum_loop;
        l_enum_values := apex_string.join(l_enum_str_arr, ':');
      end if;
      
      -- Handle default value
      if l_prop_obj.has('default') then
        case l_data_type
          when 'string' then
            l_default_value := l_prop_obj.get_string('default');
          when 'boolean' then
            l_default_value := case when l_prop_obj.get_boolean('default') then '1' else '0' end;
          when 'number' then
            l_default_value := to_char(l_prop_obj.get_number('default'));
          when 'integer' then
            l_default_value := to_char(l_prop_obj.get_number('default'));
          else
            l_default_value := l_prop_obj.get_string('default');
        end case;
      end if;

      l_is_array_num := case when l_is_array then 1 else 0 end;

      -- Insert the parameter
      insert into uc_ai_tool_parameters ( -- @dbLinter ignore(G-3210) we do not process too many rows and do pre-processing
        tool_id,
        name,
        description,
        required,
        data_type,
        min_num_val,
        max_num_val,
        enum_values,
        default_value,
        is_array,
        array_min_items,
        array_max_items,
        pattern,
        format,
        min_length,
        max_length,
        parent_param_id,
        created_by,
        created_at,
        updated_by,
        updated_at
      ) values (
        p_tool_id,
        l_prop_name,
        nvl(l_description, 'Parameter: ' || l_prop_name),
        l_is_required,
        l_data_type,
        l_min_num_val,
        l_max_num_val,
        l_enum_values,
        l_default_value,
        l_is_array_num,
        l_array_min_items,
        l_array_max_items,
        l_pattern,
        l_format,
        l_min_length,
        l_max_length,
        p_parent_param_id,
        p_created_by,
        systimestamp,
        p_created_by,
        systimestamp
      ) returning id into l_current_param_id;
      
      -- Handle nested object properties
      -- (an array of objects has them in its items schema)
      if l_data_type = 'object' then
        l_nested_src := case
                          when l_is_array then treat(l_prop_obj.get('items') as json_object_t)
                          else l_prop_obj
                        end;
        l_nested_properties := treat(l_nested_src.get('properties') as json_object_t);
        l_nested_required := treat(l_nested_src.get('required') as json_array_t);
        
        -- Convert required array to key list
        l_nested_required_keys_arr := json_key_list();
        if l_nested_required is not null then
          <<nested_required_loop>>
          for j in 0 .. l_nested_required.get_size - 1 loop
            l_nested_required_keys_arr.extend;
            l_nested_required_keys_arr(l_nested_required_keys_arr.count) := l_nested_required.get_string(j);
          end loop nested_required_loop;
        end if;
        
        -- Recursively create nested parameters
        create_parameters_recursive(
          p_properties => l_nested_properties
        , p_required_keys => l_nested_required_keys_arr
        , p_parent_param_id => l_current_param_id
        , p_created_by => p_created_by
        , p_tool_id => p_tool_id
      );
      end if;
      
    end loop property_loop;
  exception
    when others then
      uc_ai_logger.log_error('Error in create_parameters_recursive: %s', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;  
  end create_parameters_recursive;

  /*
   * Inserts tags for a tool.
   *
   * Tag names are lowercased to satisfy the uc_ai_tool_tags_tag_lower_ck check
   * constraint and de-duplicated (case-insensitively) before insert. Without the
   * de-duplication a p_tags array containing repeated or case-variant values
   * (e.g. 'Foo' and 'foo') would violate the uc_ai_tool_tags_uk unique key
   * (tool_id, tag_name) and raise ORA-00001, aborting the enclosing tool merge.
   */
  procedure insert_tool_tags(
    p_tool_id    in uc_ai_tools.id%type
  , p_tags       in apex_t_varchar2
  , p_created_by in uc_ai_tool_tags.created_by%type
  )
  as
  begin
    if p_tags is null or p_tags.count = 0 then
      return;
    end if;

    insert into uc_ai_tool_tags (
      tool_id,
      tag_name,
      created_by,
      created_at,
      updated_by,
      updated_at
    )
    select p_tool_id,
           tag_name,
           p_created_by,
           systimestamp,
           p_created_by,
           systimestamp
      from (
        select distinct lower(column_value) as tag_name
          from table(p_tags)
         where column_value is not null
      );
  end insert_tool_tags;

  /*
   * Decides the execution target and the code mode access a tool row gets.
   * A value that is not passed (null) falls back to the stored one (merge of an
   * existing tool), then to the default ('server', 'both').
   *
   * A client tool is never callable from a program: 'both' becomes 'direct', and
   * 'code' is an error. The table has the same rule as a check constraint; this
   * check gives the clear message.
   */
  procedure resolve_target_and_access(
    p_tool_code        in  uc_ai_tools.code%type
  , p_requested_target in  varchar2
  , p_requested_access in  varchar2
  , p_stored_target    in  varchar2
  , p_stored_access    in  varchar2
  , po_target          out varchar2
  , po_access          out varchar2
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'resolve_target_and_access';
  begin
    po_target := coalesce(p_requested_target, p_stored_target, 'server');
    po_access := coalesce(p_requested_access, p_stored_access, 'both');

    if po_target not in ('server', 'client') then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'execution target of tool ' || p_tool_code
      , p1           => 'The value is "' || substr(po_target, 1, 50) || '". Use "server" or "client".'
      );
    end if;

    if po_target = 'client' then
      -- exact values, like the check constraint of the table: 'CODE' or a typo is
      -- no reason to guess "direct"
      if po_access is null or po_access not in ('both', 'direct') then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'code mode access of tool ' || p_tool_code
        , p1           => 'A client tool cannot be called from a code-mode program. The value is "'
                          || substr(po_access, 1, 50) || '". Use "direct" (or "both", which becomes "direct").'
        );
      end if;
      po_access := 'direct';
    end if;
  end resolve_target_and_access;

  /*
   * Decides the approval mode, the approval condition and the code mode access a
   * tool row gets. Same strictness as resolve_target_and_access: the mode is one of
   * the three exact values, never another one.
   *
   * A null mode (and a null condition) falls back to the stored values (merge of an
   * existing tool), then to 'never' without a condition. A mode that is passed
   * replaces the condition with p_requested_condition (null removes it).
   *
   * A mode other than 'never' keeps a tool out of code mode: 'both'
   * becomes 'direct', 'code' is an error. 'never' with a condition is an error.
   * The table has the same rules as check constraints; this check gives the clear
   * message. pio_access is the access that resolve_target_and_access decided.
   */
  procedure resolve_approval(
    p_tool_code           in     uc_ai_tools.code%type
  , p_requested_mode      in     varchar2
  , p_requested_condition in     clob
  , p_stored_mode         in     varchar2
  , p_stored_condition    in     clob
  , po_mode               out    varchar2
  , po_condition          out    clob
  , pio_access            in out varchar2
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'resolve_approval';
  begin
    po_mode := coalesce(p_requested_mode, p_stored_mode, 'never');

    if po_mode is null or po_mode not in ('never', 'always', 'first_use_per_session') then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'approval mode of tool ' || p_tool_code
      , p1           => 'The value is "' || substr(po_mode, 1, 50)
                        || '". Use "never", "always" or "first_use_per_session".'
      );
    end if;

    if p_requested_mode is null and p_requested_condition is null then
      po_condition := p_stored_condition;
    else
      po_condition := p_requested_condition;
    end if;
    if po_condition is not null and sys.dbms_lob.getlength(po_condition) = 0 then
      po_condition := null;
    end if;

    if po_mode = 'never' then
      if po_condition is not null then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'approval condition of tool ' || p_tool_code
        , p1           => 'The approval mode is "never", so a condition has no use. Use "always" or "first_use_per_session", or remove the condition.'
        );
      end if;
      return;
    end if;

    validate_approval_condition(p_tool_code, po_condition);

    -- exact values, like the check constraint of the table
    if pio_access is null or pio_access not in ('both', 'direct') then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'code mode access of tool ' || p_tool_code
      , p1           => 'A tool with an approval mode cannot be called from a code-mode program. The value is "'
                        || substr(pio_access, 1, 50) || '". Use "direct" (or "both", which becomes "direct").'
      );
    end if;
    pio_access := 'direct';
  end resolve_approval;

  /*
   * Creates a new tool definition from a JSON schema
   */
  function create_tool_from_schema(
    p_tool_code             in uc_ai_tools.code%type,
    p_description           in uc_ai_tools.description%type,
    p_function_call         in uc_ai_tools.function_call%type,
    p_json_schema           in json_object_t,
    p_active                in uc_ai_tools.active%type default 1,
    p_version               in uc_ai_tools.version%type default '1.0',
    p_authorization_schema  in uc_ai_tools.authorization_schema%type default null,
    p_created_by            in uc_ai_tools.created_by%type default coalesce(sys_context('APEX$SESSION','app_user'), sys_context('userenv', 'session_user')),
    p_tags                  in apex_t_varchar2 default apex_t_varchar2(),
    p_code_mode_access      in uc_ai_tools.code_mode_access%type default 'both',
    p_server_condition      in uc_ai_tools.server_condition%type default null,
    p_execution_target      in uc_ai_tools.execution_target%type default 'server',
    p_approval_mode         in varchar2 default 'never',
    p_approval_condition    in clob default null
  ) return uc_ai_tools.id%type
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'create_tool_from_schema';

    -- wide on purpose: resolve_target_and_access validates the value, and a local that
    -- is as short as the column would raise ORA-06502 for a too long target
    l_target varchar2(4000 char);
    l_access varchar2(4000 char);
    l_approval_mode      varchar2(4000 char);
    l_approval_condition clob;

    l_tool_id uc_ai_tools.id%type;
    l_properties json_object_t;
    l_required_arr json_array_t;
    l_required_keys_arr json_key_list := json_key_list();
    l_schema_clob clob;
  begin
    uc_ai_logger.log('Creating tool from schema', l_scope, 'Tool: ' || p_tool_code);

    validate_server_condition(p_tool_code, p_server_condition);
    resolve_target_and_access(
      p_tool_code        => p_tool_code
    , p_requested_target => p_execution_target
    , p_requested_access => p_code_mode_access
    , p_stored_target    => null
    , p_stored_access    => null
    , po_target          => l_target
    , po_access          => l_access
    );
    resolve_approval(
      p_tool_code           => p_tool_code
    , p_requested_mode      => p_approval_mode
    , p_requested_condition => p_approval_condition
    , p_stored_mode         => null
    , p_stored_condition    => null
    , po_mode               => l_approval_mode
    , po_condition          => l_approval_condition
    , pio_access            => l_access
    );

    l_schema_clob := case when p_json_schema is not null then p_json_schema.to_clob else null end;

    -- Create the tool record
    insert into uc_ai_tools (
      code,
      description,
      active,
      response_schema,
      version,
      function_call,
      authorization_schema,
      server_condition,
      code_mode_access,
      execution_target,
      approval_mode,
      approval_condition,
      created_by,
      created_at,
      updated_by,
      updated_at
    ) values (
      p_tool_code,
      p_description,
      p_active,
      l_schema_clob, -- Store the original schema for reference
      p_version,
      p_function_call,
      p_authorization_schema,
      p_server_condition,
      l_access,
      l_target,
      l_approval_mode,
      l_approval_condition,
      p_created_by,
      systimestamp,
      p_created_by,
      systimestamp
    ) returning id into l_tool_id;

    uc_ai_logger.log('Created tool with ID: ' || l_tool_id, l_scope);

    if l_schema_clob is null then
      return l_tool_id;
    end if;

    -- Extract properties and required array from schema
    l_properties := treat(p_json_schema.get('properties') as json_object_t);
    l_required_arr := treat(p_json_schema.get('required') as json_array_t);

    -- Convert required array to key list for easier processing
    if l_required_arr is not null then
      <<required_loop>>
      for i in 0 .. l_required_arr.get_size - 1 loop
        l_required_keys_arr.extend;
        l_required_keys_arr(l_required_keys_arr.count) := l_required_arr.get_string(i);
      end loop required_loop;
    end if;

    -- Create parameters from schema properties
    create_parameters_recursive(
      p_properties => l_properties
    , p_required_keys => l_required_keys_arr
    , p_parent_param_id => null
    , p_created_by => p_created_by
    , p_tool_id => l_tool_id
    );

    -- Create tags if provided
    insert_tool_tags(
      p_tool_id    => l_tool_id
    , p_tags       => p_tags
    , p_created_by => p_created_by
    );

    uc_ai_logger.log('Successfully created tool with schema', l_scope, 'Tool ID: ' || l_tool_id);

    return l_tool_id;

  exception
    when others then
      uc_ai_logger.log_error('Error in create_tool_from_schema', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end create_tool_from_schema;

  /*
   * Creates or updates a tool definition from a JSON schema
   *
   * If a tool with the same code already exists, it will be updated.
   * Parameters and tags are replaced (deleted and recreated) on update.
   */
  function merge_tool_from_schema(
    p_tool_code             in uc_ai_tools.code%type,
    p_description           in uc_ai_tools.description%type,
    p_function_call         in uc_ai_tools.function_call%type,
    p_json_schema           in json_object_t,
    p_active                in uc_ai_tools.active%type default 1,
    p_version               in uc_ai_tools.version%type default '1.0',
    p_authorization_schema  in uc_ai_tools.authorization_schema%type default null,
    p_created_by            in uc_ai_tools.created_by%type default coalesce(sys_context('APEX$SESSION','app_user'), sys_context('userenv', 'session_user')),
    p_tags                  in apex_t_varchar2 default apex_t_varchar2(),
    p_code_mode_access      in uc_ai_tools.code_mode_access%type default null,
    p_server_condition      in uc_ai_tools.server_condition%type default null,
    p_execution_target      in uc_ai_tools.execution_target%type default null,
    p_approval_mode         in varchar2 default null,
    p_approval_condition    in clob default null
  ) return uc_ai_tools.id%type
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'merge_tool_from_schema';

    l_tool_id uc_ai_tools.id%type;
    l_existing_tool_id uc_ai_tools.id%type;
    l_stored_target uc_ai_tools.execution_target%type;
    l_stored_access uc_ai_tools.code_mode_access%type;
    l_stored_approval_mode      uc_ai_tools.approval_mode%type;
    l_stored_approval_condition uc_ai_tools.approval_condition%type;
    l_approval_mode             varchar2(4000 char);
    l_approval_condition        clob;
    -- wide on purpose: resolve_target_and_access validates the value, and a local that
    -- is as short as the column would raise ORA-06502 for a too long target
    l_target varchar2(4000 char);
    l_access varchar2(4000 char);
    l_properties json_object_t;
    l_required_arr json_array_t;
    l_required_keys_arr json_key_list := json_key_list();
    l_schema_clob clob;
  begin
    uc_ai_logger.log('Merging tool from schema', l_scope, 'Tool: ' || p_tool_code);

    validate_server_condition(p_tool_code, p_server_condition);

    l_schema_clob := case when p_json_schema is not null then p_json_schema.to_clob else null end;

    -- Check if tool already exists
    begin
      select id, execution_target, code_mode_access, approval_mode, approval_condition
        into l_existing_tool_id, l_stored_target, l_stored_access, l_stored_approval_mode, l_stored_approval_condition
        from uc_ai_tools
       where code = p_tool_code;
    exception
      when no_data_found then
        l_existing_tool_id := null;
    end;

    -- null keeps the stored value (a new tool gets the defaults). A merge never
    -- changes the execution target of a tool unless a value is passed.
    resolve_target_and_access(
      p_tool_code        => p_tool_code
    , p_requested_target => p_execution_target
    , p_requested_access => p_code_mode_access
    , p_stored_target    => l_stored_target
    , p_stored_access    => l_stored_access
    , po_target          => l_target
    , po_access          => l_access
    );
    -- null mode and null condition keep the stored policy
    resolve_approval(
      p_tool_code           => p_tool_code
    , p_requested_mode      => p_approval_mode
    , p_requested_condition => p_approval_condition
    , p_stored_mode         => l_stored_approval_mode
    , p_stored_condition    => l_stored_approval_condition
    , po_mode               => l_approval_mode
    , po_condition          => l_approval_condition
    , pio_access            => l_access
    );

    if l_existing_tool_id is not null then
      -- Update existing tool
      update uc_ai_tools
         set description          = p_description,
             active               = p_active,
             response_schema      = l_schema_clob,
             version              = p_version,
             function_call        = p_function_call,
             authorization_schema = p_authorization_schema,
             server_condition     = p_server_condition,
             -- null keeps the stored value: re-running a merge script must not
             -- silently widen a tool that was narrowed to 'direct' or 'code'
             -- (resolve_target_and_access applied that rule)
             code_mode_access     = l_access,
             execution_target     = l_target,
             approval_mode        = l_approval_mode,
             approval_condition   = l_approval_condition,
             updated_by           = p_created_by,
             updated_at           = systimestamp
       where id = l_existing_tool_id;

      l_tool_id := l_existing_tool_id;

      uc_ai_logger.log('Updated existing tool with ID: ' || l_tool_id, l_scope);

      -- Delete existing parameters (cascade will handle nested params)
      delete from uc_ai_tool_parameters
       where tool_id = l_tool_id;

      -- Delete existing tags
      delete from uc_ai_tool_tags
       where tool_id = l_tool_id;
    else
      -- Create new tool record
      insert into uc_ai_tools (
        code,
        description,
        active,
        response_schema,
        version,
        function_call,
        authorization_schema,
        server_condition,
        code_mode_access,
        execution_target,
        approval_mode,
        approval_condition,
        created_by,
        created_at,
        updated_by,
        updated_at
      ) values (
        p_tool_code,
        p_description,
        p_active,
        l_schema_clob,
        p_version,
        p_function_call,
        p_authorization_schema,
        p_server_condition,
        l_access,
        l_target,
        l_approval_mode,
        l_approval_condition,
        p_created_by,
        systimestamp,
        p_created_by,
        systimestamp
      ) returning id into l_tool_id;

      uc_ai_logger.log('Created new tool with ID: ' || l_tool_id, l_scope);
    end if;

    if l_schema_clob is null then
      return l_tool_id;
    end if;

    -- Extract properties and required array from schema
    l_properties := treat(p_json_schema.get('properties') as json_object_t);
    l_required_arr := treat(p_json_schema.get('required') as json_array_t);

    -- Convert required array to key list for easier processing
    if l_required_arr is not null then
      <<required_loop>>
      for i in 0 .. l_required_arr.get_size - 1 loop
        l_required_keys_arr.extend;
        l_required_keys_arr(l_required_keys_arr.count) := l_required_arr.get_string(i);
      end loop required_loop;
    end if;

    -- Create parameters from schema properties
    create_parameters_recursive(
      p_properties => l_properties
    , p_required_keys => l_required_keys_arr
    , p_parent_param_id => null
    , p_created_by => p_created_by
    , p_tool_id => l_tool_id
    );

    -- Create tags if provided
    insert_tool_tags(
      p_tool_id    => l_tool_id
    , p_tags       => p_tags
    , p_created_by => p_created_by
    );

    uc_ai_logger.log('Successfully merged tool with schema', l_scope, 'Tool ID: ' || l_tool_id);

    return l_tool_id;

  exception
    when others then
      uc_ai_logger.log_error('Error in merge_tool_from_schema', l_scope, sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end merge_tool_from_schema;


  procedure set_tool_approval(
    p_tool_code          in uc_ai_tools.code%type,
    p_approval_mode      in varchar2,
    p_approval_condition in clob default null
  )
  as
    l_scope          uc_ai_logger.scope := gc_scope_prefix || 'set_tool_approval';
    l_stored_access  uc_ai_tools.code_mode_access%type;
    l_access         varchar2(4000 char);
    l_mode           varchar2(4000 char);
    l_condition      clob;
  begin
    -- a null mode would keep the stored one in resolve_approval; here it is a mistake
    if p_approval_mode is null then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'approval mode of tool ' || p_tool_code
      , p1           => 'The value is null. Use "never", "always" or "first_use_per_session".'
      );
    end if;

    begin
      select code_mode_access
        into l_stored_access
        from uc_ai_tools
       where code = p_tool_code
         for update;
    exception
      when no_data_found then -- @dblinter ignore(G-5040): the error is raised by raise_error
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_tool_not_found
        , p_scope      => l_scope
        , p0           => p_tool_code
        );
    end;

    l_access := l_stored_access;
    resolve_approval(
      p_tool_code           => p_tool_code
    , p_requested_mode      => p_approval_mode
    , p_requested_condition => p_approval_condition
    , p_stored_mode         => null
    , p_stored_condition    => null
    , po_mode               => l_mode
    , po_condition          => l_condition
    , pio_access            => l_access
    );

    update uc_ai_tools
       set approval_mode      = l_mode,
           approval_condition = l_condition,
           code_mode_access   = l_access,
           updated_by         = coalesce(sys_context('APEX$SESSION','app_user'), sys_context('userenv', 'session_user')),
           updated_at         = systimestamp
     where code = p_tool_code;
  end set_tool_approval;

end uc_ai_tools_api;
/
