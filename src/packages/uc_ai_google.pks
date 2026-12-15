create or replace package uc_ai_google 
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


  -- Google Gemini models
  -- See https://ai.google.dev/gemini-api/docs/models/gemini
  c_model_gemini_4_argon          constant uc_ai.model_type := 'gemini-4-argon';

  c_model_gemini_3_8_flash        constant uc_ai.model_type := 'gemini-3.8-flash';
  c_model_gemini_3_7_flash        constant uc_ai.model_type := 'gemini-3.7-flash';
  c_model_gemini_3_6_flash        constant uc_ai.model_type := 'gemini-3.6-flash';
  c_model_gemini_3_5_flash        constant uc_ai.model_type := 'gemini-3.5-flash';
  c_model_gemini_3_5_flash_lite   constant uc_ai.model_type := 'gemini-3.5-flash-lite';
  c_model_gemini_3_1_flash_lite   constant uc_ai.model_type := 'gemini-3.1-flash-lite';

  c_model_gemini_3_1_pro          constant uc_ai.model_type := 'gemini-3.1-pro-preview';
  c_model_gemini_3_flash          constant uc_ai.model_type := 'gemini-3-flash-preview';

  -- Google shut down this preview model. Requests to it fail.
  c_model_gemini_3_pro            constant uc_ai.model_type := 'gemini-3-pro-preview';

  c_model_gemini_2_5_pro        constant uc_ai.model_type := 'gemini-2.5-pro';
  c_model_gemini_2_5_flash      constant uc_ai.model_type := 'gemini-2.5-flash';
  c_model_gemini_2_5_flash_lite constant uc_ai.model_type := 'gemini-2.5-flash-lite';

  -- Google shut down the models below. Requests to them fail.
  -- They stay here for backward compatibility of code that references the constants.
  c_model_gemini_2_0_flash        constant uc_ai.model_type := 'gemini-2.0-flash';
  c_model_gemini_2_0_flash_lite   constant uc_ai.model_type := 'gemini-2.0-flash-lite';

  c_model_gemini_1_5_flash            constant uc_ai.model_type := 'gemini-1.5-flash';
  c_model_gemini_1_5_flash_8b         constant uc_ai.model_type := 'gemini-1.5-flash-8b';
  c_model_gemini_1_5_pro              constant uc_ai.model_type := 'gemini-1.5-pro';

  -- Decision model. Use with uc_ai.decide (the default model of the provider google there).
  -- It cannot chat: uc_ai.generate_text does not accept it. See https://aistudio.google.com/docs/decisions-api
  c_model_gemini_decision_1    constant uc_ai.model_type := 'gemini-decision-1';

  -- Transcription model: use with uc_ai.transcribe, not with generate_text
  -- See https://ai.google.dev/gemini-api/docs/transcribe
  c_model_gemini_3_5_transcribe constant uc_ai.model_type := 'gemini-3.5-transcribe';

  -- Embedding models
  -- See https://ai.google.dev/gemini-api/docs/embeddings#model-versions
  c_model_gemini_embedding_2   constant uc_ai.model_type := 'gemini-embedding-2-preview';
  c_model_gemini_embedding_001 constant uc_ai.model_type := 'gemini-embedding-001';


  -- Guide the model on the number of thinking tokens to use when generating a response
  -- Min and max values are model-dependent, reasoning can't be disabled with 2.5 Pro
  -- More info at https://ai.google.dev/gemini-api/docs/thinking#set-budget
  g_reasoning_budget pls_integer; -- -1 → dynamic, 0 → no reasoning budget

  -- type: url query string: key=your_api_key
  g_apex_web_credential varchar2(255 char);

  /*
   * Google Gemini implementation for text generation 
   */
  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t;

  -- Optimize embeddings for a specific task
  -- See https://ai.google.dev/gemini-api/docs/embeddings#supported-task-types for supported types
  g_embedding_task_type varchar2(255 char) := 'SEMANTIC_SIMILARITY';

  -- How many dimensions the embedding output should have
  -- See https://ai.google.dev/gemini-api/docs/embeddings#control-embedding-size for-details
  g_embedding_output_dimensions pls_integer := 1536; -- Default is 1536, other valid values depend on the model used

  /*
   * Google Gemini implementation for embeddings generation
   * 
   * p_input: JSON array of strings to embed
   * p_model: Embedding model to use (e.g., gemini-embedding-001)
   * 
   * Returns: JSON object {"embeddings": [one array per input string], "usage": {"prompt_tokens", "total_tokens"}}
   * (a count the provider does not report is null)
   */
  function generate_embeddings (
    p_input in json_array_t
  , p_model in uc_ai.model_type
  , p_settings in uc_ai_settings.t_settings default null
  ) return json_object_t;


  /*
   * Converts standardized LM messages into Google's contents array, lifting the
   * system prompt out into its own field.
   *
   * Exposed so the request payload can be asserted without an HTTP call (see
   * test_uc_ai_reasoning_replay). Not part of the stable public API - the part
   * shape follows whatever the provider requires and may change.
   */
  procedure convert_lm_messages_to_google(
    p_lm_messages in json_array_t,
    po_system_prompt out nocopy clob,
    po_google_messages out nocopy json_array_t
  );

end uc_ai_google;
/
