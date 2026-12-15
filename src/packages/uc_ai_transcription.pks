create or replace package uc_ai_transcription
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
   * Provider dispatcher and shared helpers for audio transcription (speech to
   * text). Applications call uc_ai.transcribe / uc_ai.transcribe_text; those build
   * the settings record and call transcribe() here. Each provider has a private
   * adapter in the body that turns the neutral call into the provider request and
   * the provider response into the neutral result.
   *
   * Neutral result (json_object_t):
   *   text              the transcript
   *   segments          [{text, start, end, speaker?}] in seconds (numbers); an empty
   *                     array when the provider returns no segments
   *   words             [{text, start, end, speaker?}] in seconds; only when the
   *                     provider returns word timings
   *   language          ISO-639-1 code, or null when the provider reports none
   *                     (OpenAI Whisper reports a name like "english"; it is mapped)
   *   duration_seconds  length of the audio, or null when the provider reports none
   *   usage             {audio_seconds?, input_tokens?, output_tokens?, total_tokens?}
   *                     only what the provider reports; when it reports no audio
   *                     seconds but a duration, audio_seconds is the duration
   *   model             the model the provider reports, else the requested model
   *   warnings          [text] non-fatal problems, for example an option the provider
   *                     or model does not support
   *   raw               the provider response as returned
   *
   * The request body holds the whole audio file. It is never logged.
   *
   * Errors before any HTTP call:
   *   -20306  p_provider is null, unknown or has no transcription support (the
   *           message lists openai, mistral, xai, google)
   *   -20508  the media type is not supported by the provider, or null /
   *           application/octet-stream and not recognised from the first bytes
   *   -20503  the audio is empty or larger than the limit of the provider (OpenAI:
   *           25 MB), or an option has the wrong shape
   * -20302 (c_err_provider_response) is raised when the provider reports an error,
   * for example an unknown model.
   *
   * Media types: the type is normalised (lower case, parameters removed, aliases:
   * audio/mp3 to audio/mpeg; audio/x-wav, audio/wave and audio/vnd.wave to
   * audio/wav; audio/x-m4a, audio/m4a and audio/x-mp4 to audio/mp4; audio/x-flac to
   * audio/flac; audio/opus to audio/ogg; video/webm to audio/webm; video/mp4 to
   * audio/mp4). With a null type or application/octet-stream the type is detected
   * from the first bytes: ID3 tag or MPEG frame (mpeg), RIFF WAVE (wav), OggS
   * (ogg), fLaC (flac), ftyp at offset 4 (mp4), EBML header (webm). The file name
   * of the upload is audio.mp3, .wav, .m4a, .ogg, .flac or .webm.
   *   OpenAI   mpeg, mp4, wav, webm, ogg, flac
   *   Mistral  mpeg, mp4, wav, ogg, flac
   *   xAI      mpeg, mp4, wav, ogg, flac
   *   Google   mpeg, wav, ogg, flac
   *
   * Neutral options (p_options, a json_object_t). An option that the provider or
   * model does not support adds a text to warnings; it does not fail the call.
   * A value with the wrong shape raises -20503. An unknown key adds a warning.
   *   language    ISO-639-1 code of the spoken language, a string
   *   prompt      text with context or spelling hints, a string
   *   keywords    array of strings: names and terms to recognise
   *   timestamps  array with 'word' and / or 'segment'
   *   diarize     boolean: label the speakers (speaker in segments and words)
   *   extra_body  object. Multipart providers (OpenAI, Mistral, xAI): each key
   *               becomes a form field and replaces a field of the same name that
   *               UC AI set (a string, number or boolean as text; an array as a
   *               repeated field, for OpenAI as key[]; an object as JSON text).
   *               Google: the keys are merged into the JSON body (top-level keys
   *               replace; generation_config replaces the whole object). The keys
   *               model and file (Google: model and input) always win.
   *
   * OpenAI: multipart POST {base}/audio/transcriptions, base default
   * https://api.openai.com/v1. Default model uc_ai_openai.c_model_gpt_4o_transcribe;
   * others are c_model_gpt_4o_mini_transcribe, c_model_gpt_4o_transcribe_diarize,
   * c_model_gpt_transcribe and c_model_whisper_1.
   * The response format follows the model: whisper-1 uses verbose_json (segments,
   * language, duration; timestamps word and segment); a model that ends in
   * -diarize uses diarized_json with chunking_strategy auto (segments with
   * speaker; no word timings); gpt-transcribe, gpt-4o-transcribe and
   * gpt-4o-mini-transcribe use json (text and usage only; timestamps give a
   * warning). An unknown model id (a local server) gets no response_format, and
   * verbose_json when timestamps are requested. language goes to language (to
   * languages[] for gpt-transcribe). keywords go to keywords[] (gpt-transcribe
   * only, else a warning). diarize works with the diarize model only (else a
   * warning); the diarize models do not accept a prompt (left out with a warning).
   * The uc_ai.g_base_url of OpenAI also serves OpenAI-compatible
   * Whisper servers (whisper.cpp server, speaches). UC AI sends the same
   * Authorization header as for chat: a web credential, or the key of
   * uc_ai_get_key('openai'). A local server without authentication needs a key
   * function that returns any text. The 25 MB limit is checked only when
   * g_base_url is null. usage has audio_seconds (duration billing) or the token
   * counts.
   *
   * Mistral: multipart POST {base}/audio/transcriptions, base default
   * https://api.mistral.ai/v1. Default model uc_ai_mistral.c_model_voxtral_mini_transcribe_3_0.
   * language goes to language, keywords to context_bias, timestamps to
   * timestamp_granularities, diarize to diarize (UC AI adds the segment
   * granularity, which Mistral needs for diarization). Mistral supports segment
   * timestamps only: the timestamp 'word' gives a warning and segment timestamps.
   * prompt is not supported (warning). The models voxtral-mini-latest,
   * voxtral-mini-2507 and voxtral-mini-2602 cannot combine language with
   * timestamps: the timestamps are left out with a warning. usage has
   * audio_seconds (prompt_audio_seconds) and the token counts; segments have the
   * speaker_id as speaker.
   *
   * xAI: multipart POST {base}/stt, base default https://api.x.ai/v1; the file is
   * the last field. Default model uc_ai_xai.c_model_grok_voice_transcribe_2_0.
   * language goes to language, keywords to keyterm, diarize to diarize. xAI always
   * returns word timings: they are in words (segments is empty); the timestamp
   * option 'segment' and prompt give a warning. The speaker is a number as text.
   *
   * Google: JSON POST {base}/interactions (Interactions API), base default
   * https://generativelanguage.googleapis.com/v1beta (a g_base_url that ends in
   * /models is shortened). Default model uc_ai_google.c_model_gemini_3_5_transcribe.
   * The audio goes inline as base64, so the request is limited by the size the
   * API accepts for one request (about 20 MB); UC AI does not check it. language
   * goes to transcription_config.language_codes, keywords to custom_vocabulary,
   * diarize to mode.diarization_mode, the timestamp 'word' to
   * mode.timestamp_granularities. Words with timings come back as annotations: they
   * are in words (segments is empty). Google does not accept custom_vocabulary
   * together with word timestamps: the keywords are left out with a warning.
   * prompt and the timestamp 'segment' give a warning. Google reports no language
   * and no duration (usage has the token counts).
   */
  function transcribe (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in uc_ai.provider_type
  , p_model      in uc_ai.model_type
  , p_options    in json_object_t
  , p_settings   in uc_ai_settings.t_settings
  ) return json_object_t;

end uc_ai_transcription;
/
