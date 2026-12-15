create or replace package test_uc_ai_chat_client as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Chat client tools: policy, gate and validation (LLM-free))
  --%suitepath(uc_ai.chat)
  --%rollback(manual)

  -- Model-free tests of uc_ai_chat_client. The fixtures (a client tool, an
  -- agent and executions, chat rows, policy rows) are created inside the test and
  -- rolled back after each test. Nothing is committed, so a failed run leaves no
  -- row behind. The exec context is set by hand with uc_ai.set_exec_context.
  --
  -- Exception: the claim tests. claim_action is an autonomous transaction and does
  -- not see rows that the test has not committed. Their fixtures (user rows and
  -- action rows of the sessions TEST_CT_SESSION and TEST_CT_SESSION_OTHER) are
  -- committed, and before_each, after_each and teardown delete them again (the
  -- actions go with the user rows, on delete cascade).

  --%beforeeach
  procedure before_each;

  --%aftereach
  procedure after_each;

  --%afterall
  procedure teardown;

  -- ---- policy API -----------------------------------------------------------

  --%test(allow_tool rejects a server tool and an unknown tool)
  procedure test_allow_tool_rejects_server_tool;

  --%test(allow_tool rejects item names, pages, regions and values that do not fit the tool)
  procedure test_allow_tool_rejects_bad_item_name;

  --%test(allow_tool stores page values upper case and is idempotent)
  procedure test_allow_tool_idempotent;

  --%test(revoke_tool removes one value or every value of a scope)
  procedure test_revoke_tool;

  -- ---- snapshot ---------------------------------------------------------------

  --%test(the snapshot merges the rows of the page with the rows of the app)
  procedure test_snapshot_page_and_app_rows;

  --%test(the snapshot skips inactive tools and rows of tools that are no client tool)
  procedure test_snapshot_skips_inactive_tool;

  -- ---- the gate ---------------------------------------------------------------

  --%test(the tool is enabled only while exactly one turn is processing with the tool in its snapshot)
  procedure test_enabled_needs_processing_turn;

  --%test(two processing turns of one session disable every client tool)
  procedure test_enabled_fails_closed_two_turns;

  --%test(a nested execution never gets a client tool)
  procedure test_enabled_false_nested_execution;

  --%test(a processing turn of another session does not enable the tool)
  procedure test_enabled_ignores_other_session;

  -- ---- validation -------------------------------------------------------------

  --%test(apex_navigate accepts only pages of the allow-list, in any case and as a number)
  procedure test_validate_navigate_allow_list;

  --%test(apex_navigate never accepts a URL, even when the policy lists it)
  procedure test_validate_navigate_rejects_url;

  --%test(apex_set_item checks the item name pattern and the value size)
  procedure test_validate_set_item_pattern;

  --%test(apex_refresh_region checks the region pattern and the allow-list, case sensitive)
  procedure test_validate_refresh_region;

  --%test(apex_show_message judges the length after control characters are removed)
  procedure test_validate_show_message_length;

  --%test(an empty allow-list differs from a missing tool and from no policy)
  procedure test_validate_empty_array_vs_null;

  --%test(arguments that are no JSON object are rejected, never raised)
  procedure test_validate_bad_arguments;

  --%test(the rejection reason lists at most 20 allowed values)
  procedure test_validate_reason_lists_20_values;

  --%test(a custom client tool has no check here)
  procedure test_validate_custom_tool_null;

  --%test(the overload without a policy reads the policy of the running turn)
  procedure test_validate_reads_turn_policy;

  --%test(clean_message_text removes control characters)
  procedure test_clean_message_text;

  -- ---- built-in tools -----------------------------------------------------------

  --%test(the four built-in tools are registered as active client tools with the schema)
  procedure test_builtins_registered_as_client;

  --%test(registering the built-in tools again keeps the rows and their ids)
  procedure test_builtins_reregister_idempotent;

  --%test(no built-in tool is offered outside an enabled turn)
  procedure test_builtins_hidden_outside_turn;

  --%test(every built-in tool rejects a bad call with a rejected result)
  procedure test_builtins_reject_bad_input;

  -- ---- widgets package: turn_tool_calls and resolve_source ----------------------

  --%test(turn_tool_calls pairs calls with results, adds toolCallId and leaves out output that is no JSON)
  procedure test_turn_tool_calls_shape;

  --%test(resolve_source takes the latest call, ignores a provider prefix and raises -20900 for a bad source)
  procedure test_resolve_source;

  -- ---- build_action_list ------------------------------------------------------------

  --%test(calls whose output is not queued, is missing or is no JSON are skipped)
  procedure test_build_skips_rejected_calls;

  --%test(a client tool call that waits for approval (placeholder result) or was refused gives no action)
  procedure test_build_skips_approval_pending_call;

  --%test(server tools, unknown tools and a custom tool the policy does not enable give no action)
  procedure test_build_skips_server_tools;

  --%test(a provider prefix and any case in the tool name are matched)
  procedure test_build_matches_prefixed_name;

  --%test(a policy that no longer allows the call drops the action)
  procedure test_build_drops_when_policy_disallows;

  --%test(only canonical keys of a built-in tool and only declared parameters of a custom tool are sent)
  procedure test_build_strips_ctx_and_undeclared_args;

  --%test(page and item names are sent upper case, the region as it is)
  procedure test_build_normalizes_values;

  --%test(show message text has no control characters and the type defaults to success)
  procedure test_build_show_message_clean;

  --%test(only the last apex_navigate stays and it is the last action)
  procedure test_build_single_navigate_last;

  --%test(a turn has at most 10 actions and a navigation keeps its place at the end)
  procedure test_build_caps_action_count;

  --%test(a payload over 256 KB is dropped and the other actions stay)
  procedure test_build_drops_oversize_payload;

  --%test(data_source tool:name is resolved into data and not sent as an argument)
  procedure test_build_resolves_data_source;

  --%test(a data_source that cannot be resolved drops the action)
  procedure test_build_drops_bad_data_source;

  -- ---- store_actions -----------------------------------------------------------------

  --%test(store_actions writes the actions with seq 1 to n for a real user message)
  procedure test_store_actions_writes_rows;

  --%test(a second store_actions call for the same user message keeps the first set)
  procedure test_store_actions_second_call_keeps_first;

  --%test(store_actions never raises and leaves no row behind)
  procedure test_store_actions_never_raises;

  -- ---- claim_action -------------------------------------------------------------------

  --%test(a claim works once, the second claim says already_claimed)
  procedure test_claim_once;

  --%test(an action of another user is not found, and it stays unclaimed)
  procedure test_claim_other_user_not_found;

  --%test(a claim with a wrong session id is not found)
  procedure test_claim_wrong_session_not_found;

  --%test(an unknown action id and a null id are not found)
  procedure test_claim_unknown_id_not_found;

  --%test(an action older than the time to live is expired and stays unclaimed)
  procedure test_claim_expired;

  --%test(a turn that is not done gives not_found and no claim)
  procedure test_claim_turn_not_done;

  --%test(a claim touches only its own action)
  procedure test_claim_leaves_other_actions;

  -- ---- write_actions -------------------------------------------------------------------

  --%test(write_actions writes only unclaimed actions, in seq order, with the contract keys)
  procedure test_write_actions_only_unclaimed;

  --%test(write_actions leaves out expired actions)
  procedure test_write_actions_omits_expired;

  --%test(the member is absent without actions, for another user and for a turn that is not done)
  procedure test_write_actions_absent_when_none;

  --%test(args, nested values, data rows and text over 32 KB are written in full)
  procedure test_write_actions_shape;

  --%test(without a working url the apex_navigate action is left out and the others stay)
  procedure test_write_actions_navigate_without_url;

  --%test(in an APEX session apex_navigate gets a url built from the page value)
  procedure test_write_actions_navigate_url;

  -- ---- review follow-up ----------------------------------------------------------------

  --%test(a claim of an action of an older turn is not found and write_actions omits it)
  procedure test_claim_older_turn_not_found;

  --%test(a call id that repeats in the tool rounds of a turn pairs each call with its own result)
  procedure test_turn_tool_calls_repeated_ids;

  --%test(two tools with the same call id are paired by tool name)
  procedure test_turn_tool_calls_same_id_two_tools;

  --%test(a custom tool reads a data source only from the tools of its policy list)
  procedure test_build_data_source_policy;

  --%test(a call of an inactive client tool gives no action)
  procedure test_build_skips_inactive_client_tool;

  --%test(a value of a custom client tool must be the code of an active tool)
  procedure test_allow_tool_custom_value;


  -- ---- tool approval: resume turn and browser ---------------------------------

  --%test(a client call that an approval resumed in this turn is an action in call order, the queued filter still applies)
  procedure test_build_includes_resumed_client_call;

  --%test(store_actions stores the actions of a call that the resume of an approval ran in this turn)
  procedure test_store_actions_includes_resumed_call;

  --%test(a resumed client call is checked against the policy of the turn)
  procedure test_store_actions_resume_needs_policy;

  --%test(write_approvals writes the pending requests of the user and the session as the browser contract says)
  procedure test_write_approvals_shape;

  --%test(write_approvals writes nothing when no request of the user waits)
  procedure test_write_approvals_absent_when_none;

  --%test(parse_approval_id takes only a whole number of 1 to 18 digits)
  procedure test_parse_approval_id;

  --%test(the text of the resume message is fixed)
  procedure test_resume_message_texts;

  --%test(a resume turn copies the values of the newest user row of the session)
  procedure test_read_resume_source_copies_newest_row;

  --%test(a turn that is pending or processing blocks the resume, only the newest user row counts)
  procedure test_read_resume_source_turn_running;

  --%test(a session without user rows and a newest row of another user are not found)
  procedure test_read_resume_source_not_found;

  --%test(the decision flow refuses a bad id, a foreign request, a running turn and another agent, and changes nothing)
  procedure test_resume_refuses_and_changes_nothing;

  --%test(a user who does not own the session is not the owner, a new session is open)
  procedure test_is_session_owner;

  --%test(a page of AI_FETCH_MESSAGES is the newest rows, a poll returns them oldest first)
  procedure test_select_page_ids;

  -- ---- ask_user -------------------------------------------------------------------

  --%test(ask_user checks the count of questions and options and the length of each text)
  procedure test_ask_user_validate_limits;

  --%test(ask_user rejects arguments of the wrong shape with a reason for the model)
  procedure test_ask_user_validate_shape;

  --%test(ask_user is rejected when the policy does not enable it, a value list is ignored)
  procedure test_ask_user_not_enabled;

  --%test(ask_user gets a queued result in an enabled turn and a rejected result for a bad call)
  procedure test_ask_user_call_status;

  --%test(the action of ask_user has the canonical questions with clean texts and allowOther)
  procedure test_ask_user_canonical_args;

  --%test(allow_tool and revoke_tool take no value for ask_user)
  procedure test_allow_tool_ask_user_no_value;

  --%test(write_questions writes the questions of the newest done turn with its user message id)
  procedure test_write_questions_shape;

  --%test(write_questions writes at most 4 items in the order of the actions)
  procedure test_write_questions_cap_four;

  --%test(write_questions writes nothing for another user or session, a turn not done or a newer user row)
  procedure test_write_questions_absent;

  --%test(write_questions skips a payload it cannot read and writes the others)
  procedure test_write_questions_skips_bad_payload;

  --%test(an ask_user row cannot be claimed and write_actions leaves it out)
  procedure test_claim_ask_user_not_found;

  --%test(store_actions stores an ask_user call, it is a question and no client action)
  procedure test_store_actions_ask_user_is_question;

  -- ---- custom client tool with one object parameter ---------------------------------

  --%test(the unwrapped arguments of a sole object parameter are wrapped again, wrapped ones stay)
  procedure test_custom_args_wraps_sole_object;

  --%test(empty arguments stay out for an optional object parameter and are wrapped for a required one)
  procedure test_custom_args_empty_object_param;

  --%test(an array parameter is never a wrapper)
  procedure test_custom_args_array_param_not_wrapped;

  --%test(a tool with two top level parameters gets no wrapper)
  procedure test_custom_args_two_params_not_wrapped;

  -- ---- read_resume_source and the job of a turn -------------------------------------

  --%test(the job of any turn of the session blocks the resume with turn_running)
  procedure test_read_resume_source_job_blocks;

end test_uc_ai_chat_client;
/
