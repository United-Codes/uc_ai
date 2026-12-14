create or replace package test_uc_ai_chat_follow_up as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(UC AI Chat: follow-up detection of execute_agent_job (LLM-free))
  --%suitepath(uc_ai.chat)
  --%rollback(manual)

  -- Every turn runs execute_agent_job end to end against uc_ai_test_http_mock:
  -- no provider is reached and no key is read. A turn fails when the mock
  -- answers with HTTP 500.

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_state;

  --%test(After a failed first turn the next turn runs as an initial call and is answered)
  procedure failed_first_turn_recovers;

  --%test(After a good turn and a failed turn the next turn is still a follow-up)
  procedure follow_up_survives_failed_turn;

  --%test(A workflow agent, which takes no follow-up message, answers every turn as a new run)
  procedure workflow_agent_second_turn;

end test_uc_ai_chat_follow_up;
/
