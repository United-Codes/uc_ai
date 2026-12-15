create or replace package body uc_ai_agents_api as
  -- @dblinter ignore(G-7210): agent CRUD, validation and versioning share one private state and helper set; splitting them would need a new public package, which is a spec change

  gc_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';


  -- ============================================================================
  -- Private Types
  -- ============================================================================

  type t_agent_code_list is table of uc_ai_agents.code%type;

  -- Environment/session context captured once per top-level execution
  type t_exec_env is record (
    created_by        uc_ai_agent_executions.created_by%type,
    db_user           uc_ai_agent_executions.db_user%type,
    apex_user         uc_ai_agent_executions.apex_user%type,
    audience          uc_ai_agent_executions.audience%type,
    apex_session_id   uc_ai_agent_executions.apex_session_id%type,
    apex_app_id       uc_ai_agent_executions.apex_app_id%type,
    apex_page_id      uc_ai_agent_executions.apex_page_id%type,
    os_user           uc_ai_agent_executions.os_user%type,
    host              uc_ai_agent_executions.host%type,
    ip_address        uc_ai_agent_executions.ip_address%type,
    module            uc_ai_agent_executions.module%type,
    action            uc_ai_agent_executions.action%type,
    client_identifier uc_ai_agent_executions.client_identifier%type,
    sid               uc_ai_agent_executions.sid%type,
    env_context       clob
  );

  -- @dblinter ignore(g-7230): allow use of global variables
  -- @dblinter ignore(g-9104): package-global record, g_ prefix is intended (not a local var)
  g_exec_env   t_exec_env;
  g_exec_depth pls_integer := 0;

  -- Guards against runaway / circular agent nesting (an agent that ultimately
  -- delegates back to itself). Bounds the recursion of nested execute_agent
  -- calls before the PL/SQL call stack overflows or costs run away.
  c_max_exec_depth constant pls_integer := 25;

  -- Execution hook: a package implementing before_execution/after_execution
  -- (see the spec's "Execution Hooks" section) that execute_agent dispatches to
  -- at the top level. Resolved by convention to a VALID package named UC_AI_HOOK
  -- unless an explicit override is registered via set_execution_hook.
  c_hook_convention constant varchar2(128 char) := 'UC_AI_HOOK';
  -- @dblinter ignore(g-7230): allow use of global variables
  g_hook_override   varchar2(128 char);          -- explicit override (null = use convention)
  g_hook_pkg        varchar2(128 char);           -- resolved package name (null = no hook)
  g_hook_resolved   boolean := false;             -- whether convention resolution has run this session
  -- before_tool_call / augment_system_prompt are optional; cache whether the
  -- resolved hook implements them so we never execute-immediate a missing
  -- procedure (which would break every dispatch for a hook that only
  -- implements before/after_execution).
  g_hook_tool_cb          pls_integer;            -- 1 = has before_tool_call, 0 = not, null = unknown
  g_hook_prompt_cb        pls_integer;            -- 1 = has augment_system_prompt, 0 = not, null = unknown


  -- ============================================================================
  -- Private Helper Functions
  -- ============================================================================

  /*
   * Resolves the execution hook package name: an explicit override wins;
   * otherwise the convention (a VALID package named UC_AI_HOOK in this schema),
   * resolved once and cached per session. Returns null when no hook exists.
   */
  function resolve_hook_pkg return varchar2
  as
  begin
    if g_hook_override is not null then
      return g_hook_override;
    end if;

    if not g_hook_resolved then
      begin
        select object_name
          into g_hook_pkg
          from user_objects
         where object_type = 'PACKAGE'
           and object_name = c_hook_convention
           and status = 'VALID';
      exception
        when no_data_found then
          g_hook_pkg := null;
      end;
      g_hook_resolved := true;
    end if;

    return g_hook_pkg;
  end resolve_hook_pkg;


  /*
   * Probes whether the resolved hook package implements an optional procedure
   * (e.g. BEFORE_TOOL_CALL, AUGMENT_SYSTEM_PROMPT). Splits a schema-qualified
   * override (SCHEMA.PKG) so the lookup finds cross-schema hooks. Callers cache
   * the result per session.
   */
  function hook_implements(
    p_pkg       in varchar2,
    p_procedure in varchar2
  ) return pls_integer
  as
    l_owner varchar2(128 char);
    l_name  varchar2(128 char);
    l_cnt   pls_integer;
  begin
    if instr(p_pkg, '.') > 0 then
      l_owner := upper(substr(p_pkg, 1, instr(p_pkg, '.') - 1));
      l_name  := upper(substr(p_pkg, instr(p_pkg, '.') + 1));
    else
      l_owner := sys_context('userenv', 'current_schema');
      l_name  := upper(p_pkg);
    end if;

    select count(*)
      into l_cnt
      from all_procedures
     where owner          = l_owner
       and object_name    = l_name
       and procedure_name = p_procedure;

    return l_cnt;
  end hook_implements;


  /*
   * Fires the pre-execution hook (top-level only). Exceptions PROPAGATE by
   * design: a hook raising here (e.g. a budget hard-cap) vetoes the execution
   * before any row is created or tokens are spent.
   */
  procedure fire_before_hook(
    p_agent_id    in uc_ai_agent_executions.agent_id%type,
    p_agent_code  in uc_ai_agents.code%type,
    p_created_by  in uc_ai_agent_executions.created_by%type,
    p_apex_app_id in uc_ai_agent_executions.apex_app_id%type,
    p_session_id  in uc_ai_agent_executions.session_id%type
  )
  as
    l_pkg  varchar2(128 char);
    l_stmt varchar2(500 char);
  begin
    l_pkg := resolve_hook_pkg();
    if l_pkg is null then
      return;
    end if;

    l_stmt := 'begin ' || l_pkg || '.before_execution(:1, :2, :3, :4, :5); end;';
    execute immediate l_stmt
      using in p_agent_id, in p_agent_code, in p_created_by, in p_apex_app_id, in p_session_id;
  end fire_before_hook;


  /*
   * Fires the post-execution hook (top-level only). Best-effort: any error is
   * logged and swallowed so cost/audit recording can never fail a finished run.
   */
  procedure fire_after_hook(
    p_exec_id       in uc_ai_agent_executions.id%type,
    p_status        in varchar2,
    p_input_tokens  in number,
    p_output_tokens in number
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'fire_after_hook';
    l_pkg   varchar2(128 char);
    l_stmt  varchar2(500 char);
  begin
    l_pkg := resolve_hook_pkg();
    if l_pkg is null then
      return;
    end if;

    l_stmt := 'begin ' || l_pkg || '.after_execution(:1, :2, :3, :4); end;';
    execute immediate l_stmt
      using in p_exec_id, in p_status, in p_input_tokens, in p_output_tokens;
  exception
    when others then
      uc_ai_logger.log_error(
        p_text  => 'after_execution hook failed for execution ' || p_exec_id
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end fire_after_hook;


  /*
   * Registers/overrides/clears the execution hook package. See the spec.
   */
  procedure set_execution_hook(p_package_name in varchar2 default null)
  as
    l_name varchar2(261 char);
    l_dot  pls_integer;
  begin
    if p_package_name is null then
      g_hook_override := null;
    else
      -- validates SCHEMA.PACKAGE syntax (raises ORA-44003 on bad input); no existence check
      l_name := sys.dbms_assert.qualified_sql_name(p_package_name);
      -- Drop a schema prefix that names the owner of this package: the dispatch
      -- resolves a bare name in this schema anyway. In a schema that has the name
      -- of one of its packages (UC_AI), "UC_AI.X" resolves to the package UC_AI
      -- and every dispatch fails with PLS-00302.
      l_dot := instr(l_name, '.');
      if l_dot > 0
         and upper(trim(both '"' from substr(l_name, 1, l_dot - 1))) = $$plsql_unit_owner
      then
        l_name := substr(l_name, l_dot + 1);
      end if;
      g_hook_override := l_name;
    end if;
    -- force convention re-resolution on next dispatch
    g_hook_resolved  := false;
    g_hook_pkg       := null;
    g_hook_tool_cb   := null;
    g_hook_prompt_cb := null;
  end set_execution_hook;


  function get_execution_hook return varchar2
  as
  begin
    return resolve_hook_pkg();
  end get_execution_hook;


  /*
   * Fires the optional per-tool-call hook. See the spec. Exceptions propagate
   * (a raise vetoes the tool call). The before_tool_call procedure is optional:
   * its presence on the resolved hook package is probed once and cached, so a
   * hook that only implements before/after_execution is simply never called here.
   */
  procedure fire_before_tool_hook(
    p_tool_code   in varchar2
  , p_agent_id    in number   default null
  , p_agent_code  in varchar2 default null
  , p_created_by  in varchar2 default null
  , p_session_id  in varchar2 default null
  , p_apex_app_id in number   default null
  )
  as
    l_pkg   varchar2(128 char);
    l_stmt  varchar2(500 char);
  begin
    l_pkg := resolve_hook_pkg();
    if l_pkg is null then
      return;
    end if;

    -- Probe once whether the resolved hook implements before_tool_call
    if g_hook_tool_cb is null then
      g_hook_tool_cb := hook_implements(l_pkg, 'BEFORE_TOOL_CALL');
    end if;

    if g_hook_tool_cb = 0 then
      return;
    end if;

    l_stmt := 'begin ' || l_pkg || '.before_tool_call(:1, :2, :3, :4, :5, :6); end;';
    execute immediate l_stmt
      using in p_agent_id, in p_agent_code, in p_tool_code, in p_created_by, in p_session_id, in p_apex_app_id;
  end fire_before_tool_hook;


  /*
   * Fires the optional system-prompt augmentation hook. See the spec. Dispatch
   * is BEST-EFFORT: any hook error is logged and swallowed and the prompt is
   * left unchanged — a broken prompt augmenter must never fail a run. The
   * augment_system_prompt procedure is optional; its presence on the resolved
   * hook package is probed once and cached (like before_tool_call).
   */
  procedure fire_augment_prompt_hook(
    pio_system_prompt in out nocopy clob
  )
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'fire_augment_prompt_hook';
    l_pkg    varchar2(128 char);
    l_stmt   varchar2(500 char);
    l_prompt clob;
  begin
    l_pkg := resolve_hook_pkg();
    if l_pkg is null then
      return;
    end if;

    -- Probe once whether the resolved hook implements augment_system_prompt
    if g_hook_prompt_cb is null then
      g_hook_prompt_cb := hook_implements(l_pkg, 'AUGMENT_SYSTEM_PROMPT');
    end if;

    if g_hook_prompt_cb = 0 then
      return;
    end if;

    -- work on a copy so a hook raising mid-mutation cannot leave the caller's
    -- prompt half-modified
    l_prompt := pio_system_prompt;
    l_stmt := 'begin ' || l_pkg || '.augment_system_prompt(:1); end;';
    execute immediate l_stmt using in out l_prompt;
    pio_system_prompt := l_prompt;
  exception
    when others then
      uc_ai_logger.log_error(
        p_text  => 'augment_system_prompt hook failed - prompt left unchanged'
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end fire_augment_prompt_hook;

  /*
   * Extracts all agent_code references from a JSON object recursively
   */
  procedure extract_agent_codes(
    p_json       in json_element_t,
    pio_codes    in out nocopy t_agent_code_list
  )
  as
    l_scope    uc_ai_logger.scope := gc_scope_prefix || 'extract_agent_codes';
    l_obj      json_object_t;
    l_arr      json_array_t;
    l_keys     json_key_list;
    l_key      varchar2(4000 char);
    l_elem     json_element_t;
    l_code     uc_ai_agents.code%type;
  begin
    if p_json is null then
      return;
    end if;

    if p_json.is_object then
      l_obj := treat(p_json as json_object_t);
      l_keys := l_obj.get_keys;
      
      <<key_loop>>
      for i in 1 .. l_keys.count loop
        l_key := l_keys(i);
        
        -- Check for agent_code keys
        if l_key in ('agent_code', 'orchestrator_profile_code', 'moderator_agent_code', 
                     'initial_agent_code', 'summarizer_agent_code') then
          if l_obj.get(l_key).is_string then
            l_code := l_obj.get_string(l_key);
            pio_codes.extend;
            pio_codes(pio_codes.count) := l_code;
          end if;
        else
          -- Recurse into nested objects/arrays
          l_elem := l_obj.get(l_key);
          if l_elem is not null then
            extract_agent_codes(l_elem, pio_codes);
          end if;
        end if;
      end loop key_loop;
      
    elsif p_json.is_array then
      l_arr := treat(p_json as json_array_t);
      
      <<array_loop>>
      for i in 0 .. l_arr.get_size - 1 loop
        l_elem := l_arr.get(i);
        if l_elem is not null then
          extract_agent_codes(l_elem, pio_codes);
        end if;
      end loop array_loop;
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error extracting agent codes', l_scope);
      raise;
  end extract_agent_codes;


  /*
   * Checks if an agent with the given code exists
   */
  function agent_exists(
    p_agent_code in uc_ai_agents.code%type
  ) return boolean
  as
    l_count number;
  begin
    -- First check if it's a prompt profile (for orchestrator_profile_code)
    select count(*)
    into l_count
    from uc_ai_prompt_profiles
    where code = p_agent_code
      and status = 'active';
    
    if l_count > 0 then
      return true;
    end if;
    
    -- Then check agents
    select count(*)
    into l_count
    from uc_ai_agents
    where code = p_agent_code
      and status = c_status_active;
    
    return l_count > 0;
  end agent_exists;


  /*
   * Raises an error if an orchestration config names a decision agent as a
   * participant or target. A decision agent answers typed questions and cannot
   * chat, so it cannot take part in a handoff or a conversation.
   * Reads the keys the engines read (handoff_agents, agents) and the key the
   * conversation validator names (participant_agents), plus initial_agent_code.
   * A config that is not valid JSON names nothing: the other validators report it.
   */
  procedure check_no_decision_agents(
    p_orchestration_config in clob,
    p_what                 in varchar2,
    p_scope                in varchar2
  )
  as
    l_found varchar2(4000 char);
  begin
    select listagg(distinct n.code, ', ') within group (order by n.code)
      into l_found
      from (
             select j.code
               from json_table(p_orchestration_config, '$.handoff_agents[*]'
                      columns (code varchar2(255 char) path '$.agent_code')) j
             union all
             select j.code
               from json_table(p_orchestration_config, '$.agents[*]'
                      columns (code varchar2(255 char) path '$.agent_code')) j
             union all
             select j.code
               from json_table(p_orchestration_config, '$.participant_agents[*]'
                      columns (code varchar2(255 char) path '$.agent_code')) j
             union all
             select j.code
               from json_table(p_orchestration_config, '$'
                      columns (code varchar2(255 char) path '$.initial_agent_code')) j
           ) n
     where exists (
             select 1
               from uc_ai_agents a
              where a.code = n.code
                and a.agent_type = c_type_decision
           );

    if l_found is not null then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => p_scope
      , p0           => p_what
      , p1           => 'a decision agent cannot chat; invalid: ' || l_found
      );
    end if;
  end check_no_decision_agents;


  /*
   * Snapshots the caller's environment/session context.
   * Must run BEFORE uc_ai_agent_exec_api.create_apex_session_if_needed —
   * the synthetic APEX session persists for the DB session and would
   * mask the real caller.
   */
  function snapshot_exec_env return t_exec_env
  as
    l_env t_exec_env;
    l_ctx json_object_t := json_object_t();

    procedure put_if_set(p_key in varchar2, p_val in varchar2)
    as
    begin
      if p_val is not null then
        l_ctx.put(p_key, p_val);
      end if;
    end put_if_set;

    procedure put_if_set(p_key in varchar2, p_val in number)
    as
    begin
      if p_val is not null then
        l_ctx.put(p_key, p_val);
      end if;
    end put_if_set;
  begin
    l_env.db_user           := sys_context('userenv', 'session_user');
    l_env.os_user           := sys_context('userenv', 'os_user');
    l_env.host              := sys_context('userenv', 'host');
    l_env.ip_address        := sys_context('userenv', 'ip_address');
    l_env.module            := sys_context('userenv', 'module');
    l_env.action            := sys_context('userenv', 'action');
    l_env.client_identifier := sys_context('userenv', 'client_identifier');
    l_env.sid               := to_number(sys_context('userenv', 'sid'));

    l_env.apex_user := sys_context('APEX$SESSION', 'APP_USER');
    -- Default caller class: a database session (job, trigger, SQL client) has no
    -- browser identity at all, and neither does uc_ai's own synthetic session.
    l_env.audience := c_audience_db;

    if l_env.apex_user = uc_ai_agent_exec_api.c_synthetic_apex_user then
      -- uc_ai's own synthetic session — not real caller context
      l_env.apex_user := null;
    elsif l_env.apex_user is not null then
      l_env.apex_session_id := to_number(sys_context('APEX$SESSION', 'APP_SESSION'));
      l_env.apex_app_id     := apex_application.g_flow_id;
      l_env.apex_page_id    := apex_application.g_flow_step_id;

      -- A real APEX session exists; let APEX itself say whether it is
      -- authenticated. is_authenticated is the POSITIVE test on purpose: it is
      -- false both outside a session and for an anonymous one, so anything we
      -- cannot prove authenticated is recorded as public. Asking APEX also keeps
      -- this correct for an app whose public user was renamed away from the
      -- default 'nobody', which a username comparison could not do.
      begin
        l_env.audience := case
                            when apex_authentication.is_authenticated then c_audience_auth
                            else c_audience_public
                          end;
      exception
        -- @dblinter ignore(g-5040): any APEX failure here must be swallowed; a run must never fail over caller classification
        when others then
          -- A real session was proven to exist, so record the more restrictive
          -- class rather than guessing.
          l_env.audience := c_audience_public;
      end;
    end if;

    l_env.created_by := coalesce(l_env.apex_user, l_env.db_user);

    put_if_set('session_user', l_env.db_user);
    put_if_set('current_schema', sys_context('userenv', 'current_schema'));
    put_if_set('os_user', l_env.os_user);
    put_if_set('client_identifier', l_env.client_identifier);
    put_if_set('client_info', sys_context('userenv', 'client_info'));
    put_if_set('ip_address', l_env.ip_address);
    put_if_set('host', l_env.host);
    put_if_set('terminal', sys_context('userenv', 'terminal'));
    put_if_set('module', l_env.module);
    put_if_set('action', l_env.action);
    put_if_set('sid', l_env.sid);
    put_if_set('apex_user', l_env.apex_user);
    put_if_set('audience', l_env.audience);
    put_if_set('apex_session_id', l_env.apex_session_id);
    put_if_set('apex_app_id', l_env.apex_app_id);
    put_if_set('apex_page_id', l_env.apex_page_id);

    l_env.env_context := l_ctx.to_clob;

    return l_env;
  end snapshot_exec_env;


  /*
   * Works out the run context in force for this execution.
   *
   * A run inherits the context it is nested in, or - for a top-level turn that
   * continues a conversation - the one the session was bound to. p_run_context may
   * ADD keys but may not change one that is already bound: a session that answers
   * about document 7 has persisted messages, and possibly memory files, under that
   * binding, so silently re-targeting it would expose them to another document.
   * Re-passing the same value every turn is idempotent and expected of a front end.
   *
   * "Already bound" means the key holds a value. A key the base does not have, or
   * holds as JSON null, is not bound yet and the caller's value is taken. A JSON
   * null from the caller carries no value either, so it never replaces a binding
   * and never counts as a conflict - the same reading of JSON null that
   * uc_ai.run_context_value uses everywhere else.
   *
   * Returns the effective bag serialized as a JSON object, or null when neither
   * side supplied anything.
   */
  function resolve_run_context(
    p_run_context in json_object_t,
    p_inherited   in clob,
    p_session_id  in varchar2,
    p_top_level   in boolean
  ) return clob
  as
    l_scope    uc_ai_logger.scope := gc_scope_prefix || 'resolve_run_context';
    l_base     clob := p_inherited;
    l_incoming clob;
    l_obj      json_object_t;
    l_keys     json_key_list;
    l_key      varchar2(4000 char);
    l_existing varchar2(4000 char);
    l_new      varchar2(4000 char);
  begin
    -- A top-level turn is not nested inside anything, so its starting point is
    -- whatever the session was bound to on its first turn.
    if p_top_level and p_session_id is not null then
      begin
        select run_context
          into l_base
          from uc_ai_agent_sessions
         where session_id = p_session_id;
      exception
        when no_data_found then
          l_base := null;
      end;
    end if;

    if p_run_context is null then
      return l_base;
    end if;

    if l_base is null then
      return p_run_context.to_clob;
    end if;

    l_obj  := json_object_t.parse(l_base);
    -- Serialized once, not once per key: the loop below reads it for every key
    -- the caller supplied.
    l_incoming := p_run_context.to_clob;
    l_keys     := p_run_context.get_keys;

    <<merge_keys>>
    for i in 1 .. l_keys.count loop
      l_key      := l_keys(i);
      l_new      := uc_ai.run_context_value(l_incoming, l_key);
      l_existing := uc_ai.run_context_value(l_base, l_key);

      if l_existing is null then
        -- Not bound yet: take the caller's element as it stands.
        l_obj.put(l_key, p_run_context.get(l_key));
      elsif l_new is not null and l_new != l_existing then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_run_context_conflict
        , p_scope      => l_scope
        , p0           => l_key
        , p1           => l_existing
        , p2           => l_new
        );
      end if;
    end loop merge_keys;

    return l_obj.to_clob;
  end resolve_run_context;


  /*
   * Creates an execution record and returns its ID.
   * Commits in an autonomous transaction (Logger-style telemetry): execution
   * rows are immediately visible to other sessions and survive a rollback of
   * the calling transaction.
   */
  function create_execution(
    p_agent_id         in uc_ai_agents.id%type,
    p_session_id       in varchar2,
    p_parent_exec_id   in uc_ai_agent_executions.id%type,
    p_input_parameters in json_object_t,
    p_run_context      in clob default null
  ) return uc_ai_agent_executions.id%type
  as
    -- @dblinter ignore(g-3330): intentional Logger-style telemetry; execution rows must survive a rollback of the calling transaction
    pragma autonomous_transaction;
    l_scope   uc_ai_logger.scope := gc_scope_prefix || 'create_execution';
    l_exec_id uc_ai_agent_executions.id%type;
    l_params clob;
    l_turn_index uc_ai_agent_executions.turn_index%type;
    e_fk_violation exception;
    pragma exception_init(e_fk_violation, -2291);
    -- Self-deadlock: the autonomous insert blocks on the agent_id FK because the
    -- referenced agent row is still uncommitted in the calling transaction, which
    -- is in turn suspended waiting for this autonomous transaction to return.
    e_deadlock exception;
    pragma exception_init(e_deadlock, -60);
  begin
    if p_input_parameters is not null then
      l_params := p_input_parameters.to_clob;
    end if;

    -- Top-level turn: make sure the conversation header exists and assign the
    -- next turn number. Nested sub-agent runs (p_parent_exec_id set) inherit the
    -- session their parent already created and leave turn_index null, so their
    -- own tokens still roll into the session total without being counted as turns.
    if p_parent_exec_id is null then
      merge into uc_ai_agent_sessions s
      using (select p_session_id as session_id from sys.dual) src
      on (s.session_id = src.session_id)
      when matched then
        -- The caller may have added a key this turn (resolve_run_context already
        -- rejected any change to a key the session was bound to on turn 1).
        update set s.run_context = p_run_context
        where p_run_context is not null
      when not matched then insert (
        session_id, root_agent_id, status, started_at, last_activity_at,
        created_by, db_user, apex_user, audience, apex_session_id, apex_app_id, apex_page_id,
        os_user, host, ip_address, module, action, client_identifier, sid, env_context,
        run_context
      ) values (
        p_session_id, p_agent_id, c_exec_running, systimestamp, systimestamp,
        g_exec_env.created_by, g_exec_env.db_user, g_exec_env.apex_user, g_exec_env.audience,
        g_exec_env.apex_session_id, g_exec_env.apex_app_id, g_exec_env.apex_page_id,
        g_exec_env.os_user, g_exec_env.host, g_exec_env.ip_address,
        g_exec_env.module, g_exec_env.action, g_exec_env.client_identifier,
        g_exec_env.sid, g_exec_env.env_context,
        p_run_context
      );

      select coalesce(max(turn_index), 0) + 1
        into l_turn_index
        from uc_ai_agent_executions
       where session_id = p_session_id;
    end if;

    insert into uc_ai_agent_executions (
      agent_id,
      parent_execution_id,
      session_id,
      turn_index,
      input_parameters,
      status,
      created_by,
      db_user,
      apex_user,
      audience,
      apex_session_id,
      apex_app_id,
      apex_page_id,
      os_user,
      host,
      ip_address,
      module,
      action,
      client_identifier,
      sid,
      env_context,
      run_context
    ) values (
      p_agent_id,
      p_parent_exec_id,
      p_session_id,
      l_turn_index,
      l_params,
      c_exec_running,
      g_exec_env.created_by,
      g_exec_env.db_user,
      g_exec_env.apex_user,
      g_exec_env.audience,
      g_exec_env.apex_session_id,
      g_exec_env.apex_app_id,
      g_exec_env.apex_page_id,
      g_exec_env.os_user,
      g_exec_env.host,
      g_exec_env.ip_address,
      g_exec_env.module,
      g_exec_env.action,
      g_exec_env.client_identifier,
      g_exec_env.sid,
      g_exec_env.env_context,
      p_run_context
    )
    returning id into l_exec_id;

    commit;
    return l_exec_id;
  exception
    when e_fk_violation then
      rollback;
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'execution'
      , p1           => 'agent (id ' || p_agent_id || ') must be committed before execution because execution telemetry uses autonomous transactions'
      );
    when e_deadlock then
      rollback;
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'execution'
      , p1           => 'agent (id ' || p_agent_id || ') and any parent records must be committed before execution: execution telemetry runs in an autonomous transaction that cannot see rows still uncommitted in the calling transaction (raised ORA-00060 self-deadlock)'
      );
    when others then
      rollback;
      raise;
  end create_execution;


  /*
   * Updates execution with completion status and results.
   * Commits in an autonomous transaction; failed/timeout rows keep their last
   * state checkpoint for diagnosis, successful ones clear it (the final state
   * lives in output_result).
   */
  procedure complete_execution(
    p_exec_id           in uc_ai_agent_executions.id%type,
    p_status            in varchar2,
    p_output_result     in json_object_t default null,
    p_error_message     in varchar2 default null,
    p_iteration_count   in number default 0,
    p_tool_calls_count  in number default 0,
    p_input_tokens      in number default 0,
    p_output_tokens     in number default 0
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; failed/timeout state checkpoints must persist even when the run rolls back
    pragma autonomous_transaction;
    l_output_result clob;
  begin
    l_output_result := case when p_output_result is not null then p_output_result.to_clob else null end;

    update uc_ai_agent_executions
    set status              = p_status,
        output_result       = l_output_result,
        error_message       = p_error_message,
        completed_at        = systimestamp,
        iteration_count     = p_iteration_count,
        tool_calls_count    = p_tool_calls_count,
        total_input_tokens  = p_input_tokens,
        total_output_tokens = p_output_tokens,
        current_state       = case when p_status = c_exec_completed then null else current_state end
    where id = p_exec_id;

    commit;
  exception
    when others then
      rollback;
      raise;
  end complete_execution;


  /*
   * Recomputes and stores the conversation header aggregates for a session.
   * Runs top-level only, once per turn, after complete_execution and message
   * persistence have committed. Token totals SUM the OWN tokens of every
   * execution in the session (each row holds only the tokens of the LLM calls
   * it made itself, so nested sub-agent runs add in without double counting).
   * Best-effort: never raises (audit/reporting must not fail a finished run).
   */
  procedure maintain_session(
    p_session_id in varchar2,
    p_status     in varchar2
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; session telemetry must survive a rollback of the calling transaction, like create_execution/complete_execution
    pragma autonomous_transaction;
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'maintain_session';
  begin
    if p_session_id is null then
      return;
    end if;

    -- A session that still has a run in flight stays "running", whatever this
    -- caller finished. A nested run given a session of its own can be a run
    -- inside a conversation another run is still working on; it must not
    -- report that conversation as completed under it.
    update uc_ai_agent_sessions s
       set s.status              = case
                                     when exists (select 1
                                                    from uc_ai_agent_executions e
                                                   where e.session_id = p_session_id
                                                     and e.status = c_exec_running)
                                     then c_exec_running
                                     else p_status
                                   end,
           s.last_activity_at    = systimestamp,
           s.turn_count          = (select count(*)
                                      from uc_ai_agent_executions e
                                     where e.session_id = p_session_id
                                       and e.turn_index is not null),
           s.total_input_tokens  = (select nvl(sum(e.total_input_tokens), 0)
                                      from uc_ai_agent_executions e
                                     where e.session_id = p_session_id),
           s.total_output_tokens = (select nvl(sum(e.total_output_tokens), 0)
                                      from uc_ai_agent_executions e
                                     where e.session_id = p_session_id),
           s.message_count       = (select count(*)
                                      from uc_ai_agent_messages m
                                     where m.session_id = p_session_id)
     where s.session_id = p_session_id;

    commit;
  exception
    when others then
      rollback;
      uc_ai_logger.log_error(
        p_text  => 'Failed to maintain session ' || p_session_id
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end maintain_session;


  /*
   * Persists the current turn's NEW messages into uc_ai_agent_messages, in
   * conversation order. The framework returns the full accumulated messages
   * array on follow-ups, so we only persist from the last 'user' message
   * onward (this turn's delta); earlier turns were persisted when they ran.
   *
   * Because trimming (apply_history_management) only governs what is sent to
   * the LLM, the delta persisted here is the complete, untrimmed record.
   * Best-effort: never raises.
   */
  procedure persist_turn_messages(
    p_exec_id    in uc_ai_agent_executions.id%type,
    p_session_id in varchar2,
    p_result     in json_object_t
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; message log must survive a rollback of the calling transaction
    pragma autonomous_transaction;
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'persist_turn_messages';
    l_messages     json_array_t;
    l_msg          json_object_t;
    l_content      json_element_t;
    l_content_arr  json_array_t;
    l_item         json_object_t;
    l_role         varchar2(50 char);
    l_type         varchar2(50 char);
    l_start_idx    pls_integer := 0;
    l_seq          number;
    l_msg_agent    uc_ai_agents.code%type;
    -- Attribution fallback: the executing turn's own agent. Wrapper patterns
    -- (conversation, handoff) override this per message via an 'agentCode'
    -- field so each row attributes to the sub-agent that produced it.
    l_exec_agent   uc_ai_agents.code%type;

    -- @dblinter ignore(G-7130): ins() deliberately closes over l_seq. One shared,
    -- monotonically increasing sequence across every call is the point - passing it
    -- in and out of each of the ~10 call sites would only move the same state around.
    procedure ins(
      p_role        in varchar2,
      p_content     in clob     default null,
      p_agent_code  in varchar2 default null,
      p_tool_name   in varchar2 default null,
      p_tool_input  in clob     default null,
      p_tool_output in clob     default null,
      p_tool_status in varchar2 default null,
      p_tool_call_id in varchar2 default null
    )
    as
    begin
      l_seq := l_seq + 1;
      insert into uc_ai_agent_messages (
        session_id, execution_id, seq, role, content, agent_code,
        tool_name, tool_input, tool_output, tool_status, tool_call_id
      ) values (
        p_session_id, p_exec_id, l_seq, p_role, p_content, p_agent_code,
        p_tool_name, p_tool_input, p_tool_output, p_tool_status, p_tool_call_id
      );
    end ins;
  begin
    if p_session_id is null or p_result is null then
      return;
    end if;

    -- Continue the session's global ordering
    select nvl(max(seq), 0)
      into l_seq
      from uc_ai_agent_messages
     where session_id = p_session_id;

    -- Attribution fallback for messages that carry no explicit 'agentCode'
    -- (direct patterns: profile/orchestrator run under their own agent).
    begin
      select a.code
        into l_exec_agent
        from uc_ai_agent_executions e
        join uc_ai_agents a on a.id = e.agent_id
       where e.id = p_exec_id;
    exception
      when no_data_found then
        l_exec_agent := null;
    end;

    -- No structured message array (e.g. some workflow agents): store the
    -- final_message as a single assistant row so the turn is not lost.
    if not p_result.has('messages') then
      if p_result.has('final_message') then
        -- get_clob returns null for the JSON object of a decision agent
        ins(p_role => 'assistant',
            p_content => case
                           when p_result.get('final_message').is_object
                             then p_result.get('final_message').to_clob
                           else p_result.get_clob('final_message')
                         end,
            p_agent_code => l_exec_agent);
        commit;
      end if;
      return;
    end if;

    l_messages := p_result.get_array('messages');

    -- Find this turn's start: the index of the LAST 'user' message.
    <<find_turn_start>>
    for i in 0 .. l_messages.get_size - 1 loop
      l_msg := treat(l_messages.get(i) as json_object_t);
      if l_msg.has('role') and l_msg.get_string('role') = 'user' then
        l_start_idx := i;
      end if;
    end loop find_turn_start;

    <<turn_messages>>
    for i in l_start_idx .. l_messages.get_size - 1 loop
      l_msg  := treat(l_messages.get(i) as json_object_t);
      l_role := l_msg.get_string('role');

      if not l_msg.has('content') then
        continue;
      end if;

      -- Attribution: caller input (user/system) has no producing agent; every
      -- other role attributes to the message's own 'agentCode' when a wrapper
      -- stamped one, else the executing turn's agent.
      if l_role in ('user', 'system') then
        l_msg_agent := null;
      else
        l_msg_agent := coalesce(l_msg.get_string('agentCode'), l_exec_agent);
      end if;

      l_content := l_msg.get('content');

      -- Content may be a plain string or an array of typed content items.
      if not l_content.is_array then
        ins(p_role => l_role, p_content => l_msg.get_clob('content'),
            p_agent_code => l_msg_agent);
        continue;
      end if;

      l_content_arr := treat(l_content as json_array_t);
      <<content_items>>
      for j in 0 .. l_content_arr.get_size - 1 loop
        l_item := treat(l_content_arr.get(j) as json_object_t);
        l_type := l_item.get_string('type');

        case l_type
          when 'text' then
            ins(p_role => l_role, p_content => l_item.get_clob('text'),
                p_agent_code => l_msg_agent);
          when 'reasoning' then
            ins(p_role => 'reasoning', p_content => l_item.get_clob('text'),
                p_agent_code => l_msg_agent);
          when 'tool_call' then
            ins(
              p_role       => 'tool_call',
              p_agent_code => l_msg_agent,
              p_tool_name  => l_item.get_string('toolName'),
              p_tool_input => l_item.get_clob('args'),
              p_tool_call_id => l_item.get_string('toolCallId')
            );
          when 'tool_result' then
            ins(
              p_role        => 'tool_result',
              p_agent_code  => l_msg_agent,
              p_tool_name   => l_item.get_string('toolName'),
              p_tool_output => l_item.get_clob('result'),
              p_tool_status => 'success',
              p_tool_call_id => l_item.get_string('toolCallId')
            );
          else
            null; -- ignore unknown content types
        end case;
      end loop content_items;
    end loop turn_messages;

    commit;
  exception
    when others then
      rollback;
      uc_ai_logger.log_error(
        p_text  => 'Failed to persist messages for execution ' || p_exec_id
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
  end persist_turn_messages;


  /*
   * Persists a mid-run state checkpoint for a running execution.
   * Commits in an autonomous transaction so running workflows can be monitored
   * from other sessions and crashed runs keep their last known state in
   * uc_ai_agent_executions.current_state. Best-effort: never raises.
   */
  procedure checkpoint_execution(
    p_exec_id       in uc_ai_agent_executions.id%type,
    p_current_state in json_object_t,
    p_last_step     in varchar2 default null
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; lets other sessions monitor running workflows and preserves last-known state of crashed runs
    pragma autonomous_transaction;
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'checkpoint_execution';
    l_state json_object_t;
    l_state_clob clob;
  begin
    if p_exec_id is null or p_current_state is null then
      return;
    end if;

    l_state := treat(p_current_state.clone as json_object_t);
    if p_last_step is not null then
      l_state.put('_last_completed_step', p_last_step);
    end if;
    l_state.put('_checkpoint_at', to_char(systimestamp, 'YYYY-MM-DD"T"HH24:MI:SS.FF3'));
    l_state_clob := l_state.to_clob;

    update uc_ai_agent_executions
    set current_state = l_state_clob
    where id = p_exec_id;

    commit;
  exception
    when others then
      -- best-effort telemetry: a checkpoint failure must never abort the run
      rollback;
      uc_ai_logger.log_error('Error writing execution checkpoint for execution ' || p_exec_id, l_scope, sqlerrm || chr(10) || sys.dbms_utility.format_error_backtrace);
  end checkpoint_execution;


  -- ============================================================================
  -- Public API Implementation
  -- ============================================================================

  /*
   * Generates a new session ID
   */
  function generate_session_id return varchar2
  as
  begin
    return sys_guid();
  end generate_session_id;


  /*
   * Sets the conversation title on a session header
   */
  procedure set_session_title(
    p_session_id in varchar2,
    p_title      in varchar2,
    p_created_by in varchar2 default null
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; the title is session telemetry like create_execution/maintain_session and must survive a rollback of the calling transaction
    pragma autonomous_transaction;
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'set_session_title';
    -- Self-deadlock: the caller holds an uncommitted lock on the header row and
    -- is suspended waiting for this autonomous transaction, which now waits for
    -- that lock. Same trap as create_execution's, so give the same answer.
    e_deadlock exception;
    pragma exception_init(e_deadlock, -60);
  begin
    if p_session_id is null then
      return;
    end if;

    update uc_ai_agent_sessions s
       set s.title = trim(substr(p_title, 1, 200))
     where s.session_id = p_session_id
       and (p_created_by is null or s.created_by = p_created_by);

    -- No row is a normal outcome, not an error: a session only gets a header
    -- once its first top-level execution starts, and p_created_by may not match.
    -- Logged all the same, or a front end whose write vanished has nothing to go on.
    if sql%rowcount = 0 then
      uc_ai_logger.log_warn(
        p_text  => 'No session header updated for title on session ' || p_session_id
      , p_scope => l_scope
      , p_extra => 'Session has no header row yet, or p_created_by (' || p_created_by
                   || ') does not match the user that opened it'
      );
    end if;

    commit;
  exception
    when e_deadlock then
      rollback;
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'session title'
      , p1           => 'the calling transaction must not hold an uncommitted change to session ' || p_session_id
                        || ': set_session_title runs in an autonomous transaction and cannot wait for a lock '
                        || 'held by its own caller (raised ORA-00060 self-deadlock). Commit first, then set the title'
      );
    when others then
      rollback;
      uc_ai_logger.log_error(
        p_text  => 'Failed to set title on session ' || p_session_id
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      raise;
  end set_session_title;


  /*
   * Records the end user's verdict on a conversation
   */
  procedure set_session_feedback(
    p_session_id in varchar2,
    p_rating     in varchar2,
    p_comment    in varchar2 default null,
    p_created_by in varchar2 default null
  )
  as
    -- @dblinter ignore(g-3330): intentional autonomous transaction; the verdict is session telemetry like create_execution/maintain_session and must survive a rollback of the calling transaction
    pragma autonomous_transaction;
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'set_session_feedback';
    l_rating uc_ai_agent_sessions.feedback_rating%type;
    -- Self-deadlock: see set_session_title.
    e_deadlock exception;
    pragma exception_init(e_deadlock, -60);
  begin
    if p_session_id is null then
      return;
    end if;

    -- An unrecognized rating is normalized away rather than raising: a front end
    -- sending a value this version predates must not hit the check constraint.
    -- substr keeps that promise for an over-long value too -- l_rating is only as
    -- wide as the column, so assigning one raw would raise ORA-06502 instead.
    l_rating := lower(trim(substr(p_rating, 1, 10)));

    if l_rating not in ('up', 'down') then
      l_rating := null;
    end if;

    -- No rating means the feedback is withdrawn, so the comment and timestamp go
    -- with it — a stale comment attached to no verdict would misreport.
    update uc_ai_agent_sessions s
       set s.feedback_rating  = l_rating
         , s.feedback_comment = case
                                  when l_rating is null then null
                                  else trim(substr(p_comment, 1, 2000))
                                end
         , s.feedback_at      = case
                                  when l_rating is null then null
                                  else systimestamp
                                end
     where s.session_id = p_session_id
       and (p_created_by is null or s.created_by = p_created_by);

    -- No row is a normal outcome, not an error: a session only gets a header
    -- once its first top-level execution starts, and p_created_by may not match.
    -- Logged all the same, or a front end whose write vanished has nothing to go on.
    if sql%rowcount = 0 then
      uc_ai_logger.log_warn(
        p_text  => 'No session header updated for feedback on session ' || p_session_id
      , p_scope => l_scope
      , p_extra => 'Session has no header row yet, or p_created_by (' || p_created_by
                   || ') does not match the user that opened it'
      );
    end if;

    commit;
  exception
    when e_deadlock then
      rollback;
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'session feedback'
      , p1           => 'the calling transaction must not hold an uncommitted change to session ' || p_session_id
                        || ': set_session_feedback runs in an autonomous transaction and cannot wait for a lock '
                        || 'held by its own caller (raised ORA-00060 self-deadlock). Commit first, then set the feedback'
      );
    when others then
      rollback;
      uc_ai_logger.log_error(
        p_text  => 'Failed to set feedback on session ' || p_session_id
      , p_scope => l_scope
      , p_extra => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
      );
      raise;
  end set_session_feedback;


  /*
   * Creates a new agent
   */
  function create_agent(
    p_code                   in uc_ai_agents.code%type,
    p_description            in uc_ai_agents.description%type,
    p_agent_type             in uc_ai_agents.agent_type%type,
    p_prompt_profile_code    in uc_ai_agents.prompt_profile_code%type default null,
    p_prompt_profile_version in uc_ai_agents.prompt_profile_version%type default null,
    p_workflow_definition    in uc_ai_agents.workflow_definition%type default null,
    p_orchestration_config   in uc_ai_agents.orchestration_config%type default null,
    p_input_schema           in uc_ai_agents.input_schema%type default null,
    p_output_schema          in uc_ai_agents.output_schema%type default null,
    p_timeout_seconds        in uc_ai_agents.timeout_seconds%type default null,
    p_max_iterations         in uc_ai_agents.max_iterations%type default null,
    p_max_history_messages   in uc_ai_agents.max_history_messages%type default null,
    p_version                in uc_ai_agents.version%type default 1,
    p_status                 in uc_ai_agents.status%type default c_status_draft,
    p_decision_config        in uc_ai_agents.decision_config%type default null
  ) return uc_ai_agents.id%type
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'create_agent';
    l_id    uc_ai_agents.id%type;
  begin
    -- Validate agent type requirements
    case p_agent_type
      when c_type_profile then
        if p_prompt_profile_code is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Profile agent'
          , p1           => 'prompt_profile_code'
          );
        end if;
        
      when c_type_workflow then
        if p_workflow_definition is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Workflow agent'
          , p1           => 'workflow_definition'
          );
        end if;
        declare
          l_validation t_validation_result;
        begin
          l_validation := validate_workflow_definition(p_workflow_definition);
          if not l_validation.is_valid then
            uc_ai_error.raise_error(
              p_error_code => uc_ai_error.c_err_invalid_config
            , p_scope      => l_scope
            , p0           => 'workflow definition'
            , p1           => l_validation.error_reason
            );
          end if;
        end;
        
      when c_type_orchestrator then
        if p_orchestration_config is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Orchestrator agent'
          , p1           => 'orchestration_config'
          );
        end if;
        
      when c_type_handoff then
        if p_orchestration_config is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Handoff agent'
          , p1           => 'orchestration_config'
          );
        end if;
        declare
          l_validation t_validation_result;
        begin
          -- Only wired in for the handoff type: the validator's conversation
          -- branch expects participant_agents while the engine reads agents.
          l_validation := validate_orchestration_config(p_orchestration_config);
          if not l_validation.is_valid then
            uc_ai_error.raise_error(
              p_error_code => uc_ai_error.c_err_invalid_config
            , p_scope      => l_scope
            , p0           => 'orchestration config'
            , p1           => l_validation.error_reason
            );
          end if;
        end;
        -- v1: transfer tools are injected via the profile execution path, so the
        -- initial agent and every handoff target must be an ACTIVE profile agent
        declare
          l_config  json_object_t;
          l_targets json_array_t;
          l_codes   apex_t_varchar2 := apex_t_varchar2();
          l_bad     varchar2(4000 char);
        begin
          l_config  := json_object_t.parse(p_orchestration_config);
          l_targets := l_config.get_array('handoff_agents');
          l_codes.extend;
          l_codes(l_codes.count) := l_config.get_string('initial_agent_code');
          <<collect_targets>>
          for i in 0 .. l_targets.get_size - 1 loop
            l_codes.extend;
            l_codes(l_codes.count) := treat(l_targets.get(i) as json_object_t).get_string('agent_code');
          end loop collect_targets;

          select listagg(t.column_value, ', ')
            into l_bad
            from table(l_codes) t
           where not exists (
                   select 1
                     from uc_ai_agents a
                    where a.code = t.column_value
                      and a.status = c_status_active
                      and a.agent_type = c_type_profile
                 );

          if l_bad is not null then
            uc_ai_error.raise_error(
              p_error_code => uc_ai_error.c_err_invalid_config
            , p_scope      => l_scope
            , p0           => 'handoff agents'
            , p1           => 'initial agent and handoff targets must be existing active profile agents; invalid: ' || l_bad
            );
          end if;
        end;

      when c_type_conversation then
        if p_orchestration_config is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Conversation agent'
          , p1           => 'orchestration_config'
          );
        end if;
        check_no_decision_agents(p_orchestration_config, 'conversation participants', l_scope);

      when c_type_decision then
        if p_decision_config is null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_missing_config
          , p_scope      => l_scope
          , p0           => 'Decision agent'
          , p1           => 'decision_config'
          );
        end if;
        -- a decision agent has no prompt profile, no steps and no delegates
        if p_prompt_profile_code is not null
           or p_prompt_profile_version is not null
           or p_workflow_definition is not null
           or p_orchestration_config is not null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_invalid_config
          , p_scope      => l_scope
          , p0           => 'decision agent'
          , p1           => 'it takes decision_config only, not prompt_profile_code, prompt_profile_version, workflow_definition or orchestration_config'
          );
        end if;
        declare
          l_validation t_validation_result;
        begin
          l_validation := validate_decision_config(p_decision_config);
          if not l_validation.is_valid then
            uc_ai_error.raise_error(
              p_error_code => uc_ai_error.c_err_invalid_config
            , p_scope      => l_scope
            , p0           => 'decision config'
            , p1           => l_validation.error_reason
            );
          end if;
        end;

      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_unknown_agent_type
        , p_scope      => l_scope
        , p0           => p_agent_type
        );
    end case;

    -- decision_config belongs to decision agents only
    if p_decision_config is not null and p_agent_type != c_type_decision then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'decision_config'
      , p1           => 'can only be used with decision agents, not ' || p_agent_type
      );
    end if;
    
    -- Validate agent references in configs
    declare
      l_validation t_validation_result;
    begin
      l_validation := validate_agent_references(p_workflow_definition, p_orchestration_config);
      if not l_validation.is_valid then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'agent references in configuration'
        , p1           => l_validation.error_reason
        );
      end if;
    end;

    insert into uc_ai_agents (
      code,
      version,
      status,
      description,
      agent_type,
      prompt_profile_code,
      prompt_profile_version,
      workflow_definition,
      orchestration_config,
      decision_config,
      input_schema,
      output_schema,
      timeout_seconds,
      max_iterations,
      max_history_messages
    ) values (
      p_code,
      p_version,
      p_status,
      p_description,
      p_agent_type,
      p_prompt_profile_code,
      p_prompt_profile_version,
      p_workflow_definition,
      p_orchestration_config,
      p_decision_config,
      p_input_schema,
      p_output_schema,
      p_timeout_seconds,
      p_max_iterations,
      p_max_history_messages
    )
    returning id into l_id;
    
    return l_id;
  exception
    when others then
      uc_ai_logger.log_error('Error creating agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end create_agent;


  /*
   * Updates an existing agent by ID
   */
  procedure update_agent(
    p_id                     in uc_ai_agents.id%type,
    p_description            in uc_ai_agents.description%type default null,
    p_prompt_profile_code    in uc_ai_agents.prompt_profile_code%type default null,
    p_prompt_profile_version in uc_ai_agents.prompt_profile_version%type default null,
    p_workflow_definition    in uc_ai_agents.workflow_definition%type default null,
    p_orchestration_config   in uc_ai_agents.orchestration_config%type default null,
    p_input_schema           in uc_ai_agents.input_schema%type default null,
    p_output_schema          in uc_ai_agents.output_schema%type default null,
    p_timeout_seconds        in uc_ai_agents.timeout_seconds%type default null,
    p_max_iterations         in uc_ai_agents.max_iterations%type default null,
    p_max_history_messages   in uc_ai_agents.max_history_messages%type default null,
    p_decision_config        in uc_ai_agents.decision_config%type default null
  )
  as
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'update_agent';
    l_agent_type uc_ai_agents.agent_type%type;
  begin
    -- The type is fixed at creation. A missing agent leaves it null and is
    -- reported by the update below.
    select max(agent_type)
      into l_agent_type
      from uc_ai_agents
     where id = p_id;

    if p_decision_config is not null then
      if l_agent_type != c_type_decision then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'decision_config'
        , p1           => 'can only be used with decision agents, not ' || l_agent_type
        );
      end if;

      declare
        l_validation t_validation_result;
      begin
        l_validation := validate_decision_config(p_decision_config);
        if not l_validation.is_valid then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_invalid_config
          , p_scope      => l_scope
          , p0           => 'decision config'
          , p1           => l_validation.error_reason
          );
        end if;
      end;
    end if;

    if l_agent_type = c_type_decision
       and (p_prompt_profile_code is not null
            or p_prompt_profile_version is not null
            or p_workflow_definition is not null
            or p_orchestration_config is not null) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'decision agent'
      , p1           => 'it takes decision_config only, not prompt_profile_code, prompt_profile_version, workflow_definition or orchestration_config'
      );
    end if;

    if l_agent_type = c_type_conversation and p_orchestration_config is not null then
      check_no_decision_agents(p_orchestration_config, 'conversation participants', l_scope);
    end if;

    -- Validate agent references if configs are being updated
    if p_workflow_definition is not null or p_orchestration_config is not null then
      declare
        l_validation t_validation_result;
      begin
        l_validation := validate_agent_references(p_workflow_definition, p_orchestration_config);
        if not l_validation.is_valid then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_invalid_config
          , p_scope      => l_scope
          , p0           => 'agent references in configuration'
          , p1           => l_validation.error_reason
          );
        end if;
      end;
    end if;

    update uc_ai_agents
    set description            = coalesce(p_description, description),
        prompt_profile_code    = coalesce(p_prompt_profile_code, prompt_profile_code),
        prompt_profile_version = coalesce(p_prompt_profile_version, prompt_profile_version),
        workflow_definition    = coalesce(p_workflow_definition, workflow_definition),
        orchestration_config   = coalesce(p_orchestration_config, orchestration_config),
        decision_config        = coalesce(p_decision_config, decision_config),
        input_schema           = coalesce(p_input_schema, input_schema),
        output_schema          = coalesce(p_output_schema, output_schema),
        timeout_seconds        = coalesce(p_timeout_seconds, timeout_seconds),
        max_iterations         = coalesce(p_max_iterations, max_iterations),
        max_history_messages   = coalesce(p_max_history_messages, max_history_messages)
    where id = p_id;

    if sql%rowcount = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_id
      );
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error updating agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end update_agent;


  /*
   * Deletes an agent by ID
   */
  procedure delete_agent(
    p_id in uc_ai_agents.id%type
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'delete_agent';
    l_code  uc_ai_agents.code%type;
  begin
    -- Get the code first
    select code into l_code
    from uc_ai_agents
    where id = p_id;
    
    -- Check if referenced
    check_agent_not_referenced(l_code);
    
    delete from uc_ai_agents
    where id = p_id;

    if sql%rowcount = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_id
      );
    end if;
  exception
    when no_data_found then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_id
      );
    when others then
      uc_ai_logger.log_error('Error deleting agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end delete_agent;


  /*
   * Deletes an agent by code and version
   */
  procedure delete_agent(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'delete_agent';
  begin
    -- Check if referenced
    check_agent_not_referenced(p_code);
    
    delete from uc_ai_agents
    where code = p_code
      and version = p_version;

    if sql%rowcount = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_code || ' v' || p_version
      );
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error deleting agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end delete_agent;


  /*
   * Deletes an agent and everything that belongs only to it.
   */
  procedure purge_agent(
    p_code in uc_ai_agents.code%type
  )
  as
    l_scope     uc_ai_logger.scope := gc_scope_prefix || 'purge_agent';
    l_agents    pls_integer;
    l_messages  pls_integer;
    l_execs     pls_integer;
    l_sessions  pls_integer;
    l_stores    pls_integer;
    l_config    pls_integer;
    -- store keys are built from the agent code (see uc_ai_memory): compare by
    -- prefix with substr, never with like - an agent code may hold an
    -- underscore, which like would read as a wildcard
    l_agent_key varchar2(4000 char) := 'agent:' || p_code;
    l_user_key  varchar2(4000 char) := 'user:' || p_code || ':';
    l_ctx_key   varchar2(4000 char) := 'context:' || p_code || ':';
  begin
    uc_ai_logger.log('Purging agent: ' || p_code, l_scope);

    select count(*) into l_agents
      from uc_ai_agents
     where code = p_code;

    if l_agents = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_code
      );
    end if;

    -- Purging an agent another one delegates to would leave that agent with a
    -- reference to nothing. Same guard as delete_agent.
    check_agent_not_referenced(p_code);

    -- Messages hang off an execution and off a session, so both sides have to
    -- go. The execution side walks the tree: a run started from inside a run of
    -- this agent belongs to the history of this agent, whatever agent it ran.
    delete from uc_ai_agent_messages
     where execution_id in (
             select e.id
               from uc_ai_agent_executions e
              start with e.agent_id in (select a.id from uc_ai_agents a where a.code = p_code)
            connect by nocycle prior e.id = e.parent_execution_id
           )
        or session_id in (
             select s.session_id
               from uc_ai_agent_sessions s
              where s.root_agent_id in (select a.id from uc_ai_agents a where a.code = p_code)
           );
    l_messages := sql%rowcount;

    -- One statement for the whole hierarchy: the self-referencing
    -- parent_execution_id is checked when the statement ends, so parents and
    -- children may go together. Two statements would need the children first.
    delete from uc_ai_agent_executions
     where id in (
             select e.id
               from uc_ai_agent_executions e
              start with e.agent_id in (select a.id from uc_ai_agents a where a.code = p_code)
            connect by nocycle prior e.id = e.parent_execution_id
           )
        or session_id in (
             select s.session_id
               from uc_ai_agent_sessions s
              where s.root_agent_id in (select a.id from uc_ai_agents a where a.code = p_code)
           );
    l_execs := sql%rowcount;

    -- The memory of the agent. A shared store, a global store, and a context
    -- store under a namespace of its own (store_code) stay: other agents read
    -- them. The files go with the store through the foreign key.
    delete from uc_ai_memory_stores s
     where s.store_key = l_agent_key                                    -- scope agent
        or substr(s.store_key, 1, length(l_user_key)) = l_user_key      -- scope user
        or substr(s.store_key, 1, length(l_ctx_key)) = l_ctx_key        -- scope context, own namespace
        or ( s.scope = 'session'
             and s.session_id in (
               select x.session_id
                 from uc_ai_agent_sessions x
                where x.root_agent_id in (select a.id from uc_ai_agents a where a.code = p_code)
             )
           );
    l_stores := sql%rowcount;

    delete from uc_ai_memory_config
     where agent_code = p_code;
    l_config := sql%rowcount;

    delete from uc_ai_agent_sessions
     where root_agent_id in (select a.id from uc_ai_agents a where a.code = p_code);
    l_sessions := sql%rowcount;

    delete from uc_ai_agents
     where code = p_code;
    l_agents := sql%rowcount;

    uc_ai_logger.log(
      'Purged agent ' || p_code
      || ': ' || l_agents || ' versions, ' || l_execs || ' executions, '
      || l_sessions || ' sessions, ' || l_messages || ' messages, '
      || l_stores || ' memory stores, ' || l_config || ' memory config rows'
    , l_scope
    );
  exception
    when others then
      uc_ai_logger.log_error('Error purging agent: ' || p_code, l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end purge_agent;


  /*
   * Changes the status of an agent by ID
   */
  procedure change_status(
    p_id     in uc_ai_agents.id%type,
    p_status in uc_ai_agents.status%type
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'change_status';
  begin
    if p_status not in (c_status_draft, c_status_active, c_status_archived) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_status
      , p_scope      => l_scope
      , p0           => p_status
      , p1           => 'draft, active, archived'
      );
    end if;

    update uc_ai_agents
    set status = p_status
    where id = p_id;

    if sql%rowcount = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_id
      );
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error changing agent status', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end change_status;


  /*
   * Changes the status of an agent by code and version
   */
  procedure change_status(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type,
    p_status  in uc_ai_agents.status%type
  )
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'change_status';
  begin
    if p_status not in (c_status_draft, c_status_active, c_status_archived) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_status
      , p_scope      => l_scope
      , p0           => p_status
      , p1           => 'draft, active, archived'
      );
    end if;

    update uc_ai_agents
    set status = p_status
    where code = p_code
      and version = p_version;

    if sql%rowcount = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_code || ' v' || p_version
      );
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error changing agent status', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end change_status;


  /*
   * Creates a new version of an existing agent
   */
  function create_new_version(
    p_code           in uc_ai_agents.code%type,
    p_source_version in uc_ai_agents.version%type,
    p_new_version    in uc_ai_agents.version%type default null
  ) return uc_ai_agents.id%type
  as
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'create_new_version';
    l_source_agent uc_ai_agents%rowtype;
    l_new_id       uc_ai_agents.id%type;
    l_version      uc_ai_agents.version%type;
  begin
    -- Get source agent
    begin
      select *
      into l_source_agent
      from uc_ai_agents
      where code = p_code
        and version = p_source_version;
    exception
      when no_data_found then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_not_found
        , p_scope      => l_scope
        , p0           => 'Source agent'
        , p1           => p_code || ' v' || p_source_version
        );
    end;

    -- Determine new version number
    if p_new_version is null then
      select nvl(max(version), 0) + 1
      into l_version
      from uc_ai_agents
      where code = p_code;
    else
      l_version := p_new_version;
    end if;

    -- Create new version
    insert into uc_ai_agents (
      code,
      version,
      status,
      description,
      agent_type,
      prompt_profile_code,
      prompt_profile_version,
      workflow_definition,
      orchestration_config,
      decision_config,
      input_schema,
      output_schema,
      timeout_seconds,
      max_iterations,
      max_history_messages
    ) values (
      l_source_agent.code,
      l_version,
      c_status_draft,
      l_source_agent.description,
      l_source_agent.agent_type,
      l_source_agent.prompt_profile_code,
      l_source_agent.prompt_profile_version,
      l_source_agent.workflow_definition,
      l_source_agent.orchestration_config,
      l_source_agent.decision_config,
      l_source_agent.input_schema,
      l_source_agent.output_schema,
      l_source_agent.timeout_seconds,
      l_source_agent.max_iterations,
      l_source_agent.max_history_messages
    )
    returning id into l_new_id;
    
    return l_new_id;
  exception
    when others then
      uc_ai_logger.log_error('Error creating new version of agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end create_new_version;


  /*
   * Gets an agent by ID
   */
  function get_agent(
    p_id in uc_ai_agents.id%type
  ) return uc_ai_agents%rowtype
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'get_agent';
    l_agent uc_ai_agents%rowtype;
  begin
    select *
    into l_agent
    from uc_ai_agents
    where id = p_id;

    return l_agent;
  exception
    when no_data_found then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Agent'
      , p1           => p_id
      );
    when others then
      uc_ai_logger.log_error('Error getting agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end get_agent;


  /*
   * Gets an agent by code and version
   */
  function get_agent(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type default null
  ) return uc_ai_agents%rowtype
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'get_agent';
    l_agent uc_ai_agents%rowtype;
  begin
    if p_version is null then
      -- Get latest active version
      select *
      into l_agent
      from uc_ai_agents
      where code = p_code
        and status = c_status_active
      order by version desc
      fetch first 1 row only;
    else
      select *
      into l_agent
      from uc_ai_agents
      where code = p_code
        and version = p_version;
    end if;

    return l_agent;
  exception
    when no_data_found then
      if p_version is null then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_not_found
        , p_scope      => l_scope
        , p0           => 'Active agent'
        , p1           => p_code
        );
      else
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_not_found
        , p_scope      => l_scope
        , p0           => 'Agent'
        , p1           => p_code || ' v' || p_version
        );
      end if;
    when others then
      uc_ai_logger.log_error('Error getting agent', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end get_agent;


  /*
   * Validates that all agent_code references exist
   */
  function validate_agent_references(
    p_workflow_definition  in clob default null,
    p_orchestration_config in clob default null
  ) return t_validation_result
  as
    l_scope     uc_ai_logger.scope := gc_scope_prefix || 'validate_agent_references';
    l_result    t_validation_result;
    l_codes_arr t_agent_code_list := t_agent_code_list();
    l_json      json_element_t;
  begin
    l_result.is_valid := true;
    l_result.error_reason := null;
    
    -- Extract codes from workflow definition
    if p_workflow_definition is not null then
      l_json := json_element_t.parse(p_workflow_definition);
      extract_agent_codes(l_json, l_codes_arr);
    end if;
    
    -- Extract codes from orchestration config
    if p_orchestration_config is not null then
      begin
        l_json := json_element_t.parse(p_orchestration_config);
      exception
        when others then
          l_result.is_valid := false;
          l_result.error_reason := 'Invalid JSON in orchestration_config: ' || sqlerrm;
          uc_ai_logger.log_error('Invalid JSON in orchestration_config.', l_scope, 'json:' || p_orchestration_config || ' | ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
          return l_result;
      end;
      extract_agent_codes(l_json, l_codes_arr);
    end if;
    
    -- Validate each code exists
    <<code_loop>>
    for i in 1 .. l_codes_arr.count loop
      if not agent_exists(l_codes_arr(i)) then
        l_result.is_valid := false;
        l_result.error_reason := 'Referenced agent or profile does not exist: ' || l_codes_arr(i);
        uc_ai_logger.log_error(l_result.error_reason, l_scope);
        return l_result;
      end if;
    end loop code_loop;
    
    return l_result;
  exception
    when others then
      uc_ai_logger.log_error('Error validating agent references', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end validate_agent_references;


  /*
   * Checks if an agent is referenced by other agents
   */
  procedure check_agent_not_referenced(
    p_agent_code in uc_ai_agents.code%type
  )
  as
    l_scope       uc_ai_logger.scope := gc_scope_prefix || 'check_agent_not_referenced';
    l_ref_count   number;
    l_search_expr varchar2(4000 char);
  begin
    -- Build search expression. Covers every place that names an agent under the
    -- key "agent_code": a workflow step, a handoff_agents entry, and a
    -- participant_agents entry.
    l_search_expr := '"agent_code"[[:space:]]*:[[:space:]]*"' || p_agent_code || '"';

    -- Search in workflow definitions and orchestration configs. The two forms
    -- that do NOT use that key need their own test: an orchestrator lists its
    -- delegates as plain strings, and a handoff names its first agent under
    -- "initial_agent_code". json_exists takes the code as a bind, so a code
    -- with a regex character in it cannot change what is searched for.
    -- @dblinter ignore(G-2180): the json_exists passing alias must be quoted; a JSON path variable name is case sensitive
    select count(*)
    into l_ref_count
    from uc_ai_agents
    where (workflow_definition is not null and regexp_like(workflow_definition, l_search_expr))
       or (orchestration_config is not null and regexp_like(orchestration_config, l_search_expr))
       or (orchestration_config is not null
           and json_exists(orchestration_config, '$.delegate_agents?(@ == $c)' passing p_agent_code as "c"))
       or (orchestration_config is not null
           and json_exists(orchestration_config, '$.initial_agent_code?(@ == $c)' passing p_agent_code as "c"));
    
    if l_ref_count > 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_has_references
      , p_scope      => l_scope
      , p0           => p_agent_code
      , p1           => l_ref_count
      );
    end if;
  exception
    when others then
      uc_ai_logger.log_error('Error checking agent references', l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end check_agent_not_referenced;


  /*
   * Validates a workflow definition JSON
   */
  function validate_workflow_definition(
    p_workflow_definition in clob
  ) return t_validation_result
  as
    l_scope         uc_ai_logger.scope := gc_scope_prefix || 'validate_workflow_definition';
    l_result        t_validation_result;
    l_json          json_object_t;
    l_workflow_type varchar2(50 char);
    l_steps         json_array_t;
  begin
    l_result.is_valid := true;
    l_result.error_reason := null;
    
    if p_workflow_definition is null then
      l_result.is_valid := false;
      l_result.error_reason := 'workflow_definition is null';
      return l_result;
    end if;
    
    l_json := json_object_t.parse(p_workflow_definition);
    
    -- Check required fields
    if not l_json.has('workflow_type') then
      l_result.is_valid := false;
      l_result.error_reason := 'Missing required field: workflow_type';
      uc_ai_logger.log_error('workflow_definition ' || l_result.error_reason, l_scope);
      return l_result;
    end if;
    
    l_workflow_type := l_json.get_string('workflow_type');
    if l_workflow_type not in (
      uc_ai_agent_exec_api.c_workflow_sequential, 
      uc_ai_agent_exec_api.c_workflow_conditional, 
      uc_ai_agent_exec_api.c_workflow_parallel, 
      uc_ai_agent_exec_api.c_workflow_loop
    ) then
      l_result.is_valid := false;
      l_result.error_reason := 'Invalid workflow_type: ' || l_workflow_type || '. Must be one of: sequential, conditional, parallel, loop';
      uc_ai_logger.log_error(l_result.error_reason, l_scope);
      return l_result;
    end if;
    
    if not l_json.has('steps') then
      l_result.is_valid := false;
      l_result.error_reason := 'Missing required field: steps';
      uc_ai_logger.log_error('workflow_definition ' || l_result.error_reason, l_scope);
      return l_result;
    end if;
    
    l_steps := l_json.get_array('steps');
    if l_steps.get_size = 0 then
      l_result.is_valid := false;
      l_result.error_reason := 'steps array is empty';
      uc_ai_logger.log_error('workflow_definition ' || l_result.error_reason, l_scope);
      return l_result;
    end if;
    
    -- Validate each step: agent steps need agent_code, PL/SQL steps need plsql_function_call
    <<step_loop>>
    for i in 0 .. l_steps.get_size - 1 loop
      declare
        l_step      json_object_t;
        l_step_type varchar2(20 char);
      begin
        l_step      := treat(l_steps.get(i) as json_object_t);
        l_step_type := coalesce(l_step.get_string('step_type'), uc_ai_agent_exec_api.c_step_agent);

        case l_step_type
          when uc_ai_agent_exec_api.c_step_agent then
            if not l_step.has('agent_code') then
              l_result.is_valid := false;
              l_result.error_reason := 'Step ' || i || ' missing required field: agent_code';
              uc_ai_logger.log_error(l_result.error_reason, l_scope);
              return l_result;
            end if;
          when uc_ai_agent_exec_api.c_step_plsql then
            -- agent_code and output_key are optional for PL/SQL steps
            if not l_step.has('plsql_function_call') or l_step.get_clob('plsql_function_call') is null then
              l_result.is_valid := false;
              l_result.error_reason := 'Step ' || i || ' (plsql) missing required field: plsql_function_call';
              uc_ai_logger.log_error(l_result.error_reason, l_scope);
              return l_result;
            end if;
          else
            l_result.is_valid := false;
            l_result.error_reason := 'Step ' || i || ' has invalid step_type: ' || l_step_type || '. Must be one of: agent, plsql';
            uc_ai_logger.log_error(l_result.error_reason, l_scope);
            return l_result;
        end case;

        -- condition must be a string holding a PL/SQL boolean expression;
        -- other types would be silently ignored at execution time
        if l_step.has('condition') and not l_step.get('condition').is_string() then
          l_result.is_valid := false;
          l_result.error_reason := 'Step ' || i || ' condition must be a string containing a PL/SQL boolean expression';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
      end;
    end loop step_loop;
    
    return l_result;
  exception
    when others then
      l_result.is_valid := false;
      l_result.error_reason := 'Error parsing workflow definition: ' || sqlerrm;
      uc_ai_logger.log_error('Error validating workflow definition: ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace, l_scope);
      raise;
  end validate_workflow_definition;


  /*
   * Validates an orchestration config JSON
   */
  function validate_orchestration_config(
    p_orchestration_config in clob
  ) return t_validation_result
  as
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'validate_orchestration_config';
    l_result       t_validation_result;
    l_json         json_object_t;
    l_pattern_type varchar2(50 char);
  begin
    l_result.is_valid := true;
    l_result.error_reason := null;
    
    if p_orchestration_config is null then
      l_result.is_valid := false;
      l_result.error_reason := 'orchestration_config is null';
      return l_result;
    end if;
    
    l_json := json_object_t.parse(p_orchestration_config);
    
    -- Check required fields based on pattern type
    if not l_json.has('pattern_type') then
      l_result.is_valid := false;
      l_result.error_reason := 'Missing required field: pattern_type';
      uc_ai_logger.log_error('orchestration_config ' || l_result.error_reason, l_scope);
      return l_result;
    end if;
    
    l_pattern_type := l_json.get_string('pattern_type');
    
    case l_pattern_type
      when 'orchestrator' then
        if not l_json.has('orchestrator_profile_code') then
          l_result.is_valid := false;
          l_result.error_reason := 'Orchestrator config missing required field: orchestrator_profile_code';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        if not l_json.has('delegate_agents') then
          l_result.is_valid := false;
          l_result.error_reason := 'Orchestrator config missing required field: delegate_agents';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        
      when 'handoff' then
        if not l_json.has('initial_agent_code') then
          l_result.is_valid := false;
          l_result.error_reason := 'Handoff config missing required field: initial_agent_code';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        if not (l_json.has('handoff_agents') and l_json.get('handoff_agents').is_array) then
          l_result.is_valid := false;
          l_result.error_reason := 'Handoff config missing required field: handoff_agents (array)';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        declare
          l_handoff_agents json_array_t;
          l_target         json_object_t;
          l_transfer_to    json_array_t;
          l_edge           varchar2(255 char);
          type t_code_set is table of boolean index by varchar2(255 char);
          l_codes          t_code_set; -- @dblinter ignore(g-9105): set of entry codes for edge validation, not a local array
        begin
          l_handoff_agents := l_json.get_array('handoff_agents');
          if l_handoff_agents.get_size = 0 then
            l_result.is_valid := false;
            l_result.error_reason := 'Handoff config handoff_agents must not be empty';
            uc_ai_logger.log_error(l_result.error_reason, l_scope);
            return l_result;
          end if;
          <<handoff_targets>>
          for i in 0 .. l_handoff_agents.get_size - 1 loop
            if not l_handoff_agents.get(i).is_object then
              l_result.is_valid := false;
              l_result.error_reason := 'Handoff config handoff_agents entry ' || i || ' must be an object';
              uc_ai_logger.log_error(l_result.error_reason, l_scope);
              return l_result;
            end if;
            l_target := treat(l_handoff_agents.get(i) as json_object_t);
            if l_target.get_string('agent_code') is null then
              l_result.is_valid := false;
              l_result.error_reason := 'Handoff config handoff_agents entry ' || i || ' missing required field: agent_code';
              uc_ai_logger.log_error(l_result.error_reason, l_scope);
              return l_result;
            end if;
            l_codes(l_target.get_string('agent_code')) := true;
          end loop handoff_targets;

          -- can_transfer_to edges must reference other handoff_agents entries
          <<edge_validation>>
          for i in 0 .. l_handoff_agents.get_size - 1 loop
            l_target := treat(l_handoff_agents.get(i) as json_object_t);
            if l_target.has('can_transfer_to') then
              if not l_target.get('can_transfer_to').is_array then
                l_result.is_valid := false;
                l_result.error_reason := 'Handoff config handoff_agents entry ' || i || ' can_transfer_to must be an array';
                uc_ai_logger.log_error(l_result.error_reason, l_scope);
                return l_result;
              end if;
              l_transfer_to := l_target.get_array('can_transfer_to');
              if l_transfer_to.get_size = 0 then
                l_result.is_valid := false;
                l_result.error_reason := 'Handoff config handoff_agents entry ' || i || ' can_transfer_to must not be empty (omit it for full mesh)';
                uc_ai_logger.log_error(l_result.error_reason, l_scope);
                return l_result;
              end if;
              <<edge_loop>>
              for j in 0 .. l_transfer_to.get_size - 1 loop
                l_edge := l_transfer_to.get_string(j);
                if l_edge is null or not l_codes.exists(l_edge) then
                  l_result.is_valid := false;
                  l_result.error_reason := 'Handoff config handoff_agents entry ' || i
                    || ' can_transfer_to references unknown agent: ' || coalesce(l_edge, '(null)');
                  uc_ai_logger.log_error(l_result.error_reason, l_scope);
                  return l_result;
                end if;
                if l_edge = l_target.get_string('agent_code') then
                  l_result.is_valid := false;
                  l_result.error_reason := 'Handoff config handoff_agents entry ' || i
                    || ' can_transfer_to must not reference itself';
                  uc_ai_logger.log_error(l_result.error_reason, l_scope);
                  return l_result;
                end if;
              end loop edge_loop;
            end if;
          end loop edge_validation;
        end;
        if l_json.has('max_handoffs')
          and coalesce(l_json.get_number('max_handoffs'), 0) < 1
        then
          l_result.is_valid := false;
          l_result.error_reason := 'Handoff config max_handoffs must be a number >= 1';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;

      when 'conversation' then
        if not l_json.has('conversation_mode') then
          l_result.is_valid := false;
          l_result.error_reason := 'Conversation config missing required field: conversation_mode';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        if not l_json.has('participant_agents') then
          l_result.is_valid := false;
          l_result.error_reason := 'Conversation config missing required field: participant_agents';
          uc_ai_logger.log_error(l_result.error_reason, l_scope);
          return l_result;
        end if;
        
      else
        l_result.is_valid := false;
        l_result.error_reason := 'Invalid pattern_type: ' || l_pattern_type || '. Must be one of: orchestrator, handoff, conversation';
        uc_ai_logger.log_error(l_result.error_reason, l_scope);
        return l_result;
    end case;
    
    return l_result;
  exception
    when others then
      l_result.is_valid := false;
      l_result.error_reason := 'Error parsing orchestration config: ' || sqlerrm;
      uc_ai_logger.log_error('Error validating orchestration config: ' || sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace, l_scope);
      return l_result;
  end validate_orchestration_config;


  /*
   * Validates the decision_config of a decision agent
   */
  function validate_decision_config(
    p_decision_config in clob
  ) return t_validation_result
  as
    l_result    t_validation_result;
    l_element   json_element_t;
    l_json      json_object_t;
    l_keys      json_key_list;
    l_value     json_element_t;
    l_questions json_object_t;
    l_model_cfg json_object_t;
    l_provider  varchar2(255 char);
    -- @dblinter ignore(G-2135): build_from_config is called for its checks, the record is not needed
    l_settings  uc_ai_settings.t_settings;

    function fail(
      p_reason in varchar2,
      p_extra  in varchar2 default null
    ) return t_validation_result
    as
      l_failed t_validation_result;
    begin
      l_failed.is_valid := false;
      l_failed.error_reason := p_reason;
      uc_ai_logger.log_error(
        'decision_config ' || p_reason
      , gc_scope_prefix || 'validate_decision_config'
      , p_extra
      );
      return l_failed;
    end fail;
  begin
    l_result.is_valid := true;
    l_result.error_reason := null;

    if p_decision_config is null then
      return fail('is null');
    end if;

    begin
      l_element := json_element_t.parse(p_decision_config);
    exception
      when others then -- @dblinter ignore(g-5040): the parse error becomes the validation result
        return fail('is not valid JSON: ' || sqlerrm, sys.dbms_utility.format_error_backtrace);
    end;

    if not l_element.is_object then
      return fail('must be a JSON object');
    end if;
    l_json := treat(l_element as json_object_t);

    -- A key that is not known is most likely a typo (question for questions)
    l_keys := l_json.get_keys;
    <<key_loop>>
    for i in 1 .. l_keys.count loop
      if l_keys(i) not in ('provider', 'model', 'state_template', 'questions', 'options', 'model_config') then
        return fail('has an unknown key: ' || substr(l_keys(i), 1, 100)
          || '. Allowed: provider, model, state_template, questions, options, model_config');
      end if;
    end loop key_loop;

    -- provider: required. The same providers as the dispatcher of uc_ai_decisions
    l_value := l_json.get('provider');
    if l_value is null or not l_value.is_string then
      return fail('requires provider (string): ' || uc_ai.c_provider_openai || ', ' || uc_ai.c_provider_typesafe || ', ' || uc_ai.c_provider_openrouter || ' or ' || uc_ai.c_provider_google);
    end if;
    l_provider := l_json.get_string('provider');
    if l_provider not in (uc_ai.c_provider_openai, uc_ai.c_provider_typesafe, uc_ai.c_provider_openrouter, uc_ai.c_provider_google) then
      return fail('has a provider without decision support: ' || substr(l_provider, 1, 100)
        || '. Allowed: ' || uc_ai.c_provider_openai || ', ' || uc_ai.c_provider_typesafe || ', ' || uc_ai.c_provider_openrouter
        || ', ' || uc_ai.c_provider_google);
    end if;

    -- model: optional, null selects the default model of the provider
    if l_json.has('model') then
      l_value := l_json.get('model');
      if not l_value.is_string and not l_value.is_null then
        return fail('model must be a string');
      end if;
    end if;

    -- state_template: required, not empty
    l_value := l_json.get('state_template');
    if l_value is null or not l_value.is_string
       or regexp_like(l_json.get_clob('state_template'), '^\s*$') then
      return fail('requires state_template (a string that is not empty)');
    end if;

    -- questions: required, at least one. uc_ai.decide checks each question when the agent runs
    l_value := l_json.get('questions');
    if l_value is null or not l_value.is_object then
      return fail('requires questions (an object with at least one question)');
    end if;
    l_questions := treat(l_value as json_object_t);
    if l_questions.get_size = 0 then
      return fail('questions must have at least one question');
    end if;

    -- options: optional object, checked by uc_ai.decide when the agent runs
    if l_json.has('options') and not l_json.get('options').is_object then
      return fail('options must be an object');
    end if;

    -- model_config: optional object. The keys are those of a prompt profile
    -- model_config; the builder of the settings record rejects an unknown key
    if l_json.has('model_config') then
      l_value := l_json.get('model_config');
      if not l_value.is_object then
        return fail('model_config must be an object');
      end if;
      l_model_cfg := treat(l_value as json_object_t);
      begin
        l_settings := uc_ai_settings.build_from_config(
          p_config   => l_model_cfg
        , p_provider => l_provider
        );
      exception
        when others then -- @dblinter ignore(g-5040): the error of the builder becomes the validation result
          return fail('has an invalid model_config: ' || sqlerrm, sys.dbms_utility.format_error_backtrace);
      end;
    end if;

    return l_result;
  end validate_decision_config;


  /*
   * Creates a sequential workflow agent
   */
  function create_sequential_workflow(
    p_code        in uc_ai_agents.code%type,
    p_description in uc_ai_agents.description%type,
    p_agent_steps in json_array_t,
    p_status      in uc_ai_agents.status%type default c_status_draft
  ) return uc_ai_agents.id%type
  as
    l_scope          uc_ai_logger.scope := gc_scope_prefix || 'create_sequential_workflow';
    l_workflow_def   json_object_t := json_object_t();
    l_steps          json_array_t := json_array_t();
    l_step           json_object_t;
    l_agent_code     varchar2(255 char);
  begin
    -- Build workflow definition
    l_workflow_def.put('workflow_type', uc_ai_agent_exec_api.c_workflow_sequential);
    
    -- Convert simple array of agent codes to step objects
    <<step_loop>>
    for i in 0 .. p_agent_steps.get_size - 1 loop
      l_agent_code := p_agent_steps.get_string(i);
      l_step := json_object_t();
      l_step.put('step_id', 'step_' || (i + 1));
      l_step.put('agent_code', l_agent_code);
      l_steps.append(l_step);
    end loop step_loop;
    
    l_workflow_def.put('steps', l_steps);
    
    return create_agent(
      p_code                => p_code,
      p_description         => p_description,
      p_agent_type          => c_type_workflow,
      p_workflow_definition => l_workflow_def.to_clob,
      p_status              => p_status
    );
  exception
    when others then
      uc_ai_logger.log_error('Error creating sequential workflow', l_scope);
      raise;
  end create_sequential_workflow;


  /*
   * Creates a parallel workflow agent
   */
  function create_parallel_workflow(
    p_code                 in uc_ai_agents.code%type,
    p_description          in uc_ai_agents.description%type,
    p_agent_steps          in json_array_t,
    p_aggregation_strategy in varchar2 default 'merge',
    p_status               in uc_ai_agents.status%type default c_status_draft
  ) return uc_ai_agents.id%type
  as
    l_scope           uc_ai_logger.scope := gc_scope_prefix || 'create_parallel_workflow';
    l_workflow_def    json_object_t := json_object_t();
    l_parallel_config json_object_t := json_object_t();
    l_steps           json_array_t := json_array_t();
    l_step            json_object_t;
    l_agent_code      varchar2(255 char);
  begin
    -- Build workflow definition
    l_workflow_def.put('workflow_type', uc_ai_agent_exec_api.c_workflow_parallel);
    
    -- Convert simple array of agent codes to step objects
    <<step_loop>>
    for i in 0 .. p_agent_steps.get_size - 1 loop
      l_agent_code := p_agent_steps.get_string(i);
      l_step := json_object_t();
      l_step.put('step_id', 'step_' || (i + 1));
      l_step.put('agent_code', l_agent_code);
      l_step.put('parallel_group', 1);  -- All in same parallel group
      l_steps.append(l_step);
    end loop step_loop;
    
    l_workflow_def.put('steps', l_steps);
    
    -- Add parallel config
    l_parallel_config.put('execution_mode', 'wait_all');
    l_parallel_config.put('aggregation_strategy', p_aggregation_strategy);
    l_workflow_def.put('parallel_config', l_parallel_config);
    
    return create_agent(
      p_code                => p_code,
      p_description         => p_description,
      p_agent_type          => c_type_workflow,
      p_workflow_definition => l_workflow_def.to_clob,
      p_status              => p_status
    );
  exception
    when others then
      uc_ai_logger.log_error('Error creating parallel workflow', l_scope);
      raise;
  end create_parallel_workflow;


  /*
   * A label of an approver: 2 to 30 characters, a lower case letter first, then
   * lower case letters, digits and underscores. The prefix uc_ai_ is reserved for
   * the two labels of the UC AI components.
   */
  function is_valid_approver(
    p_approver in varchar2
  ) return boolean
  as
  begin
    -- translate, not a regular expression: "$" also matches before a final line break
    if length(p_approver) between 2 and 30
       and translate(substr(p_approver, 1, 1), '!abcdefghijklmnopqrstuvwxyz', '!') is null
       and translate(p_approver, '!0123456789_abcdefghijklmnopqrstuvwxyz', '!') is null
    then
      return p_approver not like 'uc\_ai\_%' escape '\'
          or p_approver in (uc_ai_tool_approval.c_approver_chat, uc_ai_tool_approval.c_approver_a2a);
    end if;
    return false;
  end is_valid_approver;


  /*
   * Executes an agent by code
   */
  function execute_agent(
    p_agent_code        in uc_ai_agents.code%type,
    p_agent_version     in uc_ai_agents.version%type default null,
    p_input_parameters  in json_object_t default null,
    p_follow_up_message in clob default null,
    p_session_id        in varchar2 default null,
    p_parent_exec_id    in uc_ai_agent_executions.id%type default null,
    p_response_schema   in json_object_t default null,
    p_files             in uc_ai_message_api.t_files default null,
    p_extra_tool_tag    in varchar2 default null,
    p_run_context       in json_object_t default null,
    p_prompt_addendum   in clob default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null,
    p_acting_user       in varchar2 default null,
    p_approver          in varchar2 default null,
    p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t
  as
    l_scope          uc_ai_logger.scope := gc_scope_prefix || 'execute_agent';
    l_agent          uc_ai_agents%rowtype;
    l_exec_id        uc_ai_agent_executions.id%type;
    l_parent_exec_id uc_ai_agent_executions.id%type;
    l_session_id     varchar2(255 char);
    l_run_context    clob;
    l_result         json_object_t;
    l_usage          json_object_t;
    l_input_tokens   number := 0;
    l_output_tokens  number := 0;
    l_tool_calls     number := 0;
    l_iterations     number := 0;
    l_is_top_level   boolean;
    l_owns_session   boolean;
    l_ctx_published  boolean := false;
    l_prev_ctx       uc_ai.t_exec_context;
    l_this_ctx       uc_ai.t_exec_context;
    l_pending        json_array_t;
  begin
    uc_ai_logger.log('Executing agent: ' || p_agent_code, l_scope);

    -- Capture caller context once per top-level execution, before the
    -- synthetic APEX session masks it; nested executions reuse it
    l_is_top_level := (g_exec_depth = 0);
    if l_is_top_level then
      g_exec_env := snapshot_exec_env();
    end if;
    g_exec_depth := g_exec_depth + 1;

    -- Bail out before creating an execution row if nesting is too deep. The
    -- outer exception handler below decrements g_exec_depth as it unwinds.
    if g_exec_depth > c_max_exec_depth then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_max_exec_depth
      , p_scope      => l_scope
      , p0           => c_max_exec_depth
      );
    end if;

    uc_ai_agent_exec_api.create_apex_session_if_needed;

    -- Get agent
    l_agent := get_agent(p_agent_code, p_agent_version);

    -- Validate response_schema usage
    if p_response_schema is not null and l_agent.agent_type != c_type_profile then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'response_schema'
      , p1           => 'can only be used with profile agents, not ' || l_agent.agent_type
      );
    end if;

    -- Validate extra_tool_tag usage (engine-internal, handoff transfer tools)
    if p_extra_tool_tag is not null and l_agent.agent_type != c_type_profile then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'extra_tool_tag'
      , p1           => 'can only be used with profile agents, not ' || l_agent.agent_type
      );
    end if;

    -- Validate prompt_addendum usage: only agents that render their system
    -- prompt through a prompt profile can honour it
    if p_prompt_addendum is not null
       and sys.dbms_lob.getlength(p_prompt_addendum) > 0
       and l_agent.agent_type not in (c_type_profile, c_type_orchestrator) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'prompt_addendum'
      , p1           => 'can only be used with profile or orchestrator agents, not ' || l_agent.agent_type
      );
    end if;

    -- Validate provider/model/config overrides: only agents that run through a
    -- prompt profile have a provider, model and model config to override
    if (p_provider_override is not null or p_model_override is not null or p_config_override is not null)
       and l_agent.agent_type not in (c_type_profile, c_type_orchestrator) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'provider_override/model_override/config_override'
      , p1           => 'can only be used with profile or orchestrator agents, not ' || l_agent.agent_type
      );
    end if;

    -- Validate the approval parameters of a top-level run. A nested run ignores
    -- both (it cannot ask anybody), so they are not read there.
    if l_is_top_level then
      -- A label is 2 to 30 lower case characters. The prefix uc_ai_ belongs to the
      -- two labels of the UC AI components: no other label may use it.
      if p_approver is not null and not is_valid_approver(p_approver)
      then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'approver'
        , p1           => 'must start with a lower case letter and have 2 to 30 lower case letters, digits or underscores; the prefix uc_ai_ is reserved'
        );
      end if;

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
    end if;

    -- Validate follow_up_message usage
    if p_follow_up_message is not null then
      if l_agent.agent_type not in (c_type_profile, c_type_orchestrator, c_type_handoff) then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'follow_up_message'
        , p1           => 'can only be used with profile, orchestrator or handoff agents, not ' || l_agent.agent_type
        );
      end if;

      if p_session_id is null then
        uc_ai_error.raise_error(
          p_error_code => uc_ai_error.c_err_invalid_config
        , p_scope      => l_scope
        , p0           => 'follow_up_message'
        , p1           => 'requires p_session_id to identify the conversation to continue'
        );
      end if;
    end if;

    -- Validate file input usage (only profile/orchestrator agents build a user
    -- message; a decision agent sends the files as images with its state)
    if p_files is not null and p_files.count > 0
       and l_agent.agent_type not in (c_type_profile, c_type_orchestrator, c_type_decision) then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'files'
      , p1           => 'can only be used with profile, orchestrator or decision agents, not ' || l_agent.agent_type
      );
    end if;

    -- The context of the run this one starts from, if any. Read before the
    -- session and the parent are resolved: both fall back to it.
    l_prev_ctx := uc_ai.get_exec_context;

    -- Session: the caller's explicit id wins. A nested run without one joins
    -- the session it runs inside instead of opening one of its own - a tool
    -- handler that delegates to another agent cannot know the session id.
    -- Only a top-level turn falls through to a new session.
    l_session_id := coalesce(
                      p_session_id
                    , case when not l_is_top_level then l_prev_ctx.session_id end
                    , generate_session_id()
                    );

    -- Parent: the caller's explicit id wins. A nested run in the same session
    -- links to the run it started from, so it is recorded as a child instead of
    -- as a turn of its own. A nested run that deliberately opens another
    -- session stays unlinked and keeps a session header of its own.
    -- The ambient context is used for nested runs only: a context that a failed
    -- run left behind must not attach a fresh top-level turn to a dead parent.
    l_parent_exec_id := coalesce(
                          p_parent_exec_id
                        , case when not l_is_top_level
                                and l_session_id = l_prev_ctx.session_id
                               then l_prev_ctx.exec_id
                          end
                        );

    -- A run without a parent owns its session header: create_execution creates
    -- it, so this run also has to finish it. Without this a nested run that
    -- opens a session of its own would leave the header in "running" forever.
    l_owns_session := l_parent_exec_id is null;

    -- Fire the pre-execution hook (top-level only). A hook may veto by raising,
    -- aborting before any execution row is created or tokens are spent.
    if l_is_top_level then
      fire_before_hook(
        p_agent_id    => l_agent.id
      , p_agent_code  => p_agent_code
      , p_created_by  => g_exec_env.created_by
      , p_apex_app_id => g_exec_env.apex_app_id
      , p_session_id  => l_session_id
      );
    end if;

    -- Work out the run context before the execution row exists, so both the row
    -- and the session header record the binding this run actually ran under.
    --
    -- Nesting is decided by the execution depth, not by the parent id: a run
    -- started from inside a tool handler or a PL/SQL workflow step (and the
    -- workflow summarizer agent) is nested and must inherit the context it runs
    -- under - even when it opens a session of its own and therefore takes no
    -- parent above. Reading the session binding is reserved for a genuine
    -- top-level turn, where it also discards any execution context a previously
    -- failed run left behind instead of letting it leak into this one.
    l_run_context := resolve_run_context(
                       p_run_context => p_run_context
                     , p_inherited   => l_prev_ctx.run_context
                     , p_session_id  => l_session_id
                     , p_top_level   => l_is_top_level
                     );

    -- A memory-enabled agent that cannot resolve a store must not run. The tool
    -- could only report that as text, and a model reads such text the same way
    -- it reads an empty store: it tells the user nothing is recorded, while the
    -- run reports success. Fail here instead, where the developer sees it.
    uc_ai_memory.check_run_ready(
      p_agent_code  => p_agent_code
    , p_run_context => l_run_context
    );

    -- Create execution record
    l_exec_id := create_execution(l_agent.id, l_session_id, l_parent_exec_id, p_input_parameters, l_run_context);

    -- Publish this agent's context so the per-tool-call hook (fired deep inside
    -- generate_text) can attribute a tool call to its agent and caller. Set per
    -- execution (not just top-level) so a nested agent reports its own code;
    -- save the caller's context and restore it on every exit below.
    l_this_ctx.agent_id    := l_agent.id;
    l_this_ctx.agent_code  := p_agent_code;
    l_this_ctx.created_by  := g_exec_env.created_by;
    l_this_ctx.session_id  := l_session_id;
    l_this_ctx.apex_app_id := g_exec_env.apex_app_id;
    l_this_ctx.exec_id     := l_exec_id;
    l_this_ctx.run_context := l_run_context;
    -- Acting principal and approver. A top-level run takes them from the caller.
    -- A nested run inherits the principal and never the approver: only the
    -- caller of the top-level run can answer an approval request, and the
    -- p_acting_user/p_approver of a nested call are ignored on purpose.
    if l_is_top_level then
      l_this_ctx.acting_user := coalesce(p_acting_user, g_exec_env.created_by);
      l_this_ctx.approver    := p_approver;
      l_this_ctx.approval_ttl_minutes := p_approval_ttl_minutes;
    else
      l_this_ctx.acting_user := coalesce(l_prev_ctx.acting_user, g_exec_env.created_by);
      l_this_ctx.approver    := null;
      l_this_ctx.approval_ttl_minutes := null;
    end if;
    uc_ai.set_exec_context(l_this_ctx);
    l_ctx_published := true;

    begin
      -- Execute based on agent type (delegating to sub-package)
      case l_agent.agent_type
        when c_type_profile then
          l_result := uc_ai_agent_exec_api.execute_profile_agent(l_agent, p_input_parameters, l_exec_id, p_response_schema, p_follow_up_message, l_session_id, p_files, p_extra_tool_tag, l_run_context, p_prompt_addendum, p_provider_override, p_model_override, p_config_override);

        when c_type_workflow then
          l_result := uc_ai_agent_exec_api.execute_workflow_agent(l_agent, p_input_parameters, l_session_id, l_exec_id);

        when c_type_orchestrator then
          l_result := uc_ai_agent_exec_api.execute_orchestrator_agent(l_agent, p_input_parameters, l_session_id, l_exec_id, p_follow_up_message, p_files, l_run_context, p_prompt_addendum, p_provider_override, p_model_override, p_config_override);

        when c_type_handoff then
          l_result := uc_ai_agent_exec_api.execute_handoff_agent(l_agent, p_input_parameters, l_session_id, l_exec_id, p_follow_up_message);

        when c_type_conversation then
          l_result := uc_ai_agent_exec_api.execute_conversation_agent(l_agent, p_input_parameters, l_session_id, l_exec_id);

        when c_type_decision then
          l_result := uc_ai_agent_exec_api.execute_decision_agent(l_agent, p_input_parameters, l_exec_id, p_files, l_run_context);

        else
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_unknown_agent_type
          , p_scope      => l_scope
          , p0           => l_agent.agent_type
          );
      end case;

      l_result.put('execution_id', l_exec_id);
      l_result.put('agent_code', p_agent_code);
      l_result.put('agent_version', l_agent.version);
      l_result.put('session_id', l_session_id);
      l_result.put('status', c_exec_completed);

      uc_ai_logger.log('Agent execution completed: ' || p_agent_code, l_scope, l_result.to_clob);

      -- Extract token usage from result. Each execution records only the OWN
      -- tokens of the LLM calls it made itself: profile and orchestrator agents
      -- return a generate_text() usage object, while workflow/handoff/
      -- conversation agents make no direct LLM calls (all their tokens live on
      -- their child executions) and therefore keep their own totals at 0.
      -- Conversation-wide totals are the SUM across every execution in the
      -- session and are maintained on the session header (see maintain_session).
      if l_result.has('usage') then
        l_usage := l_result.get_object('usage');
        l_input_tokens := nvl(l_usage.get_number('prompt_tokens'), 0);
        l_output_tokens := nvl(l_usage.get_number('completion_tokens'), 0);
      end if;

      -- The counters the run reports about itself: the provider counts the tool
      -- calls of a profile or orchestrator turn (a delegation is one of them),
      -- and a workflow counts the steps it ran. Both stay 0 for a run that
      -- reports neither. Without this, complete_execution writes its own
      -- defaults and both columns read 0 for every run.
      l_tool_calls := nvl(l_result.get_number('tool_calls_count'), 0);
      l_iterations := nvl(l_result.get_number('_workflow_iterations'), 0);

      -- Requests of this session, user and approver that wait for a decision (top-level
      -- only: a nested run cannot ask). They are the requests of this turn and the older
      -- ones that the turn reused. Added only when there are some, the status stays completed.
      if l_is_top_level then
        l_pending := uc_ai_tool_approval.pending_for_execution(l_session_id, l_this_ctx.approver, l_this_ctx.acting_user);
        if l_pending.get_size > 0 then
          l_result.put('pending_approvals', l_pending);
        end if;
      end if;

      -- Update execution as completed
      complete_execution(
        p_exec_id          => l_exec_id,
        p_status           => c_exec_completed,
        p_output_result    => l_result,
        p_iteration_count  => l_iterations,
        p_tool_calls_count => l_tool_calls,
        p_input_tokens     => l_input_tokens,
        p_output_tokens    => l_output_tokens
      );

      -- Persist this turn's messages (top-level only; nested sub-agent runs are
      -- captured via their parent turn's result). Message persistence runs
      -- before maintain_session so the header's message_count includes the
      -- messages just written.
      if l_is_top_level then
        persist_turn_messages(l_exec_id, l_session_id, l_result);
      end if;

      -- Refresh the conversation header of the session this run owns. A nested
      -- run that joined the session of its caller leaves the header to that
      -- caller's turn.
      if l_is_top_level or l_owns_session then
        maintain_session(l_session_id, c_exec_completed);
      end if;

      -- Fire the post-execution hook (top-level only); best-effort, never raises.
      if l_is_top_level then
        fire_after_hook(l_exec_id, c_exec_completed, l_input_tokens, l_output_tokens);
      end if;

    exception
      when others then
        -- Update execution as failed
        complete_execution(
          p_exec_id       => l_exec_id,
          p_status        => c_exec_failed,
          p_error_message => sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );

        -- Refresh the conversation header of the session this run owns, to
        -- reflect the failed turn. No messages are persisted: the turn produced
        -- no usable result.
        if l_is_top_level or l_owns_session then
          maintain_session(l_session_id, c_exec_failed);
        end if;

        -- Fire the post-execution hook for the failed run (top-level only).
        if l_is_top_level then
          fire_after_hook(l_exec_id, c_exec_failed, l_input_tokens, l_output_tokens);
        end if;

        -- Restore the caller's execution context before unwinding.
        uc_ai.set_exec_context(l_prev_ctx);
        raise;
    end;

    -- Restore the caller's execution context (nested runs) / clear it (top level).
    uc_ai.set_exec_context(l_prev_ctx);
    g_exec_depth := g_exec_depth - 1;
    return l_result;
  exception
    when others then
      g_exec_depth := greatest(g_exec_depth - 1, 0);

      -- The inner handler restores the caller's context as its last statement,
      -- so an error raised inside that handler (complete_execution re-raises)
      -- would leave the context of this failed run published. The next run
      -- started by the caller would then take a dead execution as its parent
      -- and inherit the run context of a run that never finished.
      -- Only restore what was saved: before the context was published,
      -- l_prev_ctx is still empty and restoring it would clear the caller's.
      if l_ctx_published then
        uc_ai.set_exec_context(l_prev_ctx);
      end if;

      uc_ai_logger.log_error('Error executing agent: ' || p_agent_code, l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      raise;
  end execute_agent;


  /*
   * Executes an agent by ID
   */
  function execute_agent(
    p_agent_id          in uc_ai_agents.id%type,
    p_input_parameters  in json_object_t default null,
    p_follow_up_message in clob default null,
    p_session_id        in varchar2 default null,
    p_parent_exec_id    in uc_ai_agent_executions.id%type default null,
    p_response_schema   in json_object_t default null,
    p_files             in uc_ai_message_api.t_files default null,
    p_extra_tool_tag    in varchar2 default null,
    p_run_context       in json_object_t default null,
    p_prompt_addendum   in clob default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null,
    p_acting_user       in varchar2 default null,
    p_approver          in varchar2 default null,
    p_approval_ttl_minutes in pls_integer default null
  ) return json_object_t
  as
    l_scope uc_ai_logger.scope := gc_scope_prefix || 'execute_agent';
    l_agent uc_ai_agents%rowtype;
  begin
    l_agent := get_agent(p_agent_id);

    return execute_agent(
      p_agent_code        => l_agent.code,
      p_agent_version     => l_agent.version,
      p_input_parameters  => p_input_parameters,
      p_follow_up_message => p_follow_up_message,
      p_session_id        => p_session_id,
      p_parent_exec_id    => p_parent_exec_id,
      p_response_schema   => p_response_schema,
      p_files             => p_files,
      p_extra_tool_tag    => p_extra_tool_tag,
      p_run_context       => p_run_context,
      p_prompt_addendum   => p_prompt_addendum,
      p_provider_override => p_provider_override,
      p_model_override    => p_model_override,
      p_config_override   => p_config_override,
      p_acting_user       => p_acting_user,
      p_approver          => p_approver,
      p_approval_ttl_minutes => p_approval_ttl_minutes
    );
  exception
    when others then
      uc_ai_logger.log_error('Error executing agent by ID', l_scope);
      raise;
  end execute_agent;


  /*
   * Runs an agent as a tool - the whole handler of a delegating tool.
   */
  function run_agent_as_tool(
    p_agent_code    in uc_ai_agents.code%type,
    p_arguments     in clob,
    p_agent_version in uc_ai_agents.version%type default null,
    p_session_id    in varchar2 default null
  ) return clob
  as
    l_scope      uc_ai_logger.scope := gc_scope_prefix || 'run_agent_as_tool';
    l_input      json_object_t;
    l_context    json_object_t;
    l_session_id varchar2(255 char);
    l_result     json_object_t;
    l_answer     clob;
  begin
    uc_ai_logger.log('Running agent as tool: ' || p_agent_code, l_scope, p_arguments);

    -- A tool without parameters is called with no arguments at all
    if p_arguments is null or sys.dbms_lob.getlength(p_arguments) = 0 then
      l_input := json_object_t();
    else
      l_input := json_object_t(p_arguments);
    end if;

    -- The tool layer adds the run context under the reserved key. Take a copy
    -- of it: it belongs to the run, not to the prompt. The copy also keeps the
    -- reads below off a node that is about to lose its parent.
    l_context := l_input.get_object(uc_ai.c_run_context_key);
    if l_context is not null then
      l_context := json_object_t(l_context.to_clob);
    end if;
    l_input.remove(uc_ai.c_run_context_key);

    -- Session: the caller of the handler decides first. Inside an agent run the
    -- session comes from the run itself, which execute_agent inherits. Outside
    -- one - a tool of a plain generate_text call - the caller can group the runs
    -- with the reserved "session_id" key of the run context.
    -- g_exec_depth, not the published context, answers "am I inside a run": a
    -- context that a failed run left behind must not hide the fallback.
    l_session_id := p_session_id;

    if l_context is not null and l_context.has('session_id') then
      if l_session_id is null and g_exec_depth = 0 then
        l_session_id := l_context.get_string('session_id');
      end if;

      -- It names the session; it is not a value of the run. Binding it to the
      -- session would fill prompt placeholders with it and would collide with
      -- a later turn (ORA-20507).
      l_context.remove('session_id');
    end if;

    -- The key is always there, holding an empty object when the run carries no
    -- context. Keep the execution row and the session header clean of it.
    if l_context is not null and l_context.get_size = 0 then
      l_context := null;
    end if;

    l_result := execute_agent(
      p_agent_code       => p_agent_code
    , p_agent_version    => p_agent_version
    , p_input_parameters => l_input
    , p_session_id       => l_session_id
    , p_run_context      => l_context
    );

    -- get() reads text and the JSON object of a response schema alike;
    -- get_clob returns null for the object. A JSON null is not an answer: it
    -- has the key, and to_clob would give the model the 4 letters "null".
    if l_result is not null
       and l_result.has('final_message')
       and not l_result.get('final_message').is_null
    then
      l_answer := l_result.get('final_message').to_clob;
    end if;

    -- A null result is an error for the tool layer, so always answer something
    return coalesce(l_answer, 'The agent ' || p_agent_code || ' gave no answer.');
  exception
    -- @dblinter ignore(g-5040): a tool handler must answer the model in every case; a raised error would end the run of the caller
    when others then
      -- Deliberately no re-raise: the calling model reads this text as the tool
      -- result and can react to the failure or ask something else.
      uc_ai_logger.log_error('Error running agent as tool: ' || p_agent_code, l_scope, sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace);
      return 'Error executing agent: ' || sqlerrm;
  end run_agent_as_tool;


  /*
   * Gets the execution history with optional filters
   */
  function get_execution_history(
    p_session_id in varchar2 default null,
    p_agent_code in uc_ai_agents.code%type default null,
    p_status     in varchar2 default null,
    p_start_date in timestamp default null,
    p_end_date   in timestamp default null
  ) return sys_refcursor
  as
    l_scope            uc_ai_logger.scope := gc_scope_prefix || 'get_execution_history';
    l_exec_history_cur sys_refcursor;
  begin
    open l_exec_history_cur for
      select e.id,
             e.agent_id,
             a.code as agent_code,
             a.version as agent_version,
             a.agent_type,
             e.parent_execution_id,
             e.session_id,
             e.status,
             e.iteration_count,
             e.tool_calls_count,
             e.total_input_tokens,
             e.total_output_tokens,
             e.started_at,
             e.completed_at,
             e.error_message,
             e.created_by
      from uc_ai_agent_executions e
      join uc_ai_agents a on a.id = e.agent_id
      where (p_session_id is null or e.session_id = p_session_id)
        and (p_agent_code is null or a.code = p_agent_code)
        and (p_status is null or e.status = p_status)
        and (p_start_date is null or e.started_at >= p_start_date)
        and (p_end_date is null or e.started_at <= p_end_date)
      order by e.started_at desc;
    
    return l_exec_history_cur;
  exception
    when others then
      uc_ai_logger.log_error('Error getting execution history', l_scope);
      raise;
  end get_execution_history;


  /*
   * Gets detailed information about a specific execution
   */
  function get_execution_details(
    p_execution_id in uc_ai_agent_executions.id%type
  ) return json_object_t
  as
    l_scope  uc_ai_logger.scope := gc_scope_prefix || 'get_execution_details';
    l_result json_object_t := json_object_t();
    l_exec   uc_ai_agent_executions%rowtype;
    l_agent  uc_ai_agents%rowtype;
  begin
    select *
    into l_exec
    from uc_ai_agent_executions
    where id = p_execution_id;
    
    select *
    into l_agent
    from uc_ai_agents
    where id = l_exec.agent_id;
    
    l_result.put('execution_id', l_exec.id);
    l_result.put('agent_id', l_exec.agent_id);
    l_result.put('agent_code', l_agent.code);
    l_result.put('agent_version', l_agent.version);
    l_result.put('agent_type', l_agent.agent_type);
    l_result.put('parent_execution_id', l_exec.parent_execution_id);
    l_result.put('session_id', l_exec.session_id);
    l_result.put('status', l_exec.status);
    l_result.put('iteration_count', l_exec.iteration_count);
    l_result.put('tool_calls_count', l_exec.tool_calls_count);
    l_result.put('total_input_tokens', l_exec.total_input_tokens);
    l_result.put('total_output_tokens', l_exec.total_output_tokens);
    l_result.put('started_at', to_char(l_exec.started_at, 'YYYY-MM-DD"T"HH24:MI:SS'));
    l_result.put('completed_at', to_char(l_exec.completed_at, 'YYYY-MM-DD"T"HH24:MI:SS'));
    l_result.put('error_message', l_exec.error_message);
    l_result.put('created_by', l_exec.created_by);
    l_result.put('db_user', l_exec.db_user);
    l_result.put('apex_user', l_exec.apex_user);
    l_result.put('apex_app_id', l_exec.apex_app_id);
    l_result.put('apex_page_id', l_exec.apex_page_id);
    l_result.put('module', l_exec.module);
    l_result.put('client_identifier', l_exec.client_identifier);

    if l_exec.env_context is not null then
      l_result.put('env_context', json_object_t.parse(l_exec.env_context));
    end if;

    if l_exec.input_parameters is not null then
      l_result.put('input_parameters', json_object_t.parse(l_exec.input_parameters));
    end if;
    
    if l_exec.output_result is not null then
      l_result.put('output_result', json_object_t.parse(l_exec.output_result));
    end if;

    if l_exec.current_state is not null then
      l_result.put('current_state', json_object_t.parse(l_exec.current_state));
    end if;

    return l_result;
  exception
    when no_data_found then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_not_found
      , p_scope      => l_scope
      , p0           => 'Execution'
      , p1           => p_execution_id
      );
    when others then
      uc_ai_logger.log_error('Error getting execution details', l_scope);
      raise;
  end get_execution_details;


  /*
   * Lists conversation sessions (one row per session_id) with maintained
   * aggregates. This is the conversation-level counterpart to
   * get_execution_history, which drills down into the individual turns and
   * nested sub-agent runs of a session.
   */
  function list_sessions(
    p_agent_code in uc_ai_agents.code%type default null,
    p_status     in varchar2 default null,
    p_created_by in varchar2 default null,
    p_start_date in timestamp default null,
    p_end_date   in timestamp default null
  ) return sys_refcursor
  as
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'list_sessions';
    l_sessions_cur sys_refcursor;
  begin
    open l_sessions_cur for
      select s.session_id,
             s.root_agent_id,
             s.title,
             s.feedback_rating,
             s.feedback_comment,
             s.feedback_at,
             a.code as agent_code,
             a.version as agent_version,
             a.agent_type,
             s.status,
             s.turn_count,
             s.message_count,
             s.total_input_tokens,
             s.total_output_tokens,
             s.started_at,
             s.last_activity_at,
             s.created_by
      from uc_ai_agent_sessions s
      left join uc_ai_agents a on a.id = s.root_agent_id
      where (p_agent_code is null or a.code = p_agent_code)
        and (p_status is null or s.status = p_status)
        and (p_created_by is null or s.created_by = p_created_by)
        and (p_start_date is null or s.started_at >= p_start_date)
        and (p_end_date is null or s.started_at <= p_end_date)
      order by s.last_activity_at desc;

    return l_sessions_cur;
  exception
    when others then
      uc_ai_logger.log_error('Error listing sessions', l_scope);
      raise;
  end list_sessions;


  /*
   * Returns the full, untrimmed message log of a session in conversation order.
   */
  function get_session_messages(
    p_session_id in varchar2
  ) return sys_refcursor
  as
    l_scope        uc_ai_logger.scope := gc_scope_prefix || 'get_session_messages';
    l_messages_cur sys_refcursor;
  begin
    open l_messages_cur for
      select m.id,
             m.session_id,
             m.execution_id,
             m.seq,
             m.role,
             m.content,
             m.tool_name,
             m.tool_input,
             m.tool_output,
             m.tool_status,
             m.created_at,
             m.tool_call_id
      from uc_ai_agent_messages m
      where m.session_id = p_session_id
      order by m.seq;

    return l_messages_cur;
  exception
    when others then
      uc_ai_logger.log_error('Error getting session messages', l_scope);
      raise;
  end get_session_messages;

end uc_ai_agents_api;
/
