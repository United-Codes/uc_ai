-- ============================================================================
-- UC AI reporting views
-- ============================================================================
-- Installed after the tables, and refreshed by upgrade_uc_ai.sql: a view is
-- code, so a changed definition ships with a package upgrade.

-- Every memory file with its store context: what is stored where, how big it
-- is and when it was last useful — for dashboards and housekeeping decisions.
create or replace view uc_ai_v_memory_files as
select s.store_key,
       s.scope,
       s.agent_code,
       s.username,
       s.session_id,
       s.store_code,
       f.path,
       sys.dbms_lob.getlength(f.content) as char_count,
       f.created_at,
       f.updated_at,
       f.last_accessed_at,
       f.store_id,
       f.id as file_id
  from uc_ai_memory_files f
  join uc_ai_memory_stores s
    on s.id = f.store_id;

comment on table uc_ai_v_memory_files is 'Memory files joined with their store (virtual filesystem) context';

-- Usage log per day, provider, model and call type: calls, errors and tokens —
-- for cost dashboards. Reads the usage log (see uc_ai_usage_api).
create or replace view uc_ai_v_usage_daily as
select trunc(created_at) as usage_date,
       provider,
       model,
       call_type,
       agent_code,
       count(*) as call_count,
       count(case when status = 'error' then 1 end) as error_count,
       sum(input_tokens) as input_tokens,
       sum(output_tokens) as output_tokens,
       sum(reasoning_tokens) as reasoning_tokens,
       sum(total_tokens) as total_tokens,
       sum(pages) as pages,
       sum(audio_seconds) as audio_seconds,
       round(avg(duration_ms)) as avg_duration_ms
  from uc_ai_usage_log
 -- @dblinter ignore(g-3183): an alias in GROUP BY is not portable to databases before 23ai
 group by trunc(created_at), provider, model, call_type, agent_code;

comment on table uc_ai_v_usage_daily is 'Usage log totals per day, provider, model, call type and agent';

-- Every tool call that needs the approval of a user, pending or decided, with the
-- run, the session and the tool it belongs to. One object for the approval queue
-- (filter on effective_status = 'pending'), monitoring and audit. It shows the
-- frozen arguments, because they are what a person decides on. It never shows
-- the result of the call, only result_status.
create or replace view uc_ai_v_tool_approvals as
select a.id                     as approval_id,
       a.status,
       -- the stored status lags: a row only becomes expired when a later run reads it
       case when a.status in ('pending', 'approved')
             and a.expires_at <= cast(systimestamp as timestamp) then 'expired' -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp or a date takes no format model
            else a.status
       end                      as effective_status,
       a.approver,
       a.acting_user,
       a.tool_code,
       t.description            as tool_description,
       t.approval_mode,
       -- Y when the tool is gone or changed after the request: an approval would fail
       case when t.id is null then 'Y'
            when t.updated_at > a.tool_updated_at then 'Y'
            else 'N'
       end                      as tool_changed,
       a.arguments,
       a.created_at,
       a.expires_at,
       round((cast(cast(systimestamp as timestamp) as date) - cast(a.created_at as date)) * 1440, 1) as age_minutes, -- @dblinter ignore(G-9010): a timestamp with time zone to a timestamp or a date takes no format model
       a.decided_by,
       a.decided_at,
       -- Only for a denied, expired or failed request; never for an executed one, whose
       -- result is tool output. The result of a failed request can be the result of the tool
       -- itself (a tool that returned an error or a status of its own), so this member is
       -- the status member of that result, not always a status that UC AI wrote.
       case when a.status in ('denied', 'expired', 'failed')
            then json_value(a.result, '$.status' returning varchar2(30 char) null on error)
       end                      as result_status,
       a.session_id,
       s.title                  as session_title,
       a.execution_id,
       e.agent_id,
       ag.code                  as agent_code,
       ag.version               as agent_version,
       e.created_by             as run_created_by,
       e.apex_app_id,
       e.apex_page_id,
       a.resume_execution_id,
       re.status                as resume_status,
       a.tool_call_id
  from uc_ai_tool_approvals a
  join uc_ai_agent_executions e
    on e.id = a.execution_id
  left join uc_ai_agents ag
    on ag.id = e.agent_id
  left join uc_ai_agent_sessions s
    on s.session_id = a.session_id
  left join uc_ai_tools t
    on t.code = a.tool_code
  left join uc_ai_agent_executions re
    on re.id = a.resume_execution_id;

comment on table uc_ai_v_tool_approvals is 'Tool approval requests (pending and decided) with run, session and tool context. Shows the frozen arguments and the result status, never the result';
comment on column uc_ai_v_tool_approvals.effective_status is 'status, but expired for a pending or approved request that is past expires_at';
comment on column uc_ai_v_tool_approvals.tool_changed is 'Y when the tool was changed or deleted after the request. An approval then fails';
comment on column uc_ai_v_tool_approvals.arguments is 'Frozen tool arguments as the model sent them (JSON)';
comment on column uc_ai_v_tool_approvals.approver is 'Channel that may decide, for example uc_ai_chat';
comment on column uc_ai_v_tool_approvals.result_status is 'The status member of the result of a denied, expired or failed request. For a failed request it can come from the result of the tool itself, not only from UC AI. Null for any other request. The result itself is not part of the view';
