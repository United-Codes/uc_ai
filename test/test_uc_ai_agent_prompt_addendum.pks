create or replace package test_uc_ai_agent_prompt_addendum as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Agent prompt addendum and persisted tool call id (LLM-free))
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- Every test runs an agent end to end against uc_ai_test_http_mock, so no
  -- provider is reached and no key is read: the profiles name a web credential
  -- that nothing resolves. The suite asserts on the request UC AI sent (the
  -- system message) and on the rows UC AI persisted (uc_ai_agent_messages).

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_state;

  -- ---- tool_call_id ----------------------------------------------------------

  --%test(Tool call and tool result rows carry the provider tool call id, paired one to one)
  procedure tool_call_id_persisted_and_paired;

  --%test(get_session_messages returns the tool_call_id column)
  procedure tool_call_id_in_session_messages;

  -- ---- p_prompt_addendum -----------------------------------------------------

  --%test(The addendum ends the system message of the first turn, after a blank line)
  procedure addendum_ends_system_message;

  --%test(The addendum follows the MEMORY PROTOCOL block)
  procedure addendum_follows_memory_protocol;

  --%test(A follow-up turn does not add the addendum a second time)
  procedure follow_up_keeps_addendum_once;

  --%test(A null addendum leaves the system message unchanged)
  procedure null_addendum_is_unchanged;

  --%test(An orchestrator agent honours the addendum)
  procedure orchestrator_honours_addendum;

  --%test(An agent without a pinned profile version runs the latest active of two versions)
  procedure unpinned_agent_uses_latest_profile;

  --%test(A workflow agent with an addendum raises ORA-20503 before it creates a run)
  procedure workflow_rejects_addendum;

  --%test(A workflow agent without an addendum still runs)
  procedure workflow_without_addendum_runs;

  -- ---- p_response_schema -----------------------------------------------------

  --%test(A response schema keeps the model configuration of the profile on the first turn)
  procedure schema_keeps_profile_config_first_turn;

  --%test(A response schema keeps the model configuration of the profile on a follow-up turn)
  procedure schema_keeps_profile_config_follow_up;

  -- ---- p_provider_override, p_model_override, p_config_override ---------------

  --%test(A model override reaches the request of a profile agent)
  procedure model_override_reaches_request;

  --%test(A config override key is applied and a profile config key it does not name survives)
  procedure config_override_merges_profile_config;

  --%test(A config override merges nested objects key by key; arrays and scalars are replaced)
  procedure config_override_merges_nested_objects;

  --%test(An override together with a response schema keeps both)
  procedure override_keeps_response_schema;

  --%test(An orchestrator agent honours model and config overrides and still offers its delegates)
  procedure orchestrator_honours_overrides;

  --%test(A workflow agent with any override raises ORA-20503 before it creates a run)
  procedure workflow_rejects_overrides;

  --%test(A follow-up turn applies the overrides passed on that call)
  procedure follow_up_honours_overrides;

  --%test(An override does not carry over to the next run)
  procedure override_applies_to_one_run;

  --%test(merge_json_objects merges objects deeply and does not change its inputs)
  procedure merge_json_objects_contract;

  -- ---- schema ----------------------------------------------------------------

  --%test(uc_ai_agent_messages.tool_call_id is a nullable varchar2(255 char) with a comment)
  procedure tool_call_id_column_contract;

end test_uc_ai_agent_prompt_addendum;
/
