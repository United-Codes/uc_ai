-- UC AI Framework Installation Script
PROMPT ===================================================
PROMPT UC AI Framework Installation Starting...
PROMPT ===================================================

set sqlblanklines on
PROMPT Installing UC AI Framework Tables...
PROMPT This creates the core database tables for message storage and configuration
@@src/tables/install.sql


PROMPT Installing database triggers...
PROMPT This sets up automatic data validation and logging triggers
@@src/triggers/triggers.sql

PROMPT Installing database views...
PROMPT This creates the reporting views on the UC AI tables
@@src/views/views.sql

PROMPT Installing PL/SQL packages...
PROMPT This includes all AI provider packages and utility functions

PROMPT Installing package specifications (headers)...
PROMPT - Installing core types and constants...
@@src/packages/uc_ai.pks

PROMPT - Installing utility functions...
@@src/dependencies/key_function.sql

PROMPT - Installing API package specifications...
@@src/packages/uc_ai_settings.pks
@@src/packages/uc_ai_tools_api.pks
@@src/packages/uc_ai_tool_approval.pks
@@src/packages/uc_ai_message_api.pks
@@src/packages/uc_ai_prompt_profiles_api.pks
@@src/packages/uc_ai_memory.pks
@@src/packages/uc_ai_structured_output.pks
@@src/packages/uc_ai_logger.pks
@@src/packages/uc_ai_error.pks
@@src/packages/uc_ai_http.pks
@@src/packages/uc_ai_usage_api.pks
@@src/packages/uc_ai_toon.pks
@@src/packages/uc_ai_ocr.pks
@@src/packages/uc_ai_transcription.pks
@@src/packages/uc_ai_decisions.pks
@@src/packages/uc_ai_agents_api.pks
@@src/packages/uc_ai_tool_approval_api.pks
@@src/packages/uc_ai_agent_exec_api.pks
@@src/packages/uc_ai_agent_workflow_api.pks
@@src/packages/uc_ai_utils.pks
@@src/packages/uc_ai_a2a_core.pks
@@src/packages/uc_ai_a2a.pks
@@src/packages/uc_ai_chat_widgets.pks
@@src/packages/uc_ai_chat_client.pks
@@src/packages/uc_ai_chat.pks
@@src/packages/uc_ai_chat_hook.pks

PROMPT - Installing AI provider package specifications...
@@src/packages/uc_ai_anthropic.pks
@@src/packages/uc_ai_google.pks
@@src/packages/uc_ai_mistral.pks
@@src/packages/uc_ai_oci.pks
@@src/packages/uc_ai_ollama.pks
@@src/packages/uc_ai_openai.pks
@@src/packages/uc_ai_typesafe.pks
@@src/packages/uc_ai_xai.pks
@@src/packages/uc_ai_openrouter.pks
@@src/packages/uc_ai_zai.pks
@@src/packages/uc_ai_responses_api.pks

PROMPT Installing package bodies (implementations)...
PROMPT - Installing API package bodies...
@@src/packages/uc_ai_settings.pkb
@@src/packages/uc_ai_tools_api.pkb
@@src/packages/uc_ai_tool_approval.pkb
@@src/packages/uc_ai_message_api.pkb
@@src/packages/uc_ai_prompt_profiles_api.pkb
@@src/packages/uc_ai_memory.pkb
@@src/packages/uc_ai_structured_output.pkb
@@src/packages/uc_ai_logger.pkb
@@src/packages/uc_ai_error.pkb
@@src/packages/uc_ai_http.pkb
@@src/packages/uc_ai_usage_api.pkb
@@src/packages/uc_ai_toon.pkb
@@src/packages/uc_ai_ocr.pkb
@@src/packages/uc_ai_transcription.pkb
@@src/packages/uc_ai_decisions.pkb
@@src/packages/uc_ai_agents_api.pkb
@@src/packages/uc_ai_tool_approval_api.pkb
@@src/packages/uc_ai_agent_exec_api.pkb
@@src/packages/uc_ai_agent_workflow_api.pkb
@@src/packages/uc_ai_utils.pkb
@@src/packages/uc_ai_a2a_core.pkb
@@src/packages/uc_ai_a2a.pkb
@@src/packages/uc_ai_chat_widgets.pkb
@@src/packages/uc_ai_chat_client.pkb
@@src/packages/uc_ai_chat.pkb
@@src/packages/uc_ai_chat_hook.pkb
PROMPT - Installing AI provider package bodies...
@@src/packages/uc_ai_anthropic.pkb
@@src/packages/uc_ai_google.pkb
@@src/packages/uc_ai_oci.pkb
@@src/packages/uc_ai_ollama.pkb
@@src/packages/uc_ai_openai.pkb
@@src/packages/uc_ai_responses_api.pkb
PROMPT - Installing core UC AI package body...
@@src/packages/uc_ai.pkb

PROMPT Running post-installation scripts...
@@src/post-scripts/check-logger.sql
@@src/post-scripts/register_client_tools.sql
@@src/post-scripts/register_memory_tool.sql

PROMPT ===================================================
PROMPT UC AI installation complete!
PROMPT Refer to the documentation for usage instructions: https://www.united-codes.com/products/uc-ai/docs/
PROMPT ===================================================
