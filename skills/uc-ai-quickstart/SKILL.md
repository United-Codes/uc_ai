---
name: uc-ai-quickstart
description: Use when calling an AI/LLM (OpenAI, Anthropic Claude, Google Gemini, Ollama, OCI, xAI, Mistral, OpenRouter) from Oracle PL/SQL with the UC AI library — first uc_ai.generate_text call, choosing provider/model constants, setting up API keys (uc_ai_get_key or APEX web credentials), parsing the result object, binding values to a call with p_run_context, continuing conversations, or generating embeddings.
---

# UC AI Quickstart — Calling AI Models from PL/SQL

UC AI is an Oracle PL/SQL framework with a unified API across AI providers. The core call is `uc_ai.generate_text()`, which returns a `json_object_t` with the response, the full message history, and usage statistics.

## Prerequisites

- UC AI installed in the schema (packages `UC_AI`, `UC_AI_OPENAI`, … exist). If not: https://www.united-codes.com/products/uc-ai/docs/guides/installation/
- Oracle Database 12.2+, APEX installed (UC AI uses APEX APIs internally).

## API key setup

Two options — do one of these before any call:

1. **Key function**: the install created `uc_ai_get_key(p_provider in uc_ai.provider_type) return varchar2`. Replace its body so it returns your key per provider.
2. **APEX Web Credential**: create a web credential in the APEX workspace, then set the provider's global to its static ID before calling:

```sql
uc_ai_openai.g_apex_web_credential := 'OPENAI';
-- every provider package has its own g_apex_web_credential;
-- uc_ai.g_apex_web_credential is the cross-provider fallback
```

Setup guides per provider: https://www.united-codes.com/products/uc-ai/docs/guides/installation/#set-up-api-keys

## First call

```sql
declare
  l_result json_object_t;
begin
  -- API key: uc_ai_get_key function or uc_ai_openai.g_apex_web_credential := 'OPENAI';
  l_result := uc_ai.generate_text(
    p_user_prompt   => 'What is Oracle APEX?'
  , p_system_prompt => 'You are a helpful assistant. Answer briefly.'
  , p_provider      => uc_ai.c_provider_openai
  , p_model         => uc_ai_openai.c_model_gpt_5_6_luna
  );

  dbms_output.put_line('Response: ' || l_result.get_clob('final_message'));
  dbms_output.put_line('Tokens: ' || l_result.get_object('usage').get_number('total_tokens'));
end;
/
```

## Providers and models

**Always use the package constants, never string literals.** Provider constants live in `uc_ai` (spec), model constants in each `uc_ai_<provider>` spec. Model constants change with releases — check the installed provider package spec for the current list.

| Provider | Constant | Example model constants |
|----------|----------|------------------------|
| OpenAI | `uc_ai.c_provider_openai` | `uc_ai_openai.c_model_gpt_6_astra`, `c_model_gpt_6_luna`, `c_model_gpt_5_6_terra` |
| Anthropic | `uc_ai.c_provider_anthropic` | `uc_ai_anthropic.c_model_claude_5_5_opus`, `c_model_claude_5_5_sonnet`, `c_model_claude_5_5_haiku` |
| Google | `uc_ai.c_provider_google` | `uc_ai_google.c_model_gemini_4_argon`, `c_model_gemini_3_8_flash` |
| Ollama (local) | `uc_ai.c_provider_ollama` | see `uc_ai_ollama` spec; also set `uc_ai.g_base_url` |
| OCI GenAI | `uc_ai.c_provider_oci` | `uc_ai_oci.c_model_llama_4_maverick`, `c_model_cohere_command_a_reasoning` |
| xAI | `uc_ai.c_provider_xai` | `uc_ai_xai.c_model_grok_4_7`, `c_model_grok_4_20_multi_agent` |
| OpenRouter | `uc_ai.c_provider_openrouter` | see `uc_ai_openrouter` spec |
| Mistral | `uc_ai.c_provider_mistral` | `uc_ai_mistral.c_model_mistral_small`, `c_model_codestral` |

## The four generate_text overloads

```sql
-- 1) prompt-based (start a new conversation)
function generate_text (
  p_user_prompt           in clob
, p_system_prompt         in clob default null
, p_provider              in provider_type
, p_model                 in model_type
, p_max_tool_calls        in pls_integer default null   -- default 10
, p_response_json_schema  in json_object_t default null -- structured output
, p_run_context           in json_object_t default null -- values bound to this call
) return json_object_t;

-- 2) message-array (continue a conversation / full control)
function generate_text (
  p_messages              in json_array_t
, p_provider              in provider_type
, p_model                 in model_type
, p_max_tool_calls        in pls_integer default null
, p_response_json_schema  in json_object_t default null
, p_run_context           in json_object_t default null
) return json_object_t;

-- 3) + 4) config-driven variants: same shapes with an extra
--    p_config in json_object_t right after p_model
```

**Rule of thumb:** for scripts and interactive use, set the package globals (`uc_ai.g_enable_tools := true;` etc.) and use overloads 1/2. For reusable or library code, use the `p_config` overloads — they neither read nor mutate globals, are re-entrancy safe, and omitted keys fall back to framework defaults (not current global values):

```sql
l_result := uc_ai.generate_text(
  p_user_prompt => 'Summarize open tickets.'
, p_provider    => uc_ai.c_provider_openai
, p_model       => uc_ai_openai.c_model_gpt_5_6_luna
, p_config      => json_object_t('{
    "g_enable_tools": true,
    "g_tool_tags": ["tickets"],
    "g_apex_web_credential": "OPENAI",
    "openai": {"g_reasoning_effort": "low"}
  }')
);
```

