// Builds app/f2641.sql, the APEX export of the E2E app "UC AI Chat E2E".
//
// The shared components and the login page come from app/parts (cut from the
// demo app 264). The pages with the chat regions are defined below, one object
// per page, so a new configuration is a few lines here instead of an edit in a
// generated export. The plug-in itself is not part of this file: install.sh
// imports it from the release export after the app.
//
//   node app/build-app.mjs        (run from e2e/chat-plugin)

import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const part = (name) => readFileSync(join(here, "parts", name), "utf8");

export const APP_ID = 2641;

// ---------------------------------------------------------------------------
// Attribute values used on several pages
// ---------------------------------------------------------------------------

const DEBUG_ALL = [
	"return q'!{",
	'  "show_reasoning": true,',
	'  "show_tools": true,',
	'  "show_metadata": true,',
	'  "show_errors": true,',
	'  "show_debug": true',
	"}!';",
].join("\n");
const DEBUG_OFF = "return '{}';";
const DEBUG_TOOLS = `return '{"show_tools": true, "show_errors": true}';`;
const MAP_QUESTION = '{\n  "question": "#USER_MESSAGE#"\n}';
const ALL_WIDGETS = "stat_card:status:key_value:table:chart";

/** Attributes every chat region gets unless the page overrides them. */
const BASE = {
	agent_code: "E2E_AGENT",
	agent_input_mapping: MAP_QUESTION,
	avatar_icon: "fa-robot",
	display_mode: "region",
	thinking_animation: "dots",
	thinking_detail: "tools",
	welcome_message: "Ask me anything...",
	header_title: "UC AI Chat",
};

function ctxPage(id, alias, drift) {
	const item = `P${id}_RECORD`;
	return {
		id,
		alias,
		title: `Run context, drift ${drift}`,
		items: [
			{ name: item, type: "text", label: "Record", defaultIfNull: "A", submitOnChange: true },
			{ name: `P${id}_SESSION`, type: "hidden" },
		],
		regions: [
			{
				staticId: `chat_ctx_${drift}`,
				attrs: {
					header_title: `Context ${drift}`,
					debug_config: DEBUG_TOOLS,
					session_item: `P${id}_SESSION`,
					agent_run_context: `{"record_id": "&${item}."}`,
					run_context_drift: drift,
				},
			},
		],
	};
}

// ---------------------------------------------------------------------------
// Pages
// ---------------------------------------------------------------------------

