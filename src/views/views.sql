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
