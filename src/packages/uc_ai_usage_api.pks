create or replace package uc_ai_usage_api
  authid definer
as
  /**
  * UC AI
  * PL/SQL SDK to integrate AI capabilities into Oracle databases.
  *
  * Licensed under the GNU Lesser General Public License v3.0
  * Copyright (c) 2025-present United Codes
  * https://www.united-codes.com
  */

  /*
   * Usage log: one metadata-only row in uc_ai_usage_log per provider call.
   *
   * It is ON by default (mode autonomous). Set uc_ai.g_usage_log (or the
   * g_usage_log key of a p_config or a prompt profile model configuration) to:
   *   null / autonomous  the row is written in an autonomous transaction and
   *                      committed, so it survives a rollback of the caller
   *   transaction        plain insert in the caller's transaction, no commit
   *   off                no row
   * The table is the place to read token spend of every provider call, inside
   * and outside agent runs. A row of a call in an agent run carries agent_code
   * and agent_execution_id. Its run_context holds the keys of the caller's
   * p_run_context plus the keys of the run's context (the run's keys win; the
   * reserved _ctx key is removed). Tools still see only the run's context.
   *
   * A row never holds a prompt, a message, a result, a file, a tool argument or
   * an error message. See docs: guides/usage-log.
   */

  /*
   * Internal: called by uc_ai after a provider call returned or raised. Reads the
   * mode from p_settings.usage_log (null = autonomous) and returns at once when
   * it is off. Builds the
   * row from the call result (usage numbers and finish reason only) and the
   * execution context in p_settings, then inserts it.
   *
   * It never raises: a failure to write the row is logged through uc_ai_logger
   * and swallowed, because a log row must not break the call it describes.
   *
   * p_result is null for an error call; p_error_code is then the SQLCODE.
   */
  procedure log_call(
    p_settings   in uc_ai_settings.t_settings
  , p_call_type  in varchar2
  , p_provider   in varchar2
  , p_model      in varchar2
  , p_started    in timestamp with time zone
  , p_result     in json_object_t default null
  , p_error_code in number default null
  , p_request_id in varchar2 default null
  );

  /*
   * Inserts one row in the transaction of the caller. No commit.
   */
  procedure insert_row(
    p_row in uc_ai_usage_log%rowtype
  );

  /*
   * Inserts one row in an autonomous transaction and commits it. The row stays
   * when the caller rolls back.
   */
  procedure insert_row_autonomous(
    p_row in uc_ai_usage_log%rowtype
  );

  /*
   * Deletes the rows created before p_older_than. Does not commit: the caller
   * owns the transaction.
   */
  procedure purge(
    p_older_than in timestamp
  );

end uc_ai_usage_api;
/
