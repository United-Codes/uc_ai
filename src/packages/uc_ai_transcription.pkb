create or replace package body uc_ai_transcription as
  -- @dblinter ignore(g-7210): the provider adapters share the private helpers of this body (options, fields, result shape, media types); a package per adapter would have to make them public

  c_scope_prefix constant varchar2(31 char) := lower($$plsql_unit) || '.';

  -- Transcription of a long recording can take much longer than a chat call
  c_transfer_timeout constant pls_integer := 300;

  c_openai_base_url  constant varchar2(100 char) := 'https://api.openai.com/v1';
  c_mistral_base_url constant varchar2(100 char) := 'https://api.mistral.ai/v1';
  c_xai_base_url     constant varchar2(100 char) := 'https://api.x.ai/v1';
  c_google_base_url  constant varchar2(100 char) := 'https://generativelanguage.googleapis.com/v1beta';

  -- Default model of each provider
  -- gpt-4o-transcribe shuts down on 2027-02-26 (OpenAI deprecations)
  c_default_model_openai  constant varchar2(100 char) := uc_ai_openai.c_model_gpt_transcribe;
  c_default_model_mistral constant varchar2(100 char) := uc_ai_mistral.c_model_voxtral_mini_transcribe_3_0;
  c_default_model_xai     constant varchar2(100 char) := uc_ai_xai.c_model_grok_voice_transcribe_2_0;
  c_default_model_google  constant varchar2(100 char) := uc_ai_google.c_model_gemini_3_5_transcribe;

  -- OpenAI documents 25 MB for one upload
  c_openai_max_bytes constant pls_integer := 26214400;

  c_mime_mpeg constant varchar2(20 char) := 'audio/mpeg';
  c_mime_mp4  constant varchar2(20 char) := 'audio/mp4';
  c_mime_wav  constant varchar2(20 char) := 'audio/wav';
  c_mime_webm constant varchar2(20 char) := 'audio/webm';
  c_mime_ogg  constant varchar2(20 char) := 'audio/ogg';
  c_mime_flac constant varchar2(20 char) := 'audio/flac';

  -- Comma separated, without spaces (membership test is instr on ',type,')
  c_types_openai  constant varchar2(1000 char) :=
    c_mime_mpeg || ',' || c_mime_mp4 || ',' || c_mime_wav || ',' || c_mime_webm || ',' || c_mime_ogg || ',' || c_mime_flac;
  c_types_mistral constant varchar2(1000 char) :=
    c_mime_mpeg || ',' || c_mime_mp4 || ',' || c_mime_wav || ',' || c_mime_ogg || ',' || c_mime_flac;
  c_types_xai     constant varchar2(1000 char) := c_types_mistral;
  c_types_google  constant varchar2(1000 char) :=
    c_mime_mpeg || ',' || c_mime_wav || ',' || c_mime_ogg || ',' || c_mime_flac;

  -- The neutral options after the shape check
  type t_options is record (
    language   varchar2(100 char)
  , prompt     clob
  , keywords   apex_t_varchar2
  , word_ts    boolean
  , segment_ts boolean
  , diarize    boolean
  , extra_body json_object_t
  );

  -- One multipart form field; a repeated name is a repeated field
  type t_field  is record (name varchar2(200 char), value clob);
  type t_fields is table of t_field index by pls_integer;

  -- ---- media types ------------------------------------------------------------

  /*
   * 'Audio/MP3; codecs=mp3' -> 'audio/mpeg'. Aliases that clients send are mapped
   * to the one type per container that the lists below use.
   */
  function normalize_media_type (
    p_media_type in varchar2
  ) return varchar2
  as
    l_type varchar2(200 char);
  begin
    l_type := lower(trim(regexp_substr(p_media_type, '^[^;]*')));

    return case l_type
      when 'audio/mp3'       then c_mime_mpeg
      when 'audio/x-mpeg'    then c_mime_mpeg
      when 'audio/mpeg3'     then c_mime_mpeg
      when 'audio/x-wav'     then c_mime_wav
      when 'audio/wave'      then c_mime_wav
      when 'audio/vnd.wave'  then c_mime_wav
      when 'audio/x-m4a'     then c_mime_mp4
      when 'audio/m4a'       then c_mime_mp4
      when 'audio/x-mp4'     then c_mime_mp4
      when 'video/mp4'       then c_mime_mp4
      when 'audio/x-flac'    then c_mime_flac
      when 'audio/opus'      then c_mime_ogg
      when 'application/ogg' then c_mime_ogg
      when 'video/webm'      then c_mime_webm
      else l_type
    end;
  end normalize_media_type;


  /*
   * The container from the first bytes of the file, or null when it is not one
   * of the known ones. An AAC file in an ADTS stream also starts with a frame
   * sync, but its layer bits are 00; MPEG audio has a layer (01, 10 or 11).
   */
  function detect_media_type (
    p_audio in blob
  ) return varchar2
  as
    l_hex varchar2(24 char);
  begin
    l_hex := rawtohex(sys.dbms_lob.substr(p_audio, 12, 1));

    return case
      when l_hex like '494433%' then c_mime_mpeg
      when l_hex like 'FF%'
        and substr(l_hex, 3, 1) in ('E', 'F')
        and bitand(to_number(substr(l_hex, 3, 2), 'XX'), 6) != 0
      then c_mime_mpeg
      when substr(l_hex, 1, 8) = '52494646' and substr(l_hex, 17, 8) = '57415645' then c_mime_wav
      when substr(l_hex, 1, 8) = '4F676753' then c_mime_ogg
      when substr(l_hex, 1, 8) = '664C6143' then c_mime_flac
      when substr(l_hex, 9, 8) = '66747970' then c_mime_mp4
      when substr(l_hex, 1, 8) = '1A45DFA3' then c_mime_webm
    end;
  end detect_media_type;


  function supported_media_types (
    p_provider in varchar2
  ) return varchar2
  as
  begin
    return case p_provider
      when uc_ai.c_provider_openai  then c_types_openai
      when uc_ai.c_provider_mistral then c_types_mistral
      when uc_ai.c_provider_xai     then c_types_xai
      when uc_ai.c_provider_google  then c_types_google
    end;
  end supported_media_types;


  /*
   * Raises -20508 when the media type is not one the provider accepts. Runs
   * before any HTTP call, so an unsupported file costs no request.
   */
  procedure check_media_type (
    p_provider   in varchar2
  , p_media_type in varchar2
  , p_scope      in varchar2
  )
  as
    l_supported varchar2(1000 char);
  begin
    l_supported := supported_media_types(p_provider);

    if p_media_type is null or instr(',' || l_supported || ',', ',' || p_media_type || ',') = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_unsupported_content
      , p_scope      => p_scope
      , p0           => nvl(p_media_type, 'null') || ' for transcription with provider ' || p_provider
                        || '. Supported: ' || replace(l_supported, ',', ', ')
      );
    end if;
  end check_media_type;


  /*
   * The file name of the upload. OpenAI detects the format from the extension.
   */
  function file_name (
    p_media_type in varchar2
  ) return varchar2
  as
  begin
    return 'audio.' || case p_media_type
      when c_mime_mpeg then 'mp3'
      when c_mime_mp4  then 'm4a'
      when c_mime_wav  then 'wav'
      when c_mime_webm then 'webm'
      when c_mime_ogg  then 'ogg'
      when c_mime_flac then 'flac'
      else 'bin'
    end;
  end file_name;


  -- ---- shared helpers ---------------------------------------------------------

  /*
   * ISO-639-1 code of an English language name (OpenAI Whisper reports names).
   */
  function to_iso_name (
    p_name in varchar2
  ) return varchar2
  as
  begin
    return case p_name
      when 'afrikaans' then 'af'
      when 'arabic' then 'ar'
      when 'armenian' then 'hy'
      when 'azerbaijani' then 'az'
      when 'belarusian' then 'be'
      when 'bosnian' then 'bs'
      when 'bulgarian' then 'bg'
      when 'catalan' then 'ca'
      when 'chinese' then 'zh'
      when 'croatian' then 'hr'
      when 'czech' then 'cs'
      when 'danish' then 'da'
      when 'dutch' then 'nl'
      when 'english' then 'en'
      when 'estonian' then 'et'
      when 'finnish' then 'fi'
      when 'french' then 'fr'
      when 'galician' then 'gl'
      when 'german' then 'de'
      when 'greek' then 'el'
      when 'hebrew' then 'he'
      when 'hindi' then 'hi'
      when 'hungarian' then 'hu'
      when 'icelandic' then 'is'
      when 'indonesian' then 'id'
      when 'italian' then 'it'
      when 'japanese' then 'ja'
      when 'kannada' then 'kn'
      when 'kazakh' then 'kk'
      when 'korean' then 'ko'
      when 'latvian' then 'lv'
      when 'lithuanian' then 'lt'
      when 'macedonian' then 'mk'
      when 'malay' then 'ms'
      when 'marathi' then 'mr'
      when 'maori' then 'mi'
      when 'nepali' then 'ne'
      when 'norwegian' then 'no'
      when 'persian' then 'fa'
      when 'polish' then 'pl'
      when 'portuguese' then 'pt'
      when 'romanian' then 'ro'
      when 'russian' then 'ru'
      when 'serbian' then 'sr'
      when 'slovak' then 'sk'
      when 'slovenian' then 'sl'
      when 'spanish' then 'es'
      when 'swahili' then 'sw'
      when 'swedish' then 'sv'
      when 'tagalog' then 'tl'
      when 'tamil' then 'ta'
      when 'thai' then 'th'
      when 'turkish' then 'tr'
      when 'ukrainian' then 'uk'
      when 'urdu' then 'ur'
      when 'vietnamese' then 'vi'
      when 'welsh' then 'cy'
    end;
  end to_iso_name;


  /*
   * The ISO-639-1 code of a language the provider reports: a code is kept, an
   * English name (OpenAI Whisper: "english") is mapped, a tag such as en-US is
   * shortened. Null when the value is none of these.
   */
  function to_iso_language (
    p_language in varchar2
  ) return varchar2
  as
    l_name varchar2(100 char);
  begin
    l_name := lower(trim(p_language));

    if l_name is null then
      return null;
    end if;

    if regexp_like(l_name, '^[a-z]{2}$') then
      return l_name;
    end if;

    if regexp_like(l_name, '^[a-z]{2}[-_][a-z0-9]+$') then
      return substr(l_name, 1, 2);
    end if;

    return to_iso_name(l_name);
  end to_iso_language;


  /*
   * Text of a scalar JSON value as a form field needs it.
   */
  function scalar_text (
    p_element in json_element_t
  ) return clob
  as
    l_tmp json_array_t := json_array_t();
  begin
    l_tmp.append(p_element);

    return case
      when p_element.is_string then l_tmp.get_clob(0)
      -- TM9 writes 0.2 as .2: put the zero back
      when p_element.is_number then regexp_replace(to_char(l_tmp.get_number(0), 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''), '^(-?)\.', '\10.')
      when p_element.is_true   then 'true'
      when p_element.is_false  then 'false'
    end;
  end scalar_text;


  /*
   * A number of an object, or null when the key is missing or not a number.
   */
  function num_of (
    p_obj in json_object_t
  , p_key in varchar2
  ) return number
  as
  begin
    if p_obj.has(p_key) and p_obj.get(p_key).is_number then
      return p_obj.get_number(p_key);
    end if;

    return null;
  end num_of;


  /*
   * A string of an object, or null when the key is missing or not a string.
   * A number is returned as text (xAI reports the speaker as a number).
   */
  function str_of (
    p_obj in json_object_t
  , p_key in varchar2
  ) return varchar2
  as
  begin
    if p_obj.has(p_key) then
      if p_obj.get(p_key).is_string then
        return substr(p_obj.get_string(p_key), 1, 4000);
      elsif p_obj.get(p_key).is_number then
        return to_char(p_obj.get_number(p_key), 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''');
      end if;
    end if;

    return null;
  end str_of;


  procedure add_warning (
    pio_warnings in out nocopy json_array_t
  , p_text       in            varchar2
  )
  as
  begin
    pio_warnings.append(p_text);
  end add_warning;


  procedure invalid_option (
    p_key    in varchar2
  , p_reason in varchar2
  , p_scope  in varchar2
  )
  as
  begin
    uc_ai_error.raise_error(
      p_error_code => uc_ai_error.c_err_invalid_config
    , p_scope      => p_scope
    , p0           => 'transcription option ' || p_key
    , p1           => p_reason
    );
  end invalid_option;


  /*
   * Check the shape of the neutral options. A null value is the same as a missing
   * key. An unknown key adds a warning.
   */
  -- @dblinter ignore(g-7440): pio_warnings is the warning list of the call, threaded through the adapter, so in out is intentional
  function read_options (
    p_options    in            json_object_t
  , p_scope      in            varchar2
  , pio_warnings in out nocopy json_array_t
  ) return t_options
  as
    l_opts t_options;
    l_keys json_key_list;
    l_key  varchar2(200 char);
    l_arr  json_array_t;
  begin
    l_opts.keywords := apex_t_varchar2();

    if p_options is null then
      return l_opts;
    end if;

    l_keys := p_options.get_keys;
    <<option_loop>>
    for i in 1 .. l_keys.count loop
      l_key := l_keys(i);
      continue when p_options.get(l_key).is_null;

      case l_key
        when 'language' then
          if not p_options.get(l_key).is_string then
            invalid_option(l_key, 'it must be a string (ISO-639-1 code)', p_scope);
          end if;
          l_opts.language := p_options.get_string(l_key);

        when 'prompt' then
          if not p_options.get(l_key).is_string then
            invalid_option(l_key, 'it must be a string', p_scope);
          end if;
          l_opts.prompt := p_options.get_clob(l_key);

        when 'keywords' then
          if not p_options.get(l_key).is_array then
            invalid_option(l_key, 'it must be an array of strings', p_scope);
          end if;
          l_arr := p_options.get_array(l_key);
          <<keyword_loop>>
          for j in 0 .. l_arr.get_size - 1 loop
            if not l_arr.get(j).is_string then
              invalid_option(l_key, 'it must be an array of strings', p_scope);
            end if;
            if l_arr.get_string(j) is not null then
              l_opts.keywords.extend;
              l_opts.keywords(l_opts.keywords.count) := l_arr.get_string(j);
            end if;
          end loop keyword_loop;

        when 'timestamps' then
          if not p_options.get(l_key).is_array then
            invalid_option(l_key, 'it must be an array with word and / or segment', p_scope);
          end if;
          l_arr := p_options.get_array(l_key);
          <<timestamp_loop>>
          for j in 0 .. l_arr.get_size - 1 loop
            if not l_arr.get(j).is_string or l_arr.get_string(j) not in ('word', 'segment') then
              invalid_option(l_key, 'it must be an array with word and / or segment', p_scope);
            end if;
            if l_arr.get_string(j) = 'word' then
              l_opts.word_ts := true;
            else
              l_opts.segment_ts := true;
            end if;
          end loop timestamp_loop;

        when 'diarize' then
          if not p_options.get(l_key).is_boolean then
            invalid_option(l_key, 'it must be true or false', p_scope);
          end if;
          l_opts.diarize := p_options.get(l_key).is_true;

        when 'extra_body' then
          if not p_options.get(l_key).is_object then
            invalid_option(l_key, 'it must be a JSON object', p_scope);
          end if;
          l_opts.extra_body := p_options.get_object(l_key);

        else
          add_warning(pio_warnings, 'The option ' || substr(l_key, 1, 100) || ' is not known and was ignored');
      end case;
    end loop option_loop;

    return l_opts;
  end read_options;


  /*
   * Comma separated option keys; values can be large and are not logged.
   */
  function option_keys (
    p_options in json_object_t
  ) return varchar2
  as
    l_keys   json_key_list;
    l_result varchar2(4000 char);
  begin
    if p_options is null then
      return null;
    end if;

    l_keys := p_options.get_keys;
    <<key_loop>>
    for i in 1 .. l_keys.count loop
      l_result := l_result || case when i > 1 then ',' end || l_keys(i);
    end loop key_loop;

    return substr(l_result, 1, 500);
  end option_keys;


  -- ---- multipart form fields --------------------------------------------------

  -- @dblinter ignore(g-7170): the new field is appended to the collection of the caller, so in out is intentional
  procedure add_field (
    pio_fields in out nocopy t_fields
  , p_name     in            varchar2
  , p_value    in            clob
  )
  as
    l_field t_field;
  begin
    l_field.name  := p_name;
    l_field.value := p_value;
    pio_fields(pio_fields.count + 1) := l_field;
  end add_field;


  /*
   * Delete every field of this name (and of the name with [] added).
   */
  procedure drop_field (
    pio_fields in out nocopy t_fields
  , p_name     in            varchar2
  )
  as
    l_kept_arr t_fields;
  begin
    <<field_loop>>
    for i in 1 .. pio_fields.count loop
      if pio_fields(i).name not in (p_name, p_name || '[]') then
        l_kept_arr(l_kept_arr.count + 1) := pio_fields(i);
      end if;
    end loop field_loop;

    pio_fields := l_kept_arr;
  end drop_field;


  /*
   * The keys of extra_body become form fields. A key replaces the fields UC AI
   * set under the same name. The keys model and file are reserved: UC AI sets them.
   */
  procedure apply_extra_fields (
    pio_fields       in out nocopy t_fields
  , p_extra          in            json_object_t
  , p_array_suffix   in            varchar2
  )
  as
    l_keys    json_key_list;
    l_element json_element_t;
    l_arr     json_array_t;
    l_item    json_element_t;
  begin
    if p_extra is null then
      return;
    end if;

    l_keys := p_extra.get_keys;
    <<extra_loop>>
    for i in 1 .. l_keys.count loop
      continue when l_keys(i) in ('model', 'file');

      l_element := p_extra.get(l_keys(i));
      continue when l_element.is_null;

      drop_field(pio_fields, l_keys(i));

      if l_element.is_array then
        l_arr := p_extra.get_array(l_keys(i));
        <<item_loop>>
        for j in 0 .. l_arr.get_size - 1 loop
          l_item := l_arr.get(j);
          continue when l_item.is_null;
          add_field(
            pio_fields
          , l_keys(i) || p_array_suffix
          , case when l_item.is_scalar then scalar_text(l_item) else l_item.to_clob end
          );
        end loop item_loop;
      elsif l_element.is_object then
        add_field(pio_fields, l_keys(i), l_element.to_clob);
      else
        add_field(pio_fields, l_keys(i), scalar_text(l_element));
      end if;
    end loop extra_loop;
  end apply_extra_fields;


  /*
   * Names of the fields, comma separated, for the log. Values are not logged.
   */
  function field_names (
    p_fields in t_fields
  ) return varchar2
  as
    l_result varchar2(4000 char);
  begin
    <<field_loop>>
    for i in 1 .. p_fields.count loop
      l_result := l_result || case when i > 1 then ',' end || p_fields(i).name;
    end loop field_loop;

    return substr(l_result, 1, 500);
  end field_names;


  /*
   * Send the fields and the file (the last field) as one multipart POST. The
   * credential is a web credential, or else the key of the provider as a Bearer
   * token. Never logs the body: it holds the whole audio file.
   */
  function send_multipart (
    p_url            in varchar2
  , p_fields         in t_fields
  , p_audio          in blob
  , p_media_type     in varchar2
  , p_key_provider   in varchar2
  , p_web_credential in varchar2
  , p_settings       in uc_ai_settings.t_settings
  , p_scope          in varchar2
  , p_label          in varchar2
  ) return clob
  as
    l_parts apex_web_service.t_multipart_parts;
    l_body  blob;
    l_pos   pls_integer;
  begin
    apex_web_service.clear_request_headers;

    <<field_loop>>
    for i in 1 .. p_fields.count loop
      apex_web_service.append_to_multipart(
        p_multipart => l_parts
      , p_name      => p_fields(i).name
      , p_body      => p_fields(i).value
      );
    end loop field_loop;

    apex_web_service.append_to_multipart(
      p_multipart    => l_parts
    , p_name         => 'file'
    , p_filename     => file_name(p_media_type)
    , p_content_type => p_media_type
    , p_body_blob    => p_audio
    );

    -- also sets the Content-Type header with the boundary
    l_body := apex_web_service.generate_request_body(l_parts);

    if p_web_credential is null then
      l_pos := apex_web_service.g_request_headers.count + 1;
      apex_web_service.g_request_headers(l_pos).name  := 'Authorization';
      apex_web_service.g_request_headers(l_pos).value := 'Bearer ' || uc_ai_get_key(p_key_provider);
    end if;

    uc_ai_settings.apply_extra_headers(p_settings);

    uc_ai_logger.log(
      'Calling ' || p_label || ' transcription at ' || p_url || '. Web Credential: ' || nvl(p_web_credential, 'null')
    , p_scope
    , 'source=' || p_media_type || ', ' || sys.dbms_lob.getlength(p_audio) || ' bytes'
      || ', fields=' || field_names(p_fields)
    );

    return uc_ai_http.send_blob(
      p_url                  => p_url
    , p_http_method          => 'POST'
    , p_body_blob            => l_body
    , p_credential_static_id => p_web_credential
    , p_transfer_timeout     => coalesce(p_settings.transfer_timeout, c_transfer_timeout)
    );
  end send_multipart;


  -- ---- result -----------------------------------------------------------------

  /*
   * One segment or word of the neutral result.
   */
  function timed_item (
    p_text    in clob
  , p_start   in number
  , p_end     in number
  , p_speaker in varchar2
  ) return json_object_t
  as
    l_item json_object_t := json_object_t();
  begin
    l_item.put('text', p_text);
    if p_start is null then
      l_item.put_null('start');
    else
      l_item.put('start', p_start);
    end if;
    if p_end is null then
      l_item.put_null('end');
    else
      l_item.put('end', p_end);
    end if;
    if p_speaker is not null then
      l_item.put('speaker', p_speaker);
    end if;
    return l_item;
  end timed_item;


  /*
   * The neutral result. p_segments, p_words, p_usage, p_warnings and p_raw are
   * complete objects the adapter built; they are put in as they are. Words stay
   * out of the result when there are none. The usage gets audio_seconds from
   * the duration when the provider reported none.
   */
  function new_result (
    p_text     in clob
  , p_segments in json_array_t
  , p_words    in json_array_t
  , p_language in varchar2
  , p_duration in number
  , p_usage    in json_object_t
  , p_model    in varchar2
  , p_warnings in json_array_t
  , p_raw      in json_object_t
  ) return json_object_t
  as
    l_result json_object_t := json_object_t();
    l_usage  json_object_t := p_usage;
  begin
    if p_duration is not null and not l_usage.has('audio_seconds') then
      l_usage.put('audio_seconds', p_duration);
    end if;

    l_result.put('text', coalesce(p_text, empty_clob()));
    l_result.put('segments', p_segments);
    if p_words is not null and p_words.get_size > 0 then
      l_result.put('words', p_words);
    end if;
    if p_language is null then
      l_result.put_null('language');
    else
      l_result.put('language', p_language);
    end if;
    if p_duration is null then
      l_result.put_null('duration_seconds');
    else
      l_result.put('duration_seconds', p_duration);
    end if;
    l_result.put('usage', l_usage);
    l_result.put('model', p_model);
    l_result.put('warnings', p_warnings);
    l_result.put('raw', p_raw);
    return l_result;
  end new_result;


  /*
   * Parse a provider response. An error status with a flat or nested error body
   * becomes -20302 with the provider's own message; anything else that is not
   * JSON or not a success is left to uc_ai_error.parse_json_response. A response
   * without text is an error too.
   */
  function parse_response (
    p_response in clob
  , p_provider in varchar2
  , p_scope    in varchar2
  ) return json_object_t
  as
    l_status  number := apex_web_service.g_status_code;
    l_json    json_object_t;
    l_error   json_object_t;
    l_message varchar2(4000 char);
  begin
    if nvl(l_status, 0) >= 400 then
      begin
        l_json := json_object_t.parse(p_response);
      exception
        when others then -- @dblinter ignore(g-5040): a body that is not JSON is reported by parse_json_response below
          l_json := null;
      end;

      if l_json is not null then
        -- flat: {"message": "..."} (Mistral); nested: {"error": {"message": "..."}}
        l_error := l_json;
        if l_json.has('error') and l_json.get('error').is_object then
          l_error := l_json.get_object('error');
        end if;

        if l_json.has('error') and l_json.get('error').is_string then
          -- {"error": "..."} (xAI, local servers)
          l_message := substr(l_json.get_string('error'), 1, 4000);
        elsif l_error.has('message') and l_error.get('message').is_string then
          l_message := l_error.get_string('message');
        end if;

        if l_message is not null then
          uc_ai_error.raise_error(
            p_error_code => uc_ai_error.c_err_provider_response
          , p_scope      => p_scope
          , p0           => p_provider
          , p1           => 'HTTP ' || l_status || ': ' || l_message
          , p_extra      => p_response
          );
        end if;
      end if;
    end if;

    return uc_ai_error.parse_json_response(p_response, p_provider, p_scope);
  end parse_response;


  procedure require_text (
    p_response in json_object_t
  , p_raw      in clob
  , p_provider in varchar2
  , p_scope    in varchar2
  )
  as
  begin
    if not p_response.has('text') or not p_response.get('text').is_string then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_provider_response
      , p_scope      => p_scope
      , p0           => p_provider
      , p1           => 'response has no text'
      , p_extra      => p_raw
      );
    end if;
  end require_text;


  /*
   * Segments (or words) of a provider array into the neutral shape. p_text_key is
   * the key of the text ('text', or 'word' for OpenAI words), p_speaker_key the key
   * of the speaker, null when the provider has none.
   */
  function timed_items (
    p_items       in json_array_t
  , p_text_key    in varchar2
  , p_speaker_key in varchar2
  ) return json_array_t
  as
    l_result json_array_t := json_array_t();
    l_item   json_object_t;
  begin
    if p_items is null then
      return l_result;
    end if;

    <<item_loop>>
    for i in 0 .. p_items.get_size - 1 loop
      continue when not p_items.get(i).is_object;
      l_item := treat(p_items.get(i) as json_object_t);
      l_result.append(
        timed_item(
          p_text    => case when l_item.has(p_text_key) and l_item.get(p_text_key).is_string
                            then l_item.get_clob(p_text_key) else empty_clob() end
        , p_start   => num_of(l_item, 'start')
        , p_end     => num_of(l_item, 'end')
        , p_speaker => case when p_speaker_key is not null then str_of(l_item, p_speaker_key) end
        )
      );
    end loop item_loop;

    return l_result;
  end timed_items;


  function array_of (
    p_obj in json_object_t
  , p_key in varchar2
  ) return json_array_t
  as
  begin
    if p_obj.has(p_key) and p_obj.get(p_key).is_array then
      return p_obj.get_array(p_key);
    end if;

    return null;
  end array_of;


  -- ---- OpenAI adapter ---------------------------------------------------------

  -- @dblinter ignore(g-7440): pio_warnings is the warning list of the call, threaded through the adapter, so in out is intentional
  function transcribe_openai (
    p_audio      in            blob
  , p_media_type in            varchar2
  , p_model      in            varchar2
  , p_opts       in            t_options
  , p_settings   in            uc_ai_settings.t_settings
  , pio_warnings in out nocopy json_array_t
  ) return json_object_t
  as
    l_scope          uc_ai_logger.scope := c_scope_prefix || 'transcribe_openai';
    l_model          varchar2(255 char);
    l_url            varchar2(4000 char);
    l_fields_arr         t_fields;
    l_format         varchar2(20 char);
    l_is_diarize     boolean;
    l_is_whisper     boolean;
    l_is_gpt_transc  boolean;
    l_is_known       boolean;
    l_web_credential varchar2(255 char);
    l_resp           clob;
    l_resp_json      json_object_t;
    l_usage_in       json_object_t;
    l_usage          json_object_t := json_object_t();
    l_segments       json_array_t;
    l_duration       number;
    l_language       varchar2(100 char);
    l_languages      json_array_t;
  begin
    l_model := coalesce(p_model, c_default_model_openai);
    l_is_diarize    := l_model like '%-diarize';
    l_is_whisper    := l_model = uc_ai_openai.c_model_whisper_1;
    l_is_gpt_transc := l_model = uc_ai_openai.c_model_gpt_transcribe or l_model like 'gpt-transcribe-%';
    l_url := rtrim(coalesce(p_settings.base_url, c_openai_base_url), '/') || '/audio/transcriptions';
    l_is_known := l_is_diarize or l_is_whisper or l_is_gpt_transc
                  or l_model in (uc_ai_openai.c_model_gpt_4o_transcribe, uc_ai_openai.c_model_gpt_4o_mini_transcribe)
                  or l_model like 'gpt-4o-transcribe-%' or l_model like 'gpt-4o-mini-transcribe-%';

    -- the response format decides what comes back (timings, speakers)
    l_format := case
                  when l_is_diarize then 'diarized_json'
                  when l_is_whisper then 'verbose_json'
                  when not l_is_known and (nvl(p_opts.word_ts, false) or nvl(p_opts.segment_ts, false)) then 'verbose_json'
                end;

    add_field(l_fields_arr, 'model', l_model);
    if l_format is not null then
      add_field(l_fields_arr, 'response_format', l_format);
    end if;
    if p_opts.language is not null then
      add_field(l_fields_arr, case when l_is_gpt_transc then 'languages[]' else 'language' end, p_opts.language);
    end if;
    if p_opts.prompt is not null then
      if l_is_diarize then
        -- the API answers HTTP 400 "Prompt is not supported for diarization models"
        add_warning(pio_warnings, 'prompt is not supported by the OpenAI model ' || l_model || ' and was left out');
      else
        add_field(l_fields_arr, 'prompt', p_opts.prompt);
      end if;
    end if;

    if p_opts.keywords.count > 0 then
      if l_is_gpt_transc then
        <<keyword_loop>>
        for i in 1 .. p_opts.keywords.count loop
          add_field(l_fields_arr, 'keywords[]', p_opts.keywords(i));
        end loop keyword_loop;
      else
        add_warning(pio_warnings, 'keywords is not supported by the OpenAI model ' || l_model
          || '. Only gpt-transcribe takes keywords. Put the terms in prompt');
      end if;
    end if;

    case l_format
      when 'verbose_json' then
        -- Only verbose_json takes timestamp_granularities; segment is the default
        if nvl(p_opts.word_ts, false) then
          add_field(l_fields_arr, 'timestamp_granularities[]', 'word');
        end if;
        if nvl(p_opts.segment_ts, false) or not nvl(p_opts.word_ts, false) then
          add_field(l_fields_arr, 'timestamp_granularities[]', 'segment');
        end if;
      when 'diarized_json' then
        if nvl(p_opts.word_ts, false) then
          add_warning(pio_warnings, 'OpenAI model ' || l_model || ' does not support word timestamps. It returns segments with speakers');
        end if;
      else
        if nvl(p_opts.word_ts, false) then
          add_warning(pio_warnings, 'OpenAI model ' || l_model || ' does not support word timestamps. Use whisper-1');
        end if;
        if nvl(p_opts.segment_ts, false) then
          add_warning(pio_warnings, 'OpenAI model ' || l_model || ' does not support segment timestamps. Use whisper-1');
        end if;
    end case;

    if l_is_diarize then
      add_field(l_fields_arr, 'chunking_strategy', 'auto');
    elsif nvl(p_opts.diarize, false) then
      add_warning(pio_warnings, 'diarize is not supported by the OpenAI model ' || l_model
        || '. Use gpt-4o-transcribe-diarize');
    end if;

    apply_extra_fields(l_fields_arr, p_opts.extra_body, '[]');

    l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.oa_apex_web_credential);

    l_resp := send_multipart(
      p_url            => l_url
    , p_fields         => l_fields_arr
    , p_audio          => p_audio
    , p_media_type     => p_media_type
    , p_key_provider   => uc_ai.c_provider_openai
    , p_web_credential => l_web_credential
    , p_settings       => p_settings
    , p_scope          => l_scope
    , p_label          => 'OpenAI'
    );

    l_resp_json := parse_response(l_resp, 'OpenAI', l_scope);
    require_text(l_resp_json, l_resp, 'OpenAI', l_scope);

    -- Whisper names the language ("english"); gpt-transcribe lists codes
    l_language := to_iso_language(str_of(l_resp_json, 'language'));
    l_languages := array_of(l_resp_json, 'languages');
    if l_language is null and l_languages is not null and l_languages.get_size = 1
      and l_languages.get(0).is_object
    then
      l_language := to_iso_language(str_of(treat(l_languages.get(0) as json_object_t), 'code'));
    end if;

    l_duration := num_of(l_resp_json, 'duration');

    -- usage: {"type": "duration", "seconds": n} or {"type": "tokens", ...}
    if l_resp_json.has('usage') and l_resp_json.get('usage').is_object then
      l_usage_in := l_resp_json.get_object('usage');
      if str_of(l_usage_in, 'type') = 'duration' then
        l_usage.put('audio_seconds', num_of(l_usage_in, 'seconds'));
        l_duration := coalesce(l_duration, num_of(l_usage_in, 'seconds'));
      else
        if num_of(l_usage_in, 'input_tokens') is not null then
          l_usage.put('input_tokens', num_of(l_usage_in, 'input_tokens'));
        end if;
        if num_of(l_usage_in, 'output_tokens') is not null then
          l_usage.put('output_tokens', num_of(l_usage_in, 'output_tokens'));
        end if;
        if num_of(l_usage_in, 'total_tokens') is not null then
          l_usage.put('total_tokens', num_of(l_usage_in, 'total_tokens'));
        end if;
      end if;
    end if;

    l_segments := timed_items(array_of(l_resp_json, 'segments'), 'text', 'speaker');

    uc_ai_logger.log(
      'OpenAI transcription response'
    , l_scope
    , 'segments=' || l_segments.get_size || ', warnings=' || pio_warnings.get_size
      || ', response length=' || sys.dbms_lob.getlength(l_resp)
    );

    return new_result(
      p_text     => l_resp_json.get_clob('text')
    , p_segments => l_segments
    , p_words    => timed_items(array_of(l_resp_json, 'words'), 'word', null)
    , p_language => l_language
    , p_duration => l_duration
    , p_usage    => l_usage
    , p_model    => l_model
    , p_warnings => pio_warnings
    , p_raw      => l_resp_json
    );
  end transcribe_openai;


  -- ---- Mistral adapter --------------------------------------------------------

  -- @dblinter ignore(g-7440): pio_warnings is the warning list of the call, threaded through the adapter, so in out is intentional
  function transcribe_mistral (
    p_audio      in            blob
  , p_media_type in            varchar2
  , p_model      in            varchar2
  , p_opts       in            t_options
  , p_settings   in            uc_ai_settings.t_settings
  , pio_warnings in out nocopy json_array_t
  ) return json_object_t
  as
    l_scope          uc_ai_logger.scope := c_scope_prefix || 'transcribe_mistral';
    l_model          varchar2(255 char);
    l_url            varchar2(4000 char);
    l_fields_arr         t_fields;
    l_web_credential varchar2(255 char);
    l_word_ts        boolean;
    l_segment_ts     boolean;
    l_resp           clob;
    l_resp_json      json_object_t;
    l_usage_in       json_object_t;
    l_usage          json_object_t := json_object_t();
    l_segments       json_array_t;
    l_duration       number;
    l_resp_model     varchar2(255 char);
  begin
    l_model      := coalesce(p_model, c_default_model_mistral);
    l_word_ts    := nvl(p_opts.word_ts, false);
    l_segment_ts := nvl(p_opts.segment_ts, false);
    l_url := rtrim(coalesce(p_settings.base_url, c_mistral_base_url), '/') || '/audio/transcriptions';

    -- These models reject a language together with timestamps
    if p_opts.language is not null and (l_word_ts or l_segment_ts)
      and l_model in ('voxtral-mini-latest', 'voxtral-mini-2507', 'voxtral-mini-2602')
    then
      add_warning(pio_warnings, 'Mistral model ' || l_model || ' cannot combine language with timestamps.'
        || ' The timestamps were left out. Use voxtral-mini-transcribe-3-0 or leave out language');
      l_word_ts    := false;
      l_segment_ts := false;
    end if;

    -- Mistral takes one granularity and answers HTTP 400 to word ("Word-level
    -- segments are not enabled for this model"): segments are the closest result
    if l_word_ts then
      add_warning(pio_warnings, 'Mistral transcription does not support word timestamps. The result has segment timestamps');
      l_segment_ts := true;
    end if;

    -- Diarization needs segment timestamps
    if nvl(p_opts.diarize, false) then
      l_segment_ts := true;
    end if;

    if p_opts.prompt is not null then
      add_warning(pio_warnings, 'prompt is not supported by Mistral transcription. Use keywords (context_bias)');
    end if;

    add_field(l_fields_arr, 'model', l_model);
    if p_opts.language is not null then
      add_field(l_fields_arr, 'language', p_opts.language);
    end if;
    if l_segment_ts then
      add_field(l_fields_arr, 'timestamp_granularities', 'segment');
    end if;
    if nvl(p_opts.diarize, false) then
      add_field(l_fields_arr, 'diarize', 'true');
    end if;
    <<keyword_loop>>
    for i in 1 .. p_opts.keywords.count loop
      add_field(l_fields_arr, 'context_bias', p_opts.keywords(i));
    end loop keyword_loop;

    apply_extra_fields(l_fields_arr, p_opts.extra_body, null);

    l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.ms_apex_web_credential);

    l_resp := send_multipart(
      p_url            => l_url
    , p_fields         => l_fields_arr
    , p_audio          => p_audio
    , p_media_type     => p_media_type
    , p_key_provider   => uc_ai.c_provider_mistral
    , p_web_credential => l_web_credential
    , p_settings       => p_settings
    , p_scope          => l_scope
    , p_label          => 'Mistral'
    );

    l_resp_json := parse_response(l_resp, 'Mistral', l_scope);
    require_text(l_resp_json, l_resp, 'Mistral', l_scope);

    l_segments := timed_items(array_of(l_resp_json, 'segments'), 'text', 'speaker_id');

    if l_resp_json.has('usage') and l_resp_json.get('usage').is_object then
      l_usage_in := l_resp_json.get_object('usage');
      l_duration := num_of(l_usage_in, 'prompt_audio_seconds');
      if l_duration is not null then
        l_usage.put('audio_seconds', l_duration);
      end if;
      if num_of(l_usage_in, 'prompt_tokens') is not null then
        l_usage.put('input_tokens', num_of(l_usage_in, 'prompt_tokens'));
      end if;
      if num_of(l_usage_in, 'completion_tokens') is not null then
        l_usage.put('output_tokens', num_of(l_usage_in, 'completion_tokens'));
      end if;
      if num_of(l_usage_in, 'total_tokens') is not null then
        l_usage.put('total_tokens', num_of(l_usage_in, 'total_tokens'));
      end if;
    end if;

    -- without usage the end of the last segment is the best length we know
    if l_duration is null and l_segments.get_size > 0 and l_segments.get(l_segments.get_size - 1).is_object then
      l_duration := num_of(treat(l_segments.get(l_segments.get_size - 1) as json_object_t), 'end');
    end if;

    l_resp_model := str_of(l_resp_json, 'model');

    uc_ai_logger.log(
      'Mistral transcription response'
    , l_scope
    , 'segments=' || l_segments.get_size || ', warnings=' || pio_warnings.get_size
      || ', response length=' || sys.dbms_lob.getlength(l_resp)
    );

    return new_result(
      p_text     => l_resp_json.get_clob('text')
    , p_segments => l_segments
    , p_words    => null
    , p_language => to_iso_language(str_of(l_resp_json, 'language'))
    , p_duration => l_duration
    , p_usage    => l_usage
    , p_model    => coalesce(l_resp_model, l_model)
    , p_warnings => pio_warnings
    , p_raw      => l_resp_json
    );
  end transcribe_mistral;


  -- ---- xAI adapter ------------------------------------------------------------

  -- @dblinter ignore(g-7440): pio_warnings is the warning list of the call, threaded through the adapter, so in out is intentional
  function transcribe_xai (
    p_audio      in            blob
  , p_media_type in            varchar2
  , p_model      in            varchar2
  , p_opts       in            t_options
  , p_settings   in            uc_ai_settings.t_settings
  , pio_warnings in out nocopy json_array_t
  ) return json_object_t
  as
    l_scope          uc_ai_logger.scope := c_scope_prefix || 'transcribe_xai';
    l_model          varchar2(255 char);
    l_url            varchar2(4000 char);
    l_fields_arr         t_fields;
    l_web_credential varchar2(255 char);
    l_resp           clob;
    l_resp_json      json_object_t;
    l_words          json_array_t;
    l_duration       number;
  begin
    l_model := coalesce(p_model, c_default_model_xai);
    l_url := rtrim(coalesce(p_settings.base_url, c_xai_base_url), '/') || '/stt';

    if p_opts.prompt is not null then
      add_warning(pio_warnings, 'prompt is not supported by xAI transcription. Use keywords (keyterm)');
    end if;
    if nvl(p_opts.segment_ts, false) then
      add_warning(pio_warnings, 'xAI transcription returns word timings and no segments. Read words');
    end if;

    add_field(l_fields_arr, 'model', l_model);
    if p_opts.language is not null then
      add_field(l_fields_arr, 'language', p_opts.language);
    end if;
    if nvl(p_opts.diarize, false) then
      add_field(l_fields_arr, 'diarize', 'true');
    end if;
    <<keyword_loop>>
    for i in 1 .. p_opts.keywords.count loop
      add_field(l_fields_arr, 'keyterm', p_opts.keywords(i));
    end loop keyword_loop;

    apply_extra_fields(l_fields_arr, p_opts.extra_body, null);

    l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.xa_apex_web_credential);

    -- send_multipart puts the file last; xAI needs that
    l_resp := send_multipart(
      p_url            => l_url
    , p_fields         => l_fields_arr
    , p_audio          => p_audio
    , p_media_type     => p_media_type
    , p_key_provider   => uc_ai.c_provider_xai
    , p_web_credential => l_web_credential
    , p_settings       => p_settings
    , p_scope          => l_scope
    , p_label          => 'xAI'
    );

    l_resp_json := parse_response(l_resp, 'xAI', l_scope);
    require_text(l_resp_json, l_resp, 'xAI', l_scope);

    l_words    := timed_items(array_of(l_resp_json, 'words'), 'text', 'speaker');
    l_duration := num_of(l_resp_json, 'duration');

    if nvl(p_opts.word_ts, false) and l_words.get_size = 0 and trim(l_resp_json.get_string('text')) is not null then
      add_warning(pio_warnings, 'The xAI response has no word timings');
    end if;

    uc_ai_logger.log(
      'xAI transcription response'
    , l_scope
    , 'words=' || l_words.get_size || ', warnings=' || pio_warnings.get_size
      || ', response length=' || sys.dbms_lob.getlength(l_resp)
    );

    return new_result(
      p_text     => l_resp_json.get_clob('text')
    , p_segments => json_array_t()
    , p_words    => l_words
    , p_language => to_iso_language(str_of(l_resp_json, 'language'))
    , p_duration => l_duration
    , p_usage    => json_object_t()
    , p_model    => l_model
    , p_warnings => pio_warnings
    , p_raw      => l_resp_json
    );
  end transcribe_xai;


  -- ---- Google adapter ---------------------------------------------------------

  /*
   * "1.400s" -> 1.4
   */
  function offset_seconds (
    p_offset in varchar2
  ) return number
  as
  begin
    return to_number(
      regexp_substr(p_offset, '^[0-9]+(\.[0-9]+)?')
      default null on conversion error
    , '999999999990.9999999'
    , 'NLS_NUMERIC_CHARACTERS=''.,'''
    );
  end offset_seconds;


  -- @dblinter ignore(g-7440): pio_warnings is the warning list of the call, threaded through the adapter, so in out is intentional
  function transcribe_google (
    p_audio      in            blob
  , p_media_type in            varchar2
  , p_model      in            varchar2
  , p_opts       in            t_options
  , p_settings   in            uc_ai_settings.t_settings
  , pio_warnings in out nocopy json_array_t
  ) return json_object_t
  as
    l_scope          uc_ai_logger.scope := c_scope_prefix || 'transcribe_google';
    l_model          varchar2(255 char);
    l_url            varchar2(4000 char);
    l_body           json_object_t := json_object_t();
    l_input          json_array_t := json_array_t();
    l_input_item     json_object_t := json_object_t();
    l_data           clob;
    l_config         json_object_t := json_object_t();
    l_array          json_array_t;
    l_mode           json_object_t;
    l_extra_keys     json_key_list;
    l_web_credential varchar2(255 char);
    l_resp           clob;
    l_resp_json      json_object_t;
    l_steps          json_array_t;
    l_contents       json_array_t;
    l_annotations    json_array_t;
    l_step           json_object_t;
    l_content        json_object_t;
    l_annotation     json_object_t;
    l_text           clob;
    l_words          json_array_t := json_array_t();
    l_usage_in       json_object_t;
    l_usage          json_object_t := json_object_t();
    l_pos            pls_integer;
  begin
    l_model := coalesce(p_model, c_default_model_google);
    -- uc_ai.g_base_url of Google is the models URL of chat (.../v1beta/models)
    l_url := case
               when p_settings.base_url is not null
               then regexp_replace(rtrim(p_settings.base_url, '/'), '/models$')
               else c_google_base_url
             end || '/interactions';

    if p_opts.prompt is not null then
      add_warning(pio_warnings, 'prompt is not supported by Google transcription. Use keywords (custom_vocabulary)');
    end if;
    if nvl(p_opts.segment_ts, false) then
      add_warning(pio_warnings, 'Google transcription returns word timings and no segments. Use the timestamp word and read words');
    end if;

    -- transcription_config
    if p_opts.language is not null then
      l_array := json_array_t();
      l_array.append(p_opts.language);
      l_config.put('language_codes', l_array);
    end if;
    if p_opts.keywords.count > 0 and (nvl(p_opts.word_ts, false) or nvl(p_opts.diarize, false)) then
      -- the API answers HTTP 400 "custom_vocabulary is incompatible with timestamps"
      -- (and "... with diarization")
      add_warning(pio_warnings, 'Google transcription cannot combine keywords (custom_vocabulary) with word timestamps'
        || ' or diarization. The keywords were left out');
    elsif p_opts.keywords.count > 0 then
      l_array := json_array_t();
      <<keyword_loop>>
      for i in 1 .. p_opts.keywords.count loop
        l_array.append(p_opts.keywords(i));
      end loop keyword_loop;
      l_config.put('custom_vocabulary', l_array);
    end if;
    if nvl(p_opts.diarize, false) or nvl(p_opts.word_ts, false) then
      l_mode := json_object_t();
      l_mode.put('type', 'verbatim');
      if nvl(p_opts.diarize, false) then
        l_mode.put('diarization_mode', 'speaker');
      end if;
      if nvl(p_opts.word_ts, false) then
        l_array := json_array_t();
        l_array.append('word');
        l_mode.put('timestamp_granularities', l_array);
      end if;
      l_config.put('mode', l_mode);
    end if;

    -- request body
    l_data := replace(replace(apex_web_service.blob2clobbase64(p_audio), chr(10)), chr(13));
    l_input_item.put('type', 'audio');
    l_input_item.put('data', l_data);
    l_input_item.put('mime_type', p_media_type);
    l_input.append(l_input_item);

    l_extra_keys := l_config.get_keys;
    if l_extra_keys.count > 0 then
      l_mode := json_object_t();
      l_mode.put('transcription_config', l_config);
      l_body.put('generation_config', l_mode);
    end if;

    -- extra_body replaces keys; model and input are reserved
    if p_opts.extra_body is not null then
      l_extra_keys := p_opts.extra_body.get_keys;
      <<extra_loop>>
      for i in 1 .. l_extra_keys.count loop
        continue when l_extra_keys(i) in ('model', 'input');
        l_body.put(l_extra_keys(i), p_opts.extra_body.get(l_extra_keys(i)));
      end loop extra_loop;
    end if;

    l_body.put('model', l_model);
    l_body.put('input', l_input);

    apex_web_service.clear_request_headers;
    apex_web_service.g_request_headers(1).name  := 'Content-Type';
    apex_web_service.g_request_headers(1).value := 'application/json';

    l_web_credential := coalesce(p_settings.apex_web_credential, p_settings.go_apex_web_credential);

    if l_web_credential is null then
      l_pos := apex_web_service.g_request_headers.count + 1;
      apex_web_service.g_request_headers(l_pos).name  := 'x-goog-api-key';
      apex_web_service.g_request_headers(l_pos).value := uc_ai_get_key(uc_ai.c_provider_google);
    end if;

    uc_ai_settings.apply_extra_headers(p_settings);

    -- Never log l_body: it holds the whole audio file as base64
    uc_ai_logger.log(
      'Calling Google transcription at ' || l_url || '. Web Credential: ' || nvl(l_web_credential, 'null')
    , l_scope
    , 'model=' || l_model || ', source=' || p_media_type || ', ' || sys.dbms_lob.getlength(p_audio) || ' bytes'
      || ', body keys=' || nvl(option_keys(l_body), 'none')
    );

    l_resp := uc_ai_http.post(
      p_url                  => l_url
    , p_body                 => l_body.to_clob
    , p_credential_static_id => l_web_credential
    , p_transfer_timeout     => coalesce(p_settings.transfer_timeout, c_transfer_timeout)
    );

    l_resp_json := parse_response(l_resp, 'Google', l_scope);

    sys.dbms_lob.createtemporary(l_text, true);
    l_steps := array_of(l_resp_json, 'steps');
    if l_steps is not null then
      <<step_loop>>
      for i in 0 .. l_steps.get_size - 1 loop
        continue when not l_steps.get(i).is_object;
        l_step     := treat(l_steps.get(i) as json_object_t);
        l_contents := array_of(l_step, 'content');
        continue when l_contents is null;

        <<content_loop>>
        for j in 0 .. l_contents.get_size - 1 loop
          continue when not l_contents.get(j).is_object;
          l_content := treat(l_contents.get(j) as json_object_t);
          continue when str_of(l_content, 'type') != 'text' or not l_content.has('text') or not l_content.get('text').is_string;

          sys.dbms_lob.append(l_text, l_content.get_clob('text'));

          l_annotations := array_of(l_content, 'annotations');
          continue when l_annotations is null;

          <<annotation_loop>>
          for k in 0 .. l_annotations.get_size - 1 loop
            continue when not l_annotations.get(k).is_object;
            l_annotation := treat(l_annotations.get(k) as json_object_t);
            continue when str_of(l_annotation, 'type') != 'word_info';

            l_words.append(
              timed_item(
                p_text    => str_of(l_annotation, 'text')
              , p_start   => offset_seconds(str_of(l_annotation, 'start_offset'))
              , p_end     => offset_seconds(str_of(l_annotation, 'end_offset'))
              , p_speaker => str_of(l_annotation, 'speaker')
              )
            );
          end loop annotation_loop;
        end loop content_loop;
      end loop step_loop;
    else
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_provider_response
      , p_scope      => l_scope
      , p0           => 'Google'
      , p1           => 'response has no steps array'
      , p_extra      => l_resp
      );
    end if;

    if nvl(p_opts.word_ts, false) and l_words.get_size = 0 and sys.dbms_lob.getlength(l_text) > 0 then
      add_warning(pio_warnings, 'The Google response has no word timings');
    end if;

    if l_resp_json.has('usage') and l_resp_json.get('usage').is_object then
      l_usage_in := l_resp_json.get_object('usage');
      if num_of(l_usage_in, 'total_input_tokens') is not null then
        l_usage.put('input_tokens', num_of(l_usage_in, 'total_input_tokens'));
      end if;
      if num_of(l_usage_in, 'total_output_tokens') is not null then
        l_usage.put('output_tokens', num_of(l_usage_in, 'total_output_tokens'));
      end if;
      if num_of(l_usage_in, 'total_tokens') is not null then
        l_usage.put('total_tokens', num_of(l_usage_in, 'total_tokens'));
      end if;
    end if;

    uc_ai_logger.log(
      'Google transcription response'
    , l_scope
    , 'words=' || l_words.get_size || ', warnings=' || pio_warnings.get_size
      || ', response length=' || sys.dbms_lob.getlength(l_resp)
    );

    return new_result(
      p_text     => l_text
    , p_segments => json_array_t()
    , p_words    => l_words
    , p_language => null
    , p_duration => null
    , p_usage    => l_usage
    , p_model    => l_model
    , p_warnings => pio_warnings
    , p_raw      => l_resp_json
    );
  end transcribe_google;


  -- ---- dispatcher -------------------------------------------------------------

  function transcribe (
    p_audio      in blob
  , p_media_type in varchar2
  , p_provider   in uc_ai.provider_type
  , p_model      in uc_ai.model_type
  , p_options    in json_object_t
  , p_settings   in uc_ai_settings.t_settings
  ) return json_object_t
  as
    l_scope      uc_ai_logger.scope := c_scope_prefix || 'transcribe';
    l_media_type varchar2(200 char);
    l_opts       t_options;
    l_warnings   json_array_t := json_array_t();
  begin
    -- 1. provider: null, unknown and providers without transcription raise the same error
    if p_provider is null
      or p_provider not in (uc_ai.c_provider_openai, uc_ai.c_provider_mistral, uc_ai.c_provider_xai, uc_ai.c_provider_google)
    then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_unknown_provider
      , p_scope      => l_scope
      , p_message    => 'Provider %0 has no transcription support. Transcription providers: '
                        || uc_ai.c_provider_openai || ', ' || uc_ai.c_provider_mistral || ', '
                        || uc_ai.c_provider_xai || ', ' || uc_ai.c_provider_google
      , p0           => nvl(p_provider, 'null')
      );
    end if;

    -- 2. input: not empty, a media type the provider accepts, a size it accepts
    if p_audio is null or sys.dbms_lob.getlength(p_audio) = 0 then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'transcription audio'
      , p1           => 'it is null or empty'
      );
    end if;

    l_media_type := normalize_media_type(p_media_type);
    if l_media_type is null or l_media_type = 'application/octet-stream' then
      l_media_type := detect_media_type(p_audio);
    end if;
    check_media_type(p_provider, l_media_type, l_scope);

    -- a server behind g_base_url can have another limit
    if p_provider = uc_ai.c_provider_openai and p_settings.base_url is null
      and sys.dbms_lob.getlength(p_audio) > c_openai_max_bytes
    then
      uc_ai_error.raise_error(
        p_error_code => uc_ai_error.c_err_invalid_config
      , p_scope      => l_scope
      , p0           => 'transcription audio'
      , p1           => 'it has ' || sys.dbms_lob.getlength(p_audio) || ' bytes and OpenAI accepts at most '
                        || c_openai_max_bytes || ' bytes (25 MB). Compress the audio (for example mono, 16 kHz, MP3 or Opus) or split it into parts'
      );
    end if;

    l_opts := read_options(p_options, l_scope, l_warnings);

    -- 3. adapter
    if p_provider = uc_ai.c_provider_mistral then
      return transcribe_mistral(p_audio, l_media_type, p_model, l_opts, p_settings, l_warnings);
    end if;

    if p_provider = uc_ai.c_provider_xai then
      return transcribe_xai(p_audio, l_media_type, p_model, l_opts, p_settings, l_warnings);
    end if;

    if p_provider = uc_ai.c_provider_google then
      return transcribe_google(p_audio, l_media_type, p_model, l_opts, p_settings, l_warnings);
    end if;

    return transcribe_openai(p_audio, l_media_type, p_model, l_opts, p_settings, l_warnings);
  exception
    when others then -- @dblinter ignore(g-5040): logged and re-raised
      -- errors raised by raise_error are logged already
      -- @dblinter ignore(g-5020): must match the whole -20999..-20000 application-error range, no named exception applies
      if sqlcode not between -20999 and -20000 then
        uc_ai_logger.log_error(
          'Transcription failed'
        , l_scope
        , sqlerrm || ' - Backtrace: ' || sys.dbms_utility.format_error_backtrace
        );
      end if;
      raise;
  end transcribe;

end uc_ai_transcription;
/
