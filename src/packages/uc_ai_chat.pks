create or replace package uc_ai_chat 
  authid definer
as

  -- ============================================================================
  -- UC AI Chat - APEX Region Plugin
  -- Provides an AI chat interface using UC AI agent framework.
  --
  -- Each turn is one 'user' row in uc_ai_chat_messages carrying a turn_status
  -- lifecycle: pending -> processing -> done | error | cancelled. The background
  -- job (execute_agent_job) drives the status; AI_FETCH_MESSAGES reports it (and
  -- sweeps orphaned jobs); AI_CANCEL cooperatively stops a turn. Real error text
  -- is stored in error_detail and returned only when the show_errors debug flag
  -- is on.
  --
  -- Guardrails (optional UC AI Pro layer) are surfaced but never enforced here:
  -- AI_SEND_MESSAGE and AI_FETCH_MESSAGES report a coarse {state, kind} in a
  -- 'guardrail' member when the caller is close to or past a limit, and a turn
  -- refused by a limit carries turn.guardrail. Both are ungated - the kind names
  -- no limit, figure or percentage - while the underlying sqlerrm stays behind
  -- show_errors. Degrades to a silent no-op without the pro packages.
  --
  -- The conversation title and the end user's feedback both live on the core
  -- session header (uc_ai_agent_sessions), not in this plug-in's tables: neither
  -- is specific to APEX chat, and the core row is already 1:1 with a conversation.
  -- Both writes pass p_created_by => null and rely on assert_session_owner, because
  -- that header's created_by is the background job's DB user, not APP_USER.
  --
  -- Widgets (optional, region attribute "widgets"): the model may put a small
  -- widget (stat_card, status, key_value, table, chart) into its answer as a
  -- fenced ucai-widget JSON block. AI_SEND_MESSAGE normalises the enabled types
  -- from the region attribute only (never from the client) into
  -- uc_ai_chat_messages.widgets on the user row. On the first turn
  -- execute_agent_job passes the widget protocol as p_prompt_addendum. After the
  -- run it renders the answer ONCE against this turn's tool calls
  -- (uc_ai_chat_widgets.render) and stores the validated parts on the assistant
  -- row (uc_ai_chat_messages.parts), only when the answer holds a widget or a
  -- rejected one; a failure there never fails the turn. AI_FETCH_MESSAGES emits
  -- that snapshot as a 'parts' array next to the unchanged 'content'; the reason
  -- a widget was rejected follows the show_errors debug flag. Needs the UC AI
  -- release that adds uc_ai_agent_messages.tool_call_id and p_prompt_addendum.
  --
  -- Tool approval (uc_ai_tool_approval): a tool call that needs the approval of the
  -- user is frozen and the turn ends. AI_FETCH_MESSAGES lists the pending requests
  -- in the top level member "approvals". AI_APPROVE and AI_DENY (x02 = session id,
  -- x03 = approval id) store the decision and start a RESUME TURN: a new user row
  -- with a fixed text and with approval_id set. The resume turn runs the frozen
  -- call (uc_ai.dispatch_generate_text patches the history) and hands the real
  -- result to the model. execute_agent_job passes the user of the row as acting
  -- user and c_approver as approver, and closes the request after the run. The
  -- contract for the browser is in uc_ai_chat_client (THE BROWSER CONTRACT FOR
  -- APPROVALS).
  --
  -- Message pages (AI_FETCH_MESSAGES): a page is always the NEWEST rows that
  -- match. Direction "older" (the initial load and the scroll back) reads at most
  -- c_page_size rows just below the cursor, newest first. Direction "newer" (the
  -- poll) reads up to 2000 rows above the cursor, oldest first, so a turn with
  -- many tool calls and show_tools on arrives whole. A poll that finds more rows
  -- loses its OLDEST rows and still gets the answer of the turn. The cursor of the
  -- browser is the newest id, so the lost rows are not asked for again.
  --
  -- AI_APPROVE and AI_DENY answer a user who does not own the session with
  -- {"decided":false,"reason":"forbidden"} and a region of another agent with
  -- {"decided":false,"reason":"agent_mismatch"}: answers, not errors, because an
  -- APEX error handler may rewrite the text of an ORA error.
  --
  -- AJAX methods (dispatched on g_x01): AI_NEW_SESSION, AI_SET_TITLE,
  -- AI_SET_FEEDBACK, AI_SEND_MESSAGE, AI_FETCH_MESSAGES, AI_EXEC_DETAILS,
  -- AI_CANCEL, AI_CLAIM_ACTION, AI_APPROVE, AI_DENY.
  -- ============================================================================

  -- Rows of one page of AI_FETCH_MESSAGES (see "Message pages" above)
  c_page_size constant pls_integer := 200;

  procedure render_region(
    p_plugin in            apex_plugin.t_plugin,
    p_region in            apex_plugin.t_region,
    p_param  in            apex_plugin.t_region_render_param,
    p_result in out nocopy apex_plugin.t_region_render_result -- @dbLinter ignore(G-9110) For API compatibility
  );

  procedure ajax_region(
    p_plugin in            apex_plugin.t_plugin,
    p_region in            apex_plugin.t_region,
    p_param  in            apex_plugin.t_region_ajax_param,
    p_result in out nocopy apex_plugin.t_region_ajax_result -- @dbLinter ignore(G-9110) For API compatibility
  );

  -- May p_user continue the conversation p_session_id? True when p_user owns it
  -- (at least one row is theirs and no row is another user's) and, when
  -- p_run_context (a JSON object) is given, every key of it that holds a value
  -- is bound to the same value in the conversation; a key the conversation
  -- never bound counts as a mismatch. False for an unknown or empty session
  -- id. Never raises. For apps that keep the conversation id in their own item
  -- and must decide whether to show it, without reading the plug-in's tables.
  function can_resume(
    p_session_id  in varchar2,
    p_user        in varchar2,
    p_run_context in clob default null
  ) return boolean;

  -- The newest conversation of p_user with the agent p_agent_code that p_user
  -- owns and that is bound to every key of p_run_context (a JSON object) with
  -- the same value; a key the conversation never bound counts as a mismatch.
  -- Without p_run_context the newest owned conversation of the agent. Null when
  -- there is none. Looks at the 50 newest conversations only. Never raises.
  -- This is what the region's "Resume Latest Conversation" switch opens.
  function latest_session(
    p_user        in varchar2,
    p_agent_code  in varchar2,
    p_run_context in clob default null
  ) return varchar2;

  -- Background job entry point for async agent execution
  procedure execute_agent_job(
    p_user_msg_id in number
  );

  -- ============================================================================
  -- Turns that end without their job having run. Public only so that the tests can
  -- call them: ACCESSIBLE BY limits the callers.
  -- ============================================================================

  /**
   * Marks a pending or processing turn as error when its job never ran or died
   * (called by AI_FETCH_MESSAGES for the newest user row). A turn with an approval
   * (a resume turn) that is marked this way also ends its request
   * (uc_ai_tool_approval.cancel_approval). Never raises.
   */
  procedure check_orphaned_turn(
    p_user_msg_id in number,
    p_session_id  in varchar2,
    p_status      in varchar2,
    p_created_at  in timestamp
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

  /**
   * Ends the request of the approval of a turn (the user row has approval_id), see
   * uc_ai_tool_approval.cancel_approval. Called when a turn is cancelled
   * (AI_CANCEL) or did not start. A turn without an approval does nothing. Never
   * raises.
   */
  procedure cancel_turn_approval(
    p_user_msg_id in number
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

  -- ============================================================================
  -- Helpers of the AJAX methods. Public so that the parts that need no APEX session
  -- can be tested.
  -- ============================================================================

  /**
   * Tells whether the user may access the session: the session has no rows yet and
   * the core framework has not opened it under another user, or the user wrote rows
   * of it. assert_session_owner raises -20002 when this is false. AI_APPROVE and
   * AI_DENY answer "forbidden" instead.
   *
   * @param p_session_id  Chat session
   * @param p_user        The APP_USER of the request
   */
  function is_session_owner(
    p_session_id in varchar2,
    p_user       in varchar2
  ) return boolean
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

  /**
   * The ids of one page of AI_FETCH_MESSAGES, in the order of the answer. A page is
   * the NEWEST p_limit rows that match (see "Message pages" above): direction
   * "older" returns the rows below the cursor newest first, direction "newer" the
   * newest rows above the cursor oldest first. Tool rows only count when
   * p_show_tools is Y. Only rows of this user and session are returned.
   *
   * @param p_session_id  Chat session
   * @param p_user        The APP_USER of the request
   * @param p_cursor      Message id of the client, null for no cursor
   * @param p_direction   older | newer
   * @param p_show_tools  Y: tool rows count
   * @param p_limit       Rows of the page
   */
  function select_page_ids(
    p_session_id in varchar2,
    p_user       in varchar2,
    p_cursor     in number,
    p_direction  in varchar2,
    p_show_tools in varchar2,
    p_limit      in pls_integer default c_page_size
  ) return apex_t_number
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

  -- ============================================================================
  -- Resume turn of a tool approval (AI_APPROVE / AI_DENY). Public so that the
  -- parts that need no APEX session can be tested.
  -- ============================================================================

  -- What the resume turn copies from the newest user row of the session. The job
  -- reads the same values for the turn before, so the run context is byte for byte
  -- the one of that turn (the drift check of the engine, ORA-20507, does not fire).
  type t_resume_source is record (
    user_msg_id       number,
    agent_code        varchar2(255 char),
    agent_version     number,
    input_params      clob,
    session_init_code clob,
    run_context       clob,
    widgets           varchar2(200 char)
  );

  /**
   * The approval id of the browser as a number. The id is the only input of
   * AI_APPROVE and AI_DENY, so it must be a whole number of 1 to 18 digits.
   *
   * @param p_text  x03 of the request
   * @return the number, or null when the text is anything else
   */
  function parse_approval_id(
    p_text in varchar2
  ) return number;

  /**
   * The fixed text of the user row of a resume turn. Nothing of the model or the
   * browser is in it: only the id (a number) and the code of the tool of the
   * request (from the row of the request).
   * The text is built by uc_ai_tool_approval.resume_message.
   *
   * @param p_approve      true: the user approved the call; false: the user denied it
   * @param p_approval_id  Id of the request
   * @param p_tool_code    Tool of the request
   */
  function resume_message(
    p_approve     in boolean,
    p_approval_id in number,
    p_tool_code   in varchar2
  ) return varchar2;

  /**
   * Reads what a resume turn copies from the newest user row of the session, and
   * tells whether a resume turn may start now. po_reason is null when it may,
   * "not_found" when the session has no user row of this user (the newest user row
   * of the session must be of p_user), and "turn_running" when the newest user row
   * has the status pending or processing. A legacy row without a status is done.
   *
   * @param p_session_id  Chat session
   * @param p_user        The APP_USER of the request
   * @param po_source     The values to copy (only set when po_reason is null)
   * @param po_reason     null | not_found | turn_running
   *
   * ACCESSIBLE BY: it reads the run context of any session, so only uc_ai_chat and
   * the tests may call it.
   */
  procedure read_resume_source(
    p_session_id in  varchar2,
    p_user       in  varchar2,
    po_source    out nocopy t_resume_source,
    po_reason    out varchar2
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

  /**
   * Stores the decision of the user and starts the resume turn. AI_APPROVE and
   * AI_DENY call it after assert_session_owner. In this order:
   *  1. the id must be a whole number (parse_approval_id);
   *  2. the newest user row must exist and its turn must not run (read_resume_source);
   *  3. the agent of that row must be the agent of the region (the check of
   *     AI_SEND_MESSAGE: the region decides which agent runs): else the reason
   *     "agent_mismatch" (AI_SEND_MESSAGE raises -20005 for it);
   *  4. the request must be of this session, this user and the approver c_approver;
   *  5. uc_ai_tool_approval.decide stores the decision (autonomous, committed);
   *  6. submit_agent_job inserts the user row (fixed text, approval_id) and starts
   *     the job. The agent, run context, session init code and widgets are copied
   *     from the newest user row, the client tools come from the caller.
   * po_reason is null when the decision is stored, else the reason of the answer
   * (not_found | already_decided | expired | turn_running | agent_mismatch) and nothing
   * changed.
   * When the decision is stored but the job could not be started,
   * po_user_msg_id is null and po_submit_failed is true: the next turn applies the
   * decision anyway.
   *
   * @param p_session_id         Chat session (owner already asserted)
   * @param p_approval_text      x03 of the request
   * @param p_user               The APP_USER of the request
   * @param p_approve            true approves the call, false denies it
   * @param p_cfg_agent_code     agent_code attribute of the region
   * @param p_cfg_agent_version  agent_version attribute of the region
   * @param p_client_tools       policy_snapshot of the current app and page
   * @param po_reason            null | not_found | already_decided | expired | turn_running | agent_mismatch
   * @param po_user_msg_id       The user row of the resume turn
   * @param po_submit_failed     true when the decision is stored but no turn was queued
   * @param p_start_job          false: the user row is written (and committed) but no
   *                             scheduler job is created. For the tests, which run
   *                             execute_agent_job by hand.
   *
   * ACCESSIBLE BY: only uc_ai_chat and the two test packages may call this. It
   * decides for the user it is given and reads the run context of any session, so it
   * is not part of the public API (see TRUST BOUNDARY in uc_ai_tool_approval).
   */
  procedure resume_after_decision(
    p_session_id        in  varchar2,
    p_approval_text     in  varchar2,
    p_user              in  varchar2,
    p_approve           in  boolean,
    p_cfg_agent_code    in  varchar2,
    p_cfg_agent_version in  number,
    p_client_tools      in  clob,
    po_reason           out varchar2,
    po_user_msg_id      out number,
    po_submit_failed    out boolean,
    p_start_job         in  boolean default true
  )
  accessible by (package uc_ai_chat, package test_uc_ai_chat_client, package test_uc_ai_tool_approval);

end uc_ai_chat;
/
