create or replace package test_uc_ai_transcription as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Transcription tests: live OpenAI, Mistral, xAI and Google calls)
  --%suitepath(uc_ai)

  -- Each test sends the test speech file (about 4 seconds: "The quarterly report is
  -- due on Friday. Please send it to Michael Scott.") to the provider with the key
  -- of uc_ai_get_key. A call costs a fraction of a cent. The wire tests in
  -- test_uc_ai_transcription_wire cover the request and response shapes without a
  -- network.

  --%beforeeach
  procedure reset_state;

  --%test(OpenAI: the default model transcribes the speech)
  procedure openai_default;

  --%test(Mistral: the default model transcribes the speech)
  procedure mistral_default;

  --%test(xAI: the default model transcribes the speech and returns word timings)
  procedure xai_default;

  --%test(Google: the default model transcribes the speech)
  procedure google_default;

  --%test(OpenAI whisper-1 returns words and segments with start before end)
  procedure openai_whisper_timestamps;

  --%test(A WAV file with no media type is detected from its bytes)
  procedure wav_sniffed;

  --%test(A bad model name raises -20302 with the provider message)
  procedure bad_model;

end test_uc_ai_transcription;
/
