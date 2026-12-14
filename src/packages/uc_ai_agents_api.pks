create or replace package uc_ai_agents_api 
  authid definer
as

  /**
  * UC AI
  * PL/SQL SDK to integrate AI capabilities into Oracle databases.
  * 
  * Licensed under the GNU Lesser General Public License v3.0
  * Copyright (c) 2025-present United Codes
  * https://www.united-codes.com
  */

  -- Status constants
  c_status_draft    constant uc_ai_agents.status%type := 'draft';
  c_status_active   constant uc_ai_agents.status%type := 'active';
  c_status_archived constant uc_ai_agents.status%type := 'archived';

  -- Agent type constants
  c_type_profile      constant uc_ai_agents.agent_type%type := 'profile';
  c_type_workflow     constant uc_ai_agents.agent_type%type := 'workflow';
  c_type_orchestrator constant uc_ai_agents.agent_type%type := 'orchestrator';
  c_type_handoff      constant uc_ai_agents.agent_type%type := 'handoff';
  c_type_conversation constant uc_ai_agents.agent_type%type := 'conversation';
  c_type_decision     constant uc_ai_agents.agent_type%type := 'decision';

  -- Workflow type constants
  c_workflow_sequential  constant varchar2(50 char) := 'sequential';
  c_workflow_conditional constant varchar2(50 char) := 'conditional';
  c_workflow_parallel    constant varchar2(50 char) := 'parallel';
  c_workflow_loop        constant varchar2(50 char) := 'loop';

  -- Conversation mode constants
  c_conversation_round_robin constant varchar2(50 char) := 'round_robin';
  c_conversation_ai_driven   constant varchar2(50 char) := 'ai_driven';

  -- History management strategy constants
  c_history_full           constant varchar2(50 char) := 'full';
  c_history_sliding_window constant varchar2(50 char) := 'sliding_window';
  c_history_summarize      constant varchar2(50 char) := 'summarize';

  -- Execution status constants
  c_exec_pending   constant varchar2(50 char) := 'pending';
  c_exec_running   constant varchar2(50 char) := 'running';
  c_exec_completed constant varchar2(50 char) := 'completed';
  c_exec_failed    constant varchar2(50 char) := 'failed';
  c_exec_timeout   constant varchar2(50 char) := 'timeout';

  -- Caller-class ("audience") constants, recorded on every execution row and on
  -- the session header. Classified once per top-level run, before uc_ai's own
  -- synthetic APEX session can mask the real caller.
  --   public        - an APEX session that is not authenticated (anonymous visitor)
  --   authenticated - a logged-in APEX user
  --   db            - no APEX session, or uc_ai's synthetic one: a database
  --                   session, scheduler job or trigger
  -- Consumers (e.g. usage-governance extensions) use these to tell anonymous
  -- traffic apart from signed-in traffic, which a username cannot do: every
  -- anonymous visitor of an app shares one APEX public user name.
  c_audience_public constant varchar2(20 char) := 'public';
  c_audience_auth   constant varchar2(20 char) := 'authenticated';
  c_audience_db     constant varchar2(20 char) := 'db';

  -- ============================================================================
  -- Types
  -- ============================================================================

  type t_validation_result is record (
    is_valid     boolean,
    error_reason varchar2(4000 char)
  );

  -- ============================================================================
  -- Session Management
  -- ============================================================================

  /*
   * Generates a new session ID for grouping related agent executions
   * 
   * @return  A unique session ID (based on SYS_GUID)
   */
  function generate_session_id return varchar2;

  /*
   * Sets the human-readable title of a conversation on its session header.
   *
   * Front ends name conversations however they like (an LLM summary of the first
   * exchange, the user typing one in); the engine never sets this itself. The
   * title is overwritten if one already exists, so this doubles as "rename" —
   * a write-once policy, if wanted, belongs in the caller.
   *
   * Silently does nothing (logged as a warning) when the session header does not
   * exist yet (a session only gets a header once its first top-level execution
   * starts) or when p_created_by does not match the opening user.
   *
   * Commits in an autonomous transaction, so the caller's transaction must not
   * hold an uncommitted change to the session header — the write cannot wait for
   * a lock held by its own caller and raises instead.
   *
   * @param p_session_id  The session to name
   * @param p_title       The title; trimmed to 200 characters. Null or blank
   *                      clears the title (back to unnamed)
   * @param p_created_by  Optional guard: only update when the session was opened
   *                      by this user. Beware that a session opened from a
   *                      background job (no APEX session) records the DB user
   *                      here, not the end user — passing APP_USER against such
   *                      a session matches nothing and the write is lost. Pass
   *                      null when you have authorized the user yourself.
   */
  procedure set_session_title(
    p_session_id in varchar2,
    p_title      in varchar2,
    p_created_by in varchar2 default null
  );

  /*
   * Records the end user's verdict on a conversation on its session header.
   *
   * Front ends decide how (and whether) to ask; the engine never sets this
   * itself. An existing rating is overwritten, so this doubles as "change my
   * mind" — a write-once policy, if wanted, belongs in the caller.
   *
   * A null p_rating withdraws the feedback: rating, comment and timestamp are
   * cleared together, so "not rated" never decays into "rated, comment lost".
   * A rating the engine does not recognize is treated as null rather than
   * raising — the check constraint must never be what a front end hits.
   *
   * Silently does nothing (logged as a warning) when the session header does not
   * exist yet (a session only gets a header once its first top-level execution
   * starts) or when p_created_by does not match the opening user.
   *
   * Commits in an autonomous transaction, with the same caller-lock caveat as
   * set_session_title's.
   *
   * @param p_session_id  The session to rate
   * @param p_rating      'up' | 'down', or null to withdraw the feedback
   * @param p_comment     Optional free text; trimmed to 2000 characters, and
   *                      cleared along with a null rating
   * @param p_created_by  Optional guard, with the same background-job caveat as
   *                      set_session_title's
   */
  procedure set_session_feedback(
    p_session_id in varchar2,
    p_rating     in varchar2,
    p_comment    in varchar2 default null,
    p_created_by in varchar2 default null
  );

  -- ============================================================================
  -- Agent Management
  -- ============================================================================

  /*
   * Creates a new agent
   * 
   * @param p_code                   Unique code for the agent
   * @param p_description            Description of the agent
   * @param p_agent_type             Type: 'profile', 'workflow', 'orchestrator', 'handoff', 'conversation', 'decision'
   * @param p_prompt_profile_code    For profile agents: code of the referenced prompt profile
   * @param p_prompt_profile_version For profile agents: version (null = latest active)
   * @param p_workflow_definition    JSON workflow definition for workflow agents
   * @param p_orchestration_config   JSON config for orchestrator/handoff/conversation agents
   * @param p_input_schema           Optional JSON schema for input validation
   * @param p_output_schema          Optional JSON schema for output validation
   * @param p_timeout_seconds        Optional execution timeout
   * @param p_max_iterations         Optional max iterations for loops
   * @param p_max_history_messages   Optional max conversation history messages
   * @param p_version                Version number (default 1)
   * @param p_status                 Status: 'draft', 'active', or 'archived' (default 'draft')
   * @param p_decision_config        JSON config for decision agents (see validate_decision_config)
   * 
   * @return id                      The ID of the created agent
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
  ) return uc_ai_agents.id%type;


  /*
   * Updates an existing agent by ID
   * 
   * @param p_id                     ID of the agent to update
   * @param p_description            Description of the agent
   * @param p_prompt_profile_code    For profile agents: code of the referenced prompt profile
   * @param p_prompt_profile_version For profile agents: version (null = latest active)
   * @param p_workflow_definition    JSON workflow definition for workflow agents
   * @param p_orchestration_config   JSON config for orchestrator/handoff/conversation agents
   * @param p_input_schema           Optional JSON schema for input validation
   * @param p_output_schema          Optional JSON schema for output validation
   * @param p_timeout_seconds        Optional execution timeout
   * @param p_max_iterations         Optional max iterations for loops
   * @param p_max_history_messages   Optional max conversation history messages
   * @param p_decision_config        JSON config for decision agents (see validate_decision_config)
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
  );


  /*
   * Deletes an agent by ID
   * Raises an error if the agent is referenced by other agents
   * 
   * @param p_id  ID of the agent to delete
   */
  procedure delete_agent(
    p_id in uc_ai_agents.id%type
  );


  /*
   * Deletes an agent by code and version
   * Raises an error if the agent is referenced by other agents
   * 
   * @param p_code     Code of the agent
   * @param p_version  Version number
   */
  procedure delete_agent(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type
  );


  /*
   * Deletes an agent and everything that belongs only to it.
   *
   * delete_agent removes the definition of one version and nothing else, so an
   * agent that has ever run cannot be deleted: its history references it
   * (ORA-02292). This procedure is the way out. It removes, for every version
   * of the code:
   *   - the run history: the executions of the agent and every run started from
   *     them, the conversation sessions the agent opened, and the messages of
   *     both,
   *   - the memory that is only this agent's: its configuration row, its own
   *     store (scope agent), its per-user stores, its per-context stores when
   *     the agent did not share the namespace with other agents, and the stores
   *     of the sessions that go with it. The files go with the store.
   *   - every version of the agent itself.
   *
   * It keeps what other things also use: a shared or global memory store, a
   * per-context store under a namespace that `store_code` shares with other
   * agents, a session another agent opened, and the prompt profile - a profile
   * lives without an agent and other agents can use it. It also keeps a tool
   * that runs the agent: a tool names the agent in its PL/SQL text only, so
   * delete such a tool yourself.
   *
   * To keep the history, do not purge: `change_status(p_code, p_version,
   * c_status_archived)` hides an agent from resolution and keeps every row.
   *
   * Raises when another agent references this one (an orchestrator delegate, a
   * workflow step), the same as delete_agent: purging it would leave that agent
   * with a reference to nothing.
   *
   * Does not commit. Nothing is deleted until the caller commits, although the
   * rows were written in autonomous transactions.
   *
   * @param p_code  Code of the agent. Every version of it is removed.
   */
  procedure purge_agent(
    p_code in uc_ai_agents.code%type
  );


  /*
   * Changes the status of an agent by ID
   * 
   * @param p_id      ID of the agent
   * @param p_status  New status: 'draft', 'active', or 'archived'
   */
  procedure change_status(
    p_id     in uc_ai_agents.id%type,
    p_status in uc_ai_agents.status%type
  );


  /*
   * Changes the status of an agent by code and version
   * 
   * @param p_code     Code of the agent
   * @param p_version  Version number
   * @param p_status   New status: 'draft', 'active', or 'archived'
   */
  procedure change_status(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type,
    p_status  in uc_ai_agents.status%type
  );


  /*
   * Creates a new version of an existing agent
   * 
   * @param p_code           Code of the existing agent
   * @param p_source_version Source version to copy from
   * @param p_new_version    New version number (if null, increments by 1)
   * 
   * @return id              The ID of the new agent version
   */
  function create_new_version(
    p_code           in uc_ai_agents.code%type,
    p_source_version in uc_ai_agents.version%type,
    p_new_version    in uc_ai_agents.version%type default null
  ) return uc_ai_agents.id%type;


  /*
   * Gets an agent by ID
   * 
   * @param p_id  ID of the agent
   * 
   * @return      The agent record
   */
  function get_agent(
    p_id in uc_ai_agents.id%type
  ) return uc_ai_agents%rowtype;


  /*
   * Gets an agent by code and version
   * 
   * @param p_code     Code of the agent
   * @param p_version  Version number (if null, returns the latest active version)
   * 
   * @return           The agent record
   */
  function get_agent(
    p_code    in uc_ai_agents.code%type,
    p_version in uc_ai_agents.version%type default null
  ) return uc_ai_agents%rowtype;


  -- ============================================================================
  -- Validation Functions
  -- ============================================================================

  /*
   * Validates that all agent_code references in workflow/orchestration configs exist
   * 
   * @param p_workflow_definition   JSON workflow definition
   * @param p_orchestration_config  JSON orchestration config
   * 
   * @return  t_validation_result with is_valid flag and error_reason if invalid
   */
  function validate_agent_references(
    p_workflow_definition  in clob default null,
    p_orchestration_config in clob default null
  ) return t_validation_result;


  /*
   * Checks if an agent is referenced by other agents
   * Raises an exception if the agent is referenced
   * 
   * @param p_agent_code  Code of the agent to check
   */
  procedure check_agent_not_referenced(
    p_agent_code in uc_ai_agents.code%type
  );


  /*
   * Validates a workflow definition JSON
   * 
   * @param p_workflow_definition  The JSON workflow definition to validate
   * 
   * @return  Validation result with is_valid flag and error_reason (if invalid)
   */
  function validate_workflow_definition(
    p_workflow_definition in clob
  ) return t_validation_result;


  /*
   * Validates an orchestration config JSON
   * 
   * @param p_orchestration_config  The JSON orchestration config to validate
   * 
   * @return  Validation result with is_valid flag and error_reason (if invalid)
   */
  function validate_orchestration_config(
    p_orchestration_config in clob
  ) return t_validation_result;


  /*
   * Validates the decision_config of a decision agent
   *
   * decision_config is a JSON object:
   *   provider        string, required. A provider that supports uc_ai.decide: openai, typesafe, openrouter or google
   *   model           string, optional. Null uses the default model of the provider
   *   state_template  string, required, not empty. The shared text state sent to the provider
   *   questions       object, required, at least one key. One entry per named question.
   *                   The rules for a question are checked by uc_ai.decide when the agent runs
   *   options         object, optional. The p_options of uc_ai.decide
   *   model_config    object, optional. Same keys as the model_config of a prompt profile
   *                   (credentials, base_url, ...), checked by uc_ai_settings.build_from_config
   * Any other key is not valid.
   *
   * @param p_decision_config  The JSON decision config to validate
   *
   * @return  Validation result with is_valid flag and error_reason (if invalid)
   */
  function validate_decision_config(
    p_decision_config in clob
  ) return t_validation_result;


  -- ============================================================================
  -- Workflow-Specific Functions
  -- ============================================================================

  /*
   * Creates a sequential workflow agent
   * 
   * @param p_code         Unique code for the workflow
   * @param p_description  Description of the workflow
   * @param p_agent_steps  JSON array of agent codes in execution order
   * @param p_status       Status: 'draft', 'active', or 'archived' (default 'draft')
   * 
   * @return id            The ID of the created workflow agent
   */
  function create_sequential_workflow(
    p_code        in uc_ai_agents.code%type,
    p_description in uc_ai_agents.description%type,
    p_agent_steps in json_array_t,
    p_status      in uc_ai_agents.status%type default c_status_draft
  ) return uc_ai_agents.id%type;


  /*
   * Creates a parallel workflow agent
   * 
   * @param p_code                 Unique code for the workflow
   * @param p_description          Description of the workflow
   * @param p_agent_steps          JSON array of agent codes to execute in parallel
   * @param p_aggregation_strategy Aggregation strategy: 'merge', 'array', 'first' (default 'merge')
   * @param p_status               Status: 'draft', 'active', or 'archived' (default 'draft')
   * 
   * @return id                    The ID of the created workflow agent
   */
  function create_parallel_workflow(
    p_code                 in uc_ai_agents.code%type,
    p_description          in uc_ai_agents.description%type,
    p_agent_steps          in json_array_t,
    p_aggregation_strategy in varchar2 default 'merge',
    p_status               in uc_ai_agents.status%type default c_status_draft
  ) return uc_ai_agents.id%type;


  -- ============================================================================
  -- Execution Hooks (generic extension point)
  -- ============================================================================

  /*
   * Registers a package that receives execution lifecycle callbacks around the
   * top-level of execute_agent. This is a general-purpose extension point
   * (budgeting, auditing, rate-limiting, ...); this package stays agnostic of
   * what the hook does.
   *
   * The hook package must implement:
   *
   *   procedure before_execution(
   *     p_agent_id    in number,     -- uc_ai_agents.id
   *     p_agent_code  in varchar2,   -- uc_ai_agents.code
   *     p_created_by  in varchar2,   -- coalesce(APEX user, DB user) of the caller
   *     p_apex_app_id in number,     -- APEX application id (null outside APEX)
   *     p_session_id  in varchar2    -- execution session id
   *   );
   *   -- Called before any execution row is created or tokens are spent.
   *   -- May RAISE to veto the execution (e.g. a budget hard-cap); the exception
   *   -- propagates out of execute_agent and no run happens.
   *
   *   procedure after_execution(
   *     p_exec_id       in number,   -- top-level uc_ai_agent_executions.id
   *     p_status        in varchar2, -- 'completed' or 'failed'
   *     p_input_tokens  in number,
   *     p_output_tokens in number
   *   );
   *   -- Called after the top-level execution finishes (success or failure).
   *   -- Best-effort: exceptions raised here are logged and swallowed so a
   *   -- completed run is never turned into a failure by the hook.
   *
   * The hook package MAY additionally implement (optional — a package without it
   * is detected and simply not called, so existing hooks keep working):
   *
   *   procedure before_tool_call(
   *     p_agent_id    in number,     -- uc_ai_agents.id (null if called standalone)
   *     p_agent_code  in varchar2,   -- uc_ai_agents.code (null if called standalone)
   *     p_tool_code   in varchar2,   -- uc_ai_tools.code about to be executed
   *     p_created_by  in varchar2,   -- coalesce(APEX user, DB user) of the caller
   *     p_session_id  in varchar2,   -- execution session id (null if standalone)
   *     p_apex_app_id in number      -- APEX application id (null outside APEX)
   *   );
   *   -- Called before EACH tool call inside a generate_text tool-calling loop
   *   -- (fired at the provider call sites, before provider-local error handling).
   *   -- May RAISE to veto the tool call mid-run; the exception propagates out of
   *   -- generate_text and stops the run. Fires for agent runs and standalone
   *   -- generate_text tool calls alike (context fields null in the latter).
   *
   *   procedure augment_system_prompt(
   *     pio_system_prompt in out nocopy clob  -- rendered profile system prompt (may be null)
   *   );
   *   -- Called after a prompt profile's system prompt template has been
   *   -- rendered (placeholders substituted), before the model call. May append
   *   -- to or rewrite the prompt (e.g. inject standing instructions); it may
   *   -- also set a prompt where the profile had none. Fires for every
   *   -- uc_ai_prompt_profiles_api.execute_profile call, which covers agent
   *   -- first turns (profile/orchestrator/workflow-nested agents); follow-up
   *   -- turns reuse the persisted system message from the conversation
   *   -- history, so an augmentation made on the first turn travels with the
   *   -- session. Standalone generate_text calls with a raw p_system_prompt are
   *   -- NOT augmented. Read uc_ai.get_exec_context inside the hook to know
   *   -- which agent is running (fields null outside an agent run). Dispatch is
   *   -- best-effort: errors are logged and swallowed and the prompt is used
   *   -- unchanged — this hook cannot veto a run.
   *
   * Resolution: if no override is set, the hook is auto-resolved by convention
   * to a VALID package named UC_AI_HOOK in the current schema (so simply
   * installing an extension that provides UC_AI_HOOK activates it, with no
   * per-session registration). Pass an explicit name to override the
   * convention; pass NULL to clear the override and fall back to the convention.
   *
   * @param p_package_name Hook package name (schema-qualified allowed). Null clears the override.
   */
  procedure set_execution_hook(p_package_name in varchar2 default null);

  /*
   * The hook package that UC AI calls in this session: the override of
   * set_execution_hook, or else a VALID package UC_AI_HOOK in the UC AI
   * schema. Null when there is none. A caller in another schema cannot see
   * that package in the data dictionary, so it can ask here before it
   * replaces the hook with an override.
   */
  function get_execution_hook return varchar2;

  /*
   * Fires the optional per-tool-call hook (before_tool_call) on the resolved hook
   * package, if that package implements it. Called by uc_ai_tools_api at each
   * provider tool-call site, immediately before a tool runs. Exceptions PROPAGATE
   * by design: a hook raising here (e.g. a rate-limit hard-cap) vetoes the tool
   * call and stops the run. No-ops when no hook is resolved or the hook package
   * does not implement before_tool_call.
   *
   * @param p_tool_code   uc_ai_tools.code about to be executed
   * @param p_agent_id    calling agent id (null if standalone generate_text)
   * @param p_agent_code  calling agent code (null if standalone generate_text)
   * @param p_created_by  caller (coalesced to the DB session user if unknown)
   * @param p_session_id  execution session id (null if standalone)
   * @param p_apex_app_id APEX application id (null outside APEX)
   */
  procedure fire_before_tool_hook(
    p_tool_code   in varchar2
  , p_agent_id    in number   default null
  , p_agent_code  in varchar2 default null
  , p_created_by  in varchar2 default null
  , p_session_id  in varchar2 default null
  , p_apex_app_id in number   default null
  );

  /*
   * Fires the optional system-prompt augmentation hook (augment_system_prompt)
   * on the resolved hook package, if that package implements it. Called by
   * uc_ai_prompt_profiles_api.execute_profile after the profile's system
   * prompt template has been rendered. Best-effort by design: hook errors are
   * logged and swallowed and the prompt is left unchanged, so a broken
   * augmenter can never fail a run. No-ops when no hook is resolved or the
   * hook package does not implement augment_system_prompt.
   *
   * @param pio_system_prompt  the rendered system prompt; the hook may modify it
   */
  procedure fire_augment_prompt_hook(
    pio_system_prompt in out nocopy clob
  );


  -- ============================================================================
  -- Agent Execution
  -- ============================================================================

  /*
   * Executes an agent by code
   *
   * @param p_agent_code        Code of the agent to execute
   * @param p_agent_version     Version number (null = latest active)
   * @param p_input_parameters  JSON input parameters
   * @param p_follow_up_message Follow-up message to continue an existing conversation (profile/orchestrator/handoff
   *                            agents; handoff agents resume with the agent that answered the previous turn)
   * @param p_session_id        Optional session ID for grouping executions (required when using p_follow_up_message)
   * @param p_parent_exec_id    Optional parent execution ID for nested calls
   * @param p_response_schema   Optional JSON schema for response validation (profile agents only)
   * @param p_files             Optional files (documents/images) to attach to the user message
   *                            (profile/orchestrator/decision agents only). Build with uc_ai_message_api.t_files.
   * @param p_extra_tool_tag    Engine-internal: extra tool tag merged into the profile's model
   *                            config (profile agents only; used for handoff transfer tools)
   * @param p_run_context       Name/value pairs bound to this run, e.g. {"document_id":"7"}.
   *                            Every tool in the run receives them under uc_ai.c_run_context_key,
   *                            they fill prompt placeholders the input parameters do not supply,
   *                            and the Pro memory layer can scope a store by one of the keys.
   *                            Inherited by every nested run. Bound to the session on the first
   *                            turn: a later turn can add a key but cannot change one.
   * @param p_prompt_addendum   Text appended to the rendered system prompt of this run, after a blank
   *                            line and after the MEMORY PROTOCOL block. Profile and orchestrator
   *                            agents only; any other agent type raises an error. Applied on the
   *                            first turn of a conversation only: a follow-up turn reuses the
   *                            system message of the stored history, so it ignores this parameter.
   *                            Null or empty text leaves the prompt unchanged.
   * @param p_provider_override Provider for this run only, instead of the provider of the prompt
   *                            profile. Profile and orchestrator agents only; any other agent type
   *                            raises an error. Not inherited by nested runs. On a follow-up turn,
   *                            the value passed on that call applies to that turn.
   * @param p_model_override    Model for this run only, instead of the model of the prompt profile.
   *                            Same rules as p_provider_override.
   * @param p_config_override   JSON object deep-merged over the model_config_json of the prompt
   *                            profile for this run only: nested objects merge key by key, an array
   *                            or a scalar in the override replaces the profile value. A key the
   *                            override does not name keeps the profile value. Same rules as
   *                            p_provider_override.

   * @param p_acting_user       User on whose behalf the run acts (top-level runs only; default: the
   *                            caller, that is the APEX user or else the database user). A nested run
   *                            inherits the acting user of the run it starts from and ignores this parameter.
   * @param p_approver          Name of the component that can answer an approval request of a tool in
   *                            this run, for example 'uc_ai_chat' (top-level runs only; default null:
   *                            nobody can). Never inherited: a nested run cannot ask for approval.
   *                            A label has 2 to 30 characters: a lower case letter, then lower case
   *                            letters, digits and underscores. The prefix uc_ai_ is reserved: only
   *                            'uc_ai_chat' and 'uc_ai_a2a' are accepted. Any other label raises an error.
   * @param p_approval_ttl_minutes Minutes that a new approval request of this run waits for a decision,
   *                            1 to 43200 (default null: 60). Top-level runs only, never inherited.
   *                            Any other value raises an error. The time that a call has to start after
   *                            an approval stays 60 minutes.
   *
   * @return                    JSON result object. When the run froze tool calls that wait for approval,
   *                            the member pending_approvals lists them: [{"approvalId","toolCode",
   *                            "expiresAt"}] (the status stays completed; no member when nothing waits).
   *                            The requests belong to the transaction of the caller: commit after
   *                            execute_agent, or a rollback deletes them.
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
  ) return json_object_t;


  /*
   * Executes an agent by ID
   *
   * @param p_agent_id          ID of the agent to execute
   * @param p_input_parameters  JSON input parameters
   * @param p_follow_up_message Follow-up message to continue an existing conversation (profile/orchestrator/handoff
   *                            agents; handoff agents resume with the agent that answered the previous turn)
   * @param p_session_id        Optional session ID for grouping executions (required when using p_follow_up_message)
   * @param p_parent_exec_id    Optional parent execution ID for nested calls
   * @param p_response_schema   Optional JSON schema for response validation (profile agents only)
   * @param p_files             Optional files (documents/images) to attach to the user message
   *                            (profile/orchestrator/decision agents only). Build with uc_ai_message_api.t_files.
   * @param p_extra_tool_tag    Engine-internal: extra tool tag merged into the profile's model
   *                            config (profile agents only; used for handoff transfer tools)
   * @param p_run_context       Name/value pairs bound to this run, e.g. {"document_id":"7"}.
   *                            Every tool in the run receives them under uc_ai.c_run_context_key,
   *                            they fill prompt placeholders the input parameters do not supply,
   *                            and the Pro memory layer can scope a store by one of the keys.
   *                            Inherited by every nested run. Bound to the session on the first
   *                            turn: a later turn can add a key but cannot change one.
   * @param p_prompt_addendum   Text appended to the rendered system prompt of this run, after a blank
   *                            line and after the MEMORY PROTOCOL block. Profile and orchestrator
   *                            agents only; any other agent type raises an error. Applied on the
   *                            first turn of a conversation only: a follow-up turn reuses the
   *                            system message of the stored history, so it ignores this parameter.
   *                            Null or empty text leaves the prompt unchanged.
   * @param p_provider_override Provider for this run only, instead of the provider of the prompt
   *                            profile. Profile and orchestrator agents only; any other agent type
   *                            raises an error. Not inherited by nested runs. On a follow-up turn,
   *                            the value passed on that call applies to that turn.
   * @param p_model_override    Model for this run only, instead of the model of the prompt profile.
   *                            Same rules as p_provider_override.
   * @param p_config_override   JSON object deep-merged over the model_config_json of the prompt
   *                            profile for this run only: nested objects merge key by key, an array
   *                            or a scalar in the override replaces the profile value. A key the
   *                            override does not name keeps the profile value. Same rules as
   *                            p_provider_override.

   * @param p_acting_user       User on whose behalf the run acts (top-level runs only; default: the
   *                            caller, that is the APEX user or else the database user). A nested run
   *                            inherits the acting user of the run it starts from and ignores this parameter.
   * @param p_approver          Name of the component that can answer an approval request of a tool in
   *                            this run, for example 'uc_ai_chat' (top-level runs only; default null:
   *                            nobody can). Never inherited: a nested run cannot ask for approval.
   *                            A label has 2 to 30 characters: a lower case letter, then lower case
   *                            letters, digits and underscores. The prefix uc_ai_ is reserved: only
   *                            'uc_ai_chat' and 'uc_ai_a2a' are accepted. Any other label raises an error.
   * @param p_approval_ttl_minutes Minutes that a new approval request of this run waits for a decision,
   *                            1 to 43200 (default null: 60). Top-level runs only, never inherited.
   *                            Any other value raises an error. The time that a call has to start after
   *                            an approval stays 60 minutes.
   *
   * @return                    JSON result object. When the run froze tool calls that wait for approval,
   *                            the member pending_approvals lists them: [{"approvalId","toolCode",
   *                            "expiresAt"}] (the status stays completed; no member when nothing waits).
   *                            The requests belong to the transaction of the caller: commit after
   *                            execute_agent, or a rollback deletes them.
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
  ) return json_object_t;


  /*
   * Runs an agent as a tool: the whole handler of a tool that delegates to
   * another agent. Register a tool with
   *
   *   p_function_call => 'return uc_ai_agents_api.run_agent_as_tool(''my_agent'', :parameters);'
   *
   * and the model can call that agent like any other tool. The function
   *   - takes the tool arguments as the input parameters of the agent,
   *   - hands the run context of the caller to the agent, without the reserved
   *     uc_ai.c_run_context_key entry the tool layer added,
   *   - joins the session of the caller and records the run as its child,
   *   - returns the final message as text, also when a response schema made it
   *     a JSON object,
   *   - returns a failed run as text instead of raising, so the calling model
   *     reads the error and can react to it.
   *
   * Outside an agent run - a tool of a plain generate_text call - there is no
   * session to join. "session_id" in the run context is then read as the
   * session to group the run with, so it is a reserved run-context key for a
   * handler that uses this function. p_session_id overrides both.
   *
   * A conversation-type agent returns no final_message, so it cannot be run
   * this way. Use a profile, workflow, orchestrator, or handoff agent.
   *
   * The agent code is baked into the one-line handler, and the tool layer reads
   * a colon there as a second bind variable. An agent reached this way must
   * therefore have a code without a colon.
   *
   * @param p_agent_code    Code of the agent to run
   * @param p_arguments     The tool arguments as JSON text (the tool's single bind)
   * @param p_agent_version Version number (null = latest active)
   * @param p_session_id    Session to group the run with (null = the session of
   *                        the caller, see above)
   * @return                The final message of the run, or the error as text
   */
  function run_agent_as_tool(
    p_agent_code    in uc_ai_agents.code%type,
    p_arguments     in clob,
    p_agent_version in uc_ai_agents.version%type default null,
    p_session_id    in varchar2 default null
  ) return clob;


  /*
   * Persists a mid-run state checkpoint for a running execution into
   * uc_ai_agent_executions.current_state.
   *
   * Commits in an autonomous transaction so running workflows can be monitored
   * from other sessions and failed/crashed runs keep their last known state.
   * Cleared automatically when the execution completes successfully.
   * Best-effort: never raises.
   *
   * @param p_exec_id       ID of the running execution
   * @param p_current_state Current workflow state (stored as a copy)
   * @param p_last_step     Optional marker of the last completed step
   */
  procedure checkpoint_execution(
    p_exec_id       in uc_ai_agent_executions.id%type,
    p_current_state in json_object_t,
    p_last_step     in varchar2 default null
  );


  -- ============================================================================
  -- Execution History
  -- ============================================================================

  /*
   * Gets the execution history with optional filters
   * 
   * @param p_session_id  Filter by session ID
   * @param p_agent_code  Filter by agent code
   * @param p_status      Filter by execution status
   * @param p_start_date  Filter by start date (from)
   * @param p_end_date    Filter by end date (to)
   * 
   * @return              Cursor with execution records
   */
  function get_execution_history(
    p_session_id in varchar2 default null,
    p_agent_code in uc_ai_agents.code%type default null,
    p_status     in varchar2 default null,
    p_start_date in timestamp default null,
    p_end_date   in timestamp default null
  ) return sys_refcursor;


  /*
   * Gets detailed information about a specific execution
   * 
   * @param p_execution_id  ID of the execution
   * 
   * @return                JSON object with execution details
   */
  function get_execution_details(
    p_execution_id in uc_ai_agent_executions.id%type
  ) return json_object_t;


  /*
   * Lists conversation sessions (one row per session_id) with maintained
   * aggregates (turn/message counts, summed token usage, last status/activity).
   * The conversation-level counterpart to get_execution_history.
   *
   * Includes the conversation title when one has been set (see set_session_title),
   * so the result is directly usable as a conversation list, and the end user's
   * feedback when any was given (see set_session_feedback), so quality can be
   * reported on alongside cost.
   *
   * @param p_agent_code  Filter by the session's root agent code
   * @param p_status      Filter by the session's latest status
   * @param p_created_by  Filter by the opening user
   * @param p_start_date  Filter by session start date (from)
   * @param p_end_date    Filter by session start date (to)
   *
   * @return              Cursor with one row per session
   */
  function list_sessions(
    p_agent_code in uc_ai_agents.code%type default null,
    p_status     in varchar2 default null,
    p_created_by in varchar2 default null,
    p_start_date in timestamp default null,
    p_end_date   in timestamp default null
  ) return sys_refcursor;


  /*
   * Returns the full, untrimmed message log of a session in conversation order
   * (one row per message content item).
   *
   * @param p_session_id  The session to read
   *
   * @return              Cursor with the ordered message rows. The last column,
   *                      tool_call_id, holds the provider tool call id on
   *                      tool_call and tool_result rows. It is unique only
   *                      within one execution_id.
   */
  function get_session_messages(
    p_session_id in varchar2
  ) return sys_refcursor;

end uc_ai_agents_api;
/
