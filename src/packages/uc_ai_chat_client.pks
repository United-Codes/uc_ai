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
  -- For a CUSTOM client tool the values have another meaning: they are the codes of
  -- the tools whose output its data_source may read (allow_tool(app, 'acme_chart',
  -- 'get_sales')). allow_tool accepts only the code of an active tool, so a typo
  -- raises -20910. The code is stored as the tool table spells it. A custom tool
  -- without a value works, but then it can not use a data_source. See THE ACTIONS
  -- OF A TURN.
  --
  -- THE GATE
  -- is_tool_enabled tells if a client tool may be offered to the model and run in
  -- the current turn. It fails closed: true only when exactly one user row of the
  -- session has turn_status = 'processing', that row's snapshot holds the tool,
  -- and the running execution is a top-level one (parent_execution_id is null).
  -- Any error gives false. Two parallel turns of one session give false, because
  -- the package cannot tell which snapshot belongs to the call.
  --
  -- uc_ai_tools_api applies the gate twice: when it builds the tool list, and
  -- again for each call (is_tool_offered). The gate can close in the middle of a
  -- turn (the user sends a second message). A call for a closed gate is a call for
  -- a tool that was not offered: the validator does not run, the before_tool_call
  -- hook does not fire, and the model gets the error result
  -- {"error":"The tool <code> is not available anymore. Do not call it again."}.
  -- The run goes on. Nothing raises.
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
  --   - the tool is active (active = 1);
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
  --                        never sent. A declared parameter of type object or array
  --                        is copied WHOLE: keys in it that the tool does not
  --                        declare reach the browser too. The JavaScript of the
  --                        tool must read only the keys it knows. Nothing filters
  --                        nested values.
  --
  -- A custom tool may declare a parameter data_source. When the call gives it the
  -- value "tool:<tool_name>", the builder resolves it with
  -- uc_ai_chat_widgets.resolve_source and puts the rows in the top level member
  -- "data" of the action. data_source itself is not sent. The rows must be at
  -- most c_max_data_rows objects with scalar cells only (string, number, boolean
  -- or null). The policy values of the custom tool are the allow-list of source
  -- tools: the name after "tool:" must be one of them (compared case-insensitive,
  -- a provider prefix like "functions." is ignored). A tool without values can use
  -- no data_source. Without this rule the model could send the output of any tool
  -- of the turn to the browser, also when show_tools is off. When the value is not
  -- "tool:<name>", the tool is not allowed or the rows do not fit, the whole action
  -- is dropped. A data_source that is missing or null gives no data.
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
  -- THE BROWSER CONTRACT (fetch and claim)
  -- The browser gets the actions with the normal message polling
  -- (AI_FETCH_MESSAGES). write_actions adds the member "clientActions" to the
  -- "turn" object, and only when ALL of these hold: the call has a cursor (it is
  -- not the initial load), the direction is "newer", and the status of the turn
  -- is "done". The initial load and every page of older history never get
  -- actions. Only the actions of the NEWEST user message of the session are served
  -- and can be claimed (write_actions and claim_action check it): when the user
  -- sends a new message, the actions of the older turns are gone. The member lists only actions that are not claimed and not older
  -- than c_action_ttl_seconds. When there is no such action the member is ABSENT,
  -- not an empty array: the browser treats an absent member as "nothing to do".
  --
  --   "turn":{"userMessageId":4711,"status":"done","clientActions":[
  --     {"actionId":812,"seq":1,"name":"apex_refresh_region","args":{"region":"orders"}},
  --     {"actionId":814,"seq":3,"name":"acme_show_chart","args":{"title":"Sales"},
  --      "data":[{"month":"Jan","total":1200}]},
  --     {"actionId":815,"seq":4,"name":"apex_navigate","args":{"page":"ORDERS"},
  --      "url":"f?p=107:ORDERS:1234"}]}
  --
  -- "data" is present only when the action has rows. "url" is present only for
  -- apex_navigate. It is built at fetch time with apex_page.get_url from the page
  -- value that validate_call accepted, never from other text of the model. The
  -- url is built only in a live APEX session (outside one, apex_page.get_url gives
  -- a url without application and session instead of an error) and only for a
  -- page that exists in the application, as page id or alias. When the url cannot
  -- be built the action is left out and logged: the fetch does not fail and the
  -- browser sees no action to claim. The action stays unclaimed until it expires.
  --
  -- The browser claims an action with the ajax method AI_CLAIM_ACTION (x02 =
  -- session id, x03 = action id). The reply is {"claimed":true} or
  -- {"claimed":false,"reason":<reason>}. claim_action returns the reason:
  --
  --   null             the caller has claimed the action: it MAY run it now
  --   already_claimed  an earlier call claimed it (a second tab, a retry)
  --   expired          it is older than c_action_ttl_seconds
  --   not_found        no action of this user in this session has the id, or
  --                    the id is no number, or the turn is not "done" (the
  --                    package does not tell what the status of a turn is)
  --
  -- The claim is ONE update statement, so two calls at the same time cannot both
  -- succeed. A claim of an action of another user or session is never told
  -- apart from an id that does not exist. A caller that is not the owner of
  -- the session gets the error -20002 (assert_session_owner of uc_ai_chat).
  --
  -- KNOWN LIMITATION (v1)
  -- An action is not tied to the page that sent the message. A second tab or
  -- window of the same user and session, on another page, gets the same
  -- clientActions with the polling and can claim the action first. The page
  -- (an item name, a region) may not exist there or may be the wrong one. The rule
  -- below is the only protection: a page acts only for the message it sent.
  --
  -- RULES FOR THE BROWSER (apex-chat)
  --   - Act only for a userMessageId that this page sent in its own lifetime. A
  --     second tab on another page must NOT act and must NOT claim.
  --   - Run the actions in seq order, after the answer is shown.
  --   - Check that a handler for the action name exists BEFORE the claim. No
  --     handler: do not claim and let the action expire.
  --   - Claim first. Run the action only when the reply is {"claimed":true}.
  --   - show_message: the text is plain text, never HTML.
  --   - apex_set_item: the value is NOT cleaned here beyond the limit of 4000
  --     characters. The browser must set it with apex.item(<name>).setValue on a
  --     normal item, and must never render it as HTML (no innerHTML, no
  --     apex.message with markup).
  --   - apex_navigate: only when "url" is present and it has the same origin as
  --     the page.
  --   - apex_set_item and apex_refresh_region: skip the action when the item or
  --     region is not on the page.
  --   - A custom tool is registered in the browser by its name. Never write a
  --     generic dispatcher like apex.item(data.item): that rebuilds run_js.
  --
  -- THE BROWSER CONTRACT FOR APPROVALS (tool approval, see uc_ai_tool_approval)
  -- A tool call that needs the approval of the user does not run. The model tells
  -- the user that it waits, and the turn ends. The browser shows the request as a
  -- card and sends the decision. The decision starts a NEW turn (the resume turn)
  -- that runs the call and hands the real result to the model.
  --
  -- 1. The requests. AI_FETCH_MESSAGES adds the member "approvals" at the TOP LEVEL
  --    of the response, next to "turn" (not inside it). write_approvals writes it.
  --    It is written on the initial load (no cursor) and on every poll with the
  --    direction "newer", the live end of the conversation. A page of older history
  --    never gets it. The member lists only requests that are pending and not
  --    expired, of THIS session and THIS user (uc_ai_tool_approval.
  --    pending_approvals, approver "uc_ai_chat" only). When there is none, the
  --    member is ABSENT, not an empty array. A request that the user decides, or
  --    that expires, is gone from the next fetch.
  --
  --      "approvals":[{"approvalId":17,
  --                    "toolCode":"send_invoice",
  --                    "toolDescription":"Sends the invoice of an order by mail.",
  --                    "arguments":"{\"invoice_id\":42}",
  --                    "createdAt":"2026-11-02T10:15:00+00:00",
  --                    "expiresAt":"2026-11-02T11:15:00+00:00"}]
  --
  --    "toolDescription" is the text of the developer (uc_ai_tools.description) at
  --    the time of the fetch. It is absent when the tool has none. "arguments" is a
  --    STRING: the frozen arguments exactly as the model sent them. The two times
  --    are ISO 8601 with the UTC offset of the database host (like "messageDate").
  --
  -- 2. The user row of a resume turn. In the message list, the user row of a resume
  --    turn has the member "approvalId" (the request that started the turn). The
  --    member is absent on every other row.
  --
  -- 3. The decision. The ajax methods AI_APPROVE and AI_DENY (x02 = session id,
  --    x03 = approval id). The user is the APP_USER of the request, never a
  --    parameter: nothing but the two ids comes from the browser.
  --
  --      {"decided":true,"decision":"approved","userMessageId":4712,"turnStatus":"pending"}
  --      {"decided":true,"decision":"denied","userMessageId":4712,"turnStatus":"pending"}
  --      {"decided":true,"decision":"approved","turnStatus":"error"}
  --      {"decided":false,"reason":"not_found" | "already_decided" | "expired" | "turn_running"
  --                               | "forbidden" | "agent_mismatch"}
  --
  --    "decided":true with "userMessageId": the decision is stored and the resume
  --    turn is queued. The browser polls like after AI_SEND_MESSAGE. The text of
  --    the user row is fixed ("I approved call #17 of tool send_invoice. ..."), the
  --    browser shows it as the message of the user.
  --    "decided":true with "turnStatus":"error" and no userMessageId: the decision
  --    is stored, but the resume turn could not be queued. The next turn of the
  --    session applies the decision anyway (the call runs in that turn, when it was
  --    approved). The browser should say so and let the user send a message.
  --    "decided":false: nothing changed. not_found: no request of this user in this
  --    session has the id (also a request of somebody else, an id that is no number,
  --    a session without messages). already_decided: a decision exists already.
  --    expired: the request is older than uc_ai_tool_approval.c_ttl_minutes.
  --    turn_running: the newest turn of the session is still pending or processing.
  --    The request stays pending: the user can decide when the turn is done.
  --    forbidden: the user is not the owner of the session (the other methods raise
  --    -20002 for it). agent_mismatch: the region is configured for another agent
  --    than the one of the session (AI_SEND_MESSAGE raises -20005 for it). Both are
  --    answers and not errors, because an APEX error handler may rewrite the text of
  --    an ORA error, and the browser could not tell them from other failures.
  --
  -- KNOWN LIMITATIONS (approvals; the full text is in uc_ai_tool_approval)
  --   - Two tabs that decide different requests at the same moment start two resume
  --     turns. The client tool gate (exactly one processing turn) then hides the
  --     client tools in both turns, each approved client call is marked failed, and
  --     the apply_decisions of one turn may run the approved call of the other.
  --   - A resume job that is killed leaves its execution and its request
  --     "running". No sweeper ends them: the model keeps seeing approval_pending
  --     until the request expires.
  --   - A resume turn that is cancelled before the job claims it, or whose job
  --     never runs, makes its request "failed" (AI_CANCEL, the job, and the sweep of
  --     orphaned turns call uc_ai_tool_approval.cancel_approval): the call does not
  --     run later. A request that a run already claimed is not touched.
  --
  -- RULES FOR THE BROWSER (approvals)
  --   - Show the card from toolCode, toolDescription and the RAW text of
  --     "arguments", as plain text (never HTML, never parsed into friendly words).
  --     Never show text of the model in the card: it can be wrong or hostile.
  --   - Disable the approve and deny buttons while a turn runs (turn status pending
  --     or processing). The server refuses with turn_running anyway.
  --   - Send only the session id and the approval id. A card for an id that the
  --     fetch no longer returns is removed.
  --   - After a reply with "userMessageId", poll for that turn. Client actions of
  --     the resume turn belong to that user message and follow the rules above.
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

  -- The approver that the chat passes to a run (p_approver of execute_agent). A run
  -- of the chat has somebody who can ask the user, so a tool that needs approval
  -- is frozen and waits. Rows of another approver are not shown to the browser and
  -- AI_APPROVE does not decide them.
  c_approver constant varchar2(30 char) := 'uc_ai_chat';

  -- Seconds after the end of a turn during which the browser may still claim an
  -- action of that turn. The age is measured from created_at, with
  -- cast(systimestamp as timestamp): created_at is a plain TIMESTAMP that holds
  -- the clock of the database host. A comparison with systimestamp itself would
  -- read it in the SESSION time zone, and a session in another zone than the
  -- database (a client in Europe/Berlin, a database in GMT) would see every action
  -- as expired, or as valid for hours too long.
  c_action_ttl_seconds constant pls_integer := 600;

  -- Reasons that claim_action returns (see THE BROWSER CONTRACT).
  c_claim_already_claimed constant varchar2(20 char) := 'already_claimed';
  c_claim_expired         constant varchar2(20 char) := 'expired';
  c_claim_not_found       constant varchar2(20 char) := 'not_found';

  -- Built-in client tools (registered by src/post-scripts/register_client_tools.sql).
  c_tool_refresh_region constant varchar2(30 char) := 'apex_refresh_region';
  c_tool_navigate       constant varchar2(30 char) := 'apex_navigate';
  c_tool_set_item       constant varchar2(30 char) := 'apex_set_item';
  c_tool_show_message   constant varchar2(30 char) := 'apex_show_message';
  -- Not an action: the browser shows the questions as a card (see write_questions).
  c_tool_ask_user       constant varchar2(30 char) := 'ask_user';

  -- Limits of the actions of one turn (see THE ACTIONS OF A TURN).
  c_max_actions       constant pls_integer := 10;
  c_max_payload_bytes constant pls_integer := 262144;
  c_max_data_rows     constant pls_integer := 500;

  c_max_message_length constant pls_integer := 500;
  c_max_item_value     constant pls_integer := 4000;

  -- Limits of one ask_user call.
  c_max_questions       constant pls_integer := 4;
  c_min_options         constant pls_integer := 2;
  c_max_options         constant pls_integer := 6;
  c_max_question_length constant pls_integer := 300;
  c_max_option_length   constant pls_integer := 100;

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
   *                     not allowed for apex_show_message. For a custom client
   *                     tool it is optional and, when given, the code of an
   *                     ACTIVE tool that its data_source may read (a wrong code
   *                     raises -20910). The value is stored upper case for the page
   *                     and item tools, as the tool table spells it for a custom
   *                     tool, as given for the others.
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
   * with seq 1 to n in the order of build_action_list. The calls of the turn are the
   * calls that an approval resumed in this turn (uc_ai_tool_approval.executed_calls,
   * first: they ran before the model call) followed by the calls of the message log
   * (uc_ai_chat_widgets.turn_tool_calls). The rules of build_action_list apply to
   * both, so a resumed call becomes an action only when its output says "queued". Does not commit: the caller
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
   * Writes the member "clientActions" (an array) into the apex_json output that is
   * open now. The caller has an open object (the "turn" object of
   * AI_FETCH_MESSAGES). See THE BROWSER CONTRACT. It writes the actions of one
   * user message that are not claimed, that are not older than
   * c_action_ttl_seconds and whose turn has the status "done", in seq order.
   * Nothing is written when there is no such action. It never raises. Before it
   * writes anything it builds every element in memory: an action whose payload
   * cannot be read, or an apex_navigate whose url cannot be built, is left out
   * and logged.
   *
   * Needs a live APEX session for the url of apex_navigate: without one every
   * apex_navigate action is left out.
   *
   * @param p_user_msg_id  The user row of the turn.
   * @param p_user         The APP_USER of the caller (uc_ai_chat_client_actions.created_by).
   */
  procedure write_actions(
    p_user_msg_id in number,
    p_user        in varchar2
  );

  /**
   * Writes the member "approvals" (an array) into the apex_json output that is
   * open now: the pending, unexpired requests of this session and user, see THE
   * BROWSER CONTRACT FOR APPROVALS. The caller has an open object (the response of
   * AI_FETCH_MESSAGES) and calls this at its top level. Nothing is written when
   * there is no request. It never raises. The elements are built in memory before
   * the first apex_json call, and anything that is open after a write error is
   * closed again, so the response stays valid JSON.
   *
   * @param p_session_id  Chat session.
   * @param p_user        The APP_USER of the caller.
   *
   * ACCESSIBLE BY: it writes the requests of the user it is given, so only
   * AI_FETCH_MESSAGES (uc_ai_chat) and the tests may call it.
   */
  procedure write_approvals(
    p_session_id in varchar2,
    p_user       in varchar2
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client);

  /**
   * BROWSER CONTRACT FOR QUESTIONS (the built-in tool ask_user). Writes the member
   * "questions": {"userMessageId": n, "items": [{"question": text, "options":
   * [text, ...], "allowOther": boolean}]} for the ask_user calls of the newest turn
   * of the session, when that turn is done and belongs to p_user. At most
   * c_max_questions items. Nothing is written when there is no question. The
   * questions are not claimed and do not expire: they stay until the user sends
   * the next message. It never raises.
   *
   * @param p_session_id  Chat session.
   * @param p_user        The APP_USER of the caller.
   */
  procedure write_questions(
    p_session_id in varchar2,
    p_user       in varchar2
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client);

  /**
   * Claims one action for the browser. Autonomous transaction: the claim is
   * committed at once and does not depend on the transaction of the caller.
   * Does not check who owns the session: the caller (AI_CLAIM_ACTION) does.
   *
   * @param p_action_id   uc_ai_chat_client_actions.id.
   * @param p_session_id  Chat session of the action.
   * @param p_user        The APP_USER of the caller.
   * @return Null when the call claimed the action, else the reason
   *         (c_claim_already_claimed, c_claim_expired, c_claim_not_found).
   */
  function claim_action(
    p_action_id  in number,
    p_session_id in varchar2,
    p_user       in varchar2
  ) return varchar2;

  /**
   * Adds or updates the four built-in client tools (apex_refresh_region,
   * apex_navigate, apex_set_item, apex_show_message). It uses
   * uc_ai_tools_api.merge_tool_from_schema, so it is safe to call again: the rows
   * keep their ids. Does not commit.
   */
  procedure register_builtin_tools;

end uc_ai_chat_client;
/
