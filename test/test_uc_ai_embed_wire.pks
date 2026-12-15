create or replace package test_uc_ai_embed_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(uc_ai.embed token usage wire tests (LLM-free))
  --%suitepath(uc_ai)

  -- Every test runs uc_ai.embed or uc_ai.generate_embeddings end to end against
  -- the mock transport (uc_ai_test_http_mock) and a recorded or inline provider
  -- response. No provider is reached and no key is read: each call names an APEX
  -- web credential through test_uc_ai_wire.config.

  --%beforeall
  procedure register_mock;

  --%afterall
  procedure unregister_mock;

  --%beforeeach
  procedure reset_state;

  --%test(OpenAI: usage is read from the response)
  procedure openai_usage;

  --%test(OCI: usage is read from the response)
  procedure oci_usage;

  --%test(Ollama: prompt_eval_count becomes the input and total count)
  procedure ollama_usage;

  --%test(Ollama: a response without prompt_eval_count gives null counts)
  procedure ollama_no_usage;

  --%test(Google: usageMetadata is read when present, null counts when not)
  procedure google_usage;

  --%test(OpenAI: a null usage object gives null counts)
  procedure openai_null_usage;

  --%test(embed with p_config reports usage, provider and model)
  procedure embed_config_variant;

  --%test(generate_embeddings returns the same vectors as embed)
  procedure generate_embeddings_unchanged;

end test_uc_ai_embed_wire;
/
