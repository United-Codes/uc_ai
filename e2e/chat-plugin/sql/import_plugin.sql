-- Imports the UC AI Chat plug-in into the E2E app 2641.
--   sql -name local-apex242-uc_ai @sql/import_plugin.sql <plug-in export file>
-- The export is a component export of the plug-in (for example the release file
-- region_type_plugin_com_united_codes_uc_ai_chat.sql at the uc-ai repo root).
whenever sqlerror exit failure rollback
begin
  apex_application_install.set_workspace('UC_AI');
  apex_application_install.set_schema('UC_AI');
  apex_application_install.set_application_id(2641);
  apex_application_install.generate_offset;
end;
/
@&1
exit