const PAGES = [
	{
		id: 1,
		alias: "BASICS",
		title: "Basics",
		items: [{ name: "P1_SESSION", type: "hidden" }],
		regions: [
			{
				staticId: "chat_basic",
				attrs: {
					header_title: "E2E Basics",
					welcome_message: "Hello from the E2E basics page",
					avatar_icon: "fa-flask",
					debug_config: DEBUG_ALL,
					collect_feedback: "Y",
					session_item: "P1_SESSION",
					suggested_prompts: "What is APEX?\nShow me markdown #markdown",
					widgets: ALL_WIDGETS,
					custom_widgets: "e2e_files",
					resource_policy: "same_origin",
					min_height: "520px",
				},
			},
		],
	},
	{
		id: 2,
		alias: "PLAIN",
		title: "Plain",
		regions: [
			{
				staticId: "chat_plain",
				attrs: {
					header_title: "E2E Plain",
					welcome_message: "Plain welcome",
					agent_version: "1",
					debug_config: DEBUG_OFF,
					widgets: "stat_card",
					thinking_animation: "braille",
					thinking_detail: "status",
				},
			},
		],
	},
	{
		id: 3,
		alias: "DIALOG",
		title: "Dialog",
		regions: [
			{
				staticId: "chat_dialog",
				attrs: {
					header_title: "E2E Dialog",
					display_mode: "dialog",
					debug_config: DEBUG_OFF,
				},
			},
		],
	},
	{
		id: 4,
		alias: "RESUME",
		title: "Resume latest",
		regions: [
			{
				staticId: "chat_resume",
				attrs: {
					header_title: "E2E Resume",
					agent_code: "E2E_RESUME_AGENT",
					resume_latest: "Y",
					debug_config: DEBUG_OFF,
				},
			},
		],
	},
	ctxPage(5, "CTX-ERROR", "error"),
	ctxPage(6, "CTX-NEW", "new_session"),
	ctxPage(7, "CTX-IGNORE", "ignore"),
	{
		id: 8,
		alias: "PER-RECORD",
		title: "One chat per record",
		items: [{ name: "P8_RECORD", type: "text", label: "Record", defaultIfNull: "A" }],
		regions: [
			{
				staticId: "chat_record",
				attrs: {
					header_title: "E2E Per record",
					agent_code: "E2E_RECORD_AGENT",
					agent_run_context: '{"record_id": "&P8_RECORD."}',
					resume_latest: "Y",
					debug_config: DEBUG_TOOLS,
				},
			},
		],
	},
	{
		id: 9,
		alias: "MAPPING",
		title: "Input mapping",
		items: [{ name: "P9_COUNTRY", type: "hidden", always: "Atlantis" }],
		regions: [
			{
				staticId: "chat_mapping",
				attrs: {
					header_title: "E2E Mapping",
					agent_code: "E2E_MAP_AGENT",
					agent_input_mapping: [
						"{",
						'  "question": "#USER_MESSAGE#",',
						'  "username": "&APP_USER.",',
						'  "country": "&P9_COUNTRY."',
						"}",
					].join("\n"),
					// :ITEM references are inlined as quoted literals at request time
					session_init_code: "e2e_tools.set_marker(:APP_USER || '/' || :P9_COUNTRY);",
					debug_config: DEBUG_TOOLS,
				},
			},
		],
	},
	{
		id: 10,
		alias: "RESOURCES",
		title: "Resource policies",
		regions: [
			{
				staticId: "res_data",
				attrs: { header_title: "Data only", resource_policy: "data_only", debug_config: DEBUG_OFF },
			},
			{
				staticId: "res_same",
				attrs: { header_title: "Same origin", resource_policy: "same_origin", debug_config: DEBUG_OFF },
			},
			{
				staticId: "res_allow",
				attrs: {
					header_title: "Allow list",
					resource_policy: "allow_list",
					resource_allow_list: "example.com",
					debug_config: DEBUG_OFF,
				},
			},
		],
	},
	{
		id: 13,
		alias: "CLIENT",
		title: "Client tools and approval",
		items: [
			{ name: "P13_TARGET", type: "text", label: "Target" },
			{ name: "P13_SESSION", type: "hidden" },
		],
		regions: [
			{
				staticId: "chat_client",
				attrs: {
					header_title: "E2E Client",
					debug_config: DEBUG_TOOLS,
					session_item: "P13_SESSION",
				},
			},
		],
	},
	{
		id: 12,
		alias: "BAD-CTX",
		title: "Invalid run context template",
		regions: [
			{
				staticId: "chat_bad_ctx",
				attrs: {
					header_title: "E2E Bad context",
					// not valid JSON: the send must be refused, not run unbound
					agent_run_context: '{"record_id": ',
					debug_config: DEBUG_TOOLS,
				},
			},
		],
	},
	{
		id: 11,
		alias: "TWO",
		title: "Two regions",
		items: [
			{ name: "P11_LEFT", type: "hidden" },
			// Deliberately NOT protected, against the documented advice: a test
			// sets another user's conversation id through the URL and checks
			// that render_region still refuses to show it (can_resume).
			{ name: "P11_RIGHT", type: "hidden", unprotected: true },
		],
		regions: [
			{
				staticId: "chat_left",
				attrs: {
					header_title: "Left chat",
					welcome_message: "Left welcome",
					session_item: "P11_LEFT",
					debug_config: DEBUG_OFF,
				},
			},
			{
				staticId: "chat_right",
				attrs: {
					header_title: "Right chat",
					welcome_message: "Right welcome",
					session_item: "P11_RIGHT",
					debug_config: DEBUG_OFF,
				},
			},
		],
	},
];

