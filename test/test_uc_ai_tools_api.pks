create or replace package test_uc_ai_tools_api as

  -- %suite(Tools API tests)

  -- One test creates an APEX session, and that commits. utPLSQL cannot roll back
  -- around a commit, so the rollback is manual: teardown_each rolls back.
  -- %rollback(manual)

  -- %beforeeach
  procedure setup_test_data;

  -- %aftereach
  procedure teardown_each;

  -- %afterall
  procedure cleanup_test_data;

  --%test(Create tool from JSON schema with various parameter types)
  procedure test_create_tool_from_schema;

  --%test(Create tool with nested object parameters)
  procedure test_create_tool_with_nested_objects;

  --%test(Create tool with array parameters)
  procedure test_create_tool_with_arrays;

  --%test(Create tool with enum parameters)
  procedure test_create_tool_with_enums;

  --%test(Tool retrieval after creation)
  procedure test_tool_retrieval;

  --%test(Create tool with tags)
  procedure test_create_tool_with_tags;

  --%test(Merge tool creates new tool when none exists)
  procedure test_merge_tool_creates_new;

  --%test(Merge tool updates existing tool)
  procedure test_merge_tool_updates_existing;

  --%test(Merge tool replaces tags on update)
  procedure test_merge_tool_replaces_tags;

  --%test(Merge tool de-duplicates case-variant tags without ORA-00001)
  procedure test_merge_tool_dedups_tags;

  --%test(Merge tool with identical tags is idempotent across redeploys)
  procedure test_merge_tool_same_tags_twice;

  --%test(get_tools_array prefers threaded p_enable_tools over the global)
  procedure test_enable_tools_param_wins;

  --%test(Server condition decides whether get_tools_array offers a tool)
  procedure test_condition_gates_tool;

  --%test(Server condition reads the run context as :CTX)
  procedure test_condition_reads_run_context;

  --%test(A failing or null server condition hides the tool)
  procedure test_condition_fails_closed;

  --%test(A server condition with a syntax error is rejected at registration)
  procedure test_condition_syntax_error_rejected;

  --%test(An authorization scheme denies the tool without an APEX session)
  procedure test_auth_scheme_denies_without_session;

  --%test(Merge replaces the server condition)
  procedure test_merge_replaces_condition;

  --%test(execute_agent_tool runs a tool that was offered)
  procedure test_execute_offered_tool;

  --%test(execute_agent_tool returns an error result for a tool that was not offered)
  procedure test_execute_refuses_unoffered_tool;

  --%test(A server condition with a bind variable other than :CTX is rejected)
  procedure test_condition_rejects_other_bind;

  --%test(Colons in literals and comments of a server condition are not binds)
  procedure test_condition_allows_colons_in_literals;

  --%test(execute_agent_tool returns an error result for the code-mode meta-tool when the run did not offer it)
  procedure test_execute_refuses_meta_tool;

  --%test(execute_agent_tool returns an error result for a null tool code)
  procedure test_execute_refuses_null_tool_code;

  -- ---- Client tools (execution_target = 'client') ----

  --%test(A client tool is forced to code mode access direct)
  procedure test_client_tool_forced_direct;

  --%test(A client tool with code mode access code, and an unknown target, are rejected)
  procedure test_client_tool_code_access_rejected;

  --%test(A client tool is hidden and refused outside an enabled chat turn)
  procedure test_client_tool_hidden_outside_chat_turn;

  --%test(A client tool is offered and runs in a chat turn that enabled it)
  procedure test_client_tool_offered_in_enabled_turn;

  --%test(A client tool is never part of the code mode catalog)
  procedure test_client_tool_not_in_code_catalog;

  --%test(A code-mode program that calls a client tool is refused like for an unknown tool)
  procedure test_ptc_refuses_client_tool;

  --%test(A client tool whose validator accepts gives the queued result)
  procedure test_client_execute_returns_queued;

  --%test(A client tool whose validator rejects gives the rejected result with the reason)
  procedure test_client_execute_returns_rejected;

  --%test(A reason with quotes, line breaks and control characters is valid JSON)
  procedure test_client_reason_is_valid_json;

  --%test(A validator that binds :ARGUMENTS in the wrapper still binds it exactly once)
  procedure test_client_validator_binds_once;

  --%test(A failing validator rejects the call, never raises and never shows the error)
  procedure test_client_validator_error_does_not_raise;

  --%test(Merge keeps the execution target unless a value is passed)
  procedure test_merge_keeps_execution_target;

  --%test(A server tool is not changed by the client tool code)
  procedure test_server_tool_unaffected;

  --%test(A client tool called after the chat turn closed the gate gets the unavailable result, no error and no hook)
  procedure test_client_gate_closed_mid_turn_unavailable;

  --%test(A closed client gate gives the same unavailable result as every other refusal)
  procedure test_client_gate_closed_like_other_refusals;

  --%test(A failing client validator called many times does not leak cursors)
  procedure test_client_validator_failures_do_not_leak;

  --%test(A client tool takes only exact target and access values)
  procedure test_client_target_and_access_values_strict;

  --%test(A reason of more than 4000 characters is cut and the result is valid JSON)
  procedure test_client_reason_is_truncated;

  --%test(A client tool works in an APEX session, the path of the chat job)
  procedure test_client_tool_in_apex_session;

  --%test(before_tool_call does not fire the hook for a tool that was not offered)
  procedure test_hook_skips_unoffered_tool;

  -- ---- Arrays of objects ----

  --%test(An array of objects gets the fields of its items schema as child parameters)
  procedure test_array_of_objects_child_params;

  --%test(The tool schema of an array of objects has items with properties and required)
  procedure test_array_of_objects_tool_schema;

  --%test(get_tools_object_param_name returns null for a sole array of objects, the name for a sole object)
  procedure test_object_param_name_ignores_array;

end test_uc_ai_tools_api;
/
