create or replace package uc_ai_openai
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

  g_use_responses_api boolean := true;

  -- get from https://developers.openai.com/api/docs/pricing
  c_model_gpt_6_1_sol constant uc_ai.model_type := 'gpt-6.1-sol';
  c_model_gpt_6_sol constant uc_ai.model_type := 'gpt-6-sol';
  c_model_gpt_6_luna constant uc_ai.model_type := 'gpt-6-luna';
  c_model_gpt_6_astra constant uc_ai.model_type := 'gpt-6-astra';
  c_model_gpt_5_6_sol constant uc_ai.model_type := 'gpt-5.6-sol';
  c_model_gpt_5_6_terra constant uc_ai.model_type := 'gpt-5.6-terra';
  c_model_gpt_5_6_luna constant uc_ai.model_type := 'gpt-5.6-luna';

  c_model_gpt_5_5 constant uc_ai.model_type := 'gpt-5.5';
  c_model_gpt_5_5_pro constant uc_ai.model_type := 'gpt-5.5-pro';

  c_model_gpt_5_4 constant uc_ai.model_type := 'gpt-5.4';
  c_model_gpt_5_4_mini constant uc_ai.model_type := 'gpt-5.4-mini';
  c_model_gpt_5_4_nano constant uc_ai.model_type := 'gpt-5.4-nano';
  c_model_gpt_5_4_pro constant uc_ai.model_type := 'gpt-5.4-pro';

  c_model_gpt_5_2 constant uc_ai.model_type := 'gpt-5.2';
  c_model_gpt_5_2_pro constant uc_ai.model_type := 'gpt-5.2-pro';

  c_model_gpt_5_1 constant uc_ai.model_type := 'gpt-5.1';

  c_model_gpt_5 constant uc_ai.model_type := 'gpt-5';
  c_model_gpt_5_mini constant uc_ai.model_type := 'gpt-5-mini';
  c_model_gpt_5_nano constant uc_ai.model_type := 'gpt-5-nano';
  c_model_gpt_5_pro constant uc_ai.model_type := 'gpt-5-pro';

  c_model_gpt_4_1 constant uc_ai.model_type := 'gpt-4.1';
  c_model_gpt_4_1_mini constant uc_ai.model_type := 'gpt-4.1-mini';
  c_model_gpt_4o constant uc_ai.model_type := 'gpt-4o';
  c_model_gpt_4o_mini constant uc_ai.model_type := 'gpt-4o-mini';

  c_model_gpt_o3 constant uc_ai.model_type := 'o3';
  c_model_gpt_o3_pro constant uc_ai.model_type := 'o3-pro';

  -- OpenAI shut down these models. Requests to them fail.
  -- They stay here for backward compatibility of code that references the constants.
  -- See https://developers.openai.com/api/docs/deprecations
  c_model_gpt_4_1_nano constant uc_ai.model_type := 'gpt-4.1-nano';
  c_model_gpt_o1 constant uc_ai.model_type := 'o1';
  c_model_gpt_o1_pro constant uc_ai.model_type := 'o1-pro';
  c_model_gpt_o3_mini constant uc_ai.model_type := 'o3-mini';
  c_model_gpt_o4_mini constant uc_ai.model_type := 'o4-mini';
  c_model_gpt_o3_deep_research constant uc_ai.model_type := 'o3-deep-research';
  c_model_gpt_o4_mini_deep_research constant uc_ai.model_type := 'o4-mini-deep-research';
  c_model_gpt_4_5 constant uc_ai.model_type := 'gpt-4.5-preview';
  c_model_gpt_o1_mini constant uc_ai.model_type := 'o1-mini';
  c_model_chatgpt_4o constant uc_ai.model_type := 'chatgpt-4o-latest';
  c_model_gpt_4_turbo constant uc_ai.model_type := 'gpt-4-turbo';
  c_model_gpt_4 constant uc_ai.model_type := 'gpt-4';
  c_model_gpt_4_32k constant uc_ai.model_type := 'gpt-4-32k';
  c_model_gpt_3_5_turbo constant uc_ai.model_type := 'gpt-3.5-turbo';

  -- How many reasoning tokens to generate before creating a response
  -- More info at https://platform.openai.com/docs/guides/reasoning?api-mode=responses
  g_reasoning_effort varchar2(32 char) := 'low'; -- 'minimal', 'low', 'medium', 'high', 'xhigh'

  -- type: HTTP-Header, credential-name: Authorization, value: Bearer <token>
  g_apex_web_credential varchar2(255 char);

  -- Embedding models: https://platform.openai.com/docs/guides/embeddings#embedding-models
  -- Transcription models: use with uc_ai.transcribe, not with generate_text
  -- See https://platform.openai.com/docs/guides/speech-to-text
  c_model_whisper_1                 constant uc_ai.model_type := 'whisper-1';
  c_model_gpt_4o_transcribe         constant uc_ai.model_type := 'gpt-4o-transcribe';
  c_model_gpt_4o_mini_transcribe    constant uc_ai.model_type := 'gpt-4o-mini-transcribe';
  c_model_gpt_4o_transcribe_diarize constant uc_ai.model_type := 'gpt-4o-transcribe-diarize';
  c_model_gpt_transcribe            constant uc_ai.model_type := 'gpt-transcribe';

  c_model_text_embedding_3_small constant uc_ai.model_type := 'text-embedding-3-small';
  c_model_text_embedding_3_large constant uc_ai.model_type := 'text-embedding-3-large';
  c_model_text_embedding_ada_002 constant uc_ai.model_type := 'text-embedding-ada-002';

  /*
   * OpenAI implementation for text generation
   */
  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_schema         in json_object_t default null
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t;

  /*
   * OpenAI implementation for embeddings generation
   *
   * p_input: JSON array of strings to embed
   * p_model: Embedding model to use (e.g., text-embedding-3-small)
   *
   * Returns: JSON object {"embeddings": [one array per input string], "usage": {"prompt_tokens", "total_tokens"}}
   * (a count the provider does not report is null)
   */
  function generate_embeddings (
    p_input in json_array_t
  , p_model in uc_ai.model_type
  , p_settings in uc_ai_settings.t_settings default null
  ) return json_object_t;

end uc_ai_openai;
/
