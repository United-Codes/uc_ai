create or replace package uc_ai_chat_client
  authid definer
as

  -- ============================================================================
  -- UC AI Chat client tools
  --
  -- A client tool lets the model start a fixed action in the BROWSER of the chat
  -- user (refresh a region, go to a page, show a message, ...) without the model
  -- writing any JavaScript. The tool is a normal row of uc_ai_tools with
  -- execution_target = 'client'. Its function body does not do the action. It only
  -- checks the arguments. After the turn, the browser runs the action.
  --
  -- THE POLICY
  -- Which client tools a chat may use, and with which values, is decided by rows
  -- of uc_ai_chat_client_policy (allow_tool / revoke_tool), never by the model or
  -- the browser. AI_SEND_MESSAGE copies the rows that apply to the current app and
  -- page into uc_ai_chat_messages.client_tools of the user row (policy_snapshot):
  --
  --   {"apex_navigate":["10","ORDERS"],"apex_show_message":[],"acme_chart":[]}
  --
  -- A key is an enabled tool. The array holds the allowed values (page ids or
  -- aliases, item names, region static ids). An empty array means "tool on, no
  -- values". For a tool that needs a value, an empty array means that no call can
  -- succeed. The snapshot only holds ACTIVE client tools. A turn that reads the
  -- snapshot is not changed by a later change of the policy rows.
  --
  -- THE GATE
  -- is_tool_enabled tells if a client tool may be offered to the model and run in
  -- the current turn. It fails closed: true only when exactly one user row of the
  -- session has turn_status = 'processing', that row's snapshot holds the tool,
  -- and the running execution is a top-level one (parent_execution_id is null).
  -- Any error gives false. Two parallel turns of one session give false, because
  -- the package cannot tell which snapshot belongs to the call.
  --
  -- THE VALIDATION
  -- validate_call checks the arguments of a call against the snapshot. It never
  -- raises: a bad call gives a reason text that the model gets back, so it can
  -- retry. The reason lists the allowed values (at most 20). Built-in tools:
  --
  --   apex_refresh_region  region: ^[A-Za-z][A-Za-z0-9_-]{0,254}$, in the allow-list
  --   apex_navigate        page: a page id or alias, only A-Z a-z 0-9 _ -, compared
  --                        after upper(), in the allow-list. NEVER a URL: a value
  --                        with ':' '/' '.' or white space is rejected.
  --   apex_set_item        item: only A-Z a-z 0-9 _, at most 255 characters,
  --                        compared after upper(), in the allow-list.
  --                        value: text or number, at most 4000 characters
  --   apex_show_message    text: 1 to 500 characters after control characters are
  --                        removed (clean_message_text). type: success (default)
  --                        or error. A builder must apply the same default.
  --
  -- The value checks run on the raw text BEFORE upper(), so a letter whose upper
  -- case is an ASCII letter (for example the dotless i) cannot pass.
  -- A client tool that is not a built-in has no check in this package (the result
  -- is null): its own function body validates its arguments.
  --
  -- THE ACTIONS OF A TURN
  -- The tool body only validates and answers "queued". After the run,
  -- uc_ai_chat.execute_agent_job calls store_actions. It reads the tool calls of
  -- the turn (uc_ai_chat_widgets.turn_tool_calls), lets build_action_list decide
  -- which calls become actions, and writes one row of uc_ai_chat_client_actions for
  -- each. build_action_list keeps a call only when ALL of these hold:
  --
  --   - its tool is a client tool (the name is matched case-insensitive, a
  --     provider prefix like "functions." is ignored);
  --   - its output is JSON with status "queued";
  --   - the snapshot of the turn still allows it: a built-in call is validated
  --     again with validate_call, a custom tool needs its code as key in the
  --     snapshot;
  --   - nothing went wrong while the payload was built (see below).
  --
  -- The payload of an action holds the canonical keys only. The model's text is
  -- never passed on as it is:
  --
  --   apex_refresh_region  {"region"}
  --   apex_navigate        {"page"} upper case, as validate_call compared it
  --   apex_set_item        {"item"} upper case, {"value"} as text
  --   apex_show_message    {"text"} after clean_message_text, {"type"} with the
  --                        default success
  --   custom client tool   only the parameters that the tool declares at the top
  --                        level (uc_ai_tool_parameters without parent). "_ctx" is
  --                        never sent.
  --
  -- A custom tool may declare a parameter data_source. When the call gives it the
  -- value "tool:<tool_name>", the builder resolves it with
  -- uc_ai_chat_widgets.resolve_source and puts the rows in the top level member
  -- "data" of the action. data_source itself is not sent. The rows must be at
  -- most c_max_data_rows objects with scalar cells only (string, number, boolean
  -- or null). When the value is not "tool:<name>" or the rows do not fit, the whole
  -- action is dropped. A data_source that is missing or null gives no data.
  --
  -- Limits (a dropped action is logged, the turn never fails). The model has been
  -- told "queued" already, so a drop is only visible in the log:
  --
  --   - at most c_max_actions actions for one turn, the first ones in call order;
  --   - one action at most c_max_payload_bytes bytes;
  --   - at most ONE apex_navigate: the last one wins, and it is ALWAYS the last
  --     action of the list, because it leaves the page.
  --
  -- One element of the list: {"name":<code of the tool>,"toolCallId":...,
  -- "args":{...},"data":[...]}. toolCallId is missing when the provider gave none.
  -- data is missing when no data_source was resolved.
  --
  -- A second store_actions call for the same user message writes nothing and leaves
  -- the first set as it is (a turn runs once). It does not raise.
  --
  -- REGISTRATION
  -- register_builtin_tools adds or updates the four built-in tools as client tools
  -- (tag apex_client). src/post-scripts/register_client_tools.sql calls it on every
  -- install and upgrade. A tool is offered to the model only in a chat turn whose
  -- policy enables it (see THE GATE).
  --
  -- ERROR CODE
  -- -20910  allow_tool / revoke_tool got a wrong tool or value. The code is not
  --         used anywhere else in the repository (checked when this package was
  --         added). Widgets use -20901, agents -20011 to -20023, core -20301 to
  --         -20305.
  -- ============================================================================

  -- Seconds after the end of a turn during which the browser may still claim an
  -- action of that turn.
  c_action_ttl_seconds constant pls_integer := 600;

  -- Built-in client tools (registered by src/post-scripts/register_client_tools.sql).
  c_tool_refresh_region constant varchar2(30 char) := 'apex_refresh_region';
  c_tool_navigate       constant varchar2(30 char) := 'apex_navigate';
  c_tool_set_item       constant varchar2(30 char) := 'apex_set_item';
  c_tool_show_message   constant varchar2(30 char) := 'apex_show_message';

  -- Limits of the actions of one turn (see THE ACTIONS OF A TURN).
  c_max_actions       constant pls_integer := 10;
  c_max_payload_bytes constant pls_integer := 262144;
  c_max_data_rows     constant pls_integer := 500;

  c_max_message_length constant pls_integer := 500;
  c_max_item_value     constant pls_integer := 4000;

  -- At most this many allowed values are named in a rejection reason.
  c_max_listed_values constant pls_integer := 20;

  /**
   * Allows a client tool for the chat of an app (and a page). Does not commit.
   * Calling it again with the same arguments changes nothing.
   *
   * @param p_app_id     APEX application id.
   * @param p_tool_code  Code of an existing client tool (execution_target = 'client').
   * @param p_value      Value the tool may use: a page id or alias (apex_navigate),
   *                     an item name (apex_set_item) or a region static id
   *                     (apex_refresh_region). Required for these three tools,
   *                     not allowed for apex_show_message. Optional for a custom
   *                     client tool. The value is stored upper case for the page
   *                     and item tools, as given for the others.
   * @param p_page_id    Page of the app. Null = every page of the app.
   */
  procedure allow_tool(
    p_app_id    in number,
    p_tool_code in varchar2,
    p_value     in varchar2 default null,
    p_page_id   in number   default null
  );

  /**
   * Removes policy rows. Does not commit. A row that does not exist is no error.
   * The arguments have the same meaning as in allow_tool, except: a null p_value
   * removes EVERY value of the tool in that app and page scope (a null p_page_id
   * only reaches the rows that apply to every page).
   */
  procedure revoke_tool(
    p_app_id    in number,
    p_tool_code in varchar2,
    p_value     in varchar2 default null,
    p_page_id   in number   default null
  );

  /**
   * The policy snapshot for one app and page: a JSON object that maps the code of
   * each ACTIVE client tool to its list of allowed values. Rows with a null page
   * apply to every page.
   *
   * @return The JSON object, or null when no client tool is enabled.
   */
  function policy_snapshot(
    p_app_id  in number,
    p_page_id in number
  ) return clob;

  /**
   * Is a client tool enabled in the turn that runs now? See THE GATE above.
   * Never raises.
   */
  function is_tool_enabled(
    p_tool_code in varchar2
  ) return boolean;

  /**
   * Removes the control characters (also line breaks and tabs) from a text. The
   * show message action runs this on the model's text.
   */
  function clean_message_text(
    p_text in varchar2
  ) return varchar2;

  /**
   * Checks the arguments of a call against the snapshot of the current turn
   * (read the same way as is_tool_enabled does). Never raises.
   *
   * @param p_tool_code  Tool code.
   * @param p_arguments  The arguments the model gave, a JSON object.
   * @return Null when the call is valid (also for a custom client tool), else the
   *         reason, in words for the model.
   */
  function validate_call(
    p_tool_code in varchar2,
    p_arguments in clob
  ) return varchar2;

  /**
   * Like validate_call, but checks against the policy you pass. Pure: it reads no
   * table and no package state. A null or invalid policy, or a policy without the
   * tool, rejects every call of a built-in tool.
   *
   * @param p_policy  A snapshot as policy_snapshot returns it.
   */
  function validate_call(
    p_tool_code in varchar2,
    p_arguments in clob,
    p_policy    in clob
  ) return varchar2;

  /**
   * Decides which tool calls of a turn become actions for the browser, and in
   * which form. See THE ACTIONS OF A TURN. Writes nothing: it reads uc_ai_tools
   * and uc_ai_tool_parameters to learn the execution target and the declared
   * parameters of a tool. Never raises: a call that cannot be handled is dropped
   * and logged.
   *
   * @param p_tool_calls  The calls of the turn in call order, as
   *                      uc_ai_chat_widgets.turn_tool_calls returns them.
   * @param p_policy      The snapshot of the turn (policy_snapshot). Null or
   *                      invalid: no action.
   * @return The actions in the order the browser runs them, an empty array when
   *         there are none.
   */
  function build_action_list(
    p_tool_calls in json_array_t,
    p_policy     in clob
  ) return json_array_t;

  /**
   * Builds the actions of a turn and stores them in uc_ai_chat_client_actions,
   * with seq 1 to n in the order of build_action_list. Does not commit: the caller
   * commits with the rest of the turn, or rolls back. Never raises: an error is
   * logged and the rows of this call are removed again. Does nothing when
   * p_policy or p_execution_id is null, or when the user message has actions
   * already.
   *
   * @param p_user_msg_id   The user row of the turn (uc_ai_chat_messages.id).
   * @param p_session_id    Chat session.
   * @param p_execution_id  Agent execution of the turn.
   * @param p_policy        The snapshot of the turn.
   * @param p_created_by    User of the chat.
   */
  procedure store_actions(
    p_user_msg_id  in number,
    p_session_id   in varchar2,
    p_execution_id in number,
    p_policy       in clob,
    p_created_by   in varchar2
  );

  /**
   * Adds or updates the four built-in client tools (apex_refresh_region,
   * apex_navigate, apex_set_item, apex_show_message). It uses
   * uc_ai_tools_api.merge_tool_from_schema, so it is safe to call again: the rows
   * keep their ids. Does not commit.
   */
  procedure register_builtin_tools;

end uc_ai_chat_client;
/
