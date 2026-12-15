create or replace package body test_uc_ai_transcription_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initialzing variables in declare in test packages
  -- @dblinter ignore(g-5040): the error tests catch the raised error to assert on its code and message
  -- @dblinter ignore(g-7210): one suite for the whole transcription wire surface; a split would copy the shared builders and try_tr
  -- @dblinter ignore(g-5080): the error tests catch the expected exception to assert on its message; a backtrace adds nothing
  -- @dblinter ignore(g-7230): the usage log id marks where the suite started; it is state of the test run, not of the product

  -- Named on every call so no request asks uc_ai_get_key for a key.
  c_credential constant varchar2(30 char) := 'WIRE_TRANSCRIPTION_CREDENTIAL';

  c_openai_url  constant varchar2(100 char) := 'https://api.openai.com/v1/audio/transcriptions';
  c_mistral_url constant varchar2(100 char) := 'https://api.mistral.ai/v1/audio/transcriptions';
  c_xai_url     constant varchar2(100 char) := 'https://api.x.ai/v1/stt';
  c_google_url  constant varchar2(100 char) := 'https://generativelanguage.googleapis.com/v1beta/interactions';

  c_sample_openai_4o       constant varchar2(100 char) := 'openai/transcription_gpt_4o_transcribe';
  c_sample_openai_gpt      constant varchar2(100 char) := 'openai/transcription_gpt_transcribe';
  c_sample_openai_whisper  constant varchar2(100 char) := 'openai/transcription_whisper_1_verbose_timestamps';
  c_sample_openai_diarized constant varchar2(100 char) := 'openai/transcription_diarized';
  c_sample_mistral         constant varchar2(100 char) := 'mistral/transcription_voxtral';
  c_sample_mistral_diar    constant varchar2(100 char) := 'mistral/transcription_voxtral_diarized';
  c_sample_xai             constant varchar2(100 char) := 'xai/transcription_grok';
  c_sample_xai_diarized    constant varchar2(100 char) := 'xai/transcription_grok_diarized';
  c_sample_google          constant varchar2(100 char) := 'google/transcription_gemini';
  c_sample_google_words    constant varchar2(100 char) := 'google/transcription_gemini_words_diarized';

  c_spoken_text constant varchar2(200 char) := 'The quarterly report is due on Friday. Please send it to Michael Scott.';

  c_crlf constant varchar2(2 char) := chr(13) || chr(10);

  -- the highest usage log id when the suite started, and when the test started
  g_suite_log_id number := 0;
  g_min_id       number := 0;


  -- ---- helpers ---------------------------------------------------------------

  function max_log_id return number
  as
    l_id number;
  begin
    select nvl(max(id), 0) into l_id from uc_ai_usage_log;
    return l_id;
  end max_log_id;


  /*
   * Bytes for the sniffing tests: the header as hex, padded with zero bytes.
   */
  function header_blob(p_hex in varchar2) return blob
  as
  begin
    return to_blob(hextoraw(rpad(p_hex, 64, '0')));
  end header_blob;


  /*
   * A blob of exactly p_bytes zero bytes.
   */
  function sized_blob(p_bytes in pls_integer) return blob
  as
    l_blob  blob;
    l_left  pls_integer := p_bytes;
    l_chunk pls_integer;
  begin
    sys.dbms_lob.createtemporary(l_blob, true);
    <<chunk_loop>>
    while l_left > 0 loop
      l_chunk := least(l_left, 32000);
      sys.dbms_lob.writeappend(l_blob, l_chunk, sys.utl_raw.copies('00', l_chunk));
      l_left := l_left - l_chunk;
    end loop chunk_loop;
    return l_blob;
  end sized_blob;


  /*
   * Runs uc_ai.transcribe with the test mp3 unless another audio is given.
   */
  function tr(
    p_provider   in varchar2
  , p_model      in varchar2 default null
  , p_options    in json_object_t default null
  , p_media_type in varchar2 default 'audio/mpeg'
  , p_audio      in blob default null
  ) return json_object_t
  as
  begin
    return uc_ai.transcribe(
      p_audio      => coalesce(p_audio, uc_ai_test_utils.get_speech_mp3)
    , p_media_type => p_media_type
    , p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    );
  end tr;


  /*
   * Runs uc_ai.transcribe and hands back the error a test expects instead of
   * raising it. po_code is 0 when the call did not raise.
   */
  procedure try_tr(
    p_provider   in varchar2
  , p_media_type in varchar2 default 'audio/mpeg'
  , p_audio      in blob default null
  , p_options    in json_object_t default null
  , p_model      in varchar2 default null
  , po_code      out number
  , po_message   out varchar2
  )
  as
    l_result json_object_t;
  begin
    po_code := 0;
    l_result := tr(
      p_provider   => p_provider
    , p_model      => p_model
    , p_options    => p_options
    , p_media_type => p_media_type
    , p_audio      => p_audio
    );
  exception
    when others then
      po_code    := sqlcode;
      po_message := sqlerrm;
  end try_tr;


  function opts(p_json in varchar2) return json_object_t
  as
  begin
    return json_object_t.parse(p_json);
  end opts;


  -- ---- request inspection --------------------------------------------------------

  function body_of(p_index in pls_integer default 1) return clob
  as
  begin
    return uc_ai_test_http_mock.request(p_index).body;
  end body_of;


  /*
   * The values of the multipart form fields with this name, in order.
   */
  function field_values(p_name in varchar2) return apex_t_varchar2
  as
    l_body   clob := body_of;
    l_marker varchar2(300 char) := 'name="' || p_name || '"' || c_crlf || c_crlf;
    l_values apex_t_varchar2 := apex_t_varchar2();
    l_n      pls_integer := 1;
    l_pos    pls_integer;
    l_end    pls_integer;
  begin
    <<occurrence_loop>>
    loop
      l_pos := sys.dbms_lob.instr(l_body, l_marker, 1, l_n);
      exit occurrence_loop when l_pos = 0;
      l_pos := l_pos + length(l_marker);
      l_end := sys.dbms_lob.instr(l_body, c_crlf, l_pos);
      l_values.extend;
      l_values(l_values.count) := sys.dbms_lob.substr(l_body, l_end - l_pos, l_pos);
      l_n := l_n + 1;
    end loop occurrence_loop;

    return l_values;
  end field_values;


  /*
   * The only value of a form field, or null when the field is missing.
   */
  function field(p_name in varchar2) return varchar2
  as
    l_values apex_t_varchar2 := field_values(p_name);
  begin
    return case when l_values.count > 0 then l_values(1) end;
  end field;


  function field_count(p_name in varchar2) return pls_integer
  as
  begin
    return field_values(p_name).count;
  end field_count;


  /*
   * Name of the last form part of the request.
   */
  function last_part_name return varchar2
  as
    l_body   clob := body_of;
    l_marker varchar2(30 char) := 'form-data; name="';
    l_n      pls_integer := 1;
    l_pos    pls_integer;
    l_last   pls_integer := 0;
    l_end    pls_integer;
  begin
    <<part_loop>>
    loop
      l_pos := sys.dbms_lob.instr(l_body, l_marker, 1, l_n);
      exit part_loop when l_pos = 0;
      l_last := l_pos;
      l_n := l_n + 1;
    end loop part_loop;

    l_last := l_last + length(l_marker);
    l_end  := sys.dbms_lob.instr(l_body, '"', l_last);
    return sys.dbms_lob.substr(l_body, l_end - l_last, l_last);
  end last_part_name;


  /*
   * The file name of the file part.
   */
  function file_name_of return varchar2
  as
    l_body   clob := body_of;
    l_marker varchar2(30 char) := 'name="file"; filename="';
    l_pos    pls_integer;
    l_end    pls_integer;
  begin
    l_pos := sys.dbms_lob.instr(l_body, l_marker);
    if l_pos = 0 then
      return null;
    end if;
    l_pos := l_pos + length(l_marker);
    l_end := sys.dbms_lob.instr(l_body, '"', l_pos);
    return sys.dbms_lob.substr(l_body, l_end - l_pos, l_pos);
  end file_name_of;


  /*
   * The Content-Type of the file part.
   */
  function file_type_of return varchar2
  as
    l_body   clob := body_of;
    l_marker varchar2(30 char) := 'name="file"; filename="';
    l_pos    pls_integer;
    l_end    pls_integer;
  begin
    l_pos := sys.dbms_lob.instr(l_body, l_marker);
    l_pos := sys.dbms_lob.instr(l_body, 'Content-Type: ', l_pos) + length('Content-Type: ');
    l_end := sys.dbms_lob.instr(l_body, c_crlf, l_pos);
    return sys.dbms_lob.substr(l_body, l_end - l_pos, l_pos);
  end file_type_of;


  function warnings_text(p_result in json_object_t) return clob
  as
  begin
    return p_result.get_array('warnings').to_clob;
  end warnings_text;


  procedure expect_warnings(p_result in json_object_t, p_count in pls_integer, p_like in varchar2 default null)
  as
  begin
    ut.expect(p_result.get_array('warnings').get_size, 'number of warnings').to_equal(p_count);
    if p_like is not null then
      ut.expect(warnings_text(p_result), 'warning text').to_be_like(p_like);
    end if;
  end expect_warnings;


  procedure expect_no_request
  as
  begin
    ut.expect(uc_ai_test_http_mock.request_count, 'requests made').to_equal(0);
  end expect_no_request;


  procedure expect_error(
    p_code    in number
  , p_message in varchar2
  , p_expected_code in number
  , p_like    in varchar2 default null
  )
  as
  begin
    ut.expect(p_code, 'error code').to_equal(p_expected_code);
    if p_like is not null then
      ut.expect(p_message, 'error message').to_be_like(p_like);
    end if;
  end expect_error;


  procedure enqueue_openai
  as
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_4o);
  end enqueue_openai;


  procedure enqueue_mistral
  as
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_mistral);
  end enqueue_mistral;


  procedure enqueue_xai
  as
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_xai);
  end enqueue_xai;


  procedure enqueue_google
  as
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_google);
  end enqueue_google;


  function obj_at(p_array in json_array_t, p_index in pls_integer) return json_object_t
  as
  begin
    return treat(p_array.get(p_index) as json_object_t);
  end obj_at;


  function item(p_result in json_object_t, p_array in varchar2, p_index in pls_integer) return json_object_t
  as
  begin
    return obj_at(p_result.get_array(p_array), p_index);
  end item;


  function usage_of(p_result in json_object_t) return json_object_t
  as
  begin
    return p_result.get_object('usage');
  end usage_of;


  function seconds(p_value in number) return number
  as
  begin
    return round(p_value, 3);
  end seconds;


  -- ---- lifecycle -------------------------------------------------------------

  procedure register_mock
  as
  begin
    uc_ai_http.set_transport('uc_ai_test_http_mock');
    g_suite_log_id := max_log_id;
  end register_mock;


  procedure unregister_mock
  as
  begin
    uc_ai_http.set_transport(null);
    uc_ai.reset_globals;

    -- the log rows of this suite are autonomous commits; take them out again
    delete from uc_ai_usage_log
     where id > g_suite_log_id
       and call_type = 'transcribe'
       and run_context is null;
    commit;
  end unregister_mock;


  procedure reset_state
  as
  begin
    uc_ai.reset_globals;
    uc_ai_test_http_mock.reset;
    uc_ai.g_apex_web_credential := c_credential;
    g_min_id := max_log_id;
  end reset_state;


  -- ---- request shape ---------------------------------------------------------

  procedure openai_default_request
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai);

    test_uc_ai_wire.expect_url(1, c_openai_url);
    ut.expect(uc_ai_test_http_mock.request(1).http_method, 'method').to_equal('POST');
    ut.expect(uc_ai_test_http_mock.request_header(1, 'Content-Type'), 'content type').to_be_like('multipart/form-data; boundary=%');
    ut.expect(uc_ai_test_http_mock.request(1).credential, 'credential').to_equal(c_credential);
    ut.expect(field('model'), 'model').to_equal('gpt-transcribe');
    ut.expect(field_count('response_format'), 'response_format').to_equal(0);
    ut.expect(field_count('language'), 'language').to_equal(0);
    ut.expect(file_name_of, 'file name').to_equal('audio.mp3');
    ut.expect(file_type_of, 'file part type').to_equal('audio/mpeg');
    ut.expect(last_part_name, 'last part').to_equal('file');
    ut.expect(sys.dbms_lob.getlength(uc_ai_test_http_mock.request(1).body_blob) > sys.dbms_lob.getlength(uc_ai_test_utils.get_speech_mp3), 'body holds the audio').to_be_true();
    expect_warnings(l_result, 0);
    test_uc_ai_wire.expect_all_consumed(1);
  end openai_default_request;


  procedure mistral_default_request
  as
    l_result json_object_t;
  begin
    enqueue_mistral;

    l_result := tr(uc_ai.c_provider_mistral);

    test_uc_ai_wire.expect_url(1, c_mistral_url);
    ut.expect(field('model'), 'model').to_equal('voxtral-mini-transcribe-3-0');
    ut.expect(file_name_of, 'file name').to_equal('audio.mp3');
    ut.expect(field_count('timestamp_granularities'), 'granularities').to_equal(0);
    ut.expect(field_count('diarize'), 'diarize').to_equal(0);
    ut.expect(uc_ai_test_http_mock.request(1).credential, 'credential').to_equal(c_credential);
    test_uc_ai_wire.expect_all_consumed(1);
  end mistral_default_request;


  procedure xai_default_request
  as
    l_result json_object_t;
  begin
    enqueue_xai;

    l_result := tr(uc_ai.c_provider_xai);

    test_uc_ai_wire.expect_url(1, c_xai_url);
    ut.expect(field('model'), 'model').to_equal('grok-voice-transcribe-2.0');
    ut.expect(file_name_of, 'file name').to_equal('audio.mp3');
    ut.expect(last_part_name, 'the file is the last part').to_equal('file');
    test_uc_ai_wire.expect_all_consumed(1);
  end xai_default_request;


  procedure google_default_request
  as
    l_result   json_object_t;
    l_body     json_object_t;
    l_input    json_object_t;
    l_expected clob;
  begin
    enqueue_google;

    l_result := tr(uc_ai.c_provider_google);

    test_uc_ai_wire.expect_url(1, c_google_url);
    ut.expect(uc_ai_test_http_mock.request_header(1, 'Content-Type'), 'content type').to_equal('application/json');
    ut.expect(uc_ai_test_http_mock.request(1).credential, 'credential').to_equal(c_credential);

    l_body := uc_ai_test_http_mock.request_json(1);
    ut.expect(l_body.get_string('model'), 'model').to_equal('gemini-3.5-transcribe');
    ut.expect(l_body.has('generation_config'), 'no generation_config without options').to_be_false();
    ut.expect(l_body.get_array('input').get_size, 'input items').to_equal(1);

    l_input := obj_at(l_body.get_array('input'), 0);
    ut.expect(l_input.get_string('type'), 'input type').to_equal('audio');
    ut.expect(l_input.get_string('mime_type'), 'mime_type').to_equal('audio/mpeg');

    l_expected := replace(replace(apex_web_service.blob2clobbase64(uc_ai_test_utils.get_speech_mp3), chr(10)), chr(13));
    ut.expect(sys.dbms_lob.compare(l_input.get_clob('data'), l_expected), 'base64 of the exact bytes').to_equal(0);
    test_uc_ai_wire.expect_all_consumed(1);
  end google_default_request;


  procedure wav_file_name
  as
    l_result json_object_t;
    l_input  json_object_t;
  begin
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_media_type => 'audio/wav', p_audio => uc_ai_test_utils.get_speech_wav);
    ut.expect(file_name_of, 'OpenAI file name').to_equal('audio.wav');
    ut.expect(file_type_of, 'OpenAI part type').to_equal('audio/wav');

    uc_ai_test_http_mock.reset;
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google, p_media_type => 'audio/wav', p_audio => uc_ai_test_utils.get_speech_wav);
    l_input := obj_at(uc_ai_test_http_mock.request_json(1).get_array('input'), 0);
    ut.expect(l_input.get_string('mime_type'), 'Google mime_type').to_equal('audio/wav');
  end wav_file_name;


  procedure base_url_multipart
  as
    l_result json_object_t;
  begin
    uc_ai.g_base_url := 'http://localhost:8000/v1/';

    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai);
    test_uc_ai_wire.expect_url(1, 'http://localhost:8000/v1/audio/transcriptions');

    uc_ai.g_base_url := 'https://mistral.example.test/v1';
    enqueue_mistral;
    l_result := tr(uc_ai.c_provider_mistral);
    test_uc_ai_wire.expect_url(2, 'https://mistral.example.test/v1/audio/transcriptions');

    uc_ai.g_base_url := 'https://xai.example.test/v1/';
    enqueue_xai;
    l_result := tr(uc_ai.c_provider_xai);
    test_uc_ai_wire.expect_url(3, 'https://xai.example.test/v1/stt');

    test_uc_ai_wire.expect_all_consumed(3);
  end base_url_multipart;


  procedure base_url_google
  as
    l_result json_object_t;
  begin
    uc_ai.g_base_url := 'https://gemini.example.test/v1beta/models';
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google);
    test_uc_ai_wire.expect_url(1, 'https://gemini.example.test/v1beta/interactions');

    uc_ai.g_base_url := 'https://gemini.example.test/v1beta/models/';
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google);
    test_uc_ai_wire.expect_url(2, 'https://gemini.example.test/v1beta/interactions');

    uc_ai.g_base_url := 'https://gemini.example.test/v1beta';
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google);
    test_uc_ai_wire.expect_url(3, 'https://gemini.example.test/v1beta/interactions');

    test_uc_ai_wire.expect_all_consumed(3);
  end base_url_google;


  procedure model_override
  as
    l_result json_object_t;
  begin
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_model => uc_ai_openai.c_model_gpt_4o_mini_transcribe);
    ut.expect(field('model'), 'OpenAI model').to_equal('gpt-4o-mini-transcribe');
    ut.expect(l_result.get_string('model'), 'result model').to_equal('gpt-4o-mini-transcribe');

    uc_ai_test_http_mock.reset;
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google, p_model => 'gemini-test-model');
    ut.expect(uc_ai_test_http_mock.request_json(1).get_string('model'), 'Google model').to_equal('gemini-test-model');
    ut.expect(l_result.get_string('model'), 'Google result model').to_equal('gemini-test-model');
  end model_override;


  -- ---- OpenAI options ---------------------------------------------------------

  procedure openai_whisper_default_format
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_whisper_1);

    ut.expect(field('model'), 'model').to_equal('whisper-1');
    ut.expect(field('response_format'), 'response_format').to_equal('verbose_json');
    ut.expect(field_count('timestamp_granularities[]'), 'granularities').to_equal(1);
    ut.expect(field('timestamp_granularities[]'), 'granularity').to_equal('segment');
  end openai_whisper_default_format;


  procedure openai_whisper_timestamps
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_whisper_1, opts('{"timestamps":["word","segment"]}'));

    l_values := field_values('timestamp_granularities[]');
    ut.expect(l_values.count, 'granularities').to_equal(2);
    ut.expect(l_values(1), 'first').to_equal('word');
    ut.expect(l_values(2), 'second').to_equal('segment');
    ut.expect(field('response_format'), 'response_format').to_equal('verbose_json');
    expect_warnings(l_result, 0);
  end openai_whisper_timestamps;


  procedure openai_whisper_word_only
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_whisper_1, opts('{"timestamps":["word"]}'));

    ut.expect(field_count('timestamp_granularities[]'), 'granularities').to_equal(1);
    ut.expect(field('timestamp_granularities[]'), 'granularity').to_equal('word');
  end openai_whisper_word_only;


  procedure openai_gpt4o_timestamps_warning
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, p_options => opts('{"timestamps":["word","segment"]}'));

    ut.expect(field_count('timestamp_granularities[]'), 'granularities').to_equal(0);
    ut.expect(field_count('response_format'), 'response_format').to_equal(0);
    expect_warnings(l_result, 2, '%word timestamps%segment timestamps%');
  end openai_gpt4o_timestamps_warning;


  procedure openai_diarize_model
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_diarized);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe_diarize, opts('{"diarize":true}'));

    ut.expect(field('model'), 'model').to_equal('gpt-4o-transcribe-diarize');
    ut.expect(field('response_format'), 'response_format').to_equal('diarized_json');
    ut.expect(field('chunking_strategy'), 'chunking_strategy').to_equal('auto');
    ut.expect(field_count('timestamp_granularities[]'), 'granularities').to_equal(0);
    expect_warnings(l_result, 0);
  end openai_diarize_model;


  procedure openai_diarize_prompt_dropped
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_diarized);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe_diarize, opts('{"prompt":"Names: Michael Scott"}'));

    ut.expect(field_count('prompt'), 'prompt field').to_equal(0);
    expect_warnings(l_result, 1, '%prompt is not supported%');
  end openai_diarize_prompt_dropped;


  procedure openai_diarize_unsupported_warning
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, p_options => opts('{"diarize":true}'));

    ut.expect(field_count('chunking_strategy'), 'chunking_strategy').to_equal(0);
    ut.expect(field_count('diarize'), 'diarize field').to_equal(0);
    expect_warnings(l_result, 1, '%diarize is not supported%');
  end openai_diarize_unsupported_warning;


  procedure openai_gpt_transcribe_options
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_gpt);

    l_result := tr(
      uc_ai.c_provider_openai
    , uc_ai_openai.c_model_gpt_transcribe
    , opts('{"language":"en","keywords":["Michael Scott","Dunder Mifflin"]}')
    );

    ut.expect(field('languages[]'), 'languages[]').to_equal('en');
    ut.expect(field_count('language'), 'language').to_equal(0);
    l_values := field_values('keywords[]');
    ut.expect(l_values.count, 'keywords').to_equal(2);
    ut.expect(l_values(1), 'first keyword').to_equal('Michael Scott');
    ut.expect(l_values(2), 'second keyword').to_equal('Dunder Mifflin');
    expect_warnings(l_result, 0);
  end openai_gpt_transcribe_options;


  procedure openai_keywords_warning
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe, p_options => opts('{"keywords":["Scott"]}'));

    ut.expect(field_count('keywords[]'), 'keywords field').to_equal(0);
    expect_warnings(l_result, 1, '%keywords is not supported%');
  end openai_keywords_warning;


  procedure openai_language_and_prompt
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe, p_options => opts('{"language":"de","prompt":"Names: Michael Scott"}'));

    ut.expect(field('language'), 'language').to_equal('de');
    ut.expect(field_count('languages[]'), 'languages[]').to_equal(0);
    ut.expect(field('prompt'), 'prompt').to_equal('Names: Michael Scott');
    expect_warnings(l_result, 0);
  end openai_language_and_prompt;


  procedure openai_unknown_model_format
  as
    l_result json_object_t;
  begin
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, 'Systran/faster-whisper-small');
    ut.expect(field('model'), 'model').to_equal('Systran/faster-whisper-small');
    ut.expect(field_count('response_format'), 'no response_format').to_equal(0);

    uc_ai_test_http_mock.reset;
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);
    l_result := tr(uc_ai.c_provider_openai, 'Systran/faster-whisper-small', opts('{"timestamps":["word"]}'));
    ut.expect(field('response_format'), 'format with timestamps').to_equal('verbose_json');
    ut.expect(field('timestamp_granularities[]'), 'granularity').to_equal('word');
  end openai_unknown_model_format;


  -- ---- Mistral, xAI, Google options ----------------------------------------------

  procedure mistral_language_keywords_prompt
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    enqueue_mistral;

    l_result := tr(uc_ai.c_provider_mistral, p_options => opts('{"language":"en","keywords":["Scott","Michael"],"prompt":"hint"}'));

    ut.expect(field('language'), 'language').to_equal('en');
    l_values := field_values('context_bias');
    ut.expect(l_values.count, 'context_bias fields').to_equal(2);
    ut.expect(l_values(1), 'first').to_equal('Scott');
    ut.expect(l_values(2), 'second').to_equal('Michael');
    ut.expect(field_count('prompt'), 'prompt field').to_equal(0);
    expect_warnings(l_result, 1, '%prompt is not supported%');
  end mistral_language_keywords_prompt;


  procedure mistral_diarize
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_mistral_diar);

    l_result := tr(uc_ai.c_provider_mistral, p_options => opts('{"diarize":true}'));

    ut.expect(field('diarize'), 'diarize').to_equal('true');
    ut.expect(field_count('timestamp_granularities'), 'granularities').to_equal(1);
    ut.expect(field('timestamp_granularities'), 'granularity').to_equal('segment');
    expect_warnings(l_result, 0);
  end mistral_diarize;


  procedure mistral_word_warning
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_mistral_diar);

    l_result := tr(uc_ai.c_provider_mistral, p_options => opts('{"timestamps":["word"]}'));

    ut.expect(field_count('timestamp_granularities'), 'granularities').to_equal(1);
    ut.expect(field('timestamp_granularities'), 'granularity').to_equal('segment');
    expect_warnings(l_result, 1, '%does not support word timestamps%');
  end mistral_word_warning;


  procedure mistral_language_with_timestamps
  as
    l_result json_object_t;
  begin
    enqueue_mistral;
    l_result := tr(
      uc_ai.c_provider_mistral
    , uc_ai_mistral.c_model_voxtral_mini_latest
    , opts('{"language":"en","timestamps":["segment"]}')
    );
    ut.expect(field('language'), 'language').to_equal('en');
    ut.expect(field_count('timestamp_granularities'), 'granularities').to_equal(0);
    expect_warnings(l_result, 1, '%cannot combine language with timestamps%');

    -- the default model can combine them
    uc_ai_test_http_mock.reset;
    enqueue_mistral;
    l_result := tr(uc_ai.c_provider_mistral, p_options => opts('{"language":"en","timestamps":["segment"]}'));
    ut.expect(field('timestamp_granularities'), 'default model granularity').to_equal('segment');
    expect_warnings(l_result, 0);
  end mistral_language_with_timestamps;


  procedure xai_options
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_xai_diarized);

    l_result := tr(
      uc_ai.c_provider_xai
    , p_options => opts('{"language":"en","keywords":["Scott","Michael"],"diarize":true,"prompt":"hint","timestamps":["segment"]}')
    );

    ut.expect(field('language'), 'language').to_equal('en');
    ut.expect(field('diarize'), 'diarize').to_equal('true');
    l_values := field_values('keyterm');
    ut.expect(l_values.count, 'keyterm fields').to_equal(2);
    ut.expect(l_values(1), 'first').to_equal('Scott');
    ut.expect(l_values(2), 'second').to_equal('Michael');
    ut.expect(last_part_name, 'the file is the last part').to_equal('file');
    expect_warnings(l_result, 2, '%prompt is not supported%returns word timings%');
  end xai_options;


  procedure google_language_keywords
  as
    l_result json_object_t;
    l_config json_object_t;
  begin
    enqueue_google;

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"language":"en","keywords":["Michael Scott","Friday"]}'));

    l_config := uc_ai_test_http_mock.request_json(1).get_object('generation_config').get_object('transcription_config');
    ut.expect(l_config.get_array('language_codes').get_size, 'language_codes').to_equal(1);
    ut.expect(l_config.get_array('language_codes').get_string(0), 'language code').to_equal('en');
    ut.expect(l_config.get_array('custom_vocabulary').get_size, 'custom_vocabulary').to_equal(2);
    ut.expect(l_config.get_array('custom_vocabulary').get_string(0), 'first term').to_equal('Michael Scott');
    ut.expect(l_config.has('mode'), 'no mode').to_be_false();
    expect_warnings(l_result, 0);
  end google_language_keywords;


  procedure google_mode
  as
    l_result json_object_t;
    l_mode   json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_google_words);

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"diarize":true,"timestamps":["word"]}'));

    l_mode := uc_ai_test_http_mock.request_json(1).get_object('generation_config').get_object('transcription_config').get_object('mode');
    ut.expect(l_mode.get_string('type'), 'type').to_equal('verbatim');
    ut.expect(l_mode.get_string('diarization_mode'), 'diarization_mode').to_equal('speaker');
    ut.expect(l_mode.get_array('timestamp_granularities').get_size, 'granularities').to_equal(1);
    ut.expect(l_mode.get_array('timestamp_granularities').get_string(0), 'granularity').to_equal('word');
    expect_warnings(l_result, 0);
  end google_mode;


  procedure google_keywords_with_words_warning
  as
    l_result json_object_t;
    l_config json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_google_words);

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"keywords":["Scott"],"timestamps":["word"]}'));

    l_config := uc_ai_test_http_mock.request_json(1).get_object('generation_config').get_object('transcription_config');
    ut.expect(l_config.has('custom_vocabulary'), 'keywords left out').to_be_false();
    ut.expect(l_config.has('mode'), 'mode stays').to_be_true();
    expect_warnings(l_result, 1, '%cannot combine keywords%');
  end google_keywords_with_words_warning;


  procedure google_prompt_segment_warnings
  as
    l_result json_object_t;
  begin
    enqueue_google;

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"prompt":"hint","timestamps":["segment"]}'));

    ut.expect(uc_ai_test_http_mock.request_json(1).has('generation_config'), 'no generation_config').to_be_false();
    expect_warnings(l_result, 2, '%prompt is not supported%returns word timings%');
  end google_prompt_segment_warnings;


  procedure unknown_option_warning
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, p_options => opts('{"temperature":0.2,"language":null}'));

    expect_warnings(l_result, 1, '%temperature%not known%');
    ut.expect(field_count('language'), 'a null value is a missing key').to_equal(0);
    test_uc_ai_wire.expect_all_consumed(1);
  end unknown_option_warning;


  -- ---- extra_body -------------------------------------------------------------------

  procedure openai_extra_body
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);

    l_result := tr(
      uc_ai.c_provider_openai
    , uc_ai_openai.c_model_whisper_1
    , opts('{"extra_body":{"temperature":0.2,"response_format":"json","include":["logprobs","x"],"nested":{"k":1},"flag":true}}')
    );

    ut.expect(field('temperature'), 'added number').to_equal('0.2');
    ut.expect(field_count('response_format'), 'replaced field count').to_equal(1);
    ut.expect(field('response_format'), 'replaced field').to_equal('json');
    l_values := field_values('include[]');
    ut.expect(l_values.count, 'array as key[]').to_equal(2);
    ut.expect(l_values(1), 'first').to_equal('logprobs');
    ut.expect(l_values(2), 'second').to_equal('x');
    ut.expect(field('nested'), 'object as JSON text').to_equal('{"k":1}');
    ut.expect(field('flag'), 'boolean').to_equal('true');
    ut.expect(last_part_name, 'the file stays last').to_equal('file');
  end openai_extra_body;


  procedure openai_extra_body_reserved
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, p_options => opts('{"extra_body":{"model":"evil","file":"evil","other":"ok"}}'));

    ut.expect(field_count('model'), 'model count').to_equal(1);
    ut.expect(field('model'), 'model').to_equal('gpt-transcribe');
    ut.expect(field('other'), 'other field').to_equal('ok');
    ut.expect(sys.dbms_lob.instr(body_of, 'name="file"; filename="audio.mp3"') > 0, 'real file part').to_be_true();
    ut.expect(sys.dbms_lob.instr(body_of, 'evil'), 'no evil value').to_equal(0);
  end openai_extra_body_reserved;


  procedure mistral_extra_body
  as
    l_result json_object_t;
    l_values apex_t_varchar2;
  begin
    enqueue_mistral;

    l_result := tr(
      uc_ai.c_provider_mistral
    , p_options => opts('{"language":"en","extra_body":{"language":"fr","tags":["x","y"],"cfg":{"a":1},"temperature":5,"flag":false}}')
    );

    ut.expect(field_count('language'), 'language count').to_equal(1);
    ut.expect(field('language'), 'language replaced').to_equal('fr');
    l_values := field_values('tags');
    ut.expect(l_values.count, 'repeated field').to_equal(2);
    ut.expect(l_values(2), 'second tag').to_equal('y');
    ut.expect(field('cfg'), 'object as JSON text').to_equal('{"a":1}');
    ut.expect(field('temperature'), 'number as text').to_equal('5');
    ut.expect(field('flag'), 'boolean as text').to_equal('false');
  end mistral_extra_body;


  procedure xai_extra_body
  as
    l_result json_object_t;
  begin
    enqueue_xai;

    l_result := tr(uc_ai.c_provider_xai, p_options => opts('{"language":"en","extra_body":{"language":"de","format":true}}'));

    ut.expect(field_count('language'), 'language count').to_equal(1);
    ut.expect(field('language'), 'language replaced').to_equal('de');
    ut.expect(field('format'), 'added field').to_equal('true');
    ut.expect(last_part_name, 'the file stays last').to_equal('file');
  end xai_extra_body;


  procedure google_extra_body
  as
    l_result json_object_t;
    l_body   json_object_t;
  begin
    enqueue_google;

    l_result := tr(
      uc_ai.c_provider_google
    , p_options => opts('{"language":"en","extra_body":{"store":false,"system_instruction":"x","generation_config":{"temperature":0}}}')
    );

    l_body := uc_ai_test_http_mock.request_json(1);
    ut.expect(l_body.get_boolean('store'), 'store').to_be_false();
    ut.expect(l_body.get_string('system_instruction'), 'system_instruction').to_equal('x');
    ut.expect(l_body.get_object('generation_config').has('temperature'), 'replaced generation_config').to_be_true();
    ut.expect(l_body.get_object('generation_config').has('transcription_config'), 'transcription_config replaced').to_be_false();
  end google_extra_body;


  procedure google_extra_body_reserved
  as
    l_result json_object_t;
    l_body   json_object_t;
  begin
    enqueue_google;

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"extra_body":{"model":"evil","input":"evil"}}'));

    l_body := uc_ai_test_http_mock.request_json(1);
    ut.expect(l_body.get_string('model'), 'model').to_equal('gemini-3.5-transcribe');
    ut.expect(l_body.get('input').is_array, 'input stays the audio array').to_be_true();
    ut.expect(obj_at(l_body.get_array('input'), 0).get_string('type'), 'input type').to_equal('audio');
  end google_extra_body_reserved;


  -- ---- response mapping -----------------------------------------------------------

  procedure openai_whisper_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_whisper_1, opts('{"timestamps":["word","segment"]}'));

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_string('language'), 'language name mapped to a code').to_equal('en');
    ut.expect(seconds(l_result.get_number('duration_seconds')), 'duration').to_equal(3.97);
    ut.expect(l_result.get_string('model'), 'model').to_equal('whisper-1');
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(2);
    ut.expect(seconds(item(l_result, 'segments', 0).get_number('start')), 'segment 0 start').to_equal(0);
    ut.expect(seconds(item(l_result, 'segments', 0).get_number('end')), 'segment 0 end').to_equal(1.94);
    ut.expect(seconds(item(l_result, 'segments', 1).get_number('start')), 'segment 1 start').to_equal(2.46);
    ut.expect(item(l_result, 'segments', 1).get_string('text'), 'segment 1 text').to_equal(' Please send it to Michael Scott.');
    ut.expect(item(l_result, 'segments', 0).has('speaker'), 'no speaker').to_be_false();
    ut.expect(l_result.get_array('words').get_size, 'words').to_equal(13);
    ut.expect(item(l_result, 'words', 0).get_string('text'), 'word 0').to_equal('The');
    ut.expect(seconds(item(l_result, 'words', 12).get_number('end')), 'last word end').to_equal(3.88);
    ut.expect(usage_of(l_result).get_number('audio_seconds'), 'audio_seconds from usage').to_equal(4);
    ut.expect(l_result.get_object('raw').get_string('task'), 'raw').to_equal('transcribe');
    expect_warnings(l_result, 0);
  end openai_whisper_response;


  procedure openai_diarized_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_diarized);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe_diarize);

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(2);
    ut.expect(item(l_result, 'segments', 0).get_string('speaker'), 'speaker').to_equal('A');
    ut.expect(seconds(item(l_result, 'segments', 0).get_number('end')), 'segment end').to_equal(1.85);
    ut.expect(l_result.has('words'), 'no words').to_be_false();
    ut.expect(l_result.get('language').is_null, 'language is null').to_be_true();
    ut.expect(seconds(l_result.get_number('duration_seconds')), 'duration').to_equal(3.971);
    ut.expect(usage_of(l_result).get_number('input_tokens'), 'input_tokens').to_equal(39);
    ut.expect(usage_of(l_result).get_number('output_tokens'), 'output_tokens').to_equal(157);
    ut.expect(usage_of(l_result).get_number('total_tokens'), 'total_tokens').to_equal(196);
    ut.expect(seconds(usage_of(l_result).get_number('audio_seconds')), 'audio_seconds from the duration').to_equal(3.971);
  end openai_diarized_response;


  procedure openai_gpt4o_response
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_4o_transcribe);

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(0);
    ut.expect(l_result.has('words'), 'no words').to_be_false();
    ut.expect(l_result.get('language').is_null, 'language is null').to_be_true();
    ut.expect(l_result.get('duration_seconds').is_null, 'duration is null').to_be_true();
    ut.expect(l_result.get_string('model'), 'requested model').to_equal('gpt-4o-transcribe');
    ut.expect(usage_of(l_result).get_number('input_tokens'), 'input_tokens').to_equal(39);
    ut.expect(usage_of(l_result).get_number('output_tokens'), 'output_tokens').to_equal(17);
    ut.expect(usage_of(l_result).get_number('total_tokens'), 'total_tokens').to_equal(56);
    ut.expect(usage_of(l_result).has('audio_seconds'), 'no audio_seconds').to_be_false();
    ut.expect(l_result.get_object('raw').has('usage'), 'raw').to_be_true();
  end openai_gpt4o_response;


  procedure openai_gpt_transcribe_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_openai_gpt);

    l_result := tr(uc_ai.c_provider_openai, uc_ai_openai.c_model_gpt_transcribe);

    ut.expect(l_result.get_string('text'), 'text').to_equal('The quarterly report is due on Friday, please send it to Michael Scott.');
    ut.expect(l_result.get_string('language'), 'language from languages').to_equal('en');
    ut.expect(usage_of(l_result).get_number('audio_seconds'), 'audio_seconds').to_equal(4);
    ut.expect(l_result.get_number('duration_seconds'), 'duration from usage').to_equal(4);
    ut.expect(usage_of(l_result).has('input_tokens'), 'no tokens').to_be_false();
  end openai_gpt_transcribe_response;


  procedure mistral_response
  as
    l_result json_object_t;
  begin
    enqueue_mistral;

    l_result := tr(uc_ai.c_provider_mistral);

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get('language').is_null, 'language is null').to_be_true();
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(0);
    ut.expect(l_result.has('words'), 'no words').to_be_false();
    ut.expect(l_result.get_string('model'), 'model').to_equal('voxtral-mini-transcribe-3-0');
    ut.expect(l_result.get_number('duration_seconds'), 'duration').to_equal(3);
    ut.expect(usage_of(l_result).get_number('audio_seconds'), 'audio_seconds').to_equal(3);
    ut.expect(usage_of(l_result).get_number('input_tokens'), 'input_tokens').to_equal(3);
    ut.expect(usage_of(l_result).get_number('output_tokens'), 'output_tokens').to_equal(17);
    ut.expect(usage_of(l_result).get_number('total_tokens'), 'total_tokens').to_equal(395);
    ut.expect(l_result.get_object('raw').get_string('model'), 'raw').to_equal('voxtral-mini-transcribe-3-0');
    expect_warnings(l_result, 0);
  end mistral_response;


  procedure mistral_diarized_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_mistral_diar);

    l_result := tr(uc_ai.c_provider_mistral, p_options => opts('{"diarize":true}'));

    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(2);
    ut.expect(item(l_result, 'segments', 0).get_string('speaker'), 'speaker').to_equal('speaker_1');
    ut.expect(item(l_result, 'segments', 0).get_number('end'), 'segment 0 end').to_equal(2);
    ut.expect(item(l_result, 'segments', 1).get_number('start'), 'segment 1 start').to_equal(2.3);
    ut.expect(item(l_result, 'segments', 1).get_string('text'), 'segment 1 text').to_equal(' Please send it to Michael Scott.');
    ut.expect(usage_of(l_result).get_number('output_tokens'), 'output_tokens').to_equal(35);
  end mistral_diarized_response;


  procedure xai_response
  as
    l_result json_object_t;
  begin
    enqueue_xai;

    l_result := tr(uc_ai.c_provider_xai);

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(0);
    ut.expect(l_result.get_array('words').get_size, 'words').to_equal(13);
    ut.expect(item(l_result, 'words', 6).get_string('text'), 'word 6').to_equal('Friday.');
    ut.expect(item(l_result, 'words', 6).get_number('start'), 'word 6 start').to_equal(1.623);
    ut.expect(item(l_result, 'words', 6).get_number('end'), 'word 6 end').to_equal(2.064);
    ut.expect(item(l_result, 'words', 0).has('speaker'), 'no speaker').to_be_false();
    ut.expect(l_result.get_string('language'), 'language').to_equal('en');
    ut.expect(l_result.get_number('duration_seconds'), 'duration').to_equal(4.068);
    ut.expect(usage_of(l_result).get_number('audio_seconds'), 'audio_seconds from the duration').to_equal(4.068);
    ut.expect(l_result.get_string('model'), 'model').to_equal('grok-voice-transcribe-2.0');
    ut.expect(l_result.get_object('raw').get_number('duration'), 'raw').to_equal(4.068);
    expect_warnings(l_result, 0);
  end xai_response;


  procedure xai_diarized_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_xai_diarized);

    l_result := tr(uc_ai.c_provider_xai, p_options => opts('{"diarize":true}'));

    ut.expect(l_result.get_array('words').get_size, 'words').to_equal(13);
    ut.expect(item(l_result, 'words', 0).get_string('speaker'), 'numeric speaker as text').to_equal('0');
    ut.expect(item(l_result, 'words', 12).get_string('speaker'), 'last speaker').to_equal('0');
  end xai_diarized_response;


  procedure google_response
  as
    l_result json_object_t;
  begin
    enqueue_google;

    l_result := tr(uc_ai.c_provider_google);

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(0);
    ut.expect(l_result.has('words'), 'no words').to_be_false();
    ut.expect(l_result.get('language').is_null, 'language is null').to_be_true();
    ut.expect(l_result.get('duration_seconds').is_null, 'duration is null').to_be_true();
    ut.expect(l_result.get_string('model'), 'model').to_equal('gemini-3.5-transcribe');
    ut.expect(usage_of(l_result).get_number('input_tokens'), 'input_tokens').to_equal(101);
    ut.expect(usage_of(l_result).get_number('output_tokens'), 'output_tokens').to_equal(15);
    ut.expect(usage_of(l_result).get_number('total_tokens'), 'total_tokens').to_equal(116);
    ut.expect(usage_of(l_result).has('audio_seconds'), 'no audio_seconds').to_be_false();
    ut.expect(l_result.get_object('raw').get_string('status'), 'raw').to_equal('completed');
    expect_warnings(l_result, 0);
  end google_response;


  procedure google_words_response
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample(c_sample_google_words);

    l_result := tr(uc_ai.c_provider_google, p_options => opts('{"timestamps":["word"],"diarize":true}'));

    ut.expect(l_result.get_string('text'), 'text').to_equal(c_spoken_text);
    ut.expect(l_result.get_array('segments').get_size, 'segments').to_equal(0);
    ut.expect(l_result.get_array('words').get_size, 'words').to_equal(13);
    ut.expect(item(l_result, 'words', 0).get_string('text'), 'first word').to_equal('The');
    ut.expect(item(l_result, 'words', 0).get_number('start'), 'start in seconds').to_equal(0.1);
    ut.expect(item(l_result, 'words', 0).get_number('end'), 'end in seconds').to_equal(0.2);
    ut.expect(item(l_result, 'words', 0).get_string('speaker'), 'speaker').to_equal('spk:0');
    ut.expect(item(l_result, 'words', 12).get_string('text'), 'last word').to_equal('Scott.');
    ut.expect(item(l_result, 'words', 12).get_number('end'), 'last end').to_equal(3.8);
    expect_warnings(l_result, 0);
  end google_words_response;


  procedure response_without_text
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    uc_ai_test_http_mock.enqueue('{"language":"en"}');
    try_tr(uc_ai.c_provider_openai, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20302, '%no text%');

    uc_ai_test_http_mock.enqueue('{"language":"en"}');
    try_tr(uc_ai.c_provider_mistral, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20302, '%no text%');

    uc_ai_test_http_mock.enqueue('{"language":"en"}');
    try_tr(uc_ai.c_provider_xai, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20302, '%no text%');

    uc_ai_test_http_mock.enqueue('{"id":"x","status":"completed"}');
    try_tr(uc_ai.c_provider_google, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20302, '%no steps%');
  end response_without_text;


  -- ---- errors before any request ----------------------------------------------------

  procedure unknown_provider
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    try_tr('no-such-provider', po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20306, '%no-such-provider%openai%mistral%xai%google%');
    expect_no_request;
  end unknown_provider;


  procedure null_and_unsupported_provider
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    try_tr(null, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20306, '%null%');

    try_tr(uc_ai.c_provider_anthropic, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20306, '%anthropic%');

    try_tr(uc_ai.c_provider_ollama, po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20306, '%ollama%');

    expect_no_request;
  end null_and_unsupported_provider;


  procedure unsupported_media_type
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    <<provider_loop>>
    for r in (
      select column_value as provider
        from table(apex_t_varchar2(uc_ai.c_provider_openai, uc_ai.c_provider_mistral, uc_ai.c_provider_xai, uc_ai.c_provider_google))
    ) loop
      try_tr(r.provider, 'audio/aac', po_code => l_code, po_message => l_msg);
      expect_error(l_code, l_msg, -20508, '%audio/aac%' || r.provider || '%');
    end loop provider_loop;

    try_tr(uc_ai.c_provider_openai, 'application/pdf', po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%application/pdf%');

    expect_no_request;
  end unsupported_media_type;


  procedure per_provider_media_types
  as
    l_code   number;
    l_msg    varchar2(4000 char);
    l_result json_object_t;
  begin
    try_tr(uc_ai.c_provider_google, 'video/webm', po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%audio/webm%google%');

    try_tr(uc_ai.c_provider_google, 'audio/mp4', po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%audio/mp4%google%');

    try_tr(uc_ai.c_provider_mistral, 'audio/webm', po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%audio/webm%mistral%');

    expect_no_request;

    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_media_type => 'audio/webm');
    ut.expect(file_name_of, 'OpenAI takes webm').to_equal('audio.webm');
  end per_provider_media_types;


  procedure empty_audio
  as
    l_code  number;
    l_msg   varchar2(4000 char);
    l_empty blob;
  begin
    sys.dbms_lob.createtemporary(l_empty, true);

    <<provider_loop>>
    for r in (
      select column_value as provider
        from table(apex_t_varchar2(uc_ai.c_provider_openai, uc_ai.c_provider_mistral, uc_ai.c_provider_xai, uc_ai.c_provider_google))
    ) loop
      try_tr(r.provider, p_audio => l_empty, po_code => l_code, po_message => l_msg);
      expect_error(l_code, l_msg, -20503, '%audio%empty%');
    end loop provider_loop;

    -- a null blob: tr() would replace it with the test mp3, so call the API directly
    begin
      l_msg := uc_ai.transcribe(
        p_audio      => null
      , p_media_type => 'audio/mpeg'
      , p_provider   => uc_ai.c_provider_openai
      ).to_string;
      l_code := 0;
    exception
      when others then
        l_code := sqlcode;
        l_msg  := sqlerrm;
    end;
    expect_error(l_code, l_msg, -20503, '%audio%');

    expect_no_request;
  end empty_audio;


  procedure invalid_options
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    <<case_loop>>
    for r in (
      select column_value as options_json
        from table(apex_t_varchar2(
          '{"language":5}'
        , '{"prompt":true}'
        , '{"keywords":"a"}'
        , '{"keywords":[1]}'
        , '{"timestamps":"word"}'
        , '{"timestamps":["words"]}'
        , '{"timestamps":[1]}'
        , '{"diarize":"yes"}'
        , '{"extra_body":[1]}'
        , '{"extra_body":"x"}'
        ))
    ) loop
      try_tr(uc_ai.c_provider_openai, p_options => opts(r.options_json), po_code => l_code, po_message => l_msg);
      expect_error(l_code, l_msg, -20503, '%transcription option%');
    end loop case_loop;

    -- the shape check is the same for every provider
    try_tr(uc_ai.c_provider_google, p_options => opts('{"diarize":"yes"}'), po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20503, '%diarize%');

    expect_no_request;
  end invalid_options;


  procedure unknown_bytes
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    try_tr(uc_ai.c_provider_openai, 'application/octet-stream', header_blob('DEADBEEFDEADBEEF'), po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%null%');

    try_tr(uc_ai.c_provider_mistral, null, header_blob('DEADBEEFDEADBEEF'), po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508, '%null%');

    -- a text file with a media type of the audio family is not sniffed
    try_tr(uc_ai.c_provider_xai, 'application/octet-stream', sys.utl_raw.cast_to_raw('this is not audio'), po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508);

    expect_no_request;
  end unknown_bytes;


  procedure aac_is_not_mpeg
  as
    l_code   number;
    l_msg    varchar2(4000 char);
    l_result json_object_t;
  begin
    -- FF F1: ADTS frame sync with layer bits 00
    try_tr(uc_ai.c_provider_openai, null, header_blob('FFF150800000'), po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508);
    expect_no_request;

    -- FF FB: MPEG audio layer III
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_media_type => null, p_audio => header_blob('FFFB90640000'));
    ut.expect(file_name_of, 'MPEG frame').to_equal('audio.mp3');
  end aac_is_not_mpeg;


  procedure openai_size_limit
  as
    l_code number;
    l_msg  varchar2(4000 char);
    l_big  blob := sized_blob(26214401);
  begin
    try_tr(uc_ai.c_provider_openai, 'audio/mpeg', l_big, po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20503, '%26214401 bytes%25 MB%');
    expect_no_request;
  end openai_size_limit;


  -- ---- media types ---------------------------------------------------------------------

  procedure media_type_normalised
  as
    l_result json_object_t;
  begin
    enqueue_openai;

    l_result := tr(uc_ai.c_provider_openai, p_media_type => 'Audio/MP3; charset=x');

    ut.expect(file_name_of, 'file name').to_equal('audio.mp3');
    ut.expect(file_type_of, 'part content type').to_equal('audio/mpeg');

    uc_ai_test_http_mock.reset;
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google, p_media_type => '  AUDIO/WAV ;codecs=1', p_audio => uc_ai_test_utils.get_speech_wav);
    ut.expect(obj_at(uc_ai_test_http_mock.request_json(1).get_array('input'), 0).get_string('mime_type'), 'Google mime_type').to_equal('audio/wav');
  end media_type_normalised;


  procedure media_type_aliases
  as
    l_result json_object_t;
  begin
    <<alias_loop>>
    for r in (
      select column_value as pair
        from table(apex_t_varchar2(
          'audio/x-wav=wav', 'audio/wave=wav', 'audio/vnd.wave=wav'
        , 'audio/x-m4a=m4a', 'audio/m4a=m4a', 'audio/x-mp4=m4a', 'video/mp4=m4a'
        , 'audio/x-flac=flac', 'audio/opus=ogg', 'application/ogg=ogg', 'video/webm=webm'
        , 'audio/mpeg3=mp3', 'audio/x-mpeg=mp3', 'audio/mp3=mp3'
        ))
    ) loop
      uc_ai_test_http_mock.reset;
      enqueue_openai;
      l_result := tr(uc_ai.c_provider_openai, p_media_type => substr(r.pair, 1, instr(r.pair, '=') - 1));
      ut.expect(file_name_of, r.pair).to_equal('audio.' || substr(r.pair, instr(r.pair, '=') + 1));
    end loop alias_loop;
  end media_type_aliases;


  procedure sniff_mp3_wav
  as
    l_result json_object_t;
  begin
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_media_type => null, p_audio => uc_ai_test_utils.get_speech_mp3);
    ut.expect(file_name_of, 'mp3').to_equal('audio.mp3');
    ut.expect(file_type_of, 'mp3 part type').to_equal('audio/mpeg');

    uc_ai_test_http_mock.reset;
    enqueue_openai;
    l_result := tr(uc_ai.c_provider_openai, p_media_type => null, p_audio => uc_ai_test_utils.get_speech_wav);
    ut.expect(file_name_of, 'wav').to_equal('audio.wav');
    ut.expect(file_type_of, 'wav part type').to_equal('audio/wav');

    uc_ai_test_http_mock.reset;
    enqueue_google;
    l_result := tr(uc_ai.c_provider_google, p_media_type => null, p_audio => uc_ai_test_utils.get_speech_wav);
    ut.expect(obj_at(uc_ai_test_http_mock.request_json(1).get_array('input'), 0).get_string('mime_type'), 'Google wav').to_equal('audio/wav');
  end sniff_mp3_wav;


  procedure sniff_other_containers
  as
    l_result json_object_t;
  begin
    <<container_loop>>
    for r in (
      select column_value as pair
        from table(apex_t_varchar2(
          '494433040000=mp3'
        , '4F6767530002=ogg'
        , '664C61430000=flac'
        , '000000186674797069736F6D=m4a'
        , '1A45DFA39F42=webm'
        , '5249464624000000574156456666=wav'
        ))
    ) loop
      uc_ai_test_http_mock.reset;
      enqueue_openai;
      l_result := tr(
        uc_ai.c_provider_openai
      , p_media_type => 'application/octet-stream'
      , p_audio      => header_blob(substr(r.pair, 1, instr(r.pair, '=') - 1))
      );
      ut.expect(file_name_of, r.pair).to_equal('audio.' || substr(r.pair, instr(r.pair, '=') + 1));
    end loop container_loop;
  end sniff_other_containers;


  -- ---- provider errors -------------------------------------------------------------------

  procedure openai_error_body
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    uc_ai_test_http_mock.enqueue(
      '{"error":{"message":"The model `nope` does not exist or you do not have access to it.","type":"invalid_request_error","param":"model","code":"model_not_found"}}'
    , 400
    );

    try_tr(uc_ai.c_provider_openai, p_model => 'nope', po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20302, '%OpenAI%does not exist%');
    test_uc_ai_wire.expect_all_consumed(1);
  end openai_error_body;


  procedure mistral_error_body
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    uc_ai_test_http_mock.enqueue(
      '{"object":"error","message":"Invalid model: nope","type":"invalid_model","param":null,"code":"1500"}'
    , 400
    );

    try_tr(uc_ai.c_provider_mistral, p_model => 'nope', po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20302, '%Mistral%Invalid model: nope%');
    test_uc_ai_wire.expect_all_consumed(1);
  end mistral_error_body;


  procedure xai_error_body
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    uc_ai_test_http_mock.enqueue('{"code":"Client specified an invalid argument","error":"Model nope was not found"}', 400);

    try_tr(uc_ai.c_provider_xai, p_model => 'nope', po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20302, '%xAI%Model nope was not found%');
    test_uc_ai_wire.expect_all_consumed(1);
  end xai_error_body;


  procedure google_error_body
  as
    l_code number;
    l_msg  varchar2(4000 char);
  begin
    uc_ai_test_http_mock.enqueue(
      '{"error":{"code":400,"message":"custom_vocabulary is incompatible with word timestamps","status":"INVALID_ARGUMENT"}}'
    , 400
    );

    try_tr(uc_ai.c_provider_google, po_code => l_code, po_message => l_msg);

    expect_error(l_code, l_msg, -20302, '%Google%custom_vocabulary is incompatible%');
    test_uc_ai_wire.expect_all_consumed(1);
  end google_error_body;


  -- ---- text and usage log -------------------------------------------------------------

  procedure transcribe_text_returns_text
  as
    l_text clob;
  begin
    enqueue_mistral;

    l_text := uc_ai.transcribe_text(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_mistral
    );

    ut.expect(sys.dbms_lob.substr(l_text, 4000, 1), 'text').to_equal(c_spoken_text);

    uc_ai_test_http_mock.reset;
    test_uc_ai_wire.enqueue_sample(c_sample_openai_whisper);
    l_text := uc_ai.transcribe_text(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_openai
    , p_model      => uc_ai_openai.c_model_whisper_1
    , p_options    => opts('{"timestamps":["word"]}')
    );
    ut.expect(sys.dbms_lob.substr(l_text, 4000, 1), 'text with timestamps').to_equal(c_spoken_text);
  end transcribe_text_returns_text;


  procedure usage_log_row
  as
    l_text clob;
    l_row  uc_ai_usage_log%rowtype;
  begin
    enqueue_mistral;

    l_text := uc_ai.transcribe_text(
      p_audio      => uc_ai_test_utils.get_speech_mp3
    , p_media_type => 'audio/mpeg'
    , p_provider   => uc_ai.c_provider_mistral
    );

    select u.*
      into l_row
      from uc_ai_usage_log u
     where u.id = (select max(m.id) from uc_ai_usage_log m where m.id > g_min_id and m.call_type = 'transcribe');

    ut.expect(l_row.call_type, 'call_type').to_equal('transcribe');
    ut.expect(l_row.provider, 'provider').to_equal(uc_ai.c_provider_mistral);
    ut.expect(l_row.model, 'model from the result').to_equal('voxtral-mini-transcribe-3-0');
    ut.expect(l_row.status, 'status').to_equal('success');
    ut.expect(l_row.audio_seconds, 'audio_seconds').to_equal(3);
    ut.expect(l_row.input_tokens, 'input_tokens').to_equal(3);
    ut.expect(l_row.output_tokens, 'output_tokens').to_equal(17);
    ut.expect(l_row.total_tokens, 'total_tokens').to_equal(395);
    ut.expect(l_row.error_code, 'error_code').to_be_null();
  end usage_log_row;


  procedure usage_log_error_row
  as
    l_code number;
    l_msg  varchar2(4000 char);
    l_row  uc_ai_usage_log%rowtype;
  begin
    try_tr(uc_ai.c_provider_openai, 'audio/aac', po_code => l_code, po_message => l_msg);
    expect_error(l_code, l_msg, -20508);

    select u.*
      into l_row
      from uc_ai_usage_log u
     where u.id = (select max(m.id) from uc_ai_usage_log m where m.id > g_min_id and m.call_type = 'transcribe');

    ut.expect(l_row.status, 'status').to_equal('error');
    ut.expect(l_row.error_code, 'error_code').to_equal(-20508);
    ut.expect(l_row.audio_seconds, 'audio_seconds').to_be_null();
    expect_no_request;
  end usage_log_error_row;

end test_uc_ai_transcription_wire;
/
