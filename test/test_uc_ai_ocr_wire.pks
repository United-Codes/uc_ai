create or replace package test_uc_ai_ocr_wire as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(OCR wire-level request and response tests (LLM-free))
  --%suitepath(uc_ai)

  -- Every test runs uc_ai.ocr or uc_ai.ocr_text end to end and stops one step
  -- short of the network: uc_ai_http hands the request to uc_ai_test_http_mock,
  -- which records it and answers with a queued body. The Mistral responses in
  -- test/samples/mistral and test/samples/oci are real ones, recorded from the
  -- APIs. The OCI samples keep only the first three entries of each words array
  -- (the rest is word-level data the mapping does not read); everything else is
  -- as OCI sent it. The error bodies for 429 and 502, the multi-page responses
  -- and the odd table and polygon shapes are written out here, because they need
  -- a state nobody can ask the API for.
  --
  -- Except for the one test that names it, no test reads uc_ai_get_key: every
  -- call names an APEX web credential.

  --%beforeall
  procedure register_mock;

  --%afterall
  procedure unregister_mock;

  --%beforeeach
  procedure reset_state;

  -- request shape -------------------------------------------------------------
  --%test(Mistral: the request goes to /ocr with the default OCR model)
  procedure mistral_url_and_model;

  --%test(Mistral: base_url replaces the host and a trailing slash does not double)
  procedure mistral_base_url;

  --%test(Mistral: a PDF is sent as document_url with a data URL that holds the base64 of the blob)
  procedure mistral_pdf_document_url;

  --%test(Mistral: PNG and WebP are sent as image_url)
  procedure mistral_image_url;

  --%test(A media type with case and parameters is normalized in the data URL)
  procedure media_type_is_normalized;

  --%test(image/jpg is accepted as image/jpeg)
  procedure image_jpg_alias;

  --%test(Options are passed on as they are, including unknown keys and nested values)
  procedure options_pass_through;

  --%test(A very large option value reaches the request unchanged)
  procedure huge_option_value;

  --%test(tables => true sets table_format markdown, an explicit table_format wins, false sets nothing)
  procedure tables_sets_table_format;

  --%test(extra_body is merged, overrides options and cannot replace model or document)
  procedure extra_body_merge;

  --%test(extra_body that is not an object raises before any request)
  procedure extra_body_not_object;

  --%test(The model parameter replaces the default model)
  procedure model_override;

  -- authentication -------------------------------------------------------------
  --%test(With a web credential the request carries the credential and no Authorization header)
  procedure credential_replaces_auth_header;

  --%test(Without a web credential the request carries a Bearer Authorization header)
  procedure bearer_header_without_credential;

  --%test(Extra headers are sent with the OCR request)
  procedure extra_headers_are_sent;

  -- url overload ---------------------------------------------------------------
  --%test(The URL overload builds a document_url body for a PDF URL)
  procedure url_overload_document_url;

  --%test(The URL overload builds an image_url body for image URLs, with or without a query string)
  procedure url_overload_image_url;

  --%test(A data URL with an unsupported media type raises before any request)
  procedure data_url_unsupported_type;

  --%test(A document and a URL together raise before any request)
  procedure document_and_url_conflict;

  -- response mapping -------------------------------------------------------------
  --%test(The neutral result has markdown, pages, usage, model, warnings and raw)
  procedure result_shape;

  --%test(Pixel boxes are mapped to 0..1 by the page dimensions)
  procedure box_is_normalized;

  --%test(A table link in the markdown is replaced by the table content)
  procedure table_link_is_replaced;

  --%test(Pages are joined with a blank line and empty pages are left out)
  procedure pages_are_joined;

  --%test(usage_info that is null or missing leaves usage empty)
  procedure usage_info_null_is_guarded;

  --%test(A page without text gives empty markdown and no error)
  procedure empty_page_is_not_an_error;

  --%test(Page confidence is read from confidence_scores when the provider sends it)
  procedure page_confidence;

  --%test(ocr_text returns the markdown of ocr)
  procedure ocr_text_equals_markdown;

  -- OCI Document Understanding ---------------------------------------------------
  --%test(OCI: the URL is built from the region; uc_ai.g_base_url of another provider does not change it)
  procedure oci_url_from_region;

  --%test(OCI: Content-Type is exactly application/json, without a charset, also with extra headers)
  procedure oci_content_type_exact;

  --%test(OCI: the body holds compartmentId and the document as INLINE base64 of the exact bytes)
  procedure oci_compartment_and_document;

  --%test(OCI: the default features are TEXT_EXTRACTION only)
  procedure oci_default_features;

  --%test(OCI: tables => true adds TABLE_EXTRACTION, and a features option wins over it)
  procedure oci_tables_feature;

  --%test(OCI: language, documentType, features and unknown keys are passed on; pages, tables and extra_body are not OCI keys)
  procedure oci_options_pass_through;

  --%test(OCI: extra_body is merged and cannot replace compartmentId or document)
  procedure oci_extra_body_merge;

  --%test(OCI: options of the wrong shape raise -20503 before any request)
  procedure oci_invalid_options;

  --%test(OCI: a missing compartment raises -20502 before any request)
  procedure oci_missing_compartment;

  --%test(OCI: the web credential of the OCI globals is used when no general one is set, and no Authorization header is added)
  procedure oci_credential;

  --%test(OCI: a JPEG alias and TIFF are accepted)
  procedure oci_media_types;

  --%test(OCI: WebP, GIF and other types raise -20508 and no request is sent)
  procedure oci_unsupported_media_type;

  --%test(OCI: a document over 8 MB raises -20503 before the request, exactly 8 MB is sent)
  procedure oci_document_size_limit;

  --%test(OCI: the URL overload raises -20508 for a public URL and for a data URL, and no request is sent)
  procedure oci_url_overload_raises;

  --%test(OCI: the text lines become markdown, one line each, and the neutral result has all keys)
  procedure oci_result_shape;

  --%test(OCI: the box is the min and max of the polygon, the polygon is kept, boxes are inside 0..1)
  procedure oci_box_from_polygon;

  --%test(OCI: a table becomes a Markdown table at the place of its polygon and replaces the lines inside it)
  procedure oci_table_markdown_recorded;

  --%test(OCI: text above and below a table keep the reading order, a gap starts a paragraph)
  procedure oci_reading_order;

  --%test(OCI: a table without a polygon comes after the text and has no box)
  procedure oci_table_without_polygon;

  --%test(OCI: pipes in a cell are escaped and line breaks become a space)
  procedure oci_table_cell_escaping;

  --%test(OCI: missing cells, cells out of range, a wrong column count and an empty table do not raise)
  procedure oci_table_edge_cases;

  --%test(OCI: a null polygon, a missing polygon, a missing confidence and empty lines are tolerated)
  procedure oci_line_edge_cases;

  --%test(OCI: usage.pages is pageCount, the model is textExtractionModelVersion or a fixed name)
  procedure oci_usage_and_model;

  --%test(OCI: FEATURE_NOT_SUPPORTED inside a 200 for an image without text is a warning, not an error)
  procedure oci_no_text_is_warning;

  --%test(OCI: errors next to pages are warnings)
  procedure oci_errors_with_pages;

  --%test(OCI: errors without any page raise -20302, and so does a response without pages)
  procedure oci_errors_without_pages;

  --%test(OCI: an empty pages array without errors gives an empty result)
  procedure oci_empty_pages_array;

  --%test(OCI: the pages option keeps the requested 0-based pages only)
  procedure oci_pages_option;

  --%test(OCI: pages are joined with a blank line and an empty page adds nothing)
  procedure oci_pages_are_joined;

  --%test(OCI: ocr_text returns the markdown of ocr)
  procedure oci_ocr_text;

  --%test(OCI: a recorded 401 signature error raises -20302 with the OCI message)
  procedure oci_error_401;

  --%test(OCI: a recorded 400 unsupported input error raises -20302 with the OCI message)
  procedure oci_error_400;

  --%test(OCI: the request body and the base64 never appear in the log)
  procedure oci_body_is_not_logged;

  -- errors -------------------------------------------------------------------------
  --%test(A 429 flat error body raises -20302 with the provider message)
  procedure rate_limit_error;

  --%test(A recorded 400 invalid model error raises -20302 with the provider message)
  procedure invalid_model_error;

  --%test(A 502 HTML body raises -20302)
  procedure html_error_body;

  --%test(A 200 response without pages raises -20302)
  procedure response_without_pages;

  --%test(A 200 response in the flat error shape raises -20302)
  procedure error_object_in_200;

  --%test(An unsupported media type raises -20508 and no request is sent)
  procedure unsupported_media_type;

  --%test(A null media type raises -20508 and no request is sent)
  procedure null_media_type;

  --%test(A null or empty document raises -20503 and no request is sent)
  procedure empty_document;

  --%test(A null or unknown provider raises -20306 and no request is sent)
  procedure null_and_unknown_provider;

  -- Ollama vision model -----------------------------------------------------------
  --%test(Ollama: the request goes to {base_url}/chat with stream false, the model, the image as base64 and the default prompt with the UNREADABLE line)
  procedure ollama_url_and_request_shape;

  --%test(Ollama: without a base URL the request goes to the local default)
  procedure ollama_default_url;

  --%test(Ollama: the prompt option replaces the default prompt, the UNREADABLE line stays unless append_unreadable_hint is false, system adds a system message)
  procedure ollama_custom_prompt;

  --%test(Ollama: options, keep_alive and think are passed on; other keys and the neutral tables option are not sent)
  procedure ollama_options_pass_through;

  --%test(Ollama: the web credential of the Ollama globals is used when no general one is set, and no Authorization header is added)
  procedure ollama_credential;

  --%test(Ollama: PNG, JPEG (also image/jpg) and WebP are accepted)
  procedure ollama_media_types;

  --%test(Ollama: PDF, GIF and TIFF raise -20508 and no request is sent; the PDF message says PDFs are not supported)
  procedure ollama_unsupported_media_type;

  --%test(Ollama: a null model raises -20502 before any request)
  procedure ollama_null_model;

  --%test(Ollama: the URL overload raises -20508 for a public URL and for a data URL, and no request is sent)
  procedure ollama_url_overload_raises;

  --%test(Ollama: pages [0] is accepted, another page raises -20508 and a non-array raises -20503, both before any request)
  procedure ollama_pages_option;

  --%test(Ollama: options of the wrong shape raise -20503 before any request)
  procedure ollama_invalid_options;

  --%test(Ollama: a recorded response gives the neutral result with one page, no blocks, no dimensions, token usage, model and raw)
  procedure ollama_recorded_result;

  --%test(Ollama: message.thinking is not part of the markdown and stays in raw)
  procedure ollama_thinking_is_ignored;

  --%test(Ollama: one wrapping Markdown code fence is removed; a fence inside the text or two fences stay)
  procedure ollama_fence_is_stripped;

  --%test(Ollama: the UNREADABLE reply, with a period, in lower case or with spaces, gives empty markdown and a warning)
  procedure ollama_unreadable_is_warning;

  --%test(Ollama: text that only contains the word UNREADABLE is kept)
  procedure ollama_unreadable_inside_text;

  --%test(Ollama: empty or missing content gives empty markdown and a warning, no error)
  procedure ollama_empty_content;

  --%test(Ollama: usage has only the token keys the response has)
  procedure ollama_usage_partial;

  --%test(Ollama: the model of the response is used, the requested model when the response has none)
  procedure ollama_model_from_response;

  --%test(Ollama: a recorded 404 unknown model error raises -20302 with the Ollama message)
  procedure ollama_error_recorded;

  --%test(Ollama: an error body in a 200, a 500 error and a response without message raise -20302)
  procedure ollama_error_shapes;

  --%test(Ollama: ocr_text returns the markdown of ocr)
  procedure ollama_ocr_text;

  --%test(Ollama: the request body and the base64 never appear in the log)
  procedure ollama_body_is_not_logged;

  -- Tesseract (Apache Tika server) --------------------------------------------------
  -- The samples in test/samples/tesseract are real Tika 4 responses. The error
  -- bodies, the entity and pipe cases and the other tk:exception key are written
  -- out here.
  --%test(Tesseract: without options the raw file goes with PUT to /tika/json/html on the local default, with the media type as Content-Type and the web credential)
  procedure tesseract_default_request;

  --%test(Tesseract: base_url replaces the host, a trailing slash does not double, and the config endpoint uses the same host)
  procedure tesseract_base_url;

  --%test(Tesseract: language sends a multipart POST to /tika/config/json/html with a file part and a config part)
  procedure tesseract_multipart_language;

  --%test(Tesseract: config, language and ocr_strategy are merged; the keys of config stay and the options object of the caller is not changed)
  procedure tesseract_config_merge;

  --%test(Tesseract: ocr_strategy alone and config alone send a multipart POST; the strategy is case-insensitive)
  procedure tesseract_strategy_and_config_only;

  --%test(Tesseract: options of the wrong shape raise -20503 and no request is sent)
  procedure tesseract_invalid_options;

  --%test(Tesseract: WebP raises -20508 and no request is sent)
  procedure tesseract_webp_raises;

  --%test(Tesseract: a PDF with a text layer gives one page, the text and the table as a Markdown table with a header separator)
  procedure tesseract_text_layer_result;

  --%test(Tesseract: a two page OCR response gives two pages and the pages option filters them)
  procedure tesseract_two_pages;

  --%test(Tesseract: an image gives one page with the OCR text and the umlauts; usage.pages is 1)
  procedure tesseract_image_result;

  --%test(Tesseract: a response without text gives an empty page and the warning Tesseract found no text)
  procedure tesseract_no_text_warning;

  --%test(Tesseract: a container exception in a 200 raises -20302 with the first line only)
  procedure tesseract_container_exception;

  --%test(Tesseract: HTTP 403 raises -20302 with the allowPerRequestConfig hint when options were sent, and without the hint when not)
  procedure tesseract_http_403;

  --%test(Tesseract: a plain text HTTP 500 raises -20302 with the first line of the body)
  procedure tesseract_http_500;

  --%test(Tesseract: another tk:exception key becomes a warning and the text is kept)
  procedure tesseract_other_exception_warning;

  --%test(Tesseract: entities are decoded once and pipes in table cells are escaped)
  procedure tesseract_entities_and_pipes;

  --%test(Tesseract: usage.pages is xmpTPg:NPages, else the page count, and usage.bytes is the size of the document; model is tesseract)
  procedure tesseract_usage_and_model;

  --%test(Tesseract: ocr_text returns the markdown of ocr)
  procedure tesseract_ocr_text;

  --%test(Tesseract: a URL instead of a blob raises -20508 and no request is sent)
  procedure tesseract_url_overload_raises;

  --%test(Providers without OCR raise -20306 and the message lists the OCR providers, no request is sent)
  procedure unsupported_ocr_providers;

  -- robustness of the response parsers ---------------------------------------------
  --%test(Mistral: a page that is not an object becomes an empty page at its index with a warning)
  procedure mistral_page_not_object;

  --%test(Mistral: a block or a table that is not an object is skipped)
  procedure mistral_block_table_not_object;

  --%test(Mistral: blocks without page dimensions, with dimensions of 0 or without coordinates have no box)
  procedure mistral_block_without_dimensions;

  --%test(An empty page has the markdown "" (a string) for Mistral, OCI and Ollama)
  procedure empty_markdown_is_string;

  --%test(OCI: a columnCount of 6000 gives a table of 6000 columns and no overflow, a bogus one is ignored)
  procedure oci_table_wide_column_count;

  --%test(OCI: a row of more than 40000 characters in its cells gives the whole table)
  procedure oci_table_long_cells;

  --%test(OCI: a table whose cells span a grid of more than 250000 positions is skipped and its lines stay)
  procedure oci_table_grid_cap;

  --%test(OCI: extra_body can replace features with an array, and a value that is not an array raises -20503)
  procedure oci_extra_body_features;

  -- logging ------------------------------------------------------------------------
  --%test(The request body and the base64 never appear in the log)
  procedure body_is_not_logged;

end test_uc_ai_ocr_wire;
/
