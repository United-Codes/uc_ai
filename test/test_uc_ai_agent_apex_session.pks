create or replace package test_uc_ai_agent_apex_session as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Application choice for the synthetic APEX session (LLM-free))
  --%suitepath(uc_ai.agents)

  -- Tests choose_apex_session_app, the query behind create_apex_session_if_needed.
  -- The session itself is not created here: APEX may already hold a session in the
  -- test DB session, and creating one runs application initialization code.

  --%test(Choice is deterministic and is the lowest application id)
  procedure choice_is_lowest_and_stable;

  --%test(With a workspace set, the choice is an application of that workspace)
  procedure prefers_current_workspace;

  --%test(A given application id is used as is)
  procedure explicit_app_id;

  --%test(An unknown application id raises the apex session error)
  --%throws(-20454)
  procedure unknown_app_id_raises;

end test_uc_ai_agent_apex_session;
/
