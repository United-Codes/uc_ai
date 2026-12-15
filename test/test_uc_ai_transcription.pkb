create or replace package body test_uc_ai_transcription as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initialzing variables in declare in test packages
  -- @dblinter ignore(g-5040): the error test catches the raised error to assert on its code and message
  -- @dblinter ignore(g-5080): the error test catches the expected exception to assert on its message; a backtrace adds nothing

  procedure reset_state
  as
  begin
    uc_ai.reset_globals;
    uc_ai_http.set_transport(null);
  end reset_state;


  /*
   * The transcript contains the words that matter, whatever the casing or the
   * punctuation of the provider.
   */
  procedure expect_spoken_text(p_result in json_object_t)
  as
    l_text varchar2(4000 char) := lower(sys.dbms_lob.substr(p_result.get_clob('text'), 4000, 1));
  begin
    ut.expect(l_text, 'text').to_be_like('%quarterly%');
    ut.expect(l_text, 'text').to_be_like('%michael%');
  end expect_spoken_text;


  procedure openai_default
  as
    l_result json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_openai
    );

    expect_spoken_text(l_result);
    ut.expect(l_result.get_string('model'), 'model').to_equal(uc_ai_openai.c_model_gpt_4o_transcribe);
    ut.expect(l_result.has('usage'), 'usage').to_be_true();
  end openai_default;


  procedure mistral_default
  as
    l_result json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_mistral
    );

    expect_spoken_text(l_result);
    ut.expect(l_result.get_object('usage').get_number('audio_seconds') > 0, 'audio_seconds').to_be_true();
  end mistral_default;


  procedure xai_default
  as
    l_result json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_xai
    );

    expect_spoken_text(l_result);
    ut.expect(l_result.get_array('words').get_size > 0, 'words').to_be_true();
    ut.expect(l_result.get_number('duration_seconds') > 0, 'duration').to_be_true();
  end xai_default;


  procedure google_default
  as
    l_result json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_google
    );

    expect_spoken_text(l_result);
    ut.expect(l_result.get_object('usage').get_number('total_tokens') > 0, 'total_tokens').to_be_true();
  end google_default;


  procedure openai_whisper_timestamps
  as
    l_result json_object_t;
    l_item   json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_openai
    , p_model      => uc_ai_openai.c_model_whisper_1
    , p_options    => json_object_t('{"timestamps":["word","segment"]}')
    );

    expect_spoken_text(l_result);
    ut.expect(l_result.get_string('language'), 'language').to_equal('en');
    ut.expect(l_result.get_array('segments').get_size > 0, 'segments').to_be_true();
    ut.expect(l_result.get_array('words').get_size > 0, 'words').to_be_true();

    l_item := treat(l_result.get_array('segments').get(0) as json_object_t);
    ut.expect(l_item.get_number('start') < l_item.get_number('end'), 'segment start before end').to_be_true();

    l_item := treat(l_result.get_array('words').get(0) as json_object_t);
    ut.expect(l_item.get_number('start') < l_item.get_number('end'), 'word start before end').to_be_true();
  end openai_whisper_timestamps;


  procedure wav_sniffed
  as
    l_result json_object_t;
  begin
    l_result := uc_ai.transcribe(
      p_audio      => uc_ai_test_utils.get_speech_wav
    , p_media_type => null
    , p_provider   => uc_ai.c_provider_openai
    );

    expect_spoken_text(l_result);
  end wav_sniffed;


  procedure bad_model
  as
    l_result json_object_t;
    l_code   number;
    l_msg    varchar2(4000 char);
  begin
    begin
      l_result := uc_ai.transcribe(
        p_audio      => uc_ai_test_utils.get_speech_mp3
      , p_media_type => 'audio/mpeg'
      , p_provider   => uc_ai.c_provider_openai
      , p_model      => 'no-such-transcribe-model'
      );
      l_code := 0;
    exception
      when others then
        l_code := sqlcode;
        l_msg  := sqlerrm;
    end;

    ut.expect(l_code, 'error code').to_equal(-20302);
    ut.expect(l_msg, 'message').to_be_like('%no-such-transcribe-model%');
  end bad_model;

end test_uc_ai_transcription;
/
