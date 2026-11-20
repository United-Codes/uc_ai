create or replace package test_uc_ai_transcription_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Transcription wire-level request and response tests (LLM-free))
  --%suitepath(uc_ai)
  --%rollback(manual)

  -- Every test runs uc_ai.transcribe or uc_ai.transcribe_text end to end and stops
  -- one step short of the network: uc_ai_http hands the request to
  -- uc_ai_test_http_mock, which records it and answers with a queued body. The
  -- responses in test/samples/{openai,mistral,xai,google}/transcription_*.json are
  -- real ones, recorded from the APIs for the test audio ("The quarterly report is
  -- due on Friday. Please send it to Michael Scott."). The error bodies and the
  -- requests with unusual options are written out here, because they need a state
  -- nobody can ask the API for.
  --
  -- No test reads uc_ai_get_key: every call names an APEX web credential.

  --%beforeall
  procedure register_mock;

  --%afterall
  procedure unregister_mock;

  --%beforeeach
  procedure reset_state;

  -- request shape -------------------------------------------------------------
  --%test(OpenAI: POST /audio/transcriptions with the default model, a multipart file and no response_format)
  procedure openai_default_request;

  --%test(Mistral: POST /audio/transcriptions with the default model)
  procedure mistral_default_request;

  --%test(xAI: POST /stt with the default model and the file as the last part)
  procedure xai_default_request;

  --%test(Google: POST /interactions with base64 audio, mime_type and the default model)
  procedure google_default_request;

  --%test(The file name and the part content type follow the media type: audio.wav for wav)
  procedure wav_file_name;

  --%test(g_base_url replaces the host for OpenAI, Mistral and xAI; a trailing slash does not double)
  procedure base_url_multipart;

  --%test(g_base_url of Google loses a /models suffix)
  procedure base_url_google;

  --%test(The model parameter replaces the default model)
  procedure model_override;

  -- OpenAI options ----------------------------------------------------------------
  --%test(OpenAI whisper-1 uses verbose_json and asks for segment timestamps by default)
  procedure openai_whisper_default_format;

  --%test(OpenAI whisper-1 with word and segment timestamps sends both granularities)
  procedure openai_whisper_timestamps;

  --%test(OpenAI whisper-1 with word timestamps only sends only word)
  procedure openai_whisper_word_only;

  --%test(OpenAI gpt-4o-transcribe has no timestamps: a warning and no granularity field)
  procedure openai_gpt4o_timestamps_warning;

  --%test(OpenAI diarize model uses diarized_json and chunking_strategy auto)
  procedure openai_diarize_model;

  --%test(OpenAI diarize model drops the prompt with a warning)
  procedure openai_diarize_prompt_dropped;

  --%test(OpenAI diarize on a model without diarization gives a warning)
  procedure openai_diarize_unsupported_warning;

  --%test(OpenAI gpt-transcribe sends the language as languages[] and keywords as keywords[])
  procedure openai_gpt_transcribe_options;

  --%test(OpenAI keywords on gpt-4o-transcribe give a warning and no field)
  procedure openai_keywords_warning;

  --%test(OpenAI language and prompt are plain fields for a model other than gpt-transcribe)
  procedure openai_language_and_prompt;

  --%test(OpenAI unknown model (local server) gets no response_format; timestamps switch to verbose_json)
  procedure openai_unknown_model_format;

  -- Mistral, xAI, Google options --------------------------------------------------
  --%test(Mistral: language, one context_bias field per keyword, and a warning for prompt)
  procedure mistral_language_keywords_prompt;

  --%test(Mistral: diarize sends diarize true and adds the segment granularity)
  procedure mistral_diarize;

  --%test(Mistral: the timestamp word gives a warning and segment granularity)
  procedure mistral_word_warning;

  --%test(Mistral: the voxtral-mini-latest model leaves out timestamps when language is set)
  procedure mistral_language_with_timestamps;

  --%test(xAI: language, one keyterm field per keyword, diarize; prompt and segment give warnings; the file stays last)
  procedure xai_options;

  --%test(Google: language_codes and custom_vocabulary go to generation_config.transcription_config)
  procedure google_language_keywords;

  --%test(Google: diarize and word timestamps go to transcription_config.mode)
  procedure google_mode;

  --%test(Google: keywords together with word timestamps are left out with a warning)
  procedure google_keywords_with_words_warning;

  --%test(Google: prompt and the segment timestamp give warnings)
  procedure google_prompt_segment_warnings;

  --%test(An unknown option key adds a warning and the call goes on)
  procedure unknown_option_warning;

  -- extra_body ----------------------------------------------------------------------
  --%test(OpenAI extra_body adds a field, replaces a field UC AI set, and sends an array as key[])
  procedure openai_extra_body;

  --%test(OpenAI extra_body cannot replace model or file)
  procedure openai_extra_body_reserved;

  --%test(Mistral extra_body: an array is a repeated field, an object is JSON text, a number is text)
  procedure mistral_extra_body;

  --%test(xAI extra_body replaces a field and keeps the file last)
  procedure xai_extra_body;

  --%test(Google extra_body merges top-level keys; generation_config replaces the whole object)
  procedure google_extra_body;

  --%test(Google extra_body cannot replace model or input)
  procedure google_extra_body_reserved;

  -- response mapping --------------------------------------------------------------
  --%test(OpenAI whisper-1: text, segments, words, language code, duration, audio_seconds, model, raw)
  procedure openai_whisper_response;

  --%test(OpenAI diarize model: segments with speaker, token usage, duration as audio_seconds)
  procedure openai_diarized_response;

  --%test(OpenAI gpt-4o-transcribe: text and tokens only)
  procedure openai_gpt4o_response;

  --%test(OpenAI gpt-transcribe: language from languages, audio_seconds from duration usage)
  procedure openai_gpt_transcribe_response;

  --%test(Mistral: text, audio_seconds, tokens, duration and no segments)
  procedure mistral_response;

  --%test(Mistral diarized: segments with speaker_id as speaker)
  procedure mistral_diarized_response;

  --%test(xAI: word timings in words, no segments, language and duration)
  procedure xai_response;

  --%test(xAI diarized: the numeric speaker is text)
  procedure xai_diarized_response;

  --%test(Google: text and token usage; no words, language or duration)
  procedure google_response;

  --%test(Google with word timings: words in seconds with speaker)
  procedure google_words_response;

  --%test(A response without text raises -20302)
  procedure response_without_text;

  -- errors before any request ---------------------------------------------------------
  --%test(An unknown provider raises -20306 and sends no request)
  procedure unknown_provider;

  --%test(A null provider and a provider without transcription raise -20306)
  procedure null_and_unsupported_provider;

  --%test(An unsupported media type raises -20508 and sends no request)
  procedure unsupported_media_type;

  --%test(Google rejects video/webm and audio/mp4; OpenAI accepts webm; Mistral rejects webm)
  procedure per_provider_media_types;

  --%test(A null or empty blob raises -20503 and sends no request)
  procedure empty_audio;

  --%test(Options of the wrong shape raise -20503 and send no request)
  procedure invalid_options;

  --%test(octet-stream or null media type with unknown bytes raises -20508)
  procedure unknown_bytes;

  --%test(An AAC (ADTS) stream is not taken for MPEG audio)
  procedure aac_is_not_mpeg;

  --%test(OpenAI audio over 25 MB raises -20503 and sends no request)
  procedure openai_size_limit;

  -- media types ---------------------------------------------------------------------
  --%test(A media type with case and parameters is normalised)
  procedure media_type_normalised;

  --%test(Media type aliases map to one container)
  procedure media_type_aliases;

  --%test(A null media type is detected from the bytes: mp3 and wav)
  procedure sniff_mp3_wav;

  --%test(octet-stream is detected from the bytes: ogg, flac, mp4 and webm)
  procedure sniff_other_containers;

  -- provider errors -------------------------------------------------------------------
  --%test(OpenAI HTTP 400 with a nested error raises -20302 with the provider message)
  procedure openai_error_body;

  --%test(Mistral HTTP 400 with a flat message raises -20302 with the provider message)
  procedure mistral_error_body;

  --%test(xAI HTTP 400 with an error string raises -20302 with the provider message)
  procedure xai_error_body;

  --%test(Google HTTP 400 with a nested error raises -20302 with the provider message)
  procedure google_error_body;

  -- text and usage log --------------------------------------------------------------
  --%test(transcribe_text returns only the text)
  procedure transcribe_text_returns_text;

  --%test(A transcribe call writes a usage log row with call_type transcribe and audio_seconds)
  procedure usage_log_row;

  --%test(A failed transcribe call writes an error row)
  procedure usage_log_error_row;

end test_uc_ai_transcription_wire;
/
