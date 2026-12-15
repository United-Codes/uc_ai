create or replace package uc_ai_prompt_profiles_api 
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

  c_status_draft    constant uc_ai_prompt_profiles.status%type := 'draft';
  c_status_active   constant uc_ai_prompt_profiles.status%type := 'active';
  c_status_archived constant uc_ai_prompt_profiles.status%type := 'archived';

  /*
   * Creates a new prompt profile
   * 
   * @param p_code                    Unique code for the prompt profile
   * @param p_description             Description of the prompt profile
   * @param p_system_prompt_template  System prompt template with placeholders
   * @param p_user_prompt_template    User prompt template with placeholders
   * @param p_provider                AI provider (e.g., 'openai', 'anthropic')
   * @param p_model                   Model name (e.g., 'gpt-4', 'claude-3-opus')
   * @param p_model_config_json       Optional JSON configuration for model parameters
   * @param p_response_schema         Optional JSON schema for structured output
   * @param p_parameters_schema       Optional JSON schema defining expected parameters
   * @param p_version                 Version number (default 1)
   * @param p_status                  Status: 'draft', 'active', or 'archived' (default 'draft')
   * 
   * @return id                       The ID of the created prompt profile
   */
  function create_prompt_profile(
    p_code                    in uc_ai_prompt_profiles.code%type,
    p_description             in uc_ai_prompt_profiles.description%type,
    p_system_prompt_template  in uc_ai_prompt_profiles.system_prompt_template%type,
    p_user_prompt_template    in uc_ai_prompt_profiles.user_prompt_template%type,
    p_provider                in uc_ai_prompt_profiles.provider%type,
    p_model                   in uc_ai_prompt_profiles.model%type,
    p_model_config_json       in uc_ai_prompt_profiles.model_config_json%type default null,
    p_response_schema         in uc_ai_prompt_profiles.response_schema%type default null,
    p_parameters_schema       in uc_ai_prompt_profiles.parameters_schema%type default null,
    p_version                 in uc_ai_prompt_profiles.version%type default 1,
    p_status                  in uc_ai_prompt_profiles.status%type default c_status_draft
  ) return uc_ai_prompt_profiles.id%type;


  /*
   * Updates an existing prompt profile from a row
   *
   * Read the row with get_prompt_profile, change the columns you need, and pass
   * the row back. Columns you do not touch keep their value.
   *
   * The row is selected by its id. The columns code, version, and status are
   * not changed. Use change_status to change the status.
   *
   * @param p_profile  The prompt profile row (uc_ai_prompt_profiles%rowtype)
   */
  procedure update_prompt_profile(
    p_profile in uc_ai_prompt_profiles%rowtype
  );


  /*
   * Updates an existing prompt profile
   *
   * @deprecated Use update_prompt_profile(p_profile) with the row from
   *             get_prompt_profile. This overload writes every column it is
   *             given, and an omitted optional parameter sets its column to null.
   * 
   * @param p_id                      ID of the prompt profile to update
   * @param p_description             Description of the prompt profile
   * @param p_system_prompt_template  System prompt template with placeholders
   * @param p_user_prompt_template    User prompt template with placeholders
   * @param p_provider                AI provider
   * @param p_model                   Model name
   * @param p_model_config_json       Optional JSON configuration for model parameters
   * @param p_response_schema         Optional JSON schema for structured output
   * @param p_parameters_schema       Optional JSON schema defining expected parameters
   */
  procedure update_prompt_profile(
    p_id                      in uc_ai_prompt_profiles.id%type,
    p_description             in uc_ai_prompt_profiles.description%type,
    p_system_prompt_template  in uc_ai_prompt_profiles.system_prompt_template%type,
    p_user_prompt_template    in uc_ai_prompt_profiles.user_prompt_template%type,
    p_provider                in uc_ai_prompt_profiles.provider%type,
    p_model                   in uc_ai_prompt_profiles.model%type,
    p_model_config_json       in uc_ai_prompt_profiles.model_config_json%type default null,
    p_response_schema         in uc_ai_prompt_profiles.response_schema%type default null,
    p_parameters_schema       in uc_ai_prompt_profiles.parameters_schema%type default null
  );
  pragma deprecate(update_prompt_profile, 'update_prompt_profile with all columns is deprecated; pass a uc_ai_prompt_profiles%rowtype from get_prompt_profile instead');


  /*
   * Updates an existing prompt profile by code and version
   *
   * @deprecated Use update_prompt_profile(p_profile) with the row from
   *             get_prompt_profile. This overload writes every column it is
   *             given, and an omitted optional parameter sets its column to null.
   * 
   * @param p_code                    Unique code for the prompt profile
   * @param p_version                 Version number
   * @param p_description             Description of the prompt profile
   * @param p_system_prompt_template  System prompt template with placeholders
   * @param p_user_prompt_template    User prompt template with placeholders
   * @param p_provider                AI provider
   * @param p_model                   Model name
   * @param p_model_config_json       Optional JSON configuration for model parameters
   * @param p_response_schema         Optional JSON schema for structured output
   * @param p_parameters_schema       Optional JSON schema defining expected parameters
   */
  procedure update_prompt_profile(
    p_code                    in uc_ai_prompt_profiles.code%type,
    p_version                 in uc_ai_prompt_profiles.version%type,
    p_description             in uc_ai_prompt_profiles.description%type,
    p_system_prompt_template  in uc_ai_prompt_profiles.system_prompt_template%type,
    p_user_prompt_template    in uc_ai_prompt_profiles.user_prompt_template%type,
    p_provider                in uc_ai_prompt_profiles.provider%type,
    p_model                   in uc_ai_prompt_profiles.model%type,
    p_model_config_json       in uc_ai_prompt_profiles.model_config_json%type default null,
    p_response_schema         in uc_ai_prompt_profiles.response_schema%type default null,
    p_parameters_schema       in uc_ai_prompt_profiles.parameters_schema%type default null
  );
  pragma deprecate(update_prompt_profile, 'update_prompt_profile with all columns is deprecated; pass a uc_ai_prompt_profiles%rowtype from get_prompt_profile instead');


  /*
   * Deletes a prompt profile by ID
   * 
   * @param p_id  ID of the prompt profile to delete
   */
  procedure delete_prompt_profile(
    p_id in uc_ai_prompt_profiles.id%type
  );


  /*
   * Deletes a prompt profile by code and version
   * 
   * @param p_code     Unique code for the prompt profile
   * @param p_version  Version number
   */
  procedure delete_prompt_profile(
    p_code    in uc_ai_prompt_profiles.code%type,
    p_version in uc_ai_prompt_profiles.version%type
  );


  /*
   * Changes the status of a prompt profile
   * 
   * @param p_id          ID of the prompt profile
   * @param p_status      New status: 'draft', 'active', or 'archived'
   */
  procedure change_status(
    p_id         in uc_ai_prompt_profiles.id%type,
    p_status     in uc_ai_prompt_profiles.status%type
  );


  /*
   * Changes the status of a prompt profile by code and version
   * 
   * @param p_code        Unique code for the prompt profile
   * @param p_version     Version number
   * @param p_status      New status: 'draft', 'active', or 'archived'
   */
  procedure change_status(
    p_code       in uc_ai_prompt_profiles.code%type,
    p_version    in uc_ai_prompt_profiles.version%type,
    p_status     in uc_ai_prompt_profiles.status%type
  );


  /*
   * Creates a new version of an existing prompt profile
   * 
   * Creates a copy of the specified profile with a new version number.
   * The new version starts in 'draft' status.
   * 
   * @param p_code                    Code of the existing prompt profile
   * @param p_source_version          Source version to copy from
   * @param p_new_version             New version number (if null, increments by 1)
   * 
   * @return id                       The ID of the new prompt profile version
   */
  function create_new_version(
    p_code           in uc_ai_prompt_profiles.code%type,
    p_source_version in uc_ai_prompt_profiles.version%type,
    p_new_version    in uc_ai_prompt_profiles.version%type default null
  ) return uc_ai_prompt_profiles.id%type;


  /*
   * Gets a prompt profile by ID
   * 
   * @param p_id  ID of the prompt profile
   * 
   * @return      The prompt profile record
   */
  function get_prompt_profile(
    p_id in uc_ai_prompt_profiles.id%type
  ) return uc_ai_prompt_profiles%rowtype;


  /*
   * Gets a prompt profile by code and version
   * 
   * @param p_code     Unique code for the prompt profile
   * @param p_version  Version number (if null, returns the latest active version)
   * 
   * @return           The prompt profile record
   */
  function get_prompt_profile(
    p_code    in uc_ai_prompt_profiles.code%type,
    p_version in uc_ai_prompt_profiles.version%type default null
  ) return uc_ai_prompt_profiles%rowtype;


  /*
   * Renders a template the way a prompt profile renders its prompts: every
   * {name} placeholder is replaced with the value of the same key in
   * p_parameters (case-insensitive; numbers and booleans become text, an object
   * or array becomes its JSON text). A placeholder without a key raises
   * c_err_missing_placeholder, exactly as execute_profile does.
   *
   * @param p_template   Template text with {name} placeholders
   * @param p_parameters JSON object with the values; null counts as no values
   * @return             The rendered text
   */
  function render_template(
    p_template   in clob,
    p_parameters in json_object_t default null
  ) return clob;


  /*
   * Executes a prompt profile with parameter substitution
   * 
   * Replaces placeholders ({placeholder}) in system and user prompt templates
   * with values from the parameters JSON object. All substitutions are case-insensitive.
   * 
   * @param p_code                Code of the prompt profile to execute
   * @param p_version             Version number (if null, uses latest active version)
   * @param p_parameters          JSON object with key-value pairs for placeholder substitution
   * @param p_provider_override   Override the profile's provider setting
   * @param p_model_override      Override the profile's model setting
   * @param p_config_override     Override the profile's model_config_json setting
   * @param p_files               Optional files (documents/images) to attach to the user message
   * @param p_prompt_addendum     Optional text appended to the rendered system prompt, after a blank
   *                              line and after the MEMORY PROTOCOL block. Null or empty text leaves
   *                              the prompt unchanged.
   *
   * @return                      JSON object response from AI provider
   */
  function execute_profile(
    p_code              in uc_ai_prompt_profiles.code%type,
    p_version           in uc_ai_prompt_profiles.version%type default null,
    p_parameters        in json_object_t default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null,
    p_files             in uc_ai_message_api.t_files default null,
    p_prompt_addendum   in clob default null
  ) return json_object_t;


  /*
   * Executes a prompt profile by ID with parameter substitution
   * 
   * @param p_id                  ID of the prompt profile to execute
   * @param p_parameters          JSON object with key-value pairs for placeholder substitution
   * @param p_provider_override   Override the profile's provider setting
   * @param p_model_override      Override the profile's model setting
   * @param p_config_override     Override the profile's model_config_json setting
   * 
   * @return                      JSON object response from AI provider
   */
  function execute_profile(
    p_id                in uc_ai_prompt_profiles.id%type,
    p_parameters        in json_object_t default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    p_config_override   in json_object_t default null
  ) return json_object_t;

  /*
   * Deep-merges two JSON objects and returns a new object (neither input is
   * changed). Keys that only one side has are kept. When both sides have a key
   * and both values are objects, the objects merge key by key, recursively.
   * In every other case (scalar, array, null, or mixed types) the value of
   * p_override wins. A null input counts as an empty object.
   *
   * @param p_base      Base object (for example the model_config_json of a profile)
   * @param p_override  Object whose values win over the base
   * @return            New merged object
   */
  function merge_json_objects(
    p_base     in json_object_t,
    p_override in json_object_t
  ) return json_object_t;

  /*
   * Prepares a profile's context for conversation continuation
   *
   * Loads the profile, applies model configuration (reasoning, tools, etc.)
   * to global variables, and returns provider/model/response_schema via OUT params.
   * Used by agent execution to set up the environment before calling
   * generate_text with a pre-built messages array.
   *
   * @param p_code              Code of the prompt profile
   * @param p_version           Version number (if null, uses latest active version)
   * @param p_config_override   Override the profile's model_config_json setting
   * @param p_provider_override Override the profile's provider setting
   * @param p_model_override    Override the profile's model setting
   * @param po_provider         OUT: resolved provider
   * @param po_model            OUT: resolved model
   * @param po_response_schema  OUT: resolved response schema (if any)
   */
  procedure prepare_profile_context(
    p_code              in uc_ai_prompt_profiles.code%type,
    p_version           in uc_ai_prompt_profiles.version%type default null,
    p_config_override   in json_object_t default null,
    p_provider_override in uc_ai_prompt_profiles.provider%type default null,
    p_model_override    in uc_ai_prompt_profiles.model%type default null,
    po_provider         out uc_ai_prompt_profiles.provider%type,
    po_model            out uc_ai_prompt_profiles.model%type,
    po_response_schema  out json_object_t
  );

end uc_ai_prompt_profiles_api;
/
