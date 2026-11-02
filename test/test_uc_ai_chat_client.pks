create or replace package test_uc_ai_chat_client as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Chat client tools: policy, gate and validation (LLM-free))
  --%suitepath(uc_ai.chat)
  --%rollback(manual)

  -- Model-free tests of uc_ai_chat_client part 1. The fixtures (a client tool, an
  -- agent and executions, chat rows, policy rows) are created inside the test and
  -- rolled back after each test. Nothing is committed, so a failed run leaves no
  -- row behind. The exec context is set by hand with uc_ai.set_exec_context.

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

end test_uc_ai_chat_client;
/
