create or replace package body test_uc_ai_embed_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initialzing variables in declare in test packages

  c_input constant varchar2(100 char) := '["APEX Office Print lets you create and manage print jobs."]';

  procedure register_mock
  as
  begin
    uc_ai_http.set_transport('uc_ai_test_http_mock');
  end register_mock;


  procedure unregister_mock
  as
  begin
    uc_ai_http.set_transport(null);
  end unregister_mock;


  procedure reset_state
  as
  begin
    uc_ai.reset_globals;
    uc_ai_test_http_mock.reset;
  end reset_state;


  procedure expect_counts(
    p_result in json_object_t
  , p_prompt in number
  , p_total  in number
  )
  as
    l_usage json_object_t := p_result.get_object('usage');
  begin
    ut.expect(l_usage.get_number('prompt_tokens'), 'prompt_tokens').to_equal(p_prompt);
    ut.expect(l_usage.get_number('total_tokens'), 'total_tokens').to_equal(p_total);
    ut.expect(l_usage.has('completion_tokens'), 'no completion_tokens key').to_be_false();
  end expect_counts;


  procedure openai_usage
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample('openai/chat/6-embedding-response');

    l_result := uc_ai.embed(
      p_input    => json_array_t(c_input)
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'text-embedding-3-small'
    , p_config   => test_uc_ai_wire.config
    );

    expect_counts(l_result, 19, 19);
    ut.expect(l_result.get_array('embeddings').get_size, 'one vector').to_equal(1);
    ut.expect(l_result.get_string('provider'), 'provider').to_equal(uc_ai.c_provider_openai);
    ut.expect(l_result.get_string('model'), 'model').to_equal('text-embedding-3-small');
    test_uc_ai_wire.expect_all_consumed(1);
  end openai_usage;


  procedure oci_usage
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample('generic/6-embedding-response');

    l_result := uc_ai.embed(
      p_input    => json_array_t(c_input)
    , p_provider => uc_ai.c_provider_oci
    , p_model    => 'cohere.embed-english-v3.0'
    , p_config   => test_uc_ai_wire.config('{"oci":{"g_compartment_id":"..."}}')
    );

    expect_counts(l_result, 16, 16);
    ut.expect(l_result.get_array('embeddings').get_size, 'one vector').to_equal(1);
    test_uc_ai_wire.expect_all_consumed(1);
  end oci_usage;


  procedure ollama_usage
  as
    l_result json_object_t;
  begin
    uc_ai_test_http_mock.enqueue(
      '{"model":"granite-embedding:30m","embeddings":[[0.1,0.2],[0.3,0.4]],"total_duration":1,"prompt_eval_count":11}');

    l_result := uc_ai.embed(
      p_input    => json_array_t('["a","b"]')
    , p_provider => uc_ai.c_provider_ollama
    , p_model    => 'granite-embedding:30m'
    , p_config   => test_uc_ai_wire.config
    );

    expect_counts(l_result, 11, 11);
    ut.expect(l_result.get_array('embeddings').get_size, 'two vectors').to_equal(2);
    test_uc_ai_wire.expect_all_consumed(1);
  end ollama_usage;


  procedure ollama_no_usage
  as
    l_result json_object_t;
  begin
    uc_ai_test_http_mock.enqueue('{"model":"m","embeddings":[[0.1,0.2]]}');

    l_result := uc_ai.embed(
      p_input    => json_array_t('["a"]')
    , p_provider => uc_ai.c_provider_ollama
    , p_model    => 'm'
    , p_config   => test_uc_ai_wire.config
    );

    expect_counts(l_result, null, null);
    ut.expect(l_result.get_object('usage').get('prompt_tokens').is_null, 'JSON null, not 0').to_be_true();
    test_uc_ai_wire.expect_all_consumed(1);
  end ollama_no_usage;


  procedure google_usage
  as
    l_result json_object_t;
  begin
    uc_ai_test_http_mock.enqueue(
      '{"embeddings":[{"values":[0.1,0.2]}],"usageMetadata":{"promptTokenCount":7,"totalTokenCount":7}}');
    l_result := uc_ai.embed(
      p_input    => json_array_t('["a"]')
    , p_provider => uc_ai.c_provider_google
    , p_model    => 'gemini-embedding-001'
    , p_config   => test_uc_ai_wire.config
    );
    expect_counts(l_result, 7, 7);

    test_uc_ai_wire.enqueue_sample('google/6-embedding-response');
    l_result := uc_ai.embed(
      p_input    => json_array_t('["a"]')
    , p_provider => uc_ai.c_provider_google
    , p_model    => 'gemini-embedding-001'
    , p_config   => test_uc_ai_wire.config
    );
    expect_counts(l_result, null, null);
    test_uc_ai_wire.expect_all_consumed(2);
  end google_usage;


  procedure openai_null_usage
  as
    l_result json_object_t;
  begin
    uc_ai_test_http_mock.enqueue('{"data":[{"embedding":[0.5]}],"usage":null}');

    l_result := uc_ai.embed(
      p_input    => json_array_t('["a"]')
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'text-embedding-3-small'
    , p_config   => test_uc_ai_wire.config
    );

    expect_counts(l_result, null, null);
    ut.expect(l_result.get_array('embeddings').get_size, 'one vector').to_equal(1);
    test_uc_ai_wire.expect_all_consumed(1);
  end openai_null_usage;


  procedure embed_config_variant
  as
    l_result json_object_t;
  begin
    test_uc_ai_wire.enqueue_sample('openrouter/6-embedding-response');

    l_result := uc_ai.embed(
      p_input    => json_array_t(c_input)
    , p_provider => uc_ai.c_provider_openrouter
    , p_model    => 'thenlper/gte-base'
    , p_config   => test_uc_ai_wire.config
    );

    ut.expect(l_result.get_object('usage').get_number('prompt_tokens'), 'prompt_tokens is read').to_be_not_null();
    ut.expect(l_result.get_string('provider'), 'provider').to_equal(uc_ai.c_provider_openrouter);
    ut.expect(l_result.get_string('model'), 'model').to_equal('thenlper/gte-base');
    ut.expect(l_result.get_array('embeddings').get_size, 'three vectors').to_equal(3);
    test_uc_ai_wire.expect_all_consumed(1);
  end embed_config_variant;


  procedure generate_embeddings_unchanged
  as
    l_embed   json_object_t;
    l_vectors json_array_t;
  begin
    test_uc_ai_wire.enqueue_sample('openai/chat/6-embedding-response');
    l_embed := uc_ai.embed(
      p_input    => json_array_t(c_input)
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'text-embedding-3-small'
    , p_config   => test_uc_ai_wire.config
    );

    test_uc_ai_wire.enqueue_sample('openai/chat/6-embedding-response');
    l_vectors := uc_ai.generate_embeddings(
      p_input    => json_array_t(c_input)
    , p_provider => uc_ai.c_provider_openai
    , p_model    => 'text-embedding-3-small'
    , p_config   => test_uc_ai_wire.config
    );

    ut.expect(l_vectors.to_clob, 'same vectors').to_equal(l_embed.get_array('embeddings').to_clob);
    ut.expect(l_vectors.get_size).to_equal(1);
    test_uc_ai_wire.expect_all_consumed(2);
  end generate_embeddings_unchanged;

end test_uc_ai_embed_wire;
/
