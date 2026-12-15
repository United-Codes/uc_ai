-- Imports the E2E app (app/f2641.sql) into workspace UC_AI.
--   sql -name local-apex242-uc_ai @sql/import_app.sql
-- Run from e2e/chat-plugin. Re-runnable: the import replaces the app.
whenever sqlerror exit failure rollback
begin
  apex_application_install.set_workspace('UC_AI');
  apex_application_install.set_schema('UC_AI');
  apex_application_install.set_application_id(2641);
  apex_application_install.generate_offset;
  apex_application_install.set_application_alias('UC-AI-CHAT-E2E');
end;
/
@app/f2641.sql
exit
