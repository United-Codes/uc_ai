-- ============================================================================
-- Register the built-in client tools
-- ============================================================================
-- Idempotent (merge), so it runs on a fresh install and on every package
-- upgrade. Four client tools run an action in the browser of the chat user after
-- the turn: apex_refresh_region, apex_navigate, apex_set_item and
-- apex_show_message. They stay hidden from the model unless a policy row of
-- uc_ai_chat_client_policy enables them (see uc_ai_chat_client.allow_tool).

begin
  uc_ai_chat_client.register_builtin_tools;
end;
/

commit;
