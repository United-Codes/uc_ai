create or replace package test_uc_ai_tools_api as

  -- %suite(Tools API tests)

  -- %beforeeach
  procedure setup_test_data;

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

  --%test(before_tool_call does not fire the hook for a tool that was not offered)
  procedure test_hook_skips_unoffered_tool;

end test_uc_ai_tools_api;
/
