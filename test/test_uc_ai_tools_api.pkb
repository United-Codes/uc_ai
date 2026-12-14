create or replace package body test_uc_ai_tools_api as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initialzing variables in declare in test packages

  gc_test_user constant varchar2(255 char) := 'TEST_USER';
  gc_test_prefix constant varchar2(50 char) := 'TEST_TOOL_';
  gc_gate_tag constant varchar2(30 char) := 'test_gate';
  gc_empty_schema constant varchar2(200 char) := '{"type": "object", "properties": {}, "required": []}';

  /*
   * Setup procedure to initialize test environment
   */
  procedure setup_test_data as
  begin
    -- Clean up any existing test data first
    cleanup_test_data;
  end setup_test_data;

  /*
   * Cleanup procedure to remove test data
   */
  procedure cleanup_test_data as
  begin
    -- Delete test tools and their parameters and tags (cascade should handle parameters and tags)
    delete from uc_ai_tools 
    where code like gc_test_prefix || '%';
  exception
    when others then
      raise;
  end cleanup_test_data;


  /*
   * Test creating a tool from a JSON schema with various parameter types
   */
  procedure test_create_tool_from_schema as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_tool_count number;
    l_param_count number;
    l_tools_array json_array_t;
  begin
    -- Prepare the test schema (settlement creation example from user request)
    l_schema := '{
      "$schema": "http://json-schema.org/draft-07/schema#",
      "type": "object",
      "title": "Create Settlement Request",
      "description": "Create a new settlement in the database",
      "properties": {
        "incident_date": {
          "type": "string",
          "description": "Date of the incident in YYYY-MM-DD format"
        },
        "claimant_first_name": {
          "type": "string",
          "description": "First name of the person making the claim"
        },
        "claimant_last_name": {
          "type": "string",
          "description": "Last name of the person making the claim"
        },
        "policy_type": {
          "type": "string",
          "description": "Type of insurance policy",
          "enum": [
            "Auto",
            "Homeowners",
            "Life",
            "Medical",
            "Property",
            "Personal Liability",
            "Marine",
            "Disability"
          ]
        },
        "incident_description": {
          "type": "string",
          "description": "Brief description of what happened during the incident"
        },
        "claimant_email": {
          "type": "string",
          "description": "Email address of the claimant"
        },
        "claimant_phone": {
          "type": "string",
          "description": "Phone number of the claimant (international format preferred)"
        },
        "insured_first_name": {
          "type": "string",
          "description": "First name of the insured person (if different from claimant)"
        },
        "insured_last_name": {
          "type": "string",
          "description": "Last name of the insured person (if different from claimant)"
        },
        "settlement_amount": {
          "type": "number",
          "description": "Initial settlement amount (defaults to 0 if not provided)",
          "minimum": 0,
          "maximum": 99999999999999.98
        },
        "currency_code": {
          "type": "string",
          "description": "3-letter ISO currency code (defaults to EUR if not provided)",
          "enum": [
            "EUR",
            "USD",
            "GBP",
            "CHF",
            "JPY",
            "CAD",
            "AUD"
          ]
        },
        "notes": {
          "type": "string",
          "description": "Additional notes or comments about the settlement"
        }
      },
      "required": [
        "incident_date",
        "claimant_first_name",
        "claimant_last_name"
      ]
    }';

    -- Create the tool
    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'CREATE_SETTLEMENT',
      p_description => 'Create a new settlement in the database',
      p_function_call => 'return create_settlement_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Verify tool was created
    select count(*) into l_tool_count 
    from uc_ai_tools 
    where id = l_tool_id and code = gc_test_prefix || 'CREATE_SETTLEMENT';

    ut.expect(l_tool_count).to_equal(1);

    -- Verify parameters were created correctly
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id;

    ut.expect(l_param_count).to_equal(12); -- 12 properties in the schema

    -- Verify required parameters
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id and required = 1;

    ut.expect(l_param_count).to_equal(3); -- 3 required properties

    -- Verify enum parameters
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id and enum_values is not null;

    ut.expect(l_param_count).to_equal(2); -- policy_type and currency_code have enums

    -- Verify numeric parameter constraints
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id 
      and name = 'settlement_amount' 
      and data_type = 'number' 
      and min_num_val = 0 
      and max_num_val = 99999999999999.98;

    ut.expect(l_param_count).to_equal(1);

    uc_ai.g_enable_tools := true;

    -- Test tool appears in tools array
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider => uc_ai.c_provider_openai
    );

    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

  end test_create_tool_from_schema;

  /*
   * Test creating a tool with nested object parameters
   */
  procedure test_create_tool_with_nested_objects as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_param_count number;
    l_tools_array json_array_t;
  begin
    -- Prepare schema with nested objects
    l_schema := '{
      "type": "object",
      "properties": {
        "customer": {
          "type": "object",
          "description": "Customer information",
          "properties": {
            "name": {
              "type": "string",
              "description": "Customer name"
            },
            "address": {
              "type": "object",
              "description": "Customer address",
              "properties": {
                "street": {"type": "string"},
                "city": {"type": "string"},
                "country": {"type": "string"}
              },
              "required": ["street", "city"]
            }
          },
          "required": ["name"]
        },
        "order_id": {
          "type": "string",
          "description": "Order identifier"
        }
      },
      "required": ["customer", "order_id"]
    }';

    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'NESTED_OBJECTS',
      p_description => 'Test tool with nested objects',
      p_function_call => 'return nested_test_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Count total parameters (including nested ones)
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id;

    -- Should have: customer, order_id, name, address, street, city, country = 7 total
    ut.expect(l_param_count).to_equal(7);

    -- Verify nested structure
    select count(*) into l_param_count 
    from uc_ai_tool_parameters p1
    join uc_ai_tool_parameters p2 on p1.id = p2.parent_param_id
    where p1.tool_id = l_tool_id 
      and p1.name = 'customer' 
      and p1.data_type = 'object'
      and p2.name = 'name';

    ut.expect(l_param_count).to_equal(1);

    uc_ai.g_enable_tools := true;

    -- Test tool appears in tools array
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider => uc_ai.c_provider_openai
    );

    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

  end test_create_tool_with_nested_objects;

  /*
   * Test creating a tool with array parameters
   */
  procedure test_create_tool_with_arrays as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_param_count number;
    l_tools_array json_array_t;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "tags": {
          "type": "array",
          "description": "List of tags",
          "items": {
            "type": "string"
          },
          "minItems": 1,
          "maxItems": 10
        },
        "scores": {
          "type": "array",
          "description": "List of scores",
          "items": {
            "type": "number",
            "minimum": 0,
            "maximum": 100
          }
        }
      }
    }';

    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'ARRAYS',
      p_description => 'Test tool with arrays',
      p_function_call => 'return array_test_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Verify array parameters
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id 
      and is_array = 1;

    ut.expect(l_param_count).to_equal(2);

    -- Verify array constraints
    select count(*) into l_param_count 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id 
      and name = 'tags'
      and array_min_items = 1 
      and array_max_items = 10;

    ut.expect(l_param_count).to_equal(1);

    uc_ai.g_enable_tools := true;

    -- Test tool appears in tools array
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider => uc_ai.c_provider_openai
    );

    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

  end test_create_tool_with_arrays;

  /*
   * Test creating a tool with enum parameters
   */
  procedure test_create_tool_with_enums as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_enum_values varchar2(4000 char);
    l_tools_array json_array_t;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "status": {
          "type": "string",
          "description": "Status code",
          "enum": ["active", "inactive", "pending"]
        },
        "priority": {
          "type": "integer",
          "description": "Priority level",
          "enum": [1, 2, 3, 4, 5]
        }
      }
    }';

    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'ENUMS',
      p_description => 'Test tool with enums',
      p_function_call => 'return enum_test_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Verify enum values for string enum
    select enum_values into l_enum_values 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id and name = 'status';

    ut.expect(l_enum_values).to_equal('active:inactive:pending');

    -- Verify enum values for integer enum
    select enum_values into l_enum_values 
    from uc_ai_tool_parameters 
    where tool_id = l_tool_id and name = 'priority';

    ut.expect(l_enum_values).to_equal('1:2:3:4:5');

    uc_ai.g_enable_tools := true;

    -- Test tool appears in tools array
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider => uc_ai.c_provider_openai
    );

    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

  end test_create_tool_with_enums;

  /*
   * Test tool retrieval and execution after creation
   */
  procedure test_tool_retrieval as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_tools_array json_array_t;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "message": {
          "type": "string",
          "description": "Test message"
        }
      },
      "required": ["message"]
    }';

    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'RETRIEVAL_TEST',
      p_description => 'Test tool retrieval',
      p_function_call => 'return ''Test result'';',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    uc_ai.g_enable_tools := true;

    -- Test tool appears in tools array
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider => uc_ai.c_provider_openai
    );

    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

  end test_tool_retrieval;

  /*
   * Test creating a tool with tags
   */
  procedure test_create_tool_with_tags as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_tags apex_t_varchar2 := apex_t_varchar2('test-tag', 'integration', 'demo');
    l_tag_count number;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "name": {
          "type": "string",
          "description": "Name parameter"
        }
      },
      "required": ["name"]
    }';

    -- Create tool with tags
    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'WITH_TAGS',
      p_description => 'Test tool with tags',
      p_function_call => 'return ''Test result'';',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => l_tags
    );

    -- Verify tool was created
    ut.expect(l_tool_id).to_be_not_null();

    -- Verify tags were created
    select count(*) into l_tag_count 
    from uc_ai_tool_tags 
    where tool_id = l_tool_id;

    ut.expect(l_tag_count).to_equal(3);

    -- Verify specific tag names exist
    select count(*) into l_tag_count
    from uc_ai_tool_tags 
    where tool_id = l_tool_id 
      and tag_name = 'test-tag';

    ut.expect(l_tag_count).to_equal(1);

    select count(*) into l_tag_count
    from uc_ai_tool_tags 
    where tool_id = l_tool_id 
      and tag_name = 'integration';

    ut.expect(l_tag_count).to_equal(1);

    select count(*) into l_tag_count
    from uc_ai_tool_tags 
    where tool_id = l_tool_id 
      and tag_name = 'demo';

    ut.expect(l_tag_count).to_equal(1);

  end test_create_tool_with_tags;

  /*
   * Test that merge_tool_from_schema creates a new tool when none exists
   */
  procedure test_merge_tool_creates_new as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_tool_count number;
    l_param_count number;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "query": {
          "type": "string",
          "description": "Search query"
        },
        "limit": {
          "type": "integer",
          "description": "Max results"
        }
      },
      "required": ["query"]
    }';

    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'MERGE_NEW',
      p_description => 'Tool created via merge',
      p_function_call => 'return search_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    ut.expect(l_tool_id).to_be_not_null();

    -- Verify tool was created
    select count(*) into l_tool_count
    from uc_ai_tools
    where id = l_tool_id and code = gc_test_prefix || 'MERGE_NEW';

    ut.expect(l_tool_count).to_equal(1);

    -- Verify parameters
    select count(*) into l_param_count
    from uc_ai_tool_parameters
    where tool_id = l_tool_id;

    ut.expect(l_param_count).to_equal(2);

  end test_merge_tool_creates_new;

  /*
   * Test that merge_tool_from_schema updates an existing tool
   */
  procedure test_merge_tool_updates_existing as
    l_tool_id_1 uc_ai_tools.id%type;
    l_tool_id_2 uc_ai_tools.id%type;
    l_schema clob;
    l_description uc_ai_tools.description%type;
    l_param_count number;
    l_required_count number;
  begin
    -- Create initial tool
    l_schema := '{
      "type": "object",
      "properties": {
        "name": {
          "type": "string",
          "description": "Name"
        }
      },
      "required": ["name"]
    }';

    l_tool_id_1 := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'MERGE_UPD',
      p_description => 'Original description',
      p_function_call => 'return original_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Merge with updated schema and description
    l_schema := '{
      "type": "object",
      "properties": {
        "first_name": {
          "type": "string",
          "description": "First name"
        },
        "last_name": {
          "type": "string",
          "description": "Last name"
        },
        "age": {
          "type": "integer",
          "description": "Age"
        }
      },
      "required": ["first_name", "last_name"]
    }';

    l_tool_id_2 := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'MERGE_UPD',
      p_description => 'Updated description',
      p_function_call => 'return updated_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user
    );

    -- Should return the same tool ID
    ut.expect(l_tool_id_2).to_equal(l_tool_id_1);

    -- Verify description was updated
    select description into l_description
    from uc_ai_tools
    where id = l_tool_id_2;

    ut.expect(l_description).to_equal('Updated description');

    -- Verify old parameters were replaced with new ones
    select count(*) into l_param_count
    from uc_ai_tool_parameters
    where tool_id = l_tool_id_2;

    ut.expect(l_param_count).to_equal(3);

    -- Verify new required parameters
    select count(*) into l_required_count
    from uc_ai_tool_parameters
    where tool_id = l_tool_id_2 and required = 1;

    ut.expect(l_required_count).to_equal(2);

  end test_merge_tool_updates_existing;

  /*
   * Test that merge_tool_from_schema replaces tags on update
   */
  procedure test_merge_tool_replaces_tags as
    l_tool_id uc_ai_tools.id%type;
    l_schema clob;
    l_tag_count number;
    l_has_new_tag number;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "value": {
          "type": "string",
          "description": "A value"
        }
      }
    }';

    -- Create tool with initial tags
    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'MERGE_TAGS',
      p_description => 'Tool with tags',
      p_function_call => 'return tag_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => apex_t_varchar2('old-tag-1', 'old-tag-2')
    );

    -- Verify initial tags
    select count(*) into l_tag_count
    from uc_ai_tool_tags
    where tool_id = l_tool_id;

    ut.expect(l_tag_count).to_equal(2);

    -- Merge with new tags
    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'MERGE_TAGS',
      p_description => 'Tool with tags',
      p_function_call => 'return tag_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => apex_t_varchar2('new-tag-1', 'new-tag-2', 'new-tag-3')
    );

    -- Verify tags were replaced
    select count(*) into l_tag_count
    from uc_ai_tool_tags
    where tool_id = l_tool_id;

    ut.expect(l_tag_count).to_equal(3);

    -- Verify old tags are gone
    select count(*) into l_has_new_tag
    from uc_ai_tool_tags
    where tool_id = l_tool_id and tag_name = 'old-tag-1';

    ut.expect(l_has_new_tag).to_equal(0);

    -- Verify new tags exist
    select count(*) into l_has_new_tag
    from uc_ai_tool_tags
    where tool_id = l_tool_id and tag_name = 'new-tag-1';

    ut.expect(l_has_new_tag).to_equal(1);

  end test_merge_tool_replaces_tags;

  /*
   * Regression: a p_tags array with case-variant / repeated values collapses
   * to the same lowercased tag_name. Before the fix these were inserted blindly
   * and collided on uc_ai_tool_tags_uk (tool_id, tag_name), raising ORA-00001
   * and aborting the merge (leaving row locks that looked like a deploy
   * "deadlock"). Tags must be de-duplicated case-insensitively instead.
   */
  procedure test_merge_tool_dedups_tags as
    l_tool_id   uc_ai_tools.id%type;
    l_schema    clob;
    l_tag_count number;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "value": { "type": "string", "description": "A value" }
      }
    }';

    -- 'Foo', 'foo' and 'FOO' all lower() to 'foo'; 'bar' is distinct.
    -- This must not raise ORA-00001.
    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'DEDUP_TAGS',
      p_description => 'Tool with duplicate tags',
      p_function_call => 'return tag_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => apex_t_varchar2('Foo', 'foo', 'FOO', 'bar')
    );

    -- Exactly two distinct tags survive: 'foo' and 'bar'
    select count(*) into l_tag_count
    from uc_ai_tool_tags
    where tool_id = l_tool_id;

    ut.expect(l_tag_count).to_equal(2);

    select count(*) into l_tag_count
    from uc_ai_tool_tags
    where tool_id = l_tool_id and tag_name = 'foo';

    ut.expect(l_tag_count).to_equal(1);
  end test_merge_tool_dedups_tags;

  /*
   * Regression: re-running a deploy that merges the same tool with the SAME
   * tags must be idempotent. On update the tags are deleted and re-inserted in
   * one transaction; re-inserting the identical (tool_id, tag_name) keys must
   * succeed and leave the tag set unchanged.
   */
  procedure test_merge_tool_same_tags_twice as
    l_tool_id   uc_ai_tools.id%type;
    l_schema    clob;
    l_tag_count number;
  begin
    l_schema := '{
      "type": "object",
      "properties": {
        "value": { "type": "string", "description": "A value" }
      }
    }';

    -- First deploy: tags absent
    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'SAME_TAGS',
      p_description => 'First deploy',
      p_function_call => 'return tag_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => apex_t_varchar2('alpha', 'beta')
    );

    -- Second deploy: identical tags already present
    l_tool_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code => gc_test_prefix || 'SAME_TAGS',
      p_description => 'Second deploy',
      p_function_call => 'return tag_function(:parameters);',
      p_json_schema => json_object_t.parse(l_schema),
      p_created_by => gc_test_user,
      p_tags => apex_t_varchar2('alpha', 'beta')
    );

    select count(*) into l_tag_count
    from uc_ai_tool_tags
    where tool_id = l_tool_id;

    ut.expect(l_tag_count).to_equal(2);
  end test_merge_tool_same_tags_twice;

  /*
   * The per-call settings snapshot threads enable_tools explicitly; the global
   * is only a fallback for direct callers. A stale/mutated global must not
   * override the threaded value (re-entrancy: a nested agent flipping the
   * global must not affect its caller's in-flight tool fetch).
   */
  procedure test_enable_tools_param_wins as
    l_tool_id uc_ai_tools.id%type;
    l_tools_array json_array_t;
  begin
    l_tool_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code => gc_test_prefix || 'ENABLE_PARAM',
      p_description => 'Test enable_tools threading',
      p_function_call => 'return ''Test result'';',
      p_json_schema => json_object_t.parse('{"type": "object", "properties": {"message": {"type": "string", "description": "Test message"}}, "required": ["message"]}'),
      p_created_by => gc_test_user
    );

    -- global disabled, threaded value enabled -> tools are returned
    uc_ai.g_enable_tools := false;
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider     => uc_ai.c_provider_openai
    , p_enable_tools => true
    );
    ut.expect(l_tools_array.get_size).to_be_greater_than(0);

    -- global enabled, threaded value disabled -> no tools
    uc_ai.g_enable_tools := true;
    l_tools_array := uc_ai_tools_api.get_tools_array(
      p_provider     => uc_ai.c_provider_openai
    , p_enable_tools => false
    );
    ut.expect(l_tools_array.get_size).to_equal(0);

    uc_ai.g_enable_tools := false;
  end test_enable_tools_param_wins;

  -- ---- Tool gates: server condition, authorization scheme, offered set ----

  function register_gated_tool(
    p_suffix       in varchar2
  , p_condition    in clob default null
  , p_scheme       in varchar2 default null
  , p_active       in number default 1
  , p_tag          in varchar2 default gc_gate_tag
  , p_access       in varchar2 default 'both'
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code            => gc_test_prefix || p_suffix
    , p_description          => 'Gate test tool'
    , p_function_call        => 'return ''{"ran":"yes"}'';'
    , p_json_schema          => json_object_t.parse(gc_empty_schema)
    , p_active               => p_active
    , p_authorization_schema => p_scheme
    , p_created_by           => gc_test_user
    , p_tags                 => apex_t_varchar2(p_tag)
    , p_code_mode_access     => p_access
    , p_server_condition     => p_condition
    );
  end register_gated_tool;

  function offered_count(
    p_run_context in clob default null
  ) return pls_integer
  as
  begin
    return uc_ai_tools_api.get_tools_array(
      p_provider     => uc_ai.c_provider_openai
    , p_tool_tags    => apex_t_varchar2(gc_gate_tag)
    , p_enable_tools => true
    , p_run_context  => p_run_context
    ).get_size;
  end offered_count;

  function gate_settings(
    p_run_context in clob default null
  , p_tags        in apex_t_varchar2 default apex_t_varchar2(gc_gate_tag)
  ) return uc_ai_settings.t_settings
  as
    l_settings uc_ai_settings.t_settings;
  begin
    l_settings                  := uc_ai_settings.build_from_globals;
    l_settings.initialized      := true;
    l_settings.enable_tools     := true;
    l_settings.tool_tags        := p_tags;
    l_settings.ctx_run_context  := p_run_context;
    return l_settings;
  end gate_settings;

  procedure test_condition_gates_tool as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool('COND_TRUE', p_condition => 'return true;');
    ut.expect(offered_count).to_equal(1);

    l_id := register_gated_tool('COND_FALSE', p_condition => 'return false;');
    -- COND_TRUE stays offered, COND_FALSE is hidden
    ut.expect(offered_count).to_equal(1);

    l_id := register_gated_tool('COND_NONE');
    ut.expect(offered_count).to_equal(2);
  end test_condition_gates_tool;

  procedure test_condition_reads_run_context as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool(
      'COND_CTX'
    , p_condition => q'[return json_value(:ctx, '$.tenant') = 'ACME';]'
    );

    ut.expect(offered_count('{"tenant":"ACME"}')).to_equal(1);
    ut.expect(offered_count('{"tenant":"OTHER"}')).to_equal(0);
    -- no run context: :CTX is an empty object, so the condition is false
    ut.expect(offered_count).to_equal(0);
  end test_condition_reads_run_context;

  procedure test_condition_fails_closed as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool('COND_NULL', p_condition => 'return null;');
    l_id := register_gated_tool(
      'COND_RAISE'
    , p_condition => q'[raise_application_error(-20001, 'boom'); return true;]'
    );
    ut.expect(offered_count).to_equal(0);
  end test_condition_fails_closed;

  procedure test_condition_syntax_error_rejected as
    l_id  uc_ai_tools.id%type;
    l_cnt pls_integer;
  begin
    begin
      l_id := register_gated_tool('COND_SYNTAX', p_condition => 'retrun tru;');
      ut.fail('A syntax error in the condition must be raised at registration');
    exception
      when others then -- @dblinter ignore(G-5040): the test asserts on the error code of the expected error
        ut.expect(sqlcode).to_equal(uc_ai_error.c_err_invalid_config);
    end;

    select count(*) into l_cnt from uc_ai_tools where code = gc_test_prefix || 'COND_SYNTAX';
    ut.expect(l_cnt).to_equal(0);
  end test_condition_syntax_error_rejected;

  procedure test_auth_scheme_denies_without_session as
    l_id uc_ai_tools.id%type;
  begin
    -- the test run has no APEX session, so no scheme can grant access
    l_id := register_gated_tool('AUTH_SCHEME', p_scheme => 'SOME_SCHEME');
    ut.expect(offered_count).to_equal(0);
  end test_auth_scheme_denies_without_session;

  procedure test_merge_replaces_condition as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool('COND_MERGE', p_condition => 'return false;');
    ut.expect(offered_count).to_equal(0);

    l_id := register_gated_tool('COND_MERGE', p_condition => 'return true;');
    ut.expect(offered_count).to_equal(1);

    l_id := register_gated_tool('COND_MERGE');
    ut.expect(offered_count).to_equal(1);
  end test_merge_replaces_condition;

  procedure test_execute_offered_tool as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    l_id := register_gated_tool(
      'EXEC_OK'
    , p_condition => q'[return json_value(:ctx, '$.tenant') = 'ACME';]'
    );

    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_test_prefix || 'EXEC_OK'
    , p_arguments => json_object_t()
    , p_settings  => gate_settings('{"tenant":"ACME"}')
    );
    ut.expect(sys.dbms_lob.substr(l_result, 100, 1)).to_equal('{"ran":"yes"}');
  end test_execute_offered_tool;

  -- the model gets an error result that names the tool, and no exception
  procedure expect_unavailable(
    p_tool_code in varchar2
  , p_settings  in uc_ai_settings.t_settings
  , p_label     in varchar2
  )
  as
    l_result clob;
  begin
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => p_tool_code
    , p_arguments => json_object_t()
    , p_settings  => p_settings
    );
    ut.expect(json_object_t.parse(l_result).get_string('error'), p_label)
      .to_be_like('The tool % is not available anymore.%');
  end expect_unavailable;

  procedure test_execute_refuses_unoffered_tool as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool('EXEC_COND', p_condition => 'return false;');
    expect_unavailable(gc_test_prefix || 'EXEC_COND', gate_settings, 'condition');

    l_id := register_gated_tool('EXEC_INACTIVE', p_active => 0);
    expect_unavailable(gc_test_prefix || 'EXEC_INACTIVE', gate_settings, 'inactive');

    -- the tool carries another tag than the run offers
    l_id := register_gated_tool('EXEC_TAG', p_tag => 'test_gate_other');
    expect_unavailable(gc_test_prefix || 'EXEC_TAG', gate_settings, 'tag');

    l_id := register_gated_tool('EXEC_SCHEME', p_scheme => 'SOME_SCHEME');
    expect_unavailable(gc_test_prefix || 'EXEC_SCHEME', gate_settings, 'scheme');

    -- a tool that does not exist
    expect_unavailable(gc_test_prefix || 'NO_SUCH_TOOL', gate_settings, 'unknown');

    -- a tool that only code mode may call is not a direct tool of a code-mode run
    l_id := register_gated_tool('EXEC_CODE_ONLY', p_access => 'code');
    declare
      l_settings uc_ai_settings.t_settings := gate_settings;
    begin
      l_settings.enable_programmatic_tools := true;
      expect_unavailable(gc_test_prefix || 'EXEC_CODE_ONLY', l_settings, 'code only');
    end;

    -- tools are switched off for the run
    l_id := register_gated_tool('EXEC_DISABLED');
    declare
      l_settings uc_ai_settings.t_settings := gate_settings;
    begin
      l_settings.enable_tools := false;
      expect_unavailable(gc_test_prefix || 'EXEC_DISABLED', l_settings, 'tools off');
    end;
  end test_execute_refuses_unoffered_tool;

  procedure test_condition_rejects_other_bind as
    l_id  uc_ai_tools.id%type;
    l_cnt pls_integer;
  begin
    begin
      l_id := register_gated_tool('COND_BIND', p_condition => 'return :APP_USER is not null;');
      ut.fail('A bind variable other than :CTX must be rejected at registration');
    exception
      when others then -- @dblinter ignore(G-5040): the test asserts on the error code of the expected error
        ut.expect(sqlcode).to_equal(uc_ai_error.c_err_invalid_config);
    end;

    select count(*) into l_cnt from uc_ai_tools where code = gc_test_prefix || 'COND_BIND';
    ut.expect(l_cnt).to_equal(0);
  end test_condition_rejects_other_bind;

  procedure test_condition_allows_colons_in_literals as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool(
      'COND_COLONS'
    , p_condition => q'[
        -- a comment with :not_a_bind
        /* and another :one */
        return to_char(sysdate, 'HH24:MI') is not null
           and q'(a :b c)' is not null
           and q'{Manager's queue:review}' is not null
           and 'it''s :fine' is not null;]'
    );
    ut.expect(offered_count).to_equal(1);
  end test_condition_allows_colons_in_literals;

  procedure test_execute_refuses_meta_tool as
    l_settings uc_ai_settings.t_settings := gate_settings;
  begin
    -- tools are on, code mode is off: the meta-tool was never offered
    l_settings.enable_programmatic_tools := false;
    expect_unavailable(uc_ai_tools_api.c_code_mode_tool_code, l_settings, 'meta-tool');
  end test_execute_refuses_meta_tool;

  procedure test_execute_refuses_null_tool_code as
    l_result clob;
  begin
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => null
    , p_arguments => json_object_t()
    , p_settings  => gate_settings
    );
    ut.expect(json_object_t.parse(l_result).get_string('error')).to_be_like('The tool (no name) is not available anymore.%');
  end test_execute_refuses_null_tool_code;

  procedure test_hook_skips_unoffered_tool as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_gated_tool('HOOK_OFFERED');
    l_id := register_gated_tool('HOOK_HIDDEN', p_condition => 'return false;');

    test_uc_ai_hook_stub.reset;
    uc_ai_agents_api.set_execution_hook('TEST_UC_AI_HOOK_STUB');

    uc_ai_tools_api.before_tool_call(gc_test_prefix || 'HOOK_HIDDEN', gate_settings);
    ut.expect(nvl(test_uc_ai_hook_stub.g_tool_count, 0), 'hidden tool').to_equal(0);

    uc_ai_tools_api.before_tool_call(gc_test_prefix || 'HOOK_OFFERED', gate_settings);
    ut.expect(test_uc_ai_hook_stub.g_tool_count, 'offered tool').to_equal(1);
    ut.expect(test_uc_ai_hook_stub.g_last_tool_code).to_equal(gc_test_prefix || 'HOOK_OFFERED');

    uc_ai_agents_api.set_execution_hook(null);
  exception
    when others then -- @dblinter ignore(G-5040): the hook must be unset when the test fails, then the error goes on
      uc_ai_agents_api.set_execution_hook(null);
      raise;
  end test_hook_skips_unoffered_tool;

end test_uc_ai_tools_api;
/
