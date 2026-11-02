create or replace package test_uc_ai_tool_approval as
  -- @dblinter ignore(g-5010): allow logger in test packages

  --%suite(Tool Approval Tests)
  --%suitepath(uc_ai.agents)
  --%rollback(manual)

  -- ==========================================================================
  -- Tool approval: the acting user and the approver of a run.
  --
  -- Every agent here is a PL/SQL-only workflow, so the suite runs without a
  -- model call. A workflow step calls probe, which copies the execution context
  -- and the provider settings record the step runs under into a package
  -- variable. The test reads that copy after the run.
  -- ==========================================================================

  --%beforeall
  procedure setup;

  --%afterall
  procedure teardown;

  --%beforeeach
  procedure reset_probe;

  -- Fixture: called from workflow steps. Records what the step can see under
  -- the given label and returns the label.
  function probe(p_label in varchar2) return varchar2;

  --%test(A top-level run without p_acting_user acts as the creator of the run)
  procedure test_acting_user_defaults_to_created_by;

  --%test(A top-level run takes the acting user and the approver from its parameters)
  procedure test_acting_user_from_param;

  --%test(A nested run inherits the acting user, never the approver, and ignores its own parameters)
  procedure test_nested_run_has_no_approver;

  --%test(The settings record carries the execution id, the acting user and the approver)
  procedure test_settings_carry_exec_id_and_approver;

  --%test(A run by agent id passes the acting user and the approver on)
  procedure test_by_id_passes_acting_user;

  --%test(The execution context holds no acting user or approver after a run)
  procedure test_context_cleared_after_run;

end test_uc_ai_tool_approval;
/