// ---------------------------------------------------------------------------
// Export writers
// ---------------------------------------------------------------------------

let nextId = 901000000000;
const id = () => nextId++;

/** A SQL literal; multi-line values become wwv_flow_string.join. */
function lit(value) {
	const q = (s) => `'${String(s).replaceAll("'", "''")}'`;
	const lines = String(value).split("\n");
	if (lines.length === 1) return q(value);
	return `wwv_flow_string.join(wwv_flow_t_varchar2(\n${lines.map((l) => `    ${q(l)}`).join(",\n")}))`;
}

function attributes(obj) {
	const keys = Object.keys(obj).sort();
	const pairs = keys.map((k) => `  ${lit(k)}, ${lit(obj[k])}`).join(",\n");
	return `wwv_flow_t_plugin_attributes(wwv_flow_t_varchar2(\n${pairs})).to_clob`;
}

function pageSql(page) {
	const out = [];
	const pad = String(page.id).padStart(5, "0");
	out.push(`prompt --application/pages/page_${pad}`, "begin");
	out.push(`wwv_flow_imp_page.create_page(
 p_id=>${page.id}
,p_name=>${lit(page.title)}
,p_alias=>${lit(page.alias)}
,p_step_title=>${lit(page.title)}
,p_autocomplete_on_off=>'OFF'
,p_page_template_options=>'#DEFAULT#'
,p_protection_level=>'N'
,p_page_component_map=>'13'
);`);

	let controlsId = null;
	if (page.items?.length) {
		controlsId = id();
		out.push(`wwv_flow_imp_page.create_page_plug(
 p_id=>wwv_flow_imp.id(${controlsId})
,p_plug_name=>'Controls'
,p_region_name=>'controls'
,p_region_template_options=>'#DEFAULT#'
,p_plug_template=>4072358936313175081
,p_plug_display_sequence=>5
,p_attributes=>wwv_flow_t_plugin_attributes(wwv_flow_t_varchar2(
  'expand_shortcuts', 'N',
  'output_as', 'HTML',
  'show_line_breaks', 'Y')).to_clob
);`);
	}

	page.regions.forEach((region, i) => {
		const attrs = { ...BASE, ...region.attrs };
		out.push(`wwv_flow_imp_page.create_page_plug(
 p_id=>wwv_flow_imp.id(${id()})
,p_plug_name=>${lit(attrs.header_title)}
,p_region_name=>${lit(region.staticId)}
,p_region_template_options=>'#DEFAULT#:t-Region--noPadding:t-Region--removeHeader js-removeLandmark:t-Region--scrollBody'
,p_plug_template=>4072358936313175081
,p_plug_display_sequence=>${10 + i * 10}
${i > 0 ? "\n,p_plug_new_grid_row=>false" : ""}
,p_plug_source_type=>'PLUGIN_COM.UNITED_CODES.UC_AI_CHAT'
,p_attributes=>${attributes(attrs)}
);`);
	});

	(page.items || []).forEach((item, i) => {
		if (item.type === "hidden") {
			out.push(`wwv_flow_imp_page.create_page_item(
 p_id=>wwv_flow_imp.id(${id()})
,p_name=>${lit(item.name)}
,p_item_sequence=>${10 + i * 10}
,p_item_plug_id=>wwv_flow_imp.id(${controlsId})
,p_display_as=>'NATIVE_HIDDEN'
,p_protection_level=>'${item.unprotected ? "N" : "I"}'
,p_attributes=>wwv_flow_t_plugin_attributes(wwv_flow_t_varchar2(
  'value_protected', '${item.unprotected ? "N" : "Y"}')).to_clob
);`);
		} else {
			out.push(`wwv_flow_imp_page.create_page_item(
 p_id=>wwv_flow_imp.id(${id()})
,p_name=>${lit(item.name)}
,p_item_sequence=>${10 + i * 10}
,p_item_plug_id=>wwv_flow_imp.id(${controlsId})
,p_prompt=>${lit(item.label)}
,p_display_as=>'NATIVE_TEXT_FIELD'
,p_cSize=>30
,p_field_template=>1609121967514267634
,p_item_template_options=>'#DEFAULT#'
,p_attributes=>wwv_flow_t_plugin_attributes(wwv_flow_t_varchar2(
  'disabled', 'N',
  'submit_when_enter_pressed', 'N',
  'subtype', 'TEXT',
  'trim_spaces', 'BOTH')).to_clob
);`);
		}
		if (item.defaultIfNull || item.always) {
			out.push(`wwv_flow_imp_page.create_page_computation(
 p_id=>wwv_flow_imp.id(${id()})
,p_computation_sequence=>${10 + i * 10}
,p_computation_item=>${lit(item.name)}
,p_computation_point=>'BEFORE_HEADER'
,p_computation_type=>'STATIC_ASSIGNMENT'
,p_computation=>${lit(item.defaultIfNull || item.always)}${
				item.defaultIfNull
					? `\n,p_compute_when=>${lit(item.name)}\n,p_compute_when_type=>'ITEM_IS_NULL'`
					: ""
			}
);`);
		}
		if (item.submitOnChange) {
			// Puts a changed value into session state without a page reload,
			// the way an app moves the record under an open chat.
			const eventId = id();
			out.push(`wwv_flow_imp_page.create_page_da_event(
 p_id=>wwv_flow_imp.id(${eventId})
,p_name=>${lit(`${item.name} changed`)}
,p_event_sequence=>${10 + i * 10}
,p_triggering_element_type=>'ITEM'
,p_triggering_element=>${lit(item.name)}
,p_bind_type=>'bind'
,p_execution_type=>'IMMEDIATE'
,p_bind_event_type=>'change'
);
wwv_flow_imp_page.create_page_da_action(
 p_id=>wwv_flow_imp.id(${id()})
,p_event_id=>wwv_flow_imp.id(${eventId})
,p_event_result=>'TRUE'
,p_action_sequence=>10
,p_execute_on_page_init=>'N'
,p_action=>'NATIVE_EXECUTE_PLSQL_CODE'
,p_attribute_01=>'null;'
,p_attribute_02=>${lit(item.name)}
,p_attribute_04=>'N'
,p_attribute_05=>'PLSQL'
,p_wait_for_result=>'Y'
);`);
		}
	});

	out.push("end;", "/");
	return out.join("\n");
}

function header() {
	return `prompt --application/set_environment
set define off verify off feedback off
whenever sqlerror exit sql.sqlcode rollback
--------------------------------------------------------------------------------
--
-- Oracle APEX export file, GENERATED by e2e/chat-plugin/app/build-app.mjs.
-- Edit build-app.mjs or app/parts, not this file.
--
-- NOTE: Calls to apex_application_install override the defaults below.
--
--------------------------------------------------------------------------------
begin
wwv_flow_imp.import_begin (
 p_version_yyyy_mm_dd=>'2024.11.30'
,p_release=>'24.2.22'
,p_default_workspace_id=>18788312388989361
,p_default_application_id=>${APP_ID}
,p_default_id_offset=>0
,p_default_owner=>'UC_AI'
);
end;
/
prompt APPLICATION ${APP_ID} - UC AI Chat E2E
`;
}

const sql = [
	header(),
	part("shared.sql"),
	...PAGES.map(pageSql),
	part("login.sql"),
	part("tail.sql"),
].join("\n");

writeFileSync(join(here, `f${APP_ID}.sql`), sql);
console.log(`wrote app/f${APP_ID}.sql (${PAGES.length} pages)`);
