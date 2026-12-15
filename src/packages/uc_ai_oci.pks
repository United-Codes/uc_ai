create or replace package uc_ai_oci 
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

  -- Oracle Cloud Infrastructure (OCI) Generative AI models
  -- See https://docs.oracle.com/en-us/iaas/Content/generative-ai/overview.htm
  
  -- Meta Llama models
  c_model_llama_4_maverick          constant uc_ai.model_type := 'meta.llama-4-maverick-17b-128e-instruct-fp8';
  c_model_llama_4_scout             constant uc_ai.model_type := 'meta.llama-4-scout-17b-16e-instruct';
  c_model_llama_3_3_70b             constant uc_ai.model_type := 'meta.llama-3.3-70b-instruct';
  c_model_llama_3_2_11b_vision      constant uc_ai.model_type := 'meta.llama-3.2-11b-vision-instruct';
  
  -- Cohere Command models
  c_model_cohere_command_a_reasoning constant uc_ai.model_type := 'cohere.command-a-reasoning';
  c_model_cohere_command_a_vision    constant uc_ai.model_type := 'cohere.command-a-vision';
  c_model_cohere_command_a_03_2025   constant uc_ai.model_type := 'cohere.command-a-03-2025';

  -- Google models (on OCI)
  c_model_google_gemini_2_5_pro        constant uc_ai.model_type := 'google.gemini-2.5-pro';
  c_model_google_gemini_2_5_flash      constant uc_ai.model_type := 'google.gemini-2.5-flash';
  c_model_google_gemini_2_5_flash_lite constant uc_ai.model_type := 'google.gemini-2.5-flash-lite';

  -- xAI Grok models
  c_model_grok_4_7                  constant uc_ai.model_type := 'xai.grok-4.7';
  c_model_grok_4_6                  constant uc_ai.model_type := 'xai.grok-4.6';
  c_model_grok_4_3                  constant uc_ai.model_type := 'xai.grok-4.3';
  c_model_grok_4_20_multi_agent     constant uc_ai.model_type := 'xai.grok-4.20-multi-agent';
  c_model_grok_4_20                 constant uc_ai.model_type := 'xai.grok-4.20';

  -- OpenAI models
  c_model_gpt_oss_120b              constant uc_ai.model_type := 'openai.gpt-oss-120b';
  c_model_gpt_oss_20b               constant uc_ai.model_type := 'openai.gpt-oss-20b';

  -- Oracle retired these models in on-demand mode. Requests to them fail.
  -- They stay here for backward compatibility of code that references the constants.
  -- See https://docs.oracle.com/en-us/iaas/Content/generative-ai/deprecating-on-demand.htm
  c_model_llama_3_2_90b_vision      constant uc_ai.model_type := 'meta.llama-3.2-90b-vision-instruct';
  c_model_llama_3_1_405b            constant uc_ai.model_type := 'meta.llama-3.1-405b-instruct';
  c_model_cohere_command_r_plus     constant uc_ai.model_type := 'cohere.command-r-plus-08-2024';
  c_model_cohere_command_r          constant uc_ai.model_type := 'cohere.command-r-08-2024';
  c_model_grok_code_fast_1          constant uc_ai.model_type := 'xai.grok-code-fast-1';
  c_model_grok_4_1_fast             constant uc_ai.model_type := 'xai.grok-4.1-fast';
  c_model_grok_4_fast               constant uc_ai.model_type := 'xai.grok-4-fast';
  c_model_grok_4                    constant uc_ai.model_type := 'xai.grok-4';
  c_model_grok_3                    constant uc_ai.model_type := 'xai.grok-3';
  c_model_grok_3_mini               constant uc_ai.model_type := 'xai.grok-3-mini';
  c_model_grok_3_fast               constant uc_ai.model_type := 'xai.grok-3-fast';
  c_model_grok_3_mini_fast          constant uc_ai.model_type := 'xai.grok-3-mini-fast';

  -- Cohere Embedding models
  -- See https://docs.oracle.com/en-us/iaas/api/#/en/generative-ai-inference/20231130/EmbedTextResult/EmbedText
  c_model_cohere_embed_4                          constant uc_ai.model_type := 'cohere.embed-v4.0';
  c_model_cohere_embed_english_image_3            constant uc_ai.model_type := 'cohere.embed-english-image-v3.0';
  c_model_cohere_embed_english_light_image_3      constant uc_ai.model_type := 'cohere.embed-english-light-image-v3.0';
  c_model_cohere_embed_multi_image_3               constant uc_ai.model_type := 'cohere.embed-multilingual-image-v3.0';
  c_model_cohere_embed_multi_image_light_3        constant uc_ai.model_type := 'cohere.embed-multilingual-light-image-v3.0';
  c_model_cohere_embed_english_3                  constant uc_ai.model_type := 'cohere.embed-english-v3.0';
  c_model_cohere_embed_english_light_3            constant uc_ai.model_type := 'cohere.embed-english-light-v3.0';
  c_model_cohere_embed_multi_3                    constant uc_ai.model_type := 'cohere.embed-multilingual-v3.0';
  c_model_cohere_embed_multi_light_3              constant uc_ai.model_type := 'cohere.embed-multilingual-light-v3.0';

  -- Global settings for OCI
  g_compartment_id varchar2(255 char); -- OCID of the compartment to use
  g_serving_type varchar2(64 char) := 'ON_DEMAND'; -- ON_DEMAND or DEDICATED
  -- OCID of the dedicated AI cluster endpoint. Required when g_serving_type is
  -- DEDICATED: that serving mode addresses the cluster endpoint and carries no
  -- model id. Ignored for ON_DEMAND.
  g_endpoint_id varchar2(255 char);
  g_region varchar2(64 char) := 'us-ashburn-1'; -- OCI region for API endpoint
  g_apex_web_credential varchar2(255 char);
  g_use_responses_api boolean := true;
  g_max_tokens pls_integer := 4096; -- Default max output tokens for OCI chat requests (GENERIC & COHERE)

  /*
   * Oracle Cloud Infrastructure (OCI) Generative AI implementation for text generation 
   */
  function generate_text (
    p_messages       in json_array_t
  , p_model          in uc_ai.model_type
  , p_max_tool_calls in pls_integer
  , p_settings       in uc_ai_settings.t_settings default null
  ) return json_object_t;

  /*
   * Oracle Cloud Infrastructure (OCI) implementation for embeddings generation
   * 
   * p_input: JSON array of strings to embed
   * p_model: Embedding model to use (e.g., cohere.embed-english-v3.0)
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
   * Converts standardized LM messages into the OCI generic (non-Cohere) chat
   * request format.
   *
   * Exposed so the request payload can be asserted without an HTTP call (see
   * test_uc_ai_reasoning_replay). Not part of the stable public API - the message
   * shape follows whatever the provider requires and may change.
   */
  procedure convert_lm_messages_to_generic_oci(
    p_lm_messages in json_array_t,
    po_oci_messages out nocopy json_array_t
  );


  /*
   * Converts standardized LM messages into the OCI Cohere chat request format,
   * which splits the system prompt and the current user message out of the history.
   *
   * Exposed for the same reason as convert_lm_messages_to_generic_oci above.
   */
  procedure convert_lm_messages_to_cohere_oci(
    p_lm_messages in json_array_t,
    po_oci_messages out nocopy json_array_t,
    po_system_prompt out nocopy clob,
    po_user_message out nocopy clob
  );

end uc_ai_oci;
/
