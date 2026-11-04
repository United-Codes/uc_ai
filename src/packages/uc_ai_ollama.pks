create or replace package uc_ai_ollama 
  authid definer
as
  -- @dblinter ignore(g-7230): allow use of global variables

  /**
  * UC AI
  * PL/SQL SDK to integrate AI capabilities into Oracle databases.
  * 
  * Licensed under the GNU Lesser General Public License v3.0
  * Copyright (c) 2025-present United Codes
  * https://www.united-codes.com
  */

  -- See https://ollama.com/library for available models

  g_apex_web_credential varchar2(255 char);
  g_use_responses_api boolean := true;

  /*
   * Ollama implementation for text generation
   */
  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t;

  function generate_embeddings (
    p_input in json_array_t
  , p_model in uc_ai.model_type
  , p_settings in uc_ai_settings.t_settings default null
  ) return json_object_t;


  /*
   * Converts standardized LM messages into Ollama's /api/chat messages array.
   *
   * Exposed so the request payload can be asserted without an HTTP call (see
   * test_uc_ai_reasoning_replay). Not part of the stable public API - the message
   * shape follows whatever the provider requires and may change.
   */
  procedure convert_lm_messages_to_ollama(
    p_lm_messages in json_array_t,
    po_ollama_messages out nocopy json_array_t
  );

end uc_ai_ollama;
/
