create or replace package test_uc_ai_decisions_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Decisions wire-level request and response tests (LLM-free))
  --%suitepath(uc_ai)

  -- Every test runs uc_ai.decide end to end and stops one step short of the
  -- network: uc_ai_http hands the request to uc_ai_test_http_mock, which records
  -- it and answers with a queued body. The OpenAI responses in
  -- test/samples/openai/decisions are real ones, recorded from the Decisions API.
  -- The answers that need a state nobody can ask the API for (a distribution that
  -- does not add up, a wrong answer type, a 429) are written out here.
  --
  -- No test reads uc_ai_get_key: every call names an APEX web credential.

  --%beforeall
  procedure register_mock;

  --%afterall
  procedure unregister_mock;

  --%beforeeach
  procedure reset_state;

  -- request shape -------------------------------------------------------------
  --%test(URL is base/decisions, the default model is gpt-6-luna and the credential is named)
  procedure url_headers_and_default_model;

  --%test(base_url replaces the host and a trailing slash does not double)
  procedure base_url_replaces_host;

  --%test(All three question types become predicate, choice and score questions)
  procedure question_array_shapes;

  --%test(The questions are sent in the order of the question ids)
  procedure question_order_follows_keys;

  --%test(A choice option or level without a description gets no description key)
  procedure optional_descriptions_omitted;

  --%test(Boolean criteria are folded into the predicate instructions)
  procedure predicate_criteria_folded;

  --%test(A text-only call sends the state as a plain string)
  procedure text_state_is_plain_string;

  --%test(Texts longer than 32k reach the request unchanged)
  procedure long_texts_reach_the_request;

  --%test(An image makes input a message array with a data URL)
  procedure image_becomes_message_array;

  --%test(An image without state sends no input_text part)
  procedure image_only_has_no_text_part;

  --%test(Two images, a media type with case and parameters and base64 with line breaks)
  procedure several_images_and_media_types;

  --%test(safety_identifier is sent and extra_body is merged but cannot replace model, input or questions)
  procedure safety_identifier_and_extra_body;

  --%test(An option the provider does not know adds a warning and is not sent)
  procedure unknown_option_warns;

  --%test(A question key the model does not know adds a warning)
  procedure unknown_question_key_warns;

  --%test(A 64 character id, an option with a dot and a 255 option choice are sent as they are)
  procedure edge_ids_and_option_names;

  --%test(A score question with 10 levels works)
  procedure ten_levels_work;

  -- response mapping ------------------------------------------------------------
  --%test(The recorded triage response becomes the neutral result)
  procedure triage_result_is_neutral;

  --%test(The wire name predicate never appears in the neutral result)
  procedure predicate_name_never_in_result;

  --%test(Choice probabilities become an object keyed by option)
  procedure choice_probabilities_object;

  --%test(Score probabilities become an object keyed by the level index)
  procedure score_probabilities_keyed_by_index;

  --%test(confidence lands in provider_metadata and boolean answers have none)
  procedure confidence_in_provider_metadata;

  --%test(usage is mapped and the provider usage object is kept in provider_metadata)
  procedure usage_is_mapped;

  --%test(Model and raw come from the response)
  procedure model_and_raw;

  --%test(Recorded responses with images, 2 levels, 10 levels, 255 options and a score map without warnings)
  procedure recorded_samples_map;

  --%test(An answer without probabilities maps without them and without a warning)
  procedure missing_probabilities_are_fine;

  -- refusal ---------------------------------------------------------------------
  --%test(A refused question gets {type: refused} and the sibling answer is kept)
  procedure refusal_keeps_sibling_answer;

  --%test(A refusal next to a valid answer does not raise and gives no warning)
  procedure refusal_among_valid_answers;

  --%test(When every question is refused the call still succeeds)
  procedure all_questions_refused;

  --%test(A refusal between answers keeps the order, the probabilities and the confidence of the others)
  procedure mixed_refusal_mapping;

  --%test(A refusal counts as the answer of its question: missing, extra and duplicate checks still apply)
  procedure refusal_still_counts_as_answer;

  --%test(A refusal without a name raises -20304)
  procedure refusal_without_name;

  --%test(raw keeps the refusal entry as the provider sent it)
  procedure refusal_raw_is_kept;

  -- provider errors ---------------------------------------------------------------
  --%test(404 model_not_found raises -20302 with the provider message)
  procedure error_unknown_model;

  --%test(400 raises -20302 with message and param)
  procedure error_400_with_param;

  --%test(429 raises -20302)
  procedure error_429;

  --%test(A 502 with an HTML body raises -20302)
  procedure error_502_html;

  --%test(A 200 with an error body raises -20302)
  procedure error_body_on_200;

  -- answers that do not match the questions ----------------------------------------
  --%test(A question without an answer raises -20304)
  procedure answer_missing;

  --%test(An answer for an unknown question raises -20304)
  procedure answer_extra;

  --%test(Two answers for one question raise -20304)
  procedure answer_duplicate;

  --%test(An answer of the wrong type raises -20304)
  procedure answer_wrong_type;

  --%test(A choice that is not an option raises -20304)
  procedure choice_not_an_option;

  --%test(A score outside the levels raises -20304)
  procedure score_out_of_range;

  --%test(A probability outside 0 to 1 raises -20304)
  procedure probability_out_of_range;

  --%test(A probability entry for an unknown option or level raises -20304)
  procedure probability_unknown_entry;

  --%test(A response without an answers array or with a bad answer raises -20304)
  procedure answers_bad_shape;

  -- distribution checks -----------------------------------------------------------------
  --%test(Probabilities that do not sum to 1 give a warning and no error)
  procedure sum_not_one_warns;

  --%test(A sum off by the 2-decimal rounding gives no warning)
  procedure sum_rounding_tolerated;

  --%test(A score that differs from the weighted mean gives a warning and no error)
  procedure mean_mismatch_warns;

  --%test(A score off by the 2-decimal rounding gives no warning)
  procedure mean_rounding_tolerated;

  -- logging ---------------------------------------------------------------------------------
  --%test(The request body, the state and the images are not logged)
  procedure body_is_not_logged;

  -- TypeSafe jev ----------------------------------------------------------------------------
  -- The jev responses in test/samples/typesafe/decisions are real ones, recorded from
  -- POST /v1/systemone. The answers that need a state nobody can ask the API for are
  -- written out here. Credential tests read uc_ai_get_key in one test and never print it.

  -- request shape
  --%test(TypeSafe: URL is base/systemone, the default model is jev-latest and the credential is named)
  procedure ts_url_headers_and_default_model;

  --%test(TypeSafe: base_url replaces the host and a trailing slash does not double)
  procedure ts_base_url_replaces_host;

  --%test(TypeSafe: the triage and the empty-level request equal the recorded requests)
  procedure ts_request_matches_recorded;

  --%test(TypeSafe: boolean becomes noul with only the criteria that have a text)
  procedure ts_noul_criteria;

  --%test(TypeSafe: a choice option without description is null, a score level without description is an empty string)
  procedure ts_blank_descriptions;

  --%test(TypeSafe: questions are an object keyed by id in the order of the question ids)
  procedure ts_question_order_follows_keys;

  --%test(TypeSafe: the state is a plain string and texts longer than 32k reach the request unchanged)
  procedure ts_state_and_long_texts;

  --%test(TypeSafe: files become assets, each is referenced in the state, and the images header is sent)
  procedure ts_images_become_assets;

  --%test(TypeSafe: without files there are no assets and no images header)
  procedure ts_no_files_no_assets;

  --%test(TypeSafe: extra_body is merged but cannot replace model, state or questions; safety_identifier warns)
  procedure ts_extra_body_and_options;

  --%test(TypeSafe: 255 options and 10 levels are sent as they are)
  procedure ts_limits_are_sent;

  -- response mapping
  --%test(TypeSafe: the recorded triage response becomes the neutral result)
  procedure ts_triage_result_is_neutral;

  --%test(TypeSafe: noul becomes boolean with the probability and the wire name never appears)
  procedure ts_noul_maps_to_boolean;

  --%test(TypeSafe: confidence lands in provider_metadata for choice and score only)
  procedure ts_confidence_in_provider_metadata;

  --%test(TypeSafe: usage is mapped and the provider usage object is kept)
  procedure ts_usage_is_mapped;

  --%test(TypeSafe: model is the resolved version from the response, else the requested one; raw is kept)
  procedure ts_model_and_raw;

  --%test(TypeSafe: recorded responses map without warnings and without refusals)
  procedure ts_recorded_samples_map;

  --%test(TypeSafe: an answer without probabilities or confidence maps without them)
  procedure ts_missing_optional_parts;

  -- provider errors
  --%test(TypeSafe: 400 with a detail object raises -20302 with the vendor message)
  procedure ts_error_unknown_model;

  --%test(TypeSafe: 400 with a detail string raises -20302 with the message)
  procedure ts_error_detail_string;

  --%test(TypeSafe: 422 with a validation list raises -20302 with message and field path, never the echoed input)
  procedure ts_error_422_validation_list;

  --%test(TypeSafe: a long validation list is cut after 3 items)
  procedure ts_error_422_many_items;

  --%test(TypeSafe: 429, 529, 401 and an HTML 502 raise -20302)
  procedure ts_error_status_codes;

  --%test(TypeSafe: a 200 with an error body raises -20302)
  procedure ts_error_body_on_200;

  -- answers that do not match the questions
  --%test(TypeSafe: a question without an answer or an answer for an unknown question raises -20304)
  procedure ts_answer_missing_or_extra;

  --%test(TypeSafe: an answer of the wrong type raises -20304, also the neutral type boolean)
  procedure ts_answer_wrong_type;

  --%test(TypeSafe: a choice that is not an option raises -20304)
  procedure ts_choice_not_an_option;

  --%test(TypeSafe: a score outside the levels raises -20304)
  procedure ts_score_out_of_range;

  --%test(TypeSafe: a probability outside 0 to 1 raises -20304)
  procedure ts_probability_out_of_range;

  --%test(TypeSafe: a probability key for an unknown option or level raises -20304)
  procedure ts_probability_unknown_key;

  --%test(TypeSafe: a response without an answers object or with a bad answer raises -20304)
  procedure ts_answers_bad_shape;

  -- distribution checks
  --%test(TypeSafe: probabilities that do not sum to 1 give a warning and no error)
  procedure ts_sum_not_one_warns;

  --%test(TypeSafe: a score computed from unrounded probabilities (1.96 for 0.03 and 0.97) gives no warning)
  procedure ts_mean_rounding_tolerated;

  --%test(TypeSafe: a score that differs from the weighted mean gives a warning and no error)
  procedure ts_mean_mismatch_warns;

  -- credential and logging
  --%test(TypeSafe: credential resolution is uc_ai.g_apex_web_credential, then uc_ai_typesafe.g_apex_web_credential)
  procedure ts_credential_resolution;

  --%test(TypeSafe: without a web credential the key comes from uc_ai_get_key('typesafe'))
  procedure ts_key_from_get_key;

  --%test(TypeSafe: the request body and the state are not logged)
  procedure ts_body_is_not_logged;

  --%test(TypeSafe: the validation echo of a 422 is not logged)
  procedure ts_422_echo_is_not_logged;

  -- OpenRouter: the triage request and response are recorded from the API
  --%test(OpenRouter: URL is base/alpha/decisions, the default model is typesafe/jev-1.13 and the credential is named)
  procedure or_url_model_and_request_shape;

  --%test(OpenRouter: base_url replaces the host and a trailing slash does not double)
  procedure or_base_url_replaces_host;

  --%test(OpenRouter: answers map to the neutral result, cost stays in provider_metadata usage)
  procedure or_response_mapping;

  --%test(OpenRouter: an error body raises -20302 with the OpenRouter message)
  procedure or_error_body;

  --%test(OpenRouter: extra_body carries provider preferences, reserved keys win, other options warn)
  procedure or_extra_body_and_options;

  --%test(OpenRouter: credential resolution is uc_ai.g_apex_web_credential, then uc_ai_openrouter.g_apex_web_credential)
  procedure or_credential_resolution;

  --%test(OpenRouter: a file raises -20508, the provider takes text only)
  procedure or_files_unsupported;

  -- Google Gemini Decisions: the triage response and the unknown model error were recorded
  -- from the API on 2026-11-12
  --%test(Google: URL is base/decisions, the default model is gemini-decision-1 and the credential is named)
  procedure go_url_model_and_request_shape;

  --%test(Google: base_url loses a trailing /models and a trailing slash)
  procedure go_base_url_maps_to_decisions;

  --%test(Google: answers map to the neutral result and total_input_tokens becomes input_tokens)
  procedure go_response_mapping;

  --%test(Google: an error body raises -20302 with the Google message)
  procedure go_error_body;

  --%test(Google: criteria shapes, empty option text and level text, boolean criteria names)
  procedure go_criteria_shapes;

  --%test(Google: files are content blocks in input, an image and a PDF)
  procedure go_files_as_content_blocks;

  --%test(Google: extra_body is merged, reserved keys win, other options warn)
  procedure go_extra_body_and_options;

  --%test(Google: credential resolution is uc_ai.g_apex_web_credential, then uc_ai_google.g_apex_web_credential)
  procedure go_credential_resolution;

  --%test(Google: without a web credential the key goes in the x-goog-api-key header)
  procedure go_key_header;

  --%test(Google: a media type the model does not take raises -20508 before any request)
  procedure go_media_type_rejected;

end test_uc_ai_decisions_wire;
/