Unknown config keys raise ORA-20503; an unknown provider key raises ORA-20306.

`p_run_context` binds name/value pairs to the call, for example
`json_object_t('{"document_id": "7"}')`. UC AI adds them to the arguments of every
tool under the reserved key `_ctx`, so a tool handler reads a value the model can
neither see nor choose, and they also fill `{placeholder}` names in a prompt
profile. See the `uc-ai-tools` skill. Inside an agent run the context of that run
wins, so a nested call cannot widen the binding.

## Reading the result

```sql
l_text   := l_result.get_clob('final_message');            -- the answer
l_reason := l_result.get_string('finish_reason');          -- stop | length | tool_calls | content_filter | max_tool_calls_exceeded | unknown
l_usage  := l_result.get_object('usage');                  -- prompt_tokens, completion_tokens, reasoning_tokens, total_tokens
l_msgs   := l_result.get_array('messages');                -- full conversation history
```

Three properties appear only in the condition that produces them: `block_reason`
(Google blocked the prompt), `provider_finish_reason` (the provider ended the run
for a reason UC AI maps to none of its own, so `finish_reason` is `unknown`), and
`error_message` (OCI Cohere reported an error instead of an answer).

Full return-object reference: see `reference.md` in this skill.

## Continuing a conversation

Take `messages` from the previous result, append the follow-up, call the message-array overload. The provider/model may even change mid-conversation:

```sql
l_messages := l_result.get_array('messages');
l_messages.append(
  uc_ai_message_api.create_simple_user_message('And in German, please?')
);

l_result := uc_ai.generate_text(
  p_messages => l_messages
, p_provider => uc_ai.c_provider_google
, p_model    => uc_ai_google.c_model_gemini_3_8_flash
);
```

## Embeddings

```sql
declare
  l_input      json_array_t := json_array_t('["Oracle APEX", "low-code development"]');
  l_embeddings json_array_t;
begin
  l_embeddings := uc_ai.generate_embeddings(
    p_input    => l_input
  , p_provider => uc_ai.c_provider_openai
  , p_model    => uc_ai_openai.c_model_text_embedding_3_small
  );
  -- returns one embedding array (json_array_t of numbers) per input string
  dbms_output.put_line('Vectors: ' || l_embeddings.get_size);
end;
/
```

A config-driven overload `generate_embeddings(p_input, p_provider, p_model, p_config)` exists as well.

To get the token usage too, call `uc_ai.embed` (UC AI 26.6+). It takes the same parameters and returns a `json_object_t` with `embeddings`, `usage` (`prompt_tokens`, `total_tokens`; `null` when the provider reports no count), `provider` and `model`. The overloads with `p_config` of both functions take an optional last `p_run_context` (stored in the usage log only).

## OCR

`uc_ai.ocr(p_document, p_media_type, p_provider, ...)` and `uc_ai.ocr_text(...)` extract text from a PDF or image with Mistral, OCI, Ollama or Tesseract (through an Apache Tika server), without a chat model. See the `uc-ai-file-analysis` skill.

## Transcription

`uc_ai.transcribe(p_audio, p_media_type, p_provider, p_model, p_options, p_run_context)` (UC AI 26.6+) turns speech in an audio BLOB into text with OpenAI, Mistral, xAI or Google, and OpenAI-compatible Whisper servers through `uc_ai.g_base_url`. It returns a `json_object_t` with `text`, `segments`, `words`, `language`, `duration_seconds`, `usage`, `model`, `warnings` and `raw`. `uc_ai.transcribe_text` returns only the text. See https://www.united-codes.com/products/uc-ai/docs/api/transcribe/

## Usage log

Since UC AI 26.6 each call of `generate_text`, `generate_embeddings`, `embed`, `ocr`, `ocr_text`, `transcribe`, `transcribe_text` and `decide` writes one metadata row to `uc_ai_usage_log` (provider, model, token counts, duration, status; never prompts or results). `uc_ai.g_usage_log` (or the key `g_usage_log` in `p_config` / a profile configuration) sets the mode: `uc_ai.c_usage_log_autonomous` (default, own committed transaction), `c_usage_log_transaction` (the caller's transaction, no commit) or `c_usage_log_off`. Delete old rows with `uc_ai_usage_api.purge(p_older_than)`. See https://www.united-codes.com/products/uc-ai/docs/guides/usage-log/

## Pitfalls

- **Globals are session-scoped.** Call `uc_ai.reset_globals;` before configuring a call so settings from earlier activity in the session don't leak in. Exception: the event callback registration (`g_event_callback`) intentionally survives resets.
- **Check `finish_reason`, and give the `case` an `else` branch.** `length` means the response was truncated, `max_tool_calls_exceeded` means the tool budget ran out, and `unknown` means the provider sent a reason UC AI does not map — `provider_finish_reason` then holds its word.
- **Errors raise exceptions** ORA-20301..20305 (`uc_ai.e_max_calls_exceeded`, `e_error_response`, `e_unhandled_format`, `e_format_processing_error`, `e_model_not_found_error`). Provider API errors surface as `e_error_response` with details in the log.
- **Feature support varies by provider** (tools, structured output, reasoning, file input). Check the provider page: https://www.united-codes.com/products/uc-ai/docs/guides/providers/

## Full documentation

- generate_text API: https://www.united-codes.com/products/uc-ai/docs/api/generate_text/
- Providers: https://www.united-codes.com/products/uc-ai/docs/guides/providers/
- Installation: https://www.united-codes.com/products/uc-ai/docs/guides/installation/
