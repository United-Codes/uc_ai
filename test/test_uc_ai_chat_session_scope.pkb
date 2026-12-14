create or replace package body test_uc_ai_chat_session_scope as

  gc_pfx    constant varchar2(30 char) := 'TEST_CHATSC_';
  gc_agent  constant varchar2(50 char) := 'TEST_CHATSC_AGENT';
  gc_other_agent constant varchar2(50 char) := 'TEST_CHATSC_OTHER_AGENT';
  gc_alice  constant varchar2(50 char) := 'TEST_CHATSC_ALICE';
  gc_bob    constant varchar2(50 char) := 'TEST_CHATSC_BOB';

  gc_doc1   constant varchar2(50 char) := '{"document_id":"1"}';
  gc_doc2   constant varchar2(50 char) := '{"document_id":"2"}';

  -- ==========================================================================
  -- Helpers
  -- ==========================================================================

  procedure delete_rows
  as
  begin
    delete from uc_ai_chat_messages where session_id like gc_pfx || '%';
    delete from uc_ai_agent_sessions where session_id like gc_pfx || '%';
    commit;
  end delete_rows;


  -- One turn: a user row (with the submitted run context) and its answer. With
  -- p_bind the engine binds the context as on a first turn (the session header
  -- keeps the first binding); without it the engine refused the turn.
  procedure add_turn(
    p_session     in varchar2,
    p_user        in varchar2,
    p_run_context in varchar2 default null,
    p_agent       in varchar2 default gc_agent,
    p_bind        in boolean  default true
  )
  as
  begin
    insert into uc_ai_chat_messages (session_id, role, content, agent_code, run_context, turn_status, created_by)
      values (gc_pfx || p_session, 'user', 'question', p_agent, p_run_context, 'done', p_user);
    insert into uc_ai_chat_messages (session_id, role, content, created_by)
      values (gc_pfx || p_session, 'assistant', 'answer', p_user);
    if p_bind and p_run_context is not null then
      merge into uc_ai_agent_sessions s
      using (select gc_pfx || p_session as session_id from dual) n
         on (s.session_id = n.session_id)
       when not matched then
         insert (session_id, run_context, created_by)
         values (n.session_id, p_run_context, p_user);
    end if;
    commit;
  end add_turn;


  function can_resume(
    p_session     in varchar2,
    p_user        in varchar2,
    p_run_context in varchar2 default null
  ) return boolean
  as
  begin
    return uc_ai_chat.can_resume(
             p_session_id  => case when p_session is not null then gc_pfx || p_session end,
             p_user        => p_user,
             p_run_context => p_run_context
           );
  end can_resume;


  function latest(
    p_user        in varchar2,
    p_run_context in varchar2 default null
  ) return varchar2
  as
  begin
    return replace(
             uc_ai_chat.latest_session(
               p_user        => p_user,
               p_agent_code  => gc_agent,
               p_run_context => p_run_context
             ),
             gc_pfx
           );
  end latest;

  -- ==========================================================================
  -- Fixture
  -- ==========================================================================

  procedure setup
  as
  begin
    delete_rows;
  end setup;


  procedure teardown
  as
  begin
    delete_rows;
  end teardown;


  procedure reset_rows
  as
  begin
    delete_rows;
  end reset_rows;

  -- ==========================================================================
  -- can_resume: owner
  -- ==========================================================================

  procedure owner_can_resume
  as
  begin
    add_turn('A', gc_alice);
    ut.expect(can_resume('A', gc_alice)).to_be_true();
  end owner_can_resume;


  procedure other_user_cannot_resume
  as
  begin
    add_turn('A', gc_alice);
    ut.expect(can_resume('A', gc_bob)).to_be_false();
  end other_user_cannot_resume;


  procedure unknown_session_not_resumable
  as
  begin
    ut.expect(can_resume('NOPE', gc_alice), 'unknown id').to_be_false();
    ut.expect(can_resume(null, gc_alice), 'null id').to_be_false();
    add_turn('A', gc_alice);
    ut.expect(can_resume('A', null), 'null user').to_be_false();
  end unknown_session_not_resumable;


  procedure system_rows_keep_ownership
  as
  begin
    add_turn('A', gc_alice);
    -- a progress placeholder and the generic error row of a failed turn
    insert into uc_ai_chat_messages (session_id, role, tool_name, tool_status, created_by)
      values (gc_pfx || 'A', 'tool_call', 'lookup', 'running', 'SYSTEM');
    insert into uc_ai_chat_messages (session_id, role, content, created_by)
      values (gc_pfx || 'A', 'assistant', 'An error occurred', 'SYSTEM');
    commit;
    ut.expect(can_resume('A', gc_alice)).to_be_true();
  end system_rows_keep_ownership;


  procedure two_owners_resumable_by_neither
  as
  begin
    add_turn('A', gc_alice);
    add_turn('A', gc_bob);
    ut.expect(can_resume('A', gc_alice), 'alice').to_be_false();
    ut.expect(can_resume('A', gc_bob), 'bob').to_be_false();
  end two_owners_resumable_by_neither;

  -- ==========================================================================
  -- can_resume: run context
  -- ==========================================================================

  procedure same_context_can_resume
  as
  begin
    add_turn('A', gc_alice, gc_doc1);
    ut.expect(can_resume('A', gc_alice, gc_doc1)).to_be_true();
  end same_context_can_resume;


  procedure changed_key_cannot_resume
  as
  begin
    add_turn('A', gc_alice, gc_doc1);
    ut.expect(can_resume('A', gc_alice, gc_doc2)).to_be_false();
    -- The engine refused a turn for record 2: its chat row holds record 2, the
    -- engine still holds record 1.
    add_turn('A', gc_alice, gc_doc2, p_bind => false);
    ut.expect(can_resume('A', gc_alice, gc_doc2), 'refused turn').to_be_false();
    ut.expect(can_resume('A', gc_alice, gc_doc1), 'engine binding').to_be_true();
  end changed_key_cannot_resume;


  procedure new_key_cannot_resume
  as
  begin
    add_turn('A', gc_alice, gc_doc1);
    ut.expect(can_resume('A', gc_alice, '{"document_id":"1","tab":"notes"}'), 'added key').to_be_false();
    add_turn('B', gc_alice);
    ut.expect(can_resume('B', gc_alice, gc_doc1), 'nothing bound yet').to_be_false();
  end new_key_cannot_resume;


  procedure invalid_context_is_false
  as
  begin
    add_turn('A', gc_alice, gc_doc1);
    ut.expect(can_resume('A', gc_alice, '{not json')).to_be_false();
  end invalid_context_is_false;

  -- ==========================================================================
  -- latest_session
  -- ==========================================================================

  procedure latest_returns_newest_match
  as
  begin
    add_turn('OLD1', gc_alice, gc_doc1);
    add_turn('DOC2', gc_alice, gc_doc2);
    add_turn('NEW1', gc_alice, gc_doc1);
    add_turn('DOC2B', gc_alice, gc_doc2);
    ut.expect(latest(gc_alice, gc_doc1), 'doc 1').to_equal('NEW1');
    ut.expect(latest(gc_alice, gc_doc2), 'doc 2').to_equal('DOC2B');
  end latest_returns_newest_match;


  procedure latest_null_for_other_record
  as
  begin
    add_turn('A', gc_alice, gc_doc1);
    ut.expect(latest(gc_alice, gc_doc2)).to_be_null();
  end latest_null_for_other_record;


  procedure latest_skips_unbound
  as
  begin
    add_turn('BOUND', gc_alice, gc_doc1);
    add_turn('UNBOUND', gc_alice);
    ut.expect(latest(gc_alice, gc_doc1), 'doc 1').to_equal('BOUND');
    ut.expect(latest(gc_alice, gc_doc2), 'doc 2').to_be_null();
  end latest_skips_unbound;


  procedure latest_skips_other_user_and_agent
  as
  begin
    add_turn('ALICE', gc_alice, gc_doc1);
    add_turn('BOB', gc_bob, gc_doc1);
    add_turn('OTHER_AGENT', gc_alice, gc_doc1, gc_other_agent);
    ut.expect(latest(gc_alice, gc_doc1), 'alice').to_equal('ALICE');
    ut.expect(latest(gc_bob, gc_doc1), 'bob').to_equal('BOB');
  end latest_skips_other_user_and_agent;


  procedure latest_without_context
  as
  begin
    add_turn('FIRST', gc_alice, gc_doc1);
    add_turn('SECOND', gc_alice);
    ut.expect(latest(gc_alice)).to_equal('SECOND');
    ut.expect(uc_ai_chat.latest_session(gc_alice, null), 'null agent').to_be_null();
    ut.expect(uc_ai_chat.latest_session(gc_alice, gc_agent, '{not json'), 'invalid context').to_be_null();
  end latest_without_context;


  procedure latest_skips_foreign_rows
  as
  begin
    add_turn('CLEAN', gc_alice, gc_doc1);
    add_turn('MIXED', gc_alice, gc_doc1);
    add_turn('MIXED', gc_bob, gc_doc1);
    ut.expect(latest(gc_alice, gc_doc1)).to_equal('CLEAN');
  end latest_skips_foreign_rows;

end test_uc_ai_chat_session_scope;
/
