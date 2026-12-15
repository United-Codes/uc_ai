create or replace package test_uc_ai_chat_session_scope as

  --%suite(UC AI Chat: which conversation a region may resume (LLM-free))
  --%suitepath(uc_ai.chat)
  --%rollback(manual)

  -- uc_ai_chat.can_resume and uc_ai_chat.latest_session decide which
  -- conversation render_region opens. The tests write uc_ai_chat_messages rows
  -- directly; no agent runs and no provider is reached.

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_rows;

  -- ---- can_resume: owner -----------------------------------------------------

  --%test(The owner may resume a conversation)
  procedure owner_can_resume;

  --%test(Another user may not resume a conversation)
  procedure other_user_cannot_resume;

  --%test(An unknown or null session id is not resumable)
  procedure unknown_session_not_resumable;

  --%test(Rows of the background job without a user (SYSTEM) do not take ownership away)
  procedure system_rows_keep_ownership;

  --%test(A conversation with rows of two users is resumable by neither)
  procedure two_owners_resumable_by_neither;

  -- ---- can_resume: run context -----------------------------------------------

  --%test(The same run context may resume)
  procedure same_context_can_resume;

  --%test(A key bound to another value may not resume)
  procedure changed_key_cannot_resume;

  --%test(A key the conversation never bound may not resume)
  procedure new_key_cannot_resume;

  --%test(A run context that is not valid JSON answers false and does not raise)
  procedure invalid_context_is_false;

  -- ---- latest_session ----------------------------------------------------------

  --%test(The newest conversation bound to the same record is returned)
  procedure latest_returns_newest_match;

  --%test(A record without a conversation returns null)
  procedure latest_null_for_other_record;

  --%test(A conversation that never bound the key is not returned for it)
  procedure latest_skips_unbound;

  --%test(Conversations of other users and other agents are not returned)
  procedure latest_skips_other_user_and_agent;

  --%test(Without a run context the newest conversation of the agent is returned)
  procedure latest_without_context;

  --%test(A conversation with rows of another user is not returned)
  procedure latest_skips_foreign_rows;

end test_uc_ai_chat_session_scope;
/
