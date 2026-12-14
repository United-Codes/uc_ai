create or replace package body test_uc_ai_tools_api as
  -- @dblinter ignore(g-5010): allow logger in test packages
  -- @dblinter ignore(g-2160): allow initialzing variables in declare in test packages
  -- @dblinter ignore(g-7210): the client tool tests belong to the tools API suite; they share its fixtures and helpers

  gc_test_user constant varchar2(255 char) := 'TEST_USER';
  gc_test_prefix constant varchar2(50 char) := 'TEST_TOOL_';
  gc_gate_tag constant varchar2(30 char) := 'test_gate';
  gc_empty_schema constant varchar2(200 char) := '{"type": "object", "properties": {}, "required": []}';
  gc_client_ok constant varchar2(50 char) := gc_test_prefix || 'CLIENT_OK';
  gc_failure_rounds constant pls_integer := 50;
  -- call_status of a tool that the run did not offer (also a client tool whose chat
  -- turn does not enable it): the error result of execute_agent_tool, no raise
  gc_unavailable constant varchar2(100 char) := 'unavailable';

  -- One parameter: an array of objects with two fields, one of them required
  gc_rows_schema constant varchar2(1000 char) := q'[{
    "type": "object",
    "properties": {
      "rows": {
        "type": "array",
        "description": "The order lines",
        "minItems": 1,
        "maxItems": 5,
        "items": {
          "type": "object",
          "properties": {
            "name": { "type": "string", "description": "Product name" },
            "qty":  { "type": "integer", "description": "Quantity", "minimum": 1 }
          },
          "required": ["name"]
        }
      }
    },
    "required": ["rows"]
  }]';

  /*
   * Setup procedure to initialize test environment
   */
  procedure setup_test_data as
  begin
    -- Clean up any existing test data first
    cleanup_test_data;
  end setup_test_data;

  /*
   * Rolls back what the test did (the suite has a manual rollback) and clears the
   * exec context, which is session state
   */
  procedure teardown_each as
  begin
    rollback;
    uc_ai.clear_exec_context;
  end teardown_each;

  /*
   * Cleanup procedure to remove test data
   */
  procedure cleanup_test_data as
  begin
    -- Delete test tools and their parameters and tags (cascade should handle parameters and tags)
    delete from uc_ai_tools 
    where code like gc_test_prefix || '%';

    -- the client tool tests publish an exec context; it is session state, which a
    -- rollback does not clear
    uc_ai.clear_exec_context;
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

  -- ---- Client tools (execution_target = 'client') ----------------------------
  --
  -- Fixtures are inserted without a commit and rolled back by utPLSQL after each
  -- test. The exec context (a package state, not a table) is cleared before each
  -- test and after the suite by cleanup_test_data.

  function register_client_tool(
    p_suffix in varchar2
  , p_body   in clob     default 'return null;'
  , p_access in varchar2 default null
  , p_active in number   default 1
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code        => gc_test_prefix || p_suffix
    , p_description      => 'Client tool test'
    , p_function_call    => p_body
    , p_json_schema      => json_object_t.parse(gc_empty_schema)
    , p_active           => p_active
    , p_created_by       => gc_test_user
    , p_tags             => apex_t_varchar2(gc_gate_tag)
    , p_code_mode_access => p_access
    , p_execution_target => 'client'
    );
  end register_client_tool;

  -- Stored column values of one tool: 'target/access'
  function target_and_access(
    p_suffix in varchar2
  ) return varchar2
  as
    l_result varchar2(100 char);
  begin
    select execution_target || '/' || code_mode_access
      into l_result
      from uc_ai_tools
     where code = gc_test_prefix || p_suffix;
    return l_result;
  exception
    when no_data_found then
      return null;
  end target_and_access;

  function make_client_exec(
    p_session in varchar2
  , p_parent  in number default null
  ) return number
  as
    l_agent_id number;
    l_exec_id  number;
  begin
    begin
      select a.id into l_agent_id from uc_ai_agents a where a.code = gc_test_prefix || 'AGENT';
    exception
      when no_data_found then
        insert into uc_ai_agents (code, version, status, description, agent_type, workflow_definition,
                                  created_by, created_at, updated_by, updated_at)
        values (gc_test_prefix || 'AGENT', 1, 'draft', 'test agent', 'workflow', '{}',
                gc_test_user, systimestamp, gc_test_user, systimestamp)
        returning id into l_agent_id;
    end;
    insert into uc_ai_agent_executions (agent_id, parent_execution_id, session_id, status, started_at)
    values (l_agent_id, p_parent, p_session, 'running', systimestamp)
    returning id into l_exec_id;
    return l_exec_id;
  end make_client_exec;

  procedure set_client_ctx(
    p_session in varchar2
  , p_exec_id in number
  )
  as
    l_ctx uc_ai.t_exec_context;
  begin
    l_ctx.session_id := p_session;
    l_ctx.exec_id    := p_exec_id;
    l_ctx.created_by := gc_test_user;
    uc_ai.set_exec_context(l_ctx);
  end set_client_ctx;

  -- The state of an enabled chat turn: a top-level execution of a session, a user
  -- row with turn_status 'processing' and a policy snapshot, and the exec context.
  -- Returns the id of the user row.
  function start_chat_turn(
    p_policy in clob     default '{"' || gc_client_ok || '":[]}'
  , p_status in varchar2 default 'processing'
  ) return number
  as
    l_session varchar2(255 char) := gc_test_prefix || 'SESSION';
    l_msg_id  number;
  begin
    set_client_ctx(l_session, make_client_exec(l_session));
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, client_tools, created_by)
    values (l_session, 'user', 'test', p_status, p_policy, gc_test_user)
    returning id into l_msg_id;
    return l_msg_id;
  end start_chat_turn;

  -- The names of the tools in the tools array, and the catalog text of the
  -- code-mode meta-tool (anthropic form: name + input_schema)
  procedure tools_in_array(
    p_programmatic in boolean
  , po_direct      out varchar2
  , po_catalog     out clob
  )
  as
    l_tools json_array_t;
    l_obj   json_object_t;
  begin
    l_tools := uc_ai_tools_api.get_tools_array(
      p_provider           => uc_ai.c_provider_anthropic
    , p_tool_tags          => apex_t_varchar2(gc_gate_tag)
    , p_enable_tools       => true
    , p_programmatic_tools => p_programmatic
    );
    <<tool_loop>>
    for i in 0 .. l_tools.get_size - 1 loop
      l_obj := treat(l_tools.get(i) as json_object_t);
      if l_obj.get_string('name') = uc_ai_tools_api.c_code_mode_tool_code then
        po_catalog := l_obj.get_object('input_schema').get_object('properties').get_object('code').get_string('description');
      else
        po_direct := po_direct || l_obj.get_string('name') || ',';
      end if;
    end loop tool_loop;
  end tools_in_array;

  -- The outcome of calling a tool through execute_agent_tool: the "status" of its
  -- JSON result, gc_unavailable for the error result of a tool that was not
  -- offered (exactly that text), or 'raised <sqlcode>'
  function call_status(
    p_suffix   in varchar2
  , p_settings in uc_ai_settings.t_settings
  ) return varchar2
  as
    l_result clob;
  begin
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_test_prefix || p_suffix
    , p_arguments => json_object_t()
    , p_settings  => p_settings
    );
    if json_value(l_result, '$.error') = 'The tool ' || gc_test_prefix || p_suffix
                                         || ' is not available anymore. Do not call it again.'
       and json_object_t.parse(l_result).get_size = 1
    then
      return gc_unavailable;
    end if;
    return coalesce(json_value(l_result, '$.status'), 'no status');
  exception
    when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
      return 'raised ' || sqlcode;
  end call_status;

  function exec_client(
    p_suffix in varchar2
  , p_args   in varchar2 default '{}'
  ) return clob
  as
  begin
    return uc_ai_tools_api.execute_tool(
      p_tool_code   => gc_test_prefix || p_suffix
    , p_arguments   => json_object_t.parse(p_args)
    , p_run_context => '{"tenant":"RUNCTX_SECRET"}'
    );
  end exec_client;

  procedure test_client_tool_forced_direct as
    l_id uc_ai_tools.id%type;
  begin
    -- the default access of create is 'both'
    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code        => gc_test_prefix || 'CLIENT_CREATE'
    , p_description      => 'Client tool test'
    , p_function_call    => 'return null;'
    , p_json_schema      => json_object_t.parse(gc_empty_schema)
    , p_created_by       => gc_test_user
    , p_execution_target => 'client'
    );
    ut.expect(target_and_access('CLIENT_CREATE'), 'create, default access').to_equal('client/direct');

    l_id := uc_ai_tools_api.create_tool_from_schema(
      p_tool_code        => gc_test_prefix || 'CLIENT_CREATE_BOTH'
    , p_description      => 'Client tool test'
    , p_function_call    => 'return null;'
    , p_json_schema      => json_object_t.parse(gc_empty_schema)
    , p_created_by       => gc_test_user
    , p_code_mode_access => 'both'
    , p_execution_target => 'client'
    );
    ut.expect(target_and_access('CLIENT_CREATE_BOTH'), 'create, access both').to_equal('client/direct');

    l_id := register_client_tool('CLIENT_MERGE');
    ut.expect(target_and_access('CLIENT_MERGE'), 'merge, no access').to_equal('client/direct');

    l_id := register_client_tool('CLIENT_MERGE_BOTH', p_access => 'both');
    ut.expect(target_and_access('CLIENT_MERGE_BOTH'), 'merge, access both').to_equal('client/direct');

    l_id := register_client_tool('CLIENT_MERGE_DIRECT', p_access => 'direct');
    ut.expect(target_and_access('CLIENT_MERGE_DIRECT'), 'merge, access direct').to_equal('client/direct');
  end test_client_tool_forced_direct;

  procedure test_client_tool_code_access_rejected as
    l_id uc_ai_tools.id%type;

    -- 0 when the call worked, else the sqlcode it raised
    function create_code(p_suffix in varchar2, p_target in varchar2, p_access in varchar2) return pls_integer is
      l_new uc_ai_tools.id%type;
    begin
      l_new := uc_ai_tools_api.create_tool_from_schema(
        p_tool_code        => gc_test_prefix || p_suffix
      , p_description      => 'Client tool test'
      , p_function_call    => 'return null;'
      , p_json_schema      => json_object_t.parse(gc_empty_schema)
      , p_created_by       => gc_test_user
      , p_code_mode_access => p_access
      , p_execution_target => p_target
      );
      return 0;
    exception
      when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
        return sqlcode;
    end create_code;

    function merge_code(p_suffix in varchar2, p_target in varchar2, p_access in varchar2) return pls_integer is
      l_new uc_ai_tools.id%type;
    begin
      l_new := uc_ai_tools_api.merge_tool_from_schema(
        p_tool_code        => gc_test_prefix || p_suffix
      , p_description      => 'Client tool test'
      , p_function_call    => 'return null;'
      , p_json_schema      => json_object_t.parse(gc_empty_schema)
      , p_created_by       => gc_test_user
      , p_code_mode_access => p_access
      , p_execution_target => p_target
      );
      return 0;
    exception
      when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
        return sqlcode;
    end merge_code;
  begin
    ut.expect(create_code('CLIENT_BAD1', 'client', 'code'), 'create client + code')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(target_and_access('CLIENT_BAD1'), 'no row for create client + code').to_be_null();

    ut.expect(merge_code('CLIENT_BAD2', 'client', 'code'), 'merge new client + code')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(target_and_access('CLIENT_BAD2'), 'no row for merge client + code').to_be_null();

    ut.expect(create_code('CLIENT_BAD3', 'bogus', 'both'), 'create unknown target')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(merge_code('CLIENT_BAD4', 'CLIENT', null), 'merge target in upper case')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(target_and_access('CLIENT_BAD3'), 'no row for unknown target').to_be_null();

    -- an existing client tool keeps its row when a merge asks for 'code'
    l_id := register_client_tool('CLIENT_STAYS');
    ut.expect(merge_code('CLIENT_STAYS', null, 'code'), 'merge existing client + code')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(target_and_access('CLIENT_STAYS'), 'row kept').to_equal('client/direct');

    -- an existing 'code' server tool cannot become a client tool by a merge
    l_id := register_gated_tool('CODE_SERVER', p_access => 'code');
    ut.expect(merge_code('CODE_SERVER', 'client', null), 'code server tool to client')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(target_and_access('CODE_SERVER'), 'server tool kept').to_equal('server/code');
  end test_client_tool_code_access_rejected;

  -- The tool is missing from the list of tools (offered_count 0), and a call that
  -- comes anyway gets the unavailable result, never an error (see
  -- test_client_gate_closed_mid_turn_unavailable).
  procedure test_client_tool_hidden_outside_chat_turn as
    l_id       uc_ai_tools.id%type;
    l_turn     number;
    l_top      number;
    l_child    number;
    l_session  varchar2(255 char) := gc_test_prefix || 'SESSION';
    l_settings uc_ai_settings.t_settings := gate_settings;
  begin
    l_id := register_client_tool('CLIENT_OK');

    ut.expect(offered_count, 'no exec context').to_equal(0);
    ut.expect(call_status('CLIENT_OK', l_settings), 'no exec context, call').to_equal(gc_unavailable);

    -- a turn that is not processing
    l_turn := start_chat_turn(p_status => 'pending');
    ut.expect(offered_count, 'turn pending').to_equal(0);
    ut.expect(call_status('CLIENT_OK', l_settings), 'turn pending, call').to_equal(gc_unavailable);
    update uc_ai_chat_messages set turn_status = 'done' where id = l_turn;
    ut.expect(offered_count, 'turn done').to_equal(0);

    -- a processing turn whose policy does not name the tool
    update uc_ai_chat_messages
       set turn_status = 'processing', client_tools = '{"other_tool":[]}'
     where id = l_turn;
    ut.expect(offered_count, 'tool not in the policy').to_equal(0);
    ut.expect(call_status('CLIENT_OK', l_settings), 'tool not in the policy, call').to_equal(gc_unavailable);

    -- a processing turn without a policy
    update uc_ai_chat_messages set client_tools = null where id = l_turn;
    ut.expect(offered_count, 'no policy').to_equal(0);

    -- the policy names the tool, but a nested execution runs
    update uc_ai_chat_messages set client_tools = '{"' || gc_client_ok || '":[]}' where id = l_turn;
    ut.expect(offered_count, 'control: top-level execution of an enabled turn').to_equal(1);
    l_top   := make_client_exec(l_session);
    l_child := make_client_exec(l_session, l_top);
    set_client_ctx(l_session, l_child);
    ut.expect(offered_count, 'nested execution').to_equal(0);
    ut.expect(call_status('CLIENT_OK', l_settings), 'nested execution, call').to_equal(gc_unavailable);
  end test_client_tool_hidden_outside_chat_turn;

  procedure test_client_tool_offered_in_enabled_turn as
    l_id       uc_ai_tools.id%type;
    l_turn     number;
    l_settings uc_ai_settings.t_settings := gate_settings;
    l_result   clob;
    l_direct   varchar2(4000 char);
    l_catalog  clob;
  begin
    l_id   := register_client_tool('CLIENT_OK');
    l_turn := start_chat_turn;
    ut.expect(l_turn).to_be_not_null();

    ut.expect(offered_count, 'offered').to_equal(1);
    tools_in_array(false, l_direct, l_catalog);
    ut.expect(instr(l_direct, gc_client_ok), 'listed by name').to_be_greater_than(0);

    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_client_ok
    , p_arguments => json_object_t()
    , p_settings  => l_settings
    );
    ut.expect(json_value(l_result, '$.status'), 'runs, queued').to_equal('queued');

    -- an inactive tool stays hidden, also in an enabled turn
    update uc_ai_tools set active = 0 where code = gc_client_ok;
    ut.expect(offered_count, 'inactive tool').to_equal(0);
  end test_client_tool_offered_in_enabled_turn;

  -- NOTE: this test also passes without the execution_target = 'server' condition
  -- of the catalog: a client tool always has code_mode_access 'direct' (forced by
  -- resolve_target_and_access and by the table's check constraint), and the
  -- catalog takes only 'code' and 'both'. The condition is defense in depth, and
  -- the table row that would test it alone cannot exist. The test checks the
  -- behaviour that counts: a client tool is not in the catalog.
  procedure test_client_tool_not_in_code_catalog as
    l_id      uc_ai_tools.id%type;
    l_turn    number;
    l_direct  varchar2(4000 char);
    l_catalog clob;
  begin
    l_id   := register_client_tool('CLIENT_OK');
    -- a server tool that code mode may call, so the catalog exists
    l_id   := register_gated_tool('CATALOG_SERVER', p_access => 'both');
    l_turn := start_chat_turn;
    ut.expect(l_turn).to_be_not_null();

    tools_in_array(true, l_direct, l_catalog);
    ut.expect(instr(l_direct, gc_client_ok), 'client tool is a direct tool').to_be_greater_than(0);
    ut.expect(instr(l_catalog, gc_test_prefix || 'CATALOG_SERVER'), 'server tool is in the catalog').to_be_greater_than(0);
    ut.expect(instr(l_catalog, gc_client_ok), 'client tool is not in the catalog').to_equal(0);
  end test_client_tool_not_in_code_catalog;

  -- NOTE: like the catalog test, this also passes without the execution_target =
  -- 'server' condition of check_ptc_tool_allowed, because the 'direct' access of a
  -- client tool is already refused there. The gate is open in this test (an
  -- enabled turn), so the refusal does not come from the gate. The test needs the
  -- MLE sandbox and is skipped when it is not installed.
  procedure test_ptc_refuses_client_tool as
    l_id       uc_ai_tools.id%type;
    l_turn     number;
    l_settings uc_ai_settings.t_settings := gate_settings;
    l_server   clob;
    l_client   clob;
    l_unknown  clob;
    l_runner   pls_integer;

    function run_program(
      p_tool     in varchar2
    , p_settings in uc_ai_settings.t_settings
    ) return clob is
      l_args json_object_t := json_object_t();
    begin
      l_args.put('code', 'const result = await callTool("' || p_tool || '", {});');
      return uc_ai_tools_api.execute_agent_tool(
               uc_ai_tools_api.c_code_mode_tool_code, l_args, p_settings);
    end run_program;
  begin
    -- skip, with a visible reason, when the code mode sandbox is not installed
    select count(*)
      into l_runner
      from user_synonyms
     where synonym_name = uc_ai_tools_api.c_ptc_runner_synonym;
    if l_runner = 0 then
      sys.dbms_output.put_line('test_ptc_refuses_client_tool skipped: the code mode sandbox is not installed');
      ut.expect(l_runner, 'skipped: the code mode sandbox is not installed').to_equal(0);
      return;
    end if;

    l_id := register_client_tool('CLIENT_OK');
    l_id := register_gated_tool('PTC_SERVER', p_access => 'code');
    -- the turn enabled the client tool: only the code mode rule can refuse it
    l_turn := start_chat_turn;
    -- both tools are offered: the client tool and the server tool
    ut.expect(offered_count, 'control: gate open for the client tool').to_equal(2);

    l_settings.enable_programmatic_tools := true;

    l_server := run_program(gc_test_prefix || 'PTC_SERVER', l_settings);
    ut.expect(json_value(l_server, '$.ran'), 'control: a server tool runs from a program').to_equal('yes');

    l_client  := run_program(gc_client_ok, l_settings);
    l_unknown := run_program(gc_test_prefix || 'NO_SUCH_TOOL', l_settings);
    ut.expect(json_object_t.parse(l_client).has('error'), 'client tool call fails').to_be_true();
    ut.expect(json_value(l_client, '$.ran'), 'validator did not run').to_be_null();
    ut.expect(replace(l_client, gc_client_ok, 'X'), 'same refusal as an unknown tool')
      .to_equal(replace(l_unknown, gc_test_prefix || 'NO_SUCH_TOOL', 'X'));
  end test_ptc_refuses_client_tool;

  procedure test_client_execute_returns_queued as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    l_json   json_object_t;
  begin
    l_id     := register_client_tool('CLIENT_OK', 'return null;');
    l_result := exec_client('CLIENT_OK', '{"page":"10","secret":"ARG_SECRET"}');
    l_json   := json_object_t.parse(l_result);

    ut.expect(l_json.get_string('status')).to_equal('queued');
    ut.expect(l_json.get_string('message'))
      .to_equal('Queued. It runs in the user''s browser after your answer. You get no result.');
    ut.expect(l_json.get_size, 'only status and message').to_equal(2);
    ut.expect(instr(l_result, 'ARG_SECRET'), 'arguments are not echoed').to_equal(0);
    ut.expect(instr(l_result, 'RUNCTX_SECRET'), 'run context is not echoed').to_equal(0);
    ut.expect(instr(l_result, uc_ai.c_run_context_key), 'no run context key').to_equal(0);

    -- an empty text is a null result in Oracle: valid, too
    l_id     := register_client_tool('CLIENT_EMPTY', q'[return '';]');
    l_result := exec_client('CLIENT_EMPTY');
    ut.expect(json_value(l_result, '$.status'), 'empty text').to_equal('queued');
  end test_client_execute_returns_queued;

  procedure test_client_execute_returns_rejected as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    l_json   json_object_t;
  begin
    l_id     := register_client_tool('CLIENT_NO', q'[return 'The page is not allowed. Allowed: 10, ORDERS';]');
    l_result := exec_client('CLIENT_NO', '{"page":"99"}');
    l_json   := json_object_t.parse(l_result);

    ut.expect(l_json.get_string('status')).to_equal('rejected');
    ut.expect(l_json.get_string('reason')).to_equal('The page is not allowed. Allowed: 10, ORDERS');
    ut.expect(l_json.get_size, 'only status and reason').to_equal(2);
    ut.expect(instr(l_result, '"queued"'), 'not queued').to_equal(0);
  end test_client_execute_returns_rejected;

  procedure test_client_reason_is_valid_json as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    -- No carriage return and no other control character here: in an APEX session
    -- (the order of the full suite can leave one) the body runs through
    -- apex_plugin_util, which changes them. That is no JSON issue.
    l_reason varchar2(4000 char) :=
      'He said "no" and ' || chr(10) || 'wrote a \ path' || chr(9) || 'with tab, '
      || '''single'' and {"json":"inside"}';
  begin
    -- the reason travels through the stored body as a literal
    l_id := register_client_tool(
      'CLIENT_QUOTES'
    , 'return ''' || replace(l_reason, '''', '''''') || ''';'
    );
    l_result := exec_client('CLIENT_QUOTES');

    -- the parse fails when the text is not valid JSON
    ut.expect(json_object_t.parse(l_result).get_string('status')).to_equal('rejected');
    ut.expect(json_object_t.parse(l_result).get_string('reason')).to_equal(l_reason);

    -- a carriage return and a control character keep the result valid JSON. The
    -- text can come back changed (see above), so only the parse is the check.
    l_id := register_client_tool(
      'CLIENT_CTRL'
    , 'return ''ctrl ' || chr(13) || chr(1) || ' end'';'
    );
    l_result := exec_client('CLIENT_CTRL');
    ut.expect(json_object_t.parse(l_result).get_string('status'), 'control characters').to_equal('rejected');
    ut.expect(json_object_t.parse(l_result).get_string('reason'), 'control characters').to_be_like('ctrl%end');
  end test_client_reason_is_valid_json;

  procedure test_client_validator_binds_once as
    l_id     uc_ai_tools.id%type;
    l_result clob;
  begin
    -- one reference of :ARGUMENTS. A second bind name in the wrapper (a colon in
    -- its text) would make exec_function_call raise "multiple bind variables".
    l_id     := register_client_tool(
      'CLIENT_BIND'
    , q'[return 'got ' || json_value(:ARGUMENTS, '$.page');]'
    );
    l_result := exec_client('CLIENT_BIND', '{"page":"ORDERS"}');
    ut.expect(json_value(l_result, '$.status')).to_equal('rejected');
    ut.expect(json_value(l_result, '$.reason'), 'the validator read the bound arguments')
      .to_equal('got ORDERS');

    -- the run context is bound with the arguments (the validator may read it)
    l_id     := register_client_tool(
      'CLIENT_BIND_CTX'
    , q'[return 'ctx ' || json_value(:ARGUMENTS, '$._ctx.tenant');]'
    );
    l_result := exec_client('CLIENT_BIND_CTX');
    ut.expect(json_value(l_result, '$.reason'), 'run context visible to the validator')
      .to_equal('ctx RUNCTX_SECRET');

    -- a second reference is still refused by the existing rule
    l_id     := register_client_tool(
      'CLIENT_BIND_TWICE'
    , q'[return json_value(:ARGUMENTS, '$.a') || json_value(:ARGUMENTS, '$.b');]'
    );
    l_result := exec_client('CLIENT_BIND_TWICE');
    ut.expect(json_value(l_result, '$.status'), 'two references').to_equal('rejected');
  end test_client_validator_binds_once;

  procedure test_client_validator_error_does_not_raise as
    l_id uc_ai_tools.id%type;

    procedure expect_generic_rejection(p_suffix in varchar2) is
      l_result clob;
    begin
      l_result := exec_client(p_suffix);
      ut.expect(json_value(l_result, '$.status'), p_suffix || ' status').to_equal('rejected');
      ut.expect(json_value(l_result, '$.reason'), p_suffix || ' reason').to_be_not_null();
      ut.expect(instr(l_result, 'SECRET_TABLE'), p_suffix || ' no error text').to_equal(0);
      ut.expect(instr(l_result, 'ORA-'), p_suffix || ' no ORA').to_equal(0);
      ut.expect(instr(l_result, 'PLS-'), p_suffix || ' no PLS').to_equal(0);
    exception
      when others then -- @dblinter ignore(G-5040): a raise is the failure under test
        ut.fail(p_suffix || ' raised ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
    end expect_generic_rejection;
  begin
    -- compile error of the body
    l_id := register_client_tool('CLIENT_COMPILE', 'retrun SECRET_TABLE;');
    expect_generic_rejection('CLIENT_COMPILE');

    -- runtime error
    l_id := register_client_tool(
      'CLIENT_RAISE'
    , q'[raise_application_error(-20001, 'SECRET_TABLE exploded'); return null;]'
    );
    expect_generic_rejection('CLIENT_RAISE');

    -- a runtime error from SQL
    l_id := register_client_tool(
      'CLIENT_SQL'
    , q'[declare l_x number; begin select 1 into l_x from SECRET_TABLE; return null; end;]'
    );
    expect_generic_rejection('CLIENT_SQL');

    -- a body that does not return
    l_id := register_client_tool('CLIENT_NO_RETURN', 'null;');
    expect_generic_rejection('CLIENT_NO_RETURN');

    -- the tool code is unknown: the same error as for every tool
    begin
      if exec_client('CLIENT_NOT_REGISTERED') is not null then
        ut.fail('An unknown tool has no result');
      end if;
    exception
      when others then -- @dblinter ignore(G-5040): the test asserts on the error code of the expected error
        ut.expect(sqlcode, 'unknown tool').to_equal(uc_ai_error.c_err_tool_not_found);
    end;
  end test_client_validator_error_does_not_raise;

  procedure test_merge_keeps_execution_target as
    l_id uc_ai_tools.id%type;

    procedure merge_it(p_suffix in varchar2, p_target in varchar2, p_access in varchar2 default null) is
      l_new uc_ai_tools.id%type;
    begin
      l_new := uc_ai_tools_api.merge_tool_from_schema(
        p_tool_code        => gc_test_prefix || p_suffix
      , p_description      => 'Merged again'
      , p_function_call    => 'return null;'
      , p_json_schema      => json_object_t.parse(gc_empty_schema)
      , p_created_by       => gc_test_user
      , p_code_mode_access => p_access
      , p_execution_target => p_target
      );
    end merge_it;
  begin
    l_id := register_client_tool('CLIENT_KEEP');
    ut.expect(target_and_access('CLIENT_KEEP'), 'created').to_equal('client/direct');

    merge_it('CLIENT_KEEP', null);
    ut.expect(target_and_access('CLIENT_KEEP'), 'merge without a target').to_equal('client/direct');

    merge_it('CLIENT_KEEP', null, 'both');
    ut.expect(target_and_access('CLIENT_KEEP'), 'merge without a target, access both').to_equal('client/direct');

    -- an explicit 'server' is allowed; the access keeps its stored value
    merge_it('CLIENT_KEEP', 'server');
    ut.expect(target_and_access('CLIENT_KEEP'), 'explicit server').to_equal('server/direct');

    merge_it('CLIENT_KEEP', null);
    ut.expect(target_and_access('CLIENT_KEEP'), 'merge after the change').to_equal('server/direct');

    -- and back: a server tool becomes a client tool only when the value is passed
    merge_it('CLIENT_KEEP', 'client');
    ut.expect(target_and_access('CLIENT_KEEP'), 'explicit client').to_equal('client/direct');

    -- a server tool stays a server tool, with its access
    l_id := register_gated_tool('SERVER_KEEP', p_access => 'both');
    ut.expect(target_and_access('SERVER_KEEP'), 'server tool created').to_equal('server/both');
    merge_it('SERVER_KEEP', null);
    ut.expect(target_and_access('SERVER_KEEP'), 'server tool, merge without a target').to_equal('server/both');

    -- a server tool with access both becomes a client tool: both turns to direct
    merge_it('SERVER_KEEP', 'client');
    ut.expect(target_and_access('SERVER_KEEP'), 'server both to client').to_equal('client/direct');
  end test_merge_keeps_execution_target;

  procedure test_server_tool_unaffected as
    l_id       uc_ai_tools.id%type;
    l_direct   varchar2(4000 char);
    l_catalog  clob;
    l_result   clob;
    l_settings uc_ai_settings.t_settings := gate_settings;
  begin
    l_id := register_gated_tool('SERVER_PLAIN');
    ut.expect(target_and_access('SERVER_PLAIN'), 'defaults').to_equal('server/both');

    -- offered with no chat turn at all, also in code mode
    ut.expect(offered_count, 'offered without a chat turn').to_equal(1);
    tools_in_array(true, l_direct, l_catalog);
    ut.expect(instr(l_direct, gc_test_prefix || 'SERVER_PLAIN'), 'direct').to_be_greater_than(0);
    ut.expect(instr(l_catalog, gc_test_prefix || 'SERVER_PLAIN'), 'catalog').to_be_greater_than(0);

    -- the result is what the body returns, not a queued or rejected result
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_test_prefix || 'SERVER_PLAIN'
    , p_arguments => json_object_t()
    , p_settings  => l_settings
    );
    ut.expect(sys.dbms_lob.substr(l_result, 100, 1)).to_equal('{"ran":"yes"}');
  end test_server_tool_unaffected;

  -- A gate that closes in the middle of a turn must not stop the run: several
  -- providers do not catch the error of a tool call. The call is a call for a tool
  -- that was not offered: the validator does not run, and the hook does not fire.
  procedure test_client_gate_closed_mid_turn_unavailable as
    l_id       uc_ai_tools.id%type;
    l_first    number;
    l_second   number;
    l_settings uc_ai_settings.t_settings := gate_settings;
    l_result   clob;
  begin
    -- the validator accepts every call: a "queued" result would show that it ran
    l_id    := register_client_tool('CLIENT_OK');
    l_first := start_chat_turn;
    ut.expect(l_first, 'first turn').to_be_not_null();
    ut.expect(offered_count, 'control: offered in the first turn').to_equal(1);
    ut.expect(call_status('CLIENT_OK', l_settings), 'control: runs').to_equal('queued');

    test_uc_ai_hook_stub.reset;
    uc_ai_agents_api.set_execution_hook('TEST_UC_AI_HOOK_STUB');
    uc_ai_tools_api.before_tool_call(gc_client_ok, l_settings);
    ut.expect(test_uc_ai_hook_stub.g_tool_count, 'control: hook fires while the gate is open').to_equal(1);

    -- the user sends a second message: two processing turns of the session
    insert into uc_ai_chat_messages (session_id, role, content, turn_status, client_tools, created_by)
    values (gc_test_prefix || 'SESSION', 'user', 'second', 'processing', '{"' || gc_client_ok || '":[]}', gc_test_user)
    returning id into l_second;
    ut.expect(l_second).to_be_not_null();
    ut.expect(offered_count, 'two processing turns').to_equal(0);

    -- the call of the model comes anyway: the provider fires the hook, then runs it
    uc_ai_tools_api.before_tool_call(gc_client_ok, l_settings);
    ut.expect(test_uc_ai_hook_stub.g_tool_count, 'no hook for a closed gate').to_equal(1);
    l_result := uc_ai_tools_api.execute_agent_tool(
      p_tool_code => gc_client_ok
    , p_arguments => json_object_t()
    , p_settings  => l_settings
    );
    ut.expect(json_value(l_result, '$.error'), 'error result')
      .to_equal('The tool ' || gc_client_ok || ' is not available anymore. Do not call it again.');
    ut.expect(json_object_t.parse(l_result).get_size, 'only the error').to_equal(1);
    ut.expect(json_value(l_result, '$.status'), 'not queued, the validator did not run').to_be_null();

    -- no processing turn at all
    update uc_ai_chat_messages set turn_status = 'done' where session_id = gc_test_prefix || 'SESSION';
    ut.expect(call_status('CLIENT_OK', l_settings), 'no processing turn').to_equal(gc_unavailable);
    uc_ai_tools_api.before_tool_call(gc_client_ok, l_settings);
    ut.expect(test_uc_ai_hook_stub.g_tool_count, 'no hook without a processing turn').to_equal(1);

    uc_ai_agents_api.set_execution_hook(null);
  exception
    when others then -- @dblinter ignore(G-5040): the hook must be unset when the test fails, then the error goes on
      uc_ai_agents_api.set_execution_hook(null);
      raise;
  end test_client_gate_closed_mid_turn_unavailable;

  -- A closed client gate is one more reason why a tool was not offered. The model
  -- gets the same result for it as for every other reason, so the result does not
  -- tell which gate refused the call.
  procedure test_client_gate_closed_like_other_refusals as
    l_id       uc_ai_tools.id%type;
    l_turn     number;
    l_settings uc_ai_settings.t_settings := gate_settings;
  begin
    l_turn := start_chat_turn(
                p_policy => '{"' || gc_client_ok || '":[],"' || gc_test_prefix || 'CLIENT_INACTIVE":[],'
                            || '"' || gc_test_prefix || 'CLIENT_TAG":[],"' || gc_test_prefix || 'CLIENT_SCHEME":[],'
                            || '"' || gc_test_prefix || 'CLIENT_COND":[]}'
              );
    ut.expect(l_turn).to_be_not_null();

    l_id := register_client_tool('CLIENT_OK');
    ut.expect(call_status('CLIENT_OK', l_settings), 'control: enabled turn').to_equal('queued');

    l_id := register_client_tool('CLIENT_INACTIVE', p_active => 0);
    ut.expect(call_status('CLIENT_INACTIVE', l_settings), 'inactive client tool').to_equal(gc_unavailable);

    -- another tag than the run offers
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code        => gc_test_prefix || 'CLIENT_TAG'
    , p_description      => 'Client tool test'
    , p_function_call    => 'return null;'
    , p_json_schema      => json_object_t.parse(gc_empty_schema)
    , p_created_by       => gc_test_user
    , p_tags             => apex_t_varchar2('test_gate_other')
    , p_execution_target => 'client'
    );
    ut.expect(call_status('CLIENT_TAG', l_settings), 'client tool of another tag').to_equal(gc_unavailable);

    -- the turn enables the tool, the scheme or the condition of the row refuses it
    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code            => gc_test_prefix || 'CLIENT_SCHEME'
    , p_description          => 'Client tool test'
    , p_function_call        => 'return null;'
    , p_json_schema          => json_object_t.parse(gc_empty_schema)
    , p_authorization_schema => 'SOME_SCHEME'
    , p_created_by           => gc_test_user
    , p_tags                 => apex_t_varchar2(gc_gate_tag)
    , p_execution_target     => 'client'
    );
    ut.expect(call_status('CLIENT_SCHEME', l_settings), 'client tool with a denying scheme').to_equal(gc_unavailable);

    l_id := uc_ai_tools_api.merge_tool_from_schema(
      p_tool_code        => gc_test_prefix || 'CLIENT_COND'
    , p_description      => 'Client tool test'
    , p_function_call    => 'return null;'
    , p_json_schema      => json_object_t.parse(gc_empty_schema)
    , p_server_condition => 'return false;'
    , p_created_by       => gc_test_user
    , p_tags             => apex_t_varchar2(gc_gate_tag)
    , p_execution_target => 'client'
    );
    ut.expect(call_status('CLIENT_COND', l_settings), 'client tool with a false condition').to_equal(gc_unavailable);

    -- unknown tool, and a server tool that is not offered
    ut.expect(call_status('NO_SUCH_TOOL', l_settings), 'unknown tool').to_equal(gc_unavailable);
    l_id := register_gated_tool('SERVER_COND', p_condition => 'return false;');
    ut.expect(call_status('SERVER_COND', l_settings), 'server tool with a false condition').to_equal(gc_unavailable);
    l_id := register_gated_tool('SERVER_INACTIVE', p_active => 0);
    ut.expect(call_status('SERVER_INACTIVE', l_settings), 'inactive server tool').to_equal(gc_unavailable);

    -- the same result when the turn does not enable the tools either
    update uc_ai_chat_messages set turn_status = 'done' where id = l_turn;
    ut.expect(call_status('CLIENT_OK', l_settings), 'control: gate closed').to_equal(gc_unavailable);
    ut.expect(call_status('CLIENT_INACTIVE', l_settings), 'inactive, gate closed').to_equal(gc_unavailable);
    ut.expect(call_status('CLIENT_TAG', l_settings), 'other tag, gate closed').to_equal(gc_unavailable);
    ut.expect(call_status('CLIENT_SCHEME', l_settings), 'scheme, gate closed').to_equal(gc_unavailable);
    ut.expect(call_status('CLIENT_COND', l_settings), 'condition, gate closed').to_equal(gc_unavailable);
    ut.expect(call_status('NO_SUCH_TOOL', l_settings), 'unknown tool, gate closed').to_equal(gc_unavailable);

    -- tools are switched off for the run
    l_settings.enable_tools := false;
    ut.expect(call_status('CLIENT_OK', l_settings), 'tools off, gate closed').to_equal(gc_unavailable);
  end test_client_gate_closed_like_other_refusals;

  procedure test_client_validator_failures_do_not_leak as
    l_id uc_ai_tools.id%type;
  begin
    l_id := register_client_tool('CLIENT_FAIL', q'[raise_application_error(-20001, 'boom'); return null;]');
    l_id := register_client_tool('CLIENT_FAIL_COMPILE', 'retrun nothing;');
    l_id := register_client_tool('CLIENT_FINE');

    <<fail_loop>>
    for i in 1 .. gc_failure_rounds loop
      -- the call never raises (ORA-01000 would be an error inside the validator
      -- run and shows as a rejected result, so the call after the loop is the check)
      if json_value(exec_client('CLIENT_FAIL'), '$.status') <> 'rejected'
         or json_value(exec_client('CLIENT_FAIL_COMPILE'), '$.status') <> 'rejected'
      then
        ut.fail('Failing validator no. ' || i || ' was not rejected');
        exit fail_loop;
      end if;
    end loop fail_loop;

    ut.expect(json_value(exec_client('CLIENT_FINE'), '$.status'), 'a good call after the failures').to_equal('queued');
  end test_client_validator_failures_do_not_leak;

  procedure test_client_target_and_access_values_strict as

    function try_create(p_suffix in varchar2, p_target in varchar2, p_access in varchar2) return pls_integer is
      l_new uc_ai_tools.id%type;
    begin
      l_new := uc_ai_tools_api.create_tool_from_schema(
        p_tool_code        => gc_test_prefix || p_suffix
      , p_description      => 'Client tool test'
      , p_function_call    => 'return null;'
      , p_json_schema      => json_object_t.parse(gc_empty_schema)
      , p_created_by       => gc_test_user
      , p_code_mode_access => p_access
      , p_execution_target => p_target
      );
      return 0;
    exception
      when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
        return sqlcode;
    end try_create;

    function try_merge(p_suffix in varchar2, p_target in varchar2, p_access in varchar2) return pls_integer is
      l_new uc_ai_tools.id%type;
    begin
      l_new := uc_ai_tools_api.merge_tool_from_schema(
        p_tool_code        => gc_test_prefix || p_suffix
      , p_description      => 'Client tool test'
      , p_function_call    => 'return null;'
      , p_json_schema      => json_object_t.parse(gc_empty_schema)
      , p_created_by       => gc_test_user
      , p_code_mode_access => p_access
      , p_execution_target => p_target
      );
      return 0;
    exception
      when others then -- @dblinter ignore(G-5040): the sqlcode is the result of this helper
        return sqlcode;
    end try_merge;
  begin
    -- a target that is longer than the column is a clear error, not ORA-06502
    ut.expect(try_create('CLIENT_LONG1', 'client_side', null), 'create client_side')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_merge('CLIENT_LONG2', 'client_side', null), 'merge client_side')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_create('CLIENT_LONG3', rpad('x', 300, 'x'), null), 'create very long target')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_create('CLIENT_UPPER', 'CLIENT', null), 'create CLIENT')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_merge('CLIENT_UPPER2', 'CLIENT', null), 'merge CLIENT')
      .to_equal(uc_ai_error.c_err_invalid_config);

    -- for a client tool the access is exactly null, 'both' or 'direct'
    ut.expect(try_create('CLIENT_ACC1', 'client', 'CODE'), 'create access CODE')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_create('CLIENT_ACC2', 'client', 'bogus'), 'create access bogus')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_merge('CLIENT_ACC3', 'client', 'DIRECT'), 'merge access DIRECT')
      .to_equal(uc_ai_error.c_err_invalid_config);
    ut.expect(try_merge('CLIENT_ACC4', 'client', 'bogus'), 'merge access bogus')
      .to_equal(uc_ai_error.c_err_invalid_config);

    ut.expect(try_create('CLIENT_ACC5', 'client', 'direct'), 'create access direct').to_equal(0);
    ut.expect(try_merge('CLIENT_ACC6', 'client', null), 'merge access null').to_equal(0);
    ut.expect(target_and_access('CLIENT_ACC5'), 'direct stays').to_equal('client/direct');

    -- nothing of the refused calls was stored
    ut.expect(target_and_access('CLIENT_LONG1'), 'no row 1').to_be_null();
    ut.expect(target_and_access('CLIENT_LONG2'), 'no row 2').to_be_null();
    ut.expect(target_and_access('CLIENT_UPPER'), 'no row 3').to_be_null();
    ut.expect(target_and_access('CLIENT_ACC1'), 'no row 4').to_be_null();
    ut.expect(target_and_access('CLIENT_ACC3'), 'no row 5').to_be_null();
  end test_client_target_and_access_values_strict;

  procedure test_client_reason_is_truncated as
    l_id     uc_ai_tools.id%type;
    l_result clob;
    l_reason varchar2(32767 char);
  begin
    l_id     := register_client_tool('CLIENT_LONGREASON', q'[return rpad('é"', 5000, 'ab"');]');
    l_result := exec_client('CLIENT_LONGREASON');

    ut.expect(json_object_t.parse(l_result).get_string('status')).to_equal('rejected');
    l_reason := json_object_t.parse(l_result).get_string('reason');
    ut.expect(length(l_reason), 'cut at 4000 characters').to_equal(4000);
    ut.expect(substr(l_reason, 1, 4), 'the start is kept').to_equal('é"ab');
  end test_client_reason_is_truncated;

  -- The chat job runs in a technical APEX session, so production reaches the tool
  -- through apex_plugin_util.get_plsql_func_result_clob and not through DBMS_SQL
  -- (every other test here has no APEX session). The test creates a session like the
  -- agent runs do and ends it again. It is skipped when no application exists or
  -- another session is already active (that one is not ours to end).
  procedure test_client_tool_in_apex_session as
    l_id       uc_ai_tools.id%type;
    l_created  boolean := false;
    l_result   clob;
    l_queued   varchar2(100 char);
    l_rejected varchar2(4000 char);
    l_failed   varchar2(100 char);
    l_reason   varchar2(4000 char);
    l_in_apex  boolean := false;

  begin
    if apex_application.g_instance is not null then
      ut.expect(true, 'skipped: an APEX session is already active').to_be_true();
      return;
    end if;

    begin
      uc_ai_agent_exec_api.create_apex_session_if_needed;
      l_created := apex_application.g_instance is not null;
    exception
      when others then -- @dblinter ignore(G-5040): no application or no rights: the test is skipped, not failed
        l_created := false;
    end;
    if not l_created then
      ut.expect(true, 'skipped: no APEX session could be created').to_be_true();
      return;
    end if;

    begin
      -- create_session may have committed: the rows are deleted at the end of the
      -- test (and by cleanup_test_data)
      l_id := register_client_tool('CLIENT_APEX_OK', 'return null;');
      l_id := register_client_tool('CLIENT_APEX_NO', q'[return 'got ' || json_value(:ARGUMENTS, '$.page') || ' "q"' || chr(10) || 'x';]');
      l_id := register_client_tool('CLIENT_APEX_ERR', q'[raise_application_error(-20001, 'SECRET_TABLE exploded'); return null;]');
      l_id := register_client_tool('CLIENT_APEX_COMPILE', 'retrun SECRET_TABLE;');

      l_in_apex := apex_application.g_instance is not null;
      l_result := exec_client('CLIENT_APEX_OK', '{"page":"ORDERS"}');
      l_queued := json_value(l_result, '$.status');
      l_result := exec_client('CLIENT_APEX_NO', '{"page":"ORDERS"}');
      l_rejected := json_value(l_result, '$.status');
      l_reason   := json_value(l_result, '$.reason');
      l_result := exec_client('CLIENT_APEX_ERR');
      l_failed := json_value(l_result, '$.status') || case when instr(l_result, 'SECRET_TABLE') > 0 then ' leak' end;
      l_result := exec_client('CLIENT_APEX_COMPILE');
      l_failed := l_failed || '/' || json_value(l_result, '$.status') || case when instr(l_result, 'SECRET_TABLE') > 0 then ' leak' end;
    exception
      when others then -- @dblinter ignore(G-5040): the session is ended first, then the error is reported
        l_failed := 'raised ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace;
    end;

    delete from uc_ai_tools where code like gc_test_prefix || 'CLIENT_APEX%';
    begin
      apex_session.delete_session;
    exception
      when others then -- @dblinter ignore(G-5040): a session that cannot be ended must not hide the test result
        sys.dbms_output.put_line('test_client_tool_in_apex_session: the APEX session could not be deleted: ' || sqlerrm || ' ' || sys.dbms_utility.format_error_backtrace);
    end;

    ut.expect(l_in_apex, 'the calls ran in an APEX session').to_be_true();
    ut.expect(l_queued, 'queued in an APEX session').to_equal('queued');
    ut.expect(l_rejected, 'rejected in an APEX session').to_equal('rejected');
    ut.expect(l_reason, 'the single bind reaches the validator').to_equal('got ORDERS "q"' || chr(10) || 'x');
    ut.expect(l_failed, 'failing validators are rejected, without error text').to_equal('rejected/rejected');
  end test_client_tool_in_apex_session;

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

  -- ==========================================================================
  -- Arrays of objects
  -- ==========================================================================

  function register_rows_tool(
    p_suffix in varchar2,
    p_schema in varchar2 default gc_rows_schema
  ) return uc_ai_tools.id%type
  as
  begin
    return uc_ai_tools_api.create_tool_from_schema(
      p_tool_code     => gc_test_prefix || p_suffix
    , p_description   => 'Array of objects test tool'
    , p_function_call => 'return ''ok'';'
    , p_json_schema   => json_object_t.parse(p_schema)
    , p_created_by    => gc_test_user
    , p_tags          => apex_t_varchar2(gc_gate_tag)
    );
  end register_rows_tool;

  procedure test_array_of_objects_child_params as
    l_tool_id  uc_ai_tools.id%type;
    l_rows_id  uc_ai_tool_parameters.id%type;
    l_type     uc_ai_tool_parameters.data_type%type;
    l_is_array uc_ai_tool_parameters.is_array%type;
    l_required uc_ai_tool_parameters.required%type;
    l_min      uc_ai_tool_parameters.array_min_items%type;
    l_max      uc_ai_tool_parameters.array_max_items%type;
    l_children varchar2(4000 char);
  begin
    l_tool_id := register_rows_tool('ROWS');

    select p.id, p.data_type, p.is_array, p.required, p.array_min_items, p.array_max_items
      into l_rows_id, l_type, l_is_array, l_required, l_min, l_max
      from uc_ai_tool_parameters p
     where p.tool_id = l_tool_id
       and p.parent_param_id is null;

    ut.expect(l_type, 'data type of the array').to_equal('object');
    ut.expect(l_is_array, 'is_array').to_equal(1);
    ut.expect(l_required, 'required').to_equal(1);
    ut.expect(l_min, 'minItems').to_equal(1);
    ut.expect(l_max, 'maxItems').to_equal(5);

    select listagg(p.name || ':' || p.data_type || ':' || p.required, ',') within group (order by p.name)
      into l_children
      from uc_ai_tool_parameters p
     where p.parent_param_id = l_rows_id;
    ut.expect(l_children, 'the fields of the items schema').to_equal('name:string:1,qty:integer:0');
  end test_array_of_objects_child_params;

  procedure test_array_of_objects_tool_schema as
    l_tool_id uc_ai_tools.id%type;
    l_tools   json_array_t;
    l_schema  json_object_t;
    l_rows    json_object_t;
    l_items   json_object_t;
  begin
    l_tool_id := register_rows_tool('ROWS');

    -- Anthropic reads input_schema, the others parameters: check both keys
    <<provider_loop>>
    for rec in (
      select column_value as provider
        from table(sys.odcivarchar2list(uc_ai.c_provider_openai, uc_ai.c_provider_anthropic, uc_ai.c_provider_google))
    ) loop
      l_tools := uc_ai_tools_api.get_tools_array(
        p_provider     => rec.provider
      , p_tool_tags    => apex_t_varchar2(gc_gate_tag)
      , p_enable_tools => true
      );
      ut.expect(l_tools.get_size, rec.provider || ': one tool').to_equal(1);

      l_schema := treat(l_tools.get(0) as json_object_t);
      l_schema := case rec.provider
                    when uc_ai.c_provider_openai    then l_schema.get_object('function').get_object('parameters')
                    when uc_ai.c_provider_anthropic then l_schema.get_object('input_schema')
                    -- google: the functionDeclarations wrapper is added by the provider package
                    else l_schema.get_object('parameters')
                  end;

      l_rows := l_schema.get_object('properties').get_object('rows');
      ut.expect(l_rows.get_string('type'), rec.provider || ': rows is an array').to_equal('array');
      ut.expect(l_rows.get_number('minItems'), rec.provider || ': minItems').to_equal(1);
      ut.expect(l_rows.get_number('maxItems'), rec.provider || ': maxItems').to_equal(5);
      l_items := l_rows.get_object('items');
      ut.expect(l_items.get_string('type'), rec.provider || ': items are objects').to_equal('object');
      ut.expect(l_items.get_object('properties').get_object('name').get_string('type'), rec.provider || ': name')
        .to_equal('string');
      ut.expect(l_items.get_object('properties').get_object('qty').get_string('type'), rec.provider || ': qty')
        .to_equal('integer');
      ut.expect(l_items.get_object('properties').get_object('qty').get_number('minimum'), rec.provider || ': qty minimum')
        .to_equal(1);
      ut.expect(l_items.get_array('required').to_string, rec.provider || ': required of the items')
        .to_equal('["name"]');
      ut.expect(l_schema.get_array('required').to_string, rec.provider || ': rows is required')
        .to_equal('["rows"]');
    end loop provider_loop;
  end test_array_of_objects_tool_schema;

  procedure test_object_param_name_ignores_array as
    l_tool_id uc_ai_tools.id%type;
  begin
    l_tool_id := register_rows_tool('ROWS');
    ut.expect(uc_ai_tools_api.get_tools_object_param_name(gc_test_prefix || 'ROWS'), 'sole array of objects')
      .to_be_null();

    -- control: a sole object parameter is the wrapper
    l_tool_id := register_rows_tool(
      'WRAPPER'
    , '{"type":"object","properties":{"config":{"type":"object","description":"Config",'
      || '"properties":{"color":{"type":"string","description":"Color"}}}},"required":["config"]}'
    );
    ut.expect(uc_ai_tools_api.get_tools_object_param_name(gc_test_prefix || 'WRAPPER'), 'sole object')
      .to_equal('config');
  end test_object_param_name_ignores_array;

end test_uc_ai_tools_api;
/
