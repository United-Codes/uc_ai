-- Deletes the chat data of the E2E users, so every suite run starts empty.
--   sql -name local-apex242-uc_ai @sql/reset_chat_data.sql
-- Only rows of E2E_ALICE / E2E_BOB and of the E2E agents are touched.
whenever sqlerror exit failure rollback
set feedback off
declare
  e_job_not_running exception;
  pragma exception_init(e_job_not_running, -27366);
  l_sessions apex_t_varchar2;
begin
  -- Stop turns that may still run from an earlier, aborted suite run.
  <<running_jobs>>
  for r_job in (select j.job_name
                  from user_scheduler_jobs j
                 where j.job_name like 'UC\_AI\_EXEC\_%' escape '\'
                   and j.state = 'RUNNING') loop
    begin
      sys.dbms_scheduler.stop_job(r_job.job_name, force => true);
    exception
      when e_job_not_running then
        null; -- finished between the query and the stop
    end;
  end loop running_jobs;

  select distinct m.session_id
    bulk collect into l_sessions
    from uc_ai_chat_messages m
   where m.created_by in ('E2E_ALICE', 'E2E_BOB');

  delete from uc_ai_chat_messages m
   where m.session_id in (select s.column_value from table(l_sessions) s);

  -- Core rows of these conversations and of every E2E agent. Children first:
  -- uc_ai_agent_messages and nested executions reference their execution.
  delete from uc_ai_agent_messages am
   where am.session_id in (select s.column_value from table(l_sessions) s)
      or am.execution_id in (
           select e.id
             from uc_ai_agent_executions e
            where e.session_id in (select s.column_value from table(l_sessions) s)
               or e.agent_id in (select a.id from uc_ai_agents a where a.code like 'E2E\_%' escape '\'))
      or am.session_id in (
           select ss.session_id
             from uc_ai_agent_sessions ss
            where ss.root_agent_id in (select a.id from uc_ai_agents a where a.code like 'E2E\_%' escape '\'));

  delete from uc_ai_agent_executions e
   where e.parent_execution_id is not null
     and (   e.session_id in (select s.column_value from table(l_sessions) s)
          or e.agent_id in (select a.id from uc_ai_agents a where a.code like 'E2E\_%' escape '\'));

  delete from uc_ai_agent_executions e
   where e.session_id in (select s.column_value from table(l_sessions) s)
      or e.agent_id in (select a.id from uc_ai_agents a where a.code like 'E2E\_%' escape '\');

  delete from uc_ai_agent_sessions ss
   where ss.session_id in (select s.column_value from table(l_sessions) s)
      or ss.root_agent_id in (select a.id from uc_ai_agents a where a.code like 'E2E\_%' escape '\');
  commit;
end;
/
exit
