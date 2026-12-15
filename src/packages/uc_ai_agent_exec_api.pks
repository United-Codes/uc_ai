create or replace package uc_ai_agent_exec_api 
  authid definer
as
  /*
   * UC AI Agent Execution API
   * 
   * Internal package for agent execution logic.
   * Contains functions to execute different agent patterns:
   * - Profile agents
   * - Workflow agents (sequential, loop, parallel)
   * - Orchestrator agents
   * - Handoff agents
   * - Conversation agents
   *
   * Copyright 2024 United Codes GmbH
   * SPDX-License-Identifier: MIT
   */


  -- ============================================================================
  -- Workflow Types
  -- ============================================================================

  c_workflow_sequential  constant varchar2(20 char) := 'sequential';
  c_workflow_conditional constant varchar2(20 char) := 'conditional';
  c_workflow_parallel    constant varchar2(20 char) := 'parallel';
  c_workflow_loop        constant varchar2(20 char) := 'loop';


  -- ============================================================================
  -- Workflow Step Types
  -- ============================================================================

  -- A step either delegates to an agent (default) or runs an inline PL/SQL snippet
  c_step_agent constant varchar2(20 char) := 'agent';
  c_step_plsql constant varchar2(20 char) := 'plsql';


  -- ============================================================================
  -- Default execution limits
  -- ============================================================================
  -- Fallbacks used when a workflow / orchestration config (and, for loops, the
  -- agent's max_iterations) does not specify its own limit.

  c_default_max_iterations constant pls_integer := 10;  -- loop workflows
  c_default_max_handoffs   constant pls_integer := 3;   -- handoff agents
  c_default_max_turns      constant pls_integer := 10;  -- conversation agents


  -- ============================================================================
  -- Conversation Modes
  -- ============================================================================

  c_conversation_round_robin constant varchar2(20 char) := 'round_robin';
  c_conversation_ai_driven   constant varchar2(20 char) := 'ai_driven';


  -- ============================================================================
  -- Session Constants
  -- ============================================================================

  -- Username of the synthetic APEX session created by create_apex_session_if_needed
  c_synthetic_apex_user constant varchar2(30 char) := 'UC_AI_AGENT_EXEC';


  -- ============================================================================
  -- Pattern Execution Functions
  -- ============================================================================

  /*
   * Executes a profile-type agent (wrapper around prompt profile)
   *
   * @param p_agent             Agent rowtype record
   * @param p_input_params      Input parameters for the agent
   * @param p_exec_id           Execution ID for tracking
   * @param p_response_schema   Optional JSON schema for response validation
   * @param p_follow_up_message Optional follow-up message for conversation continuation
   * @param p_session_id        Session ID (required for conversation continuation)
   * @param p_files             Optional files (documents/images) to attach to the user message
   * @param p_extra_tool_tag    Optional engine-supplied tool tag merged into the profile's
   *                            own model config (used by handoff agents to expose transfer tools)
   * @param p_run_context       Run context of this run (JSON object as a CLOB). Fills prompt
   *                            placeholders the input parameters do not supply.
   * @param p_prompt_addendum   Optional text appended to the rendered system prompt of the first
   *                            turn (ignored on a follow-up turn, which reuses the stored system message)
   * @param p_provider_override Optional provider for this run; replaces the provider of the prompt profile
   * @param p_model_override    Optional model for this run; replaces the model of the prompt profile
   * @param p_config_override   Optional JSON object deep-merged over the model_config_json of the
   *                            prompt profile (before the engine adds its tool tag and response schema)
   * @return JSON result from prompt profile execution
   */
  function execute_profile_agent(
    p_agent             in uc_ai_agents%rowtype,
    p_input_params      in json_object_t,
    p_exec_id           in uc_ai_agent_executions.id%type,
    p_response_schema   in json_object_t default null,
    p_follow_up_message in clob default null,
    p_session_id        in varchar2 default null,
    p_files             in uc_ai_message_api.t_files default null,
    p_extra_tool_tag    in varchar2 default null,
    p_run_context       in clob default null,
    p_prompt_addendum   in clob default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null
  ) return json_object_t;


  /*
   * Executes a decision-type agent: renders state_template with the input
   * parameters (and the run context, like a profile agent), asks the typed
   * questions through uc_ai_decisions.decide and returns the answers.
   *
   * The provider settings come from decision_config.model_config only. The
   * session globals (uc_ai.g_base_url, uc_ai.g_apex_web_credential, ...) are not
   * read and not changed, so a decision agent behaves the same in every
   * session. A credential or a base URL for the agent goes into model_config.
   *
   * Result (execute_agent adds execution_id, status and the other keys):
   *   final_message     JSON object: answers, warnings, model, provider_metadata
   *                     (provider_metadata only when the provider sent some).
   *                     A refused question stays {"type":"refused"} with no choice.
   *   usage             {prompt_tokens, completion_tokens}: the input_tokens and
   *                     output_tokens of the provider, which execute_agent records
   *   model, provider   the model the provider reports and the configured provider
   *   tool_calls_count  0
   * The raw provider response is not part of the result.
   *
   * @param p_agent        Agent rowtype record
   * @param p_input_params Input parameters; fill the {name} placeholders of state_template
   * @param p_exec_id      Execution ID for tracking
   * @param p_files        Optional files, sent with the state (images for OpenAI and
   *                       TypeSafe; images and PDF for Google; OpenRouter raises -20508)
   * @param p_run_context  Run context of this run (JSON object as a CLOB). Fills the
   *                       placeholders the input parameters do not supply.
   * @return JSON result of the decision
   */
  function execute_decision_agent(
    p_agent        in uc_ai_agents%rowtype,
    p_input_params in json_object_t,
    p_exec_id      in uc_ai_agent_executions.id%type,
    p_files        in uc_ai_message_api.t_files default null,
    p_run_context  in clob default null
  ) return json_object_t;


  /*
   * Executes a workflow-type agent
   *
   * @param p_agent        Agent rowtype record
   * @param p_input_params Input parameters for the workflow
   * @param p_session_id   Session ID for grouping executions
   * @param p_exec_id      Execution ID for tracking
   * @return JSON result from workflow execution
   */
  function execute_workflow_agent(
    p_agent          in uc_ai_agents%rowtype,
    p_input_params   in json_object_t,
    p_session_id     in varchar2,
    p_exec_id        in uc_ai_agent_executions.id%type
  ) return json_object_t;


  /*
   * Executes an orchestrator-type agent
   *
   * @param p_agent             Agent rowtype record
   * @param p_input_params      Input parameters for orchestration
   * @param p_session_id        Session ID for grouping executions
   * @param p_exec_id           Execution ID for tracking
   * @param p_follow_up_message Optional follow-up message for conversation continuation
   * @param p_files             Optional files (documents/images) to attach to the user message
   * @param p_run_context       Run context of this run (JSON object as a CLOB). Fills prompt
   *                            placeholders the input parameters do not supply.
   * @param p_prompt_addendum   Optional text appended to the rendered system prompt of the first
   *                            turn (ignored on a follow-up turn, which reuses the stored system message)
   * @param p_provider_override Optional provider for this run; replaces the provider of the orchestrator profile
   * @param p_model_override    Optional model for this run; replaces the model of the orchestrator profile
   * @param p_config_override   Optional JSON object deep-merged over the model_config_json of the
   *                            orchestrator profile (before the engine adds its tool tag and response schema)
   * @return JSON result from orchestration
   */
  function execute_orchestrator_agent(
    p_agent             in uc_ai_agents%rowtype,
    p_input_params      in json_object_t,
    p_session_id        in varchar2,
    p_exec_id           in uc_ai_agent_executions.id%type,
    p_follow_up_message in clob default null,
    p_files             in uc_ai_message_api.t_files default null,
    p_run_context       in clob default null,
    p_prompt_addendum   in clob default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null
  ) return json_object_t;


  /*
   * Executes a handoff-type agent
   *
   * @param p_agent             Agent rowtype record
   * @param p_input_params      Input parameters for handoff chain
   * @param p_session_id        Session ID for grouping executions
   * @param p_exec_id           Execution ID for tracking
   * @param p_follow_up_message Optional follow-up message: resumes the session
   *                            with the agent that answered the previous turn
   *                            (sticky active agent)
   * @return JSON result from handoff chain
   */
  function execute_handoff_agent(
    p_agent             in uc_ai_agents%rowtype,
    p_input_params      in json_object_t,
    p_session_id        in varchar2,
    p_exec_id           in uc_ai_agent_executions.id%type,
    p_follow_up_message in clob default null
  ) return json_object_t;


  /*
   * Executes a conversation-type agent
   *
   * @param p_agent        Agent rowtype record
   * @param p_input_params Input parameters for conversation
   * @param p_session_id   Session ID for grouping executions
   * @param p_exec_id      Execution ID for tracking
   * @return JSON result from conversation
   */
  function execute_conversation_agent(
    p_agent          in uc_ai_agents%rowtype,
    p_input_params   in json_object_t,
    p_session_id     in varchar2,
    p_exec_id        in uc_ai_agent_executions.id%type
  ) return json_object_t;


  -- ============================================================================
  -- Tool Registration (for Orchestrator pattern)
  -- ============================================================================

  /*
   * Registers a child agent as a tool.
   *
   * The tool handler is uc_ai_agents_api.run_agent_as_tool, which takes the
   * session and the parent execution from the context of the orchestrator run.
   * The parameters of the tool come from the input schema of the agent.
   *
   * The trigger uc_ai_tools_biu sets created_by and updated_by on the tool, on
   * its parameter rows and on its tag rows, so the caller does not give a user.
   *
   * The tool is written with uc_ai_tools_api.create_tool_from_schema, which
   * inserts. A p_tool_code that already exists therefore raises ORA-00001 on
   * the unique constraint uc_ai_tools_uk. For a setup script that runs more
   * than once, delete the tool first, or register it with
   * uc_ai_tools_api.merge_tool_from_schema and this handler:
   *   'return uc_ai_agents_api.run_agent_as_tool(''my_agent'', :parameters);'
   *
   * @param p_agent_code       Code of the agent to register
   * @param p_tool_tag         Tag to assign to the tool for identification
   * @param p_tool_code        Code of the tool. Null (the default) generates
   *                           <agent_code>_TOOL_<guid>, which the orchestrator
   *                           uses for a tool that lives for one run only.
   *                           A generated code makes the returned id the only
   *                           handle on the tool: a setup script that runs
   *                           twice then writes two tools with the same tag,
   *                           and the calling model sees the same specialist
   *                           twice under two names. Give a code of your own
   *                           for a tool that you keep.
   * @return Tool ID of the created tool
   */
  function register_agent_as_tool(
    p_agent_code       in varchar2,
    p_tool_tag         in varchar2,
    p_tool_code        in uc_ai_tools.code%type default null
  ) return uc_ai_tools.id%type;


  -- ============================================================================
  -- Transfer Requests (for Handoff pattern)
  -- ============================================================================
  -- Handoff agents expose dynamically registered transfer_to_<agent> tools to
  -- the currently active agent. The tool callback records the requested
  -- transfer here (keyed by the handoff wrapper's execution id so concurrent /
  -- nested handoff runs cannot cross-contaminate); after the agent's turn
  -- returns, execute_handoff_agent pops the request and switches agents.

  /*
   * Records a transfer request from a transfer_to_<agent> tool callback.
   * If a request already exists for the execution, the last one wins.
   *
   * @param p_handoff_exec_id Execution ID of the handoff wrapper
   * @param p_target_agent    Code of the agent to transfer to
   * @param p_context         Context summary the target agent receives
   * @param p_reason          Optional short reason for the transfer
   */
  procedure record_transfer_request(
    p_handoff_exec_id in uc_ai_agent_executions.id%type,
    p_target_agent    in uc_ai_agents.code%type,
    p_context         in clob,
    p_reason          in varchar2 default null
  );

  /*
   * Returns the pending transfer request for a handoff execution and clears
   * the slot. Returns null if no transfer was requested.
   *
   * @param p_handoff_exec_id Execution ID of the handoff wrapper
   * @return JSON object {target_agent, context} or null
   */
  function pop_transfer_request(
    p_handoff_exec_id in uc_ai_agent_executions.id%type
  ) return json_object_t;

  /*
   * Clears any pending transfer request for a handoff execution.
   *
   * @param p_handoff_exec_id Execution ID of the handoff wrapper
   */
  procedure clear_transfer_request(
    p_handoff_exec_id in uc_ai_agent_executions.id%type
  );


  /*
   * Creates a synthetic APEX session when the call runs outside APEX
   * (apex_application.g_instance is null, for example in a scheduler job).
   * Does nothing if an APEX session already exists, so a caller that creates
   * its own session before calling keeps full control.
   *
   * Creating a session runs the initialization code of the chosen
   * application. That can reset application contexts the caller set before.
   *
   * Choice of the application (always the lowest application ID):
   * - p_app_id given: exactly that application.
   * - A workspace is set in the DB session (apex_util.set_security_group_id):
   *   an application of that workspace.
   * - Otherwise: an application of any visible workspace except INTERNAL.
   *
   * @param p_app_id Optional application ID to create the session in
   * @throws c_err_apex_session if no matching application is visible
   */
  procedure create_apex_session_if_needed(
    p_app_id in number default null
  );

  /*
   * Returns the application ID that create_apex_session_if_needed uses.
   * Public so that the choice can be tested without creating a session.
   *
   * @param p_app_id Optional application ID, must be visible
   * @return Application ID
   * @throws c_err_apex_session if no matching application is visible
   */
  function choose_apex_session_app(
    p_app_id in number default null
  ) return number;

end uc_ai_agent_exec_api;
/
