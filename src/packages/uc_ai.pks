create or replace package uc_ai 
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

  c_version     constant varchar2(16 char) := '26.5';
  c_version_num constant number := 20260500;

  subtype provider_type is varchar2(64 char);
  c_provider_openai     constant provider_type := 'openai';
  c_provider_anthropic  constant provider_type := 'anthropic';
  c_provider_google     constant provider_type := 'google';
  c_provider_ollama     constant provider_type := 'ollama';
  c_provider_oci        constant provider_type := 'oci';
  c_provider_xai        constant provider_type := 'xai';
  c_provider_openrouter constant provider_type := 'openrouter';
  c_provider_mistral    constant provider_type := 'mistral';
  c_provider_zai        constant provider_type := 'zai';
  -- not a chat provider: TypeSafe jev only answers uc_ai.decide (no generate_text)
  c_provider_typesafe   constant provider_type := 'typesafe';
  -- not a chat provider: Tesseract (through an Apache Tika server) only answers uc_ai.ocr
  c_provider_tesseract  constant provider_type := 'tesseract';

  -- not a real provider, but usable for any provider that supports Responses API
  c_provider_responses_api constant provider_type := 'responses_api';

  subtype model_type is varchar2(128 char);

  subtype finish_reason_type is varchar2(64 char);

  c_finish_reason_tool_calls     constant finish_reason_type := 'tool_calls';
  c_finish_reason_stop           constant finish_reason_type := 'stop';
  c_finish_reason_length         constant finish_reason_type := 'length';
  c_finish_reason_content_filter constant finish_reason_type := 'content_filter';

  -- general global settings
  g_base_url varchar2(4000 char);

  -- extra HTTP request headers sent with every provider REST request,
  -- appended after the framework's base headers (Content-Type, auth, ...)
  -- e.g. uc_ai.g_extra_headers('X-Tenant-Id') := 'acme';
  type t_extra_headers is table of varchar2(4000 char) index by varchar2(255 char);
  -- @dblinter ignore(g-9105): public package-global collection, g_ prefix is intended (not a local var)
  g_extra_headers t_extra_headers;

  -- extra top-level JSON properties shallow-merged into every provider request
  -- body, for parameters the SDK does not wrap (e.g. top_p, stop_sequences,
  -- service_tier, metadata, Anthropic cache_control). Applied after the
  -- framework's own keys but BEFORE messages/model are added, so those reserved
  -- keys cannot be clobbered. Top-level keys override; nested objects replace
  -- wholesale. e.g. uc_ai.g_extra_body := json_object_t('{"top_p":0.9}');
  -- @dblinter ignore(g-9105): public package-global, g_ prefix is intended (not a local var)
  g_extra_body json_object_t;

  -- raw, provider-native tool definitions appended verbatim to the request's
  -- `tools` array. These are executed server-side by the provider, NOT locally,
  -- so they are sent as-is with no framework wrapping. e.g.
  --   Anthropic:         {"type":"web_search_20250305","name":"web_search"}
  --   OpenAI Responses:  {"type":"web_search_preview"}
  -- @dblinter ignore(g-9105): public package-global, g_ prefix is intended (not a local var)
  g_provider_tools json_array_t;

  -- reasoning level constants
  c_reasoning_level_low    constant varchar2(10 char) := 'low';
  c_reasoning_level_medium constant varchar2(10 char) := 'medium';
  c_reasoning_level_high   constant varchar2(10 char) := 'high';

  -- reasoning global settings
  g_enable_reasoning boolean := false;
  g_reasoning_level varchar2(10 char); -- use c_reasoning_level_* constants

  -- tools relevant global settings
  g_enable_tools boolean := false;
  g_tool_tags apex_t_varchar2;
  g_max_tool_calls pls_integer;

  -- HTTP transfer timeout in seconds for every provider REST request (chat,
  -- embeddings, OCR, decisions). null keeps the default: 180 seconds, or 300
  -- for OCR and decisions.
  g_transfer_timeout pls_integer;
  -- Programmatic tool calling ("code mode"): when true (and tools are enabled),
  -- generate_text also offers the uc_ai__run_code meta-tool, letting the model
  -- author a JS program that orchestrates the other tools in-database via Oracle
  -- MLE, returning only its final result. Opt-in per call and requires the MLE
  -- sandbox from scripts/install_ptc_sandbox.sql (23ai+): when the model calls the
  -- meta-tool without it, the run fails with a clear "sandbox not installed" error.
  g_enable_programmatic_tools boolean := false;

  -- global settings for APEX Web Credentials
  g_apex_web_credential varchar2(255 char);

  -- Usage log: one metadata-only row in uc_ai_usage_log per provider call
  -- (generate_text, embed, ocr, decide). Never holds a prompt, a result, a file
  -- or an error message. See uc_ai_usage_api.
  --   null / autonomous  the row is written in an autonomous transaction and
  --                      committed, so it survives a rollback of the caller
  --                      (default: null means autonomous)
  --   transaction        plain insert in the caller's transaction, no commit
  --   off                no row
  -- reset_globals sets it back to null (= autonomous).
  c_usage_log_off         constant varchar2(20 char) := 'off';
  c_usage_log_autonomous  constant varchar2(20 char) := 'autonomous';
  c_usage_log_transaction constant varchar2(20 char) := 'transaction';
  g_usage_log varchar2(20 char);

  -- event callback constants
  subtype event_type is varchar2(32 char);
  c_event_assistant_text      constant event_type := 'assistant_text';
  c_event_assistant_reasoning constant event_type := 'assistant_reasoning';
  c_event_tool_call           constant event_type := 'tool_call';
  c_event_tool_result         constant event_type := 'tool_result';
  c_event_response_complete   constant event_type := 'response_complete';

  -- event callback globals (session-scoped; persist across reset_globals)
  g_event_callback varchar2(128 char);
  g_callback_fatal boolean := false;

  -- correlation id for an active generate_text call (set/cleared by the framework)
  g_request_id varchar2(32 char);

  -- internal use only
  g_provider_override varchar2(4000 char);

  -- Key under which the run context is handed to every tool. The framework adds
  -- it to the tool's arguments JSON after the model produced them, so no model
  -- ever sees it. Reserved: a tool may not declare a parameter with this name.
  c_run_context_key constant varchar2(30 char) := '_ctx';

  -- Execution context (internal use only; set by the agent layer around a run).
  -- generate_text runs (and their tool-calling loops) originate deep below the
  -- agent layer, where the calling agent/user is otherwise unknown. The agent
  -- layer publishes this context here so build_from_globals can snapshot it into
  -- the per-call settings record and the per-tool-call hook can attribute a tool
  -- call to its agent and caller. Fields are null for standalone generate_text.
  type t_exec_context is record (
    agent_id    number
  , agent_code  varchar2(255 char)
  , created_by  varchar2(255 char)
  , session_id  varchar2(255 char)
  , apex_app_id number
    -- Execution row of the run that is active. Published per execution (not
    -- just per top-level turn) so a run started from inside this one - a tool
    -- handler that delegates to another agent, a PL/SQL workflow step - can be
    -- recorded as its child instead of as a turn of its own.
  , exec_id     number
    -- Run context: name/value pairs bound to this run (document_id, tenant_id,
    -- ...), serialized as a JSON object. Never sent to a model. Handed to every
    -- tool under c_run_context_key, used to fill prompt placeholders, and used
    -- by the Pro memory layer to scope a store. Held as a CLOB, not a
    -- json_object_t: JSON DOM types are references, so a record assignment
    -- would copy a pointer and the save/restore around a nested run could not
    -- protect the caller's bag.
  , run_context clob
    -- Principal on whose behalf the run acts: the user a tool call is
    -- attributed to and the user who may approve it. A top-level run takes the
    -- caller's p_acting_user, else created_by. A nested run inherits it from
    -- the run it started from.
  , acting_user varchar2(255 char)
    -- Who can answer an approval request for this run (for example
    -- 'uc_ai_chat'). Null when nobody can. Set by a top-level run only and
    -- never inherited: a nested run cannot ask anybody.
  , approver    varchar2(30 char)
    -- Minutes a new approval request of this run waits for a decision. Null: the
    -- default of uc_ai_tool_approval. Set by a top-level run only and never
    -- inherited: a nested run cannot ask anybody.
  , approval_ttl_minutes pls_integer
  );

  e_max_calls_exceeded exception;
  pragma exception_init(e_max_calls_exceeded, -20301);
  e_error_response exception;
  pragma exception_init(e_error_response, -20302);
  e_unhandled_format exception;
  pragma exception_init(e_unhandled_format, -20303);
  e_format_processing_error exception;
  pragma exception_init(e_format_processing_error, -20304);
  e_model_not_found_error exception;
  pragma exception_init(e_model_not_found_error, -20305);

  /*
   * Main interface for AI text generation
   * Routes to OpenAI implementation - could be extended for provider selection
   * 
   * See https://www.united-codes.com/products/uc-ai/docs/api/generate_text/ for API documentation
   */
  function generate_text (
    p_user_prompt           in clob
  , p_system_prompt         in clob default null
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t;

  function generate_text (
    p_messages              in json_array_t
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t;

  /*
   * Config-driven variants of generate_text.
   *
   * These take a JSON config object (the same structure accepted by
   * uc_ai_prompt_profiles_api.apply_model_config, e.g.
   *   {"g_enable_tools": true, "g_tool_tags": ["math"],
   *    "g_extra_headers": {"X-Tenant-Id": "acme"},
   *    "openai": {"g_use_responses_api": false}} )
   * and derive this call's configuration from it directly, WITHOUT reading or
   * mutating the package globals. This lets other libraries call generate_text
   * with a self-contained config instead of setting globals first, and is safe to
   * call concurrently / re-entrantly (each call owns its settings on the stack).
   *
   * Keys absent from p_config fall back to the framework defaults (the values
   * uc_ai.reset_globals restores), not to the current global values.
   */
  function generate_text (
    p_user_prompt           in clob
  , p_system_prompt         in clob default null
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_config                in json_object_t
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t;

  function generate_text (
    p_messages              in json_array_t
  , p_provider              in provider_type
  , p_model                 in model_type
  , p_config                in json_object_t
  , p_max_tool_calls        in pls_integer default null
  , p_response_json_schema  in json_object_t default null
  , p_run_context           in json_object_t default null
  ) return json_object_t;

  function generate_embeddings (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  ) return json_array_t;

  /*
   * Config-driven variant of generate_embeddings.
   *
   * Takes the same JSON config object as the config-driven generate_text
   * overloads (the structure accepted by uc_ai_prompt_profiles_api.apply_model_config)
   * and derives this call's configuration from it directly, WITHOUT reading or
   * mutating the package globals. Lets other libraries request embeddings with a
   * self-contained config; safe to call concurrently / re-entrantly.
   *
   * Keys absent from p_config fall back to the framework defaults (the values
   * uc_ai.reset_globals restores), not to the current global values.
   *
   * p_run_context (last parameter, optional; only on this config overload): name/
   * value pairs for attribution in the usage log (run_context column of
   * uc_ai_usage_log), for example a document id. Outside an agent run it is stored
   * as given. Inside an agent run the row holds these keys plus the keys of the
   * run's context; the run's keys win on a conflict. The reserved key
   * c_run_context_key is never stored. Never sent to a provider.
   * The overloads without p_config have no p_run_context (so that a positional
   * call with a p_config stays unambiguous). To attach a run context to
   * embeddings, call this overload. p_config can be an empty json_object_t(): it
   * behaves like the framework defaults (the same as uc_ai.reset_globals), but
   * this variant does not read the package globals.
   */
  function generate_embeddings (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  , p_config in json_object_t
  , p_run_context in json_object_t default null
  ) return json_array_t;

  /*
   * Embeddings with token usage. Same parameters as generate_embeddings; returns
   * a JSON object:
   *   {"embeddings": [[...], [...]],
   *    "usage": {"prompt_tokens": n, "total_tokens": n},
   *    "provider": "...", "model": "..."}
   * embeddings has one vector per input text, in input order. usage uses the
   * key names of the usage object of generate_text. An embedding has no output
   * tokens, so completion_tokens is absent (not 0). A count the provider does not
   * report is JSON null: UC AI never computes or guesses a count.
   *   OpenAI, OpenRouter, Mistral: usage.prompt_tokens, usage.total_tokens
   *   OCI: usage.promptTokens, usage.totalTokens
   *   Ollama: prompt_eval_count (for both keys)
   *   Google: usageMetadata.promptTokenCount and totalTokenCount, when sent
   * generate_embeddings returns only the embeddings array of this result.
   */
  function embed (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  ) return json_object_t;

  /*
   * Config-driven variant of embed (same mechanism as the config-driven variant
   * of generate_embeddings: the package globals are not read or changed).
   *
   * p_run_context (last parameter, optional; only on this config overload): name/
   * value pairs for attribution in the usage log (run_context column of
   * uc_ai_usage_log), for example a document id. Outside an agent run it is stored
   * as given. Inside an agent run the row holds these keys plus the keys of the
   * run's context; the run's keys win on a conflict. The reserved key
   * c_run_context_key is never stored. Never sent to a provider.
   * The overloads without p_config have no p_run_context (so that a positional
   * call with a p_config stays unambiguous). To attach a run context to
   * embeddings, call this overload. p_config can be an empty json_object_t(): it
   * behaves like the framework defaults (the same as uc_ai.reset_globals), but
   * this variant does not read the package globals.
   */
  function embed (
    p_input in json_array_t
  , p_provider in provider_type
  , p_model in model_type
  , p_config in json_object_t
  , p_run_context in json_object_t default null
  ) return json_object_t;

  /*
   * OCR: extract text from a PDF or an image.
   *
   * Returns a provider-neutral JSON object: markdown (all pages joined with a
   * blank line), pages (index, markdown, blocks with normalized boxes, dimensions),
   * usage (only what the provider reports), model, warnings and raw (the provider
   * response). See uc_ai_ocr for the full shape.
   *
   * p_provider is required: c_provider_mistral, c_provider_oci,
   * c_provider_ollama or c_provider_tesseract (an Apache Tika server at
   * g_base_url). p_model null uses the provider default (Mistral:
   * uc_ai_mistral.c_model_mistral_ocr). p_options holds provider options, passed
   * on as they are. Neutral keys: pages, tables. The key extra_body (an object)
   * is merged into the request body; the keys model and document always win.
   *
   * An unsupported media type raises -20508 before any request is sent. A
   * provider error raises -20302.
   *
   * Settings such as g_apex_web_credential come from the package globals, like in
   * generate_text.
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function ocr (
    p_document   in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t;

  /*
   * OCR of a document behind a public URL or a data: URL (Mistral only). A
   * data: URL is limited by the varchar2 size; use the blob overload for a
   * larger file.
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function ocr (
    p_url        in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t;

  /*
   * Same as ocr, returns only the text (result.markdown).
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function ocr_text (
    p_document   in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return clob;

  /*
   * Transcription: turn speech in an audio file into text.
   *
   * Returns a provider-neutral JSON object: text, segments (text, start, end in
   * seconds, speaker), words (only when the provider returns word timings),
   * language (ISO-639-1 or null), duration_seconds, usage (only what the provider
   * reports: audio_seconds, input_tokens, output_tokens, total_tokens), model,
   * warnings and raw (the provider response). See uc_ai_transcription for the full
   * shape.
   *
   * p_provider is required: c_provider_openai, c_provider_mistral, c_provider_xai
   * or c_provider_google. OpenAI also serves OpenAI-compatible Whisper servers
   * (whisper.cpp server, speaches) through g_base_url. p_model null uses the
   * provider default (OpenAI: uc_ai_openai.c_model_gpt_4o_transcribe, Mistral:
   * uc_ai_mistral.c_model_voxtral_mini_transcribe_3_0, xAI:
   * uc_ai_xai.c_model_grok_voice_transcribe_2_0, Google:
   * uc_ai_google.c_model_gemini_3_5_transcribe).
   *
   * p_media_type: audio/mpeg, audio/wav, audio/mp4, audio/ogg, audio/flac or
   * audio/webm (aliases such as audio/mp3 and audio/x-wav are normalised). Null or
   * application/octet-stream: the type is detected from the first bytes. A type
   * the provider does not support raises -20508 before any request is sent.
   *
   * p_options holds neutral options: language (ISO-639-1), prompt (context text),
   * keywords (array of terms), timestamps (array of 'word' and / or 'segment'),
   * diarize (boolean) and extra_body (an object that is added to the request: form
   * fields for OpenAI, Mistral and xAI, JSON keys for Google; the keys model and
   * file, for Google model and input, always win). An option the provider or model
   * does not support adds a text to warnings. A value with the wrong shape raises
   * -20503, as does an empty audio file or a file over the limit of the provider
   * (OpenAI: 25 MB).
   *
   * A provider error (for example an unknown model) raises -20302.
   *
   * Settings such as g_apex_web_credential come from the package globals, like in
   * generate_text.
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function transcribe (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t;

  /*
   * Same as transcribe, returns only the text (result.text).
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function transcribe_text (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in provider_type
  , p_model      in model_type default null
  , p_options    in json_object_t default null
  , p_run_context in json_object_t default null
  ) return clob;

  /*
   * EXPERIMENTAL. Decide typed answers to named questions against one shared
   * state. The provider APIs behind it are in beta, so the shape of the result can
   * still change.
   *
   * p_state is text (or JSON serialised with to_clob). p_questions is an object
   * keyed by question id; each question has a type (boolean, choice or score),
   * instructions and criteria (see uc_ai_decisions for the full shape). p_files
   * holds uc_ai_message_api.create_file_content objects; only images (png, jpeg,
   * webp) are supported, by OpenAI (png, jpeg, webp) and TypeSafe jev (png, jpeg). Google also takes
   * heic, heif, gif, bmp, tiff and PDF. OpenRouter takes text only.
   *
   * Returns a provider-neutral JSON object: answers (keyed by question id, with
   * probabilities), usage, model, provider_metadata (confidence), warnings and raw
   * (the provider response). See uc_ai_decisions for the full shape. A question the
   * provider refuses gets the answer {"type": "refused"} and the call does not
   * raise; check the answer type before you read choice, score or probability.
   *
   * p_provider is required; the supported providers are c_provider_openai,
   * c_provider_typesafe, c_provider_openrouter and c_provider_google. p_model null uses the provider
   * default (OpenAI: uc_ai_openai.c_model_gpt_6_luna, TypeSafe:
   * uc_ai_typesafe.c_model_jev_latest, OpenRouter:
   * uc_ai_openrouter.c_decision_model_jev, Google: uc_ai_google.c_model_gemini_decision_1).
   * p_options: safety_identifier (OpenAI only) and extra_body (an object merged
   * into the request; the keys model, input/state and questions always win). Other
   * keys are ignored with a warning.
   *
   * Malformed questions or input raise -20503, input the provider cannot take
   * raises -20508 (both before any request is sent). A provider error raises
   * -20302, answers that do not match the questions -20304. Probabilities that do not
   * add up are not errors: they add a text to warnings.
   *
   * Settings such as g_apex_web_credential and g_base_url come from the package
   * globals, like in generate_text.
   *
   * p_run_context (last parameter, optional): name/value pairs for attribution in
   * the usage log (run_context column of uc_ai_usage_log), for example a document
   * id. Outside an agent run it is stored as given. Inside an agent run the row
   * holds these keys plus the keys of the run's context; the run's keys win on a
   * conflict. The reserved key c_run_context_key is never stored. Never sent to a
   * provider.
   */
  function decide (
    p_state     in clob
  , p_questions in json_object_t
  , p_provider  in provider_type
  , p_model     in model_type default null
  , p_files     in json_array_t default null
  , p_options   in json_object_t default null
  , p_run_context in json_object_t default null
  ) return json_object_t;

  /*
   * Resets all global variables in uc_ai and provider packages to their default values.
   * Note: g_event_callback is intentionally preserved across resets (long-lived registration).
   */
  procedure reset_globals;

  /*
   * Register a PL/SQL procedure to receive AI activity events during generate_text calls.
   *
   * The procedure must have the signature:
   *   procedure <name>(
   *     p_request_id in varchar2,
   *     p_event_type in varchar2,
   *     p_event_data in clob          -- JSON serialized; parse with json_object_t.parse if needed
   *   );
   *
   * CLOB is used instead of json_object_t because PL/SQL object types cannot be bound via
   * EXECUTE IMMEDIATE. The CLOB is safe to store/forward beyond the callback scope.
   *
   * @param p_proc_name Qualified procedure name (e.g. 'MY_PKG.ON_AI_EVENT'). Null to clear.
   */
  procedure set_event_callback(p_proc_name in varchar2);

  /*
   * Clear the registered event callback.
   */
  procedure clear_event_callback;

  /*
   * Reads one key out of a serialized run-context bag (t_exec_context.run_context
   * or uc_ai_settings.t_settings.ctx_run_context). Returns null when the bag is
   * null, is not a JSON object, does not have the key, or holds JSON null there.
   *
   * A scalar comes back as its plain text ("7", 12, true); an object or an array
   * comes back serialized. The result is capped at 4000 characters. Tools get the
   * whole bag under c_run_context_key, so nothing is lost by the cap: it applies
   * only where UC AI itself reads one key.
   *
   * Pure: it reads no package state, so it can never be used as an ambient
   * getter. Callers must already hold the bag.
   */
  function run_context_value(
    p_run_context in clob
  , p_key         in varchar2
  ) return varchar2;

  /*
   * Internal: returns the current execution context (see t_exec_context). Used
   * by uc_ai_settings.build_from_globals to snapshot the context into the
   * per-call settings record. Fields are null when set outside an agent run.
   */
  function get_exec_context return t_exec_context;

  /*
   * Internal: publishes the execution context for the currently running agent.
   * Called by the agent layer (uc_ai_agents_api.execute_agent) around a run,
   * using save/restore so nested executions do not clobber their caller's
   * context. Not intended for user code.
   */
  procedure set_exec_context(p_context in t_exec_context);

  /*
   * Internal: clears the execution context (all fields null). Equivalent to
   * set_exec_context with an uninitialised record.
   */
  procedure clear_exec_context;

  /*
   * Internal: invokes the registered event callback. Called by uc_ai_message_api content
   * builders and by generate_text on completion. Not intended for user code.
   */
  procedure fire_event(
    p_event_type in varchar2
  , p_event_data in json_object_t
  );

end uc_ai;
/
