/**
 * Content and timing of the homepage animation.
 *
 * One refund request travels through an orchestrator and two specialist
 * agents. The orchestrator asks a model what to do, the specialists call the
 * reader's PL/SQL functions, and the functions read the reader's tables.
 *
 * Everything here is data. Every frame of the animation derives from a scene
 * index and the milliseconds elapsed inside that scene, so Previous, Next and
 * Replay can jump anywhere without state carried over from the last scene.
 *
 * Two ideas hold the file together:
 *
 * - A **beat** is one model call. It does not travel; the wire to the model
 *   glows, the model card says what it was given, and when the beat ends the
 *   agent card keeps what the model said. That makes a model call cheap
 *   enough to show all seven of them, which is what a real UC AI run makes.
 * - A **moment** is a scene plus milliseconds into it. Every "from when is
 *   this on screen" question is a moment, so nothing appears before the thing
 *   that causes it.
 *
 * All records and policy text are fictional demo content. Nothing calls a
 * model and nothing issues a refund.
 */

import { boundsOf, type Rect } from "./camera";
import type { Route } from "./geometry";

export type { Rect };

export type NodeKind =
  | "boundary"
  | "user"
  | "orchestrator"
  | "agent"
  | "tool"
  | "table"
  | "model"
  | "summary";

/** Colour role. Carries through an agent, its tools, its chips and its rows. */
export type Tone = "accent" | "billing" | "policy" | "neutral";

export interface StoryNode extends Rect {
  id: string;
  kind: NodeKind;
  title: string;
  subtitle?: string;
  tone: Tone;
  /** For a tool: the agent that owns it. For a table: the tool that reads it. */
  parent?: string;
  /**
   * The agent whose detail this node belongs to. Tools and tables exist only
   * while the camera is on their agent, which is what keeps a frame down to
   * about a dozen things to read.
   */
  detailOf?: string;
  /** Order in the opening reveal. */
  reveal: number;
  /**
   * The body of a tool, shown once the model has chosen it. Two lines of real
   * Oracle SQL with the argument already substituted, so a reader who knows
   * PL/SQL sees a function and not an API call.
   */
  sql?: string[];
  /** Columns of a table node. */
  columns?: string[];
  /**
   * Height of the card as a titled box: what an agent is until the run is
   * about its turn, and what every card falls back to in the far view, where
   * the canvas reads as a block diagram and the bodies are hidden anyway.
   */
  compactH?: number;
  /**
   * For an agent: the top of its compact card. The open card starts at `y`.
   * The two differ for the Policy agent, whose open card rises into the room
   * the Billing agent leaves when it closes. That keeps the open Policy card
   * close enough to the model to frame both at the working zoom.
   */
  compactY?: number;
  /**
   * Height before the node's own content grows it. The conversation reserves
   * room for the answer only in the scene that has one, rather than standing
   * two thirds empty for the other seven.
   */
  collapsedH?: number;
}

/* ---------------------------------------------------------------- timing */

/** How long the camera takes to reach a new shot. Matches `.af-canvas`. */
export const CAMERA_MS = 800;
/**
 * How long the outgoing scene takes to fold its detail away before the camera
 * moves. Nothing changes size while the camera is moving.
 */
export const LEAVE_MS = 400;
/**
 * How long an arriving card takes to open, after the camera has arrived and
 * before anything happens on it. Matches the height transition in the CSS.
 */
export const ARRIVE_MS = 400;
/** Height of a tool row that the model has not opened. */
export const TOOL_ROW_H = 38;
/** How long a chip takes to travel its wire. */
export const TRAVEL_MS = 700;
/** How long a chip rests on its landing point, then how long it fades. */
export const LINGER_MS = 500;
export const FADE_MS = 300;
/** Total life of a chip, from leaving to gone. */
export const CHIP_LIFE_MS = TRAVEL_MS + LINGER_MS + FADE_MS;
/** How long one model call takes. */
export const BEAT_MS = 1100;
/** A breath between two events in the same scene. */
export const GAP_MS = 200;
/** Milliseconds between node reveals in the opening scene. */
export const REVEAL_STAGGER_MS = 160;
/** Milliseconds between two rows landing in a table. */
export const ROW_STAGGER_MS = 160;
/** How long the session strip's counters take to run up. */
export const COUNT_MS = 600;

/**
 * Spacing between two chips on the same wire, wider than a chip's whole life
 * so that only one is ever moving.
 */
const CHIP_STEP_MS = CHIP_LIFE_MS + 100;

/*
 * The timeline of each scene that has more than one event, named so that a
 * moment further down can point at the same number the scene uses. Every
 * value is milliseconds after the camera arrives.
 */
const ORCH1 = { beat: 0, hand: BEAT_MS + GAP_MS };

const RUN = {
  query: 0,
  back: CHIP_STEP_MS,
  beat: CHIP_STEP_MS + CHIP_LIFE_MS + GAP_MS,
  report: CHIP_STEP_MS + CHIP_LIFE_MS + GAP_MS + BEAT_MS + GAP_MS,
};

const ORCH2 = { beat: 0, hand: BEAT_MS + GAP_MS };

const POLICY = {
  beat1: 0,
  query: BEAT_MS + GAP_MS,
  back: BEAT_MS + GAP_MS + CHIP_STEP_MS,
  beat2: BEAT_MS + GAP_MS + CHIP_STEP_MS + CHIP_LIFE_MS + GAP_MS,
  report:
    BEAT_MS + GAP_MS + CHIP_STEP_MS + CHIP_LIFE_MS + GAP_MS + BEAT_MS + GAP_MS,
};

const ANSWER = {
  beat: 0,
  hand: BEAT_MS + GAP_MS,
  /** Long enough to read the answer before the camera pulls back out. */
  pullOut: BEAT_MS + GAP_MS + TRAVEL_MS + 3000,
};

/* ----------------------------------------------------------------- canvas */

/*
 * Canvas units, 1660 x 800. Only the model sits outside the database
 * boundary: requests go out to it and decisions come back.
 *
 * The model is a wide bar along the top, so each agent's wire to it is a
 * short vertical line that crosses no other card. The Policy agent sits below
 * the Billing agent, so its wire climbs the gap between the agents and the
 * tables instead of running behind the Billing card.
 *
 * Every scene fits one camera width (see `workWidth` in camera.ts), so the
 * camera pans between three positions and never zooms while the story runs.
 *
 * An agent card carries `compactH`. Its full `h` is the open card, tall enough
 * for its tool rows, the tool the model opens, and the line the model leaves
 * behind. Until the model opens the tool, the card is shorter by the SQL, so
 * it never stands half empty. The chosen tool is placed last, so opening it
 * grows the card downward without moving the other rows.
 */
export const NODES: StoryNode[] = [
  {
    id: "db",
    kind: "boundary",
    x: 30,
    y: 138,
    w: 1610,
    h: 640,
    title: "Your Oracle Database",
    subtitle: "UC AI",
    tone: "neutral",
    reveal: 0,
  },
  {
    id: "you",
    kind: "user",
    x: 60,
    y: 200,
    w: 250,
    h: 450,
    collapsedH: 240,
    compactH: 110,
    title: "You",
    tone: "accent",
    reveal: 1,
  },
  {
    id: "orch",
    kind: "orchestrator",
    x: 350,
    y: 200,
    w: 300,
    h: 220,
    compactH: 110,
    title: "Orchestrator",
    tone: "accent",
    reveal: 2,
  },
  {
    id: "billing",
    kind: "agent",
    x: 760,
    y: 170,
    w: 470,
    h: 336,
    compactY: 170,
    compactH: 110,
    title: "Billing agent",
    tone: "billing",
    reveal: 3,
  },
  {
    id: "get_invoice",
    kind: "tool",
    x: 782,
    y: 266,
    w: 426,
    h: 38,
    title: "get_invoice",
    tone: "billing",
    parent: "billing",
    detailOf: "billing",
    reveal: 3,
  },
  {
    id: "issue_refund",
    kind: "tool",
    x: 782,
    y: 310,
    w: 426,
    h: 38,
    title: "issue_refund",
    tone: "billing",
    parent: "billing",
    detailOf: "billing",
    reveal: 3,
  },
  {
    id: "get_payments",
    kind: "tool",
    x: 782,
    y: 354,
    w: 426,
    h: 104,
    title: "get_payments",
    tone: "billing",
    parent: "billing",
    detailOf: "billing",
    reveal: 3,
    sql: [
      "select amount from payments",
      "where  invoice_id = 'INV-1003'",
    ],
  },
  {
    id: "payments",
    kind: "table",
    x: 1265,
    y: 170,
    w: 360,
    h: 268,
    title: "PAYMENTS",
    tone: "billing",
    parent: "get_payments",
    detailOf: "billing",
    reveal: 3,
    columns: ["INVOICE_ID", "AMOUNT"],
  },
  {
    id: "policy",
    kind: "agent",
    x: 760,
    y: 338,
    w: 470,
    h: 292,
    compactY: 520,
    compactH: 110,
    title: "Policy agent",
    tone: "policy",
    reveal: 4,
  },
  {
    id: "get_customer_tier",
    kind: "tool",
    x: 782,
    y: 434,
    w: 426,
    h: 38,
    title: "get_customer_tier",
    tone: "policy",
    parent: "policy",
    detailOf: "policy",
    reveal: 4,
  },
  {
    id: "find_policy",
    kind: "tool",
    x: 782,
    y: 478,
    w: 426,
    h: 104,
    title: "find_policy",
    tone: "policy",
    parent: "policy",
    detailOf: "policy",
    reveal: 4,
    sql: [
      "select rule_text from refund_policies",
      "where  reason_code = 'duplicate_payment'",
    ],
  },
  {
    id: "policies",
    kind: "table",
    x: 1265,
    y: 364,
    w: 360,
    h: 240,
    title: "REFUND_POLICIES",
    tone: "policy",
    parent: "find_policy",
    detailOf: "policy",
    reveal: 4,
    columns: ["REASON_CODE", "RULE_TEXT"],
  },
  {
    id: "model",
    kind: "model",
    x: 520,
    y: 16,
    w: 740,
    h: 110,
    title: "AI model",
    tone: "accent",
    reveal: 5,
  },
  {
    id: "summary",
    kind: "summary",
    x: 60,
    y: 694,
    w: 1550,
    h: 64,
    title: "Session",
    tone: "neutral",
    reveal: 6,
  },
];

export const NODE_BY_ID: Record<string, StoryNode> = Object.fromEntries(
  NODES.map((node) => [node.id, node]),
);

/** Nodes that exist at level 0, which is what the opening reveal counts. */
export const LEVEL0_COUNT = NODES.filter((node) => !node.detailOf).length;

/** The boundary is structure, not a story beat, so it is never dimmed. */
export const ALWAYS_LIT = new Set(["db"]);

export interface Wire {
  from: string;
  to: string;
  /** How the wire runs, when the default curve between facing edges is wrong. */
  route?: Route;
}

/*
 * A wire exists where work actually flows in this run. Every agent has a wire
 * to the model, because every agent is its own model loop. The three tools the
 * model does not choose have no wire, which is the point: they are available,
 * and this request did not need them.
 */
export const WIRES: Wire[] = [
  { from: "you", to: "orch" },
  /*
   * Right of the boundary label even in the far view, where the label is
   * larger and would otherwise cover the wire where it leaves the database.
   */
  { from: "orch", to: "model", route: { x: 625 } },
  { from: "orch", to: "billing" },
  { from: "orch", to: "policy" },
  { from: "billing", to: "model", route: { x: 995 } },
  /* Up the gap between the agents and the tables, past the Billing card. */
  { from: "policy", to: "model", route: { x: 1248, climb: true } },
  { from: "get_payments", to: "payments" },
  { from: "find_policy", to: "policies" },
];

export const wireKey = (from: string, to: string) => `${from}-${to}`;

/* ------------------------------------------------------------------ story */

export const PROMPT =
  "I was charged twice for invoice INV-1003. Can I get a refund?";

export const FINAL_ANSWER =
  "You paid €49 twice for INV-1003. The extra €49 qualifies for a refund.";

export const ANSWER_SOURCES = ["PAYMENTS", "REFUND_POLICIES"];

export const CLOSING =
  "Your agents work together. UC AI connects them to your PL/SQL tools and business data.";

/** A row of demo data. `cells` lines up with the table node's `columns`. */
export interface DataRow {
  cells: string[];
  /** Rows the where clause selects get the tone background. */
  match?: boolean;
}

export const PAYMENT_ROWS: DataRow[] = [
  { cells: ["INV-0977", "€120"] },
  { cells: ["INV-1003", "€49"], match: true },
  { cells: ["INV-1003", "€49"], match: true },
];

export const POLICY_ROWS: DataRow[] = [
  { cells: ["duplicate_payment", "Refund extra"], match: true },
  { cells: ["service_downgrade", "Pro-rate"] },
];

export const ROWS_BY_TABLE: Record<string, DataRow[]> = {
  payments: PAYMENT_ROWS,
  policies: POLICY_ROWS,
};

export const POLICY_RULE =
  "Duplicate payment: refund the extra payment to the original payment method.";

/* ---------------------------------------------------------- the provider */

export interface Provider {
  /** How the provider is named in prose. */
  name: string;
  /** A model id UC AI accepts for that provider, verbatim. */
  model: string;
}

/*
 * The model card names one real provider and one real model of that provider,
 * and shows a different pair on every visit and every replay. The point the
 * picture has to make is that the box outside the database is interchangeable,
 * and a concrete name makes that better than the word "any" does.
 *
 * Every model id here is a constant from the matching provider package.
 */
export const PROVIDERS: Provider[] = [
  { name: "Anthropic", model: "claude-opus-5" },
  { name: "OpenAI", model: "gpt-6-astra" },
  { name: "Google", model: "gemini-3.8-flash" },
  { name: "xAI", model: "grok-4.6" },
  { name: "Mistral", model: "mistral-large-latest" },
  { name: "Ollama", model: "qwen3:8b" },
  { name: "OCI", model: "meta.llama-3.3-70b-instruct" },
  { name: "OpenRouter", model: "anthropic/claude-sonnet-5" },
];

export const providerLabel = (provider: Provider) =>
  `${provider.name} · ${provider.model}`;

/** A provider other than the one on screen, so a replay always changes it. */
export function otherProvider(current: number): number {
  const step = 1 + Math.floor(Math.random() * (PROVIDERS.length - 1));
  return (current + step) % PROVIDERS.length;
}

/* -------------------------------------------------------------- moments */

/**
 * A point in the run: a scene, and milliseconds after its entry ends. The
 * entry is the outgoing detail folding away, the camera moving and the
 * arriving card opening (see `ENTRIES`), so `at: 0` is the first moment the
 * scene's own story can move.
 */
export interface Moment {
  scene: number;
  at: number;
}

/**
 * Whether the run has passed a moment.
 *
 * @param motion milliseconds since the scene's entry ended, negative during
 *   the entry. A scene reached by hand passes `Infinity`, so every end state
 *   is exact.
 */
export function reached(moment: Moment, index: number, motion: number): boolean {
  if (index !== moment.scene) {
    return index > moment.scene;
  }
  return motion >= moment.at;
}

/*
 * Scene indices, named. Every "from when" below points at the event that
 * causes it rather than at the start of a scene, so nothing on a card can
 * appear before the chip or the model call that put it there.
 */
const S_SYSTEM = 0;
const S_REQUEST = 1;
const S_ORCH1 = 2;
const S_CHOOSE = 3;
const S_RUN = 4;
const S_ORCH2 = 5;
const S_POLICY = 6;
const S_ANSWER = 7;

export const MOMENTS = {
  /** The plan card, written when the model answers the first question. */
  plan: { scene: S_ORCH1, at: ORCH1.beat + BEAT_MS },
  /** The tool the model picks, opening with the SQL it runs. */
  getPayments: { scene: S_CHOOSE, at: BEAT_MS },
  findPolicy: { scene: S_POLICY, at: POLICY.beat1 + BEAT_MS },
  /** A table appears with the tool that is about to read it. */
  paymentsShown: { scene: S_RUN, at: 0 },
  policiesShown: { scene: S_POLICY, at: POLICY.beat1 + BEAT_MS },
  /** Rows land when the query chip reaches the table. */
  paymentsRows: { scene: S_RUN, at: RUN.query + TRAVEL_MS },
  policiesRows: { scene: S_POLICY, at: POLICY.query + TRAVEL_MS },
  /** A plan line ticks when the specialist's result reaches the orchestrator. */
  tick1: { scene: S_RUN, at: RUN.report + TRAVEL_MS },
  tick2: { scene: S_POLICY, at: POLICY.report + TRAVEL_MS },
  /** The answer bubble, and the conversation card growing to hold it. */
  answer: { scene: S_ANSWER, at: ANSWER.hand + TRAVEL_MS },
  /** The session strip, once the camera has pulled back out and the cards have folded. */
  summary: { scene: S_ANSWER, at: ANSWER.pullOut + CAMERA_MS + ARRIVE_MS },
} satisfies Record<string, Moment>;

/* ------------------------------------------------------------- the scenes */

export type TransferKind = "task" | "result";

export interface Transfer {
  from: string;
  to: string;
  kind: TransferKind;
  /**
   * What is handed over. Nothing this long can travel: the gaps between cards
   * are 40 to 60 units and a label is 150 to 250, so a label in flight always
   * sat on a card's own text. A small token travels instead, and the label
   * lands inside the destination card in its message line.
   */
  label: string;
  /** Milliseconds after the camera arrives. */
  at: number;
  /**
   * Set when the landing already shows itself another way, so the label is
   * not written onto the card. The answer is one: the bubble pops.
   */
  silent?: boolean;
}

/**
 * One model call.
 *
 * A beat does not travel. The wire from the agent to the model glows for its
 * length, the model card says what it was given, and when it ends `yields`
 * stays on the agent card. That is a whole model round trip in 1.1 seconds,
 * which is what makes it affordable to show every one of them.
 */
export interface Beat {
  /** The agent that consults the model. */
  agent: string;
  /** Milliseconds after the camera arrives. */
  at: number;
  /** Shown on the model card while it thinks. */
  given: string;
  /** Written onto the agent card when the beat ends. */
  yields?: string;
}

/**
 * What the camera shows from a moment in a scene. Fields left out carry over
 * from the shot before, so a shot can change only what is lit.
 */
export interface Shot {
  /** Milliseconds into the scene. The first shot has `at: 0`. */
  at: number;
  /**
   * Nodes to frame. An empty list frames the whole canvas. Every non-empty
   * frame is shown at the same zoom, so a new frame is a pan and never a zoom.
   */
  frame?: string[];
  /**
   * Frame for a narrow viewport. The working zoom leaves the labels too small
   * on a phone, so a phone follows the focus one card at a time and lets a
   * token arrive from off frame.
   */
  narrow?: string[];
  /** Nodes drawn at full strength. Every other node is dimmed. */
  lit?: string[];
}

/** A shot with every field filled in, and where it sits in the run. */
export interface ResolvedShot {
  at: number;
  frame: string[];
  narrow: string[];
  lit: string[];
  /** The scene the shot belongs to, which decides the card heights it frames. */
  index: number;
  /** Equal for two shots the camera frames identically. */
  key: string;
  /** True when the camera has to move to reach this shot. */
  moves: boolean;
}

export interface Scene {
  id: string;
  title: string;
  /** The scene's caption, and its line in the transcript. */
  caption: string;
  /** Set when the caption is a message rather than narration. */
  quote?: boolean;
  /**
   * Shown until `captionAt`, when the caption describes something that has not
   * happened yet. The answer is the case: it is the caption once it reaches
   * the user, and not while the orchestrator is still writing it.
   */
  lead?: string;
  captionAt?: number;
  /** A closing line that replaces the caption from `captionThenAt`. */
  captionThen?: string;
  captionThenAt?: number;
  /** What the camera shows, in order. */
  shots: Shot[];
  /**
   * The agent whose card is open in this scene. Its tool rows and its table
   * exist only here; every other agent stays a titled box.
   */
  detail?: string;
  transfers: Transfer[];
  beats: Beat[];
  /**
   * Milliseconds to hold after the last movement ends. A hold is for reading
   * what just changed: long after a scene reveals the SQL or the answer, short
   * after a chip that has already landed and faded.
   */
  hold: number;
}

/*
 * The four places the camera goes. Each is framed at the same zoom, so moving
 * between them is a pan. The orchestrator shot holds both specialists, so a
 * task handed to one and a result coming back are always in frame.
 */
const USER_SHOT = ["you", "orch"];
const ORCH_SHOT = ["orch", "model", "billing", "policy"];
const BILLING_SHOT = ["model", "billing", "payments"];
const POLICY_SHOT = ["model", "policy", "policies"];

const EVERYONE = ["you", "orch", "billing", "policy", "model"];

export const SCENES: Scene[] = [
  {
    id: "system",
    title: "The system",
    caption: "Everything here runs in your Oracle database. Except the model.",
    shots: [{ at: 0, frame: [], narrow: [], lit: EVERYONE }],
    transfers: [],
    beats: [],
    /*
     * Shorter than it looks. The reveal here runs from the scene's own start,
     * since this scene has no entry, so the hold begins as the last card lands.
     */
    hold: 1700,
  },
  {
    id: "request",
    title: "The request",
    caption: PROMPT,
    quote: true,
    shots: [{ at: 0, frame: USER_SHOT, narrow: ["orch"], lit: ["you", "orch"] }],
    transfers: [
      {
        from: "you",
        to: "orch",
        kind: "task",
        label: "Refund request · INV-1003",
        at: 0,
      },
    ],
    beats: [],
    hold: 1000,
  },
  {
    id: "orch1",
    title: "The orchestrator thinks",
    caption: "The orchestrator asks the model what to do first.",
    shots: [
      { at: 0, frame: ORCH_SHOT, narrow: ["orch"], lit: ["orch", "model"] },
      /* Billing lights as its task leaves, so the task lands on a lit card. */
      { at: ORCH1.hand, lit: ["orch", "model", "billing"] },
    ],
    beats: [
      {
        agent: "orch",
        at: ORCH1.beat,
        given: "the question",
        yields: "Ask Billing first",
      },
    ],
    transfers: [
      {
        from: "orch",
        to: "billing",
        kind: "task",
        label: "Check payments · INV-1003",
        at: ORCH1.hand,
      },
    ],
    hold: 600,
  },
  {
    id: "choose",
    title: "Choose a tool",
    caption: "The model does not run code. It picks one of your functions.",
    shots: [
      {
        at: 0,
        frame: BILLING_SHOT,
        narrow: ["billing"],
        lit: ["billing", "model", "get_payments", "get_invoice", "issue_refund"],
      },
    ],
    detail: "billing",
    beats: [{ agent: "billing", at: 0, given: "the task" }],
    transfers: [],
    /* Long enough to read the SQL the model just opened. */
    hold: 2000,
  },
  {
    id: "run",
    title: "Your function runs",
    caption: "UC AI runs get_payments. Your SQL, your table, your rows.",
    shots: [
      {
        at: 0,
        frame: BILLING_SHOT,
        narrow: ["payments"],
        lit: ["billing", "get_payments", "payments", "model"],
      },
      /* The camera follows the result back to the orchestrator. */
      {
        at: RUN.report,
        frame: ORCH_SHOT,
        narrow: ["orch"],
        lit: ["billing", "get_payments", "orch"],
      },
    ],
    detail: "billing",
    transfers: [
      {
        from: "get_payments",
        to: "payments",
        kind: "task",
        label: "invoice_id = 'INV-1003'",
        at: RUN.query,
      },
      {
        from: "payments",
        to: "get_payments",
        kind: "result",
        label: "2 rows",
        at: RUN.back,
      },
      {
        from: "billing",
        to: "orch",
        kind: "result",
        label: "2 payments · €49",
        at: RUN.report,
      },
    ],
    beats: [
      {
        agent: "billing",
        at: RUN.beat,
        given: "the rows",
        yields: "2 × €49 · a duplicate",
      },
    ],
    hold: 500,
  },
  {
    id: "orch2",
    title: "The orchestrator thinks again",
    caption: "The orchestrator asks the model what is next.",
    shots: [
      { at: 0, frame: ORCH_SHOT, narrow: ["orch"], lit: ["orch", "model"] },
      { at: ORCH2.hand, lit: ["orch", "model", "policy"] },
    ],
    beats: [
      {
        agent: "orch",
        at: ORCH2.beat,
        given: "Billing's answer",
        yields: "Ask Policy next",
      },
    ],
    transfers: [
      {
        from: "orch",
        to: "policy",
        kind: "task",
        label: "Find refund rule",
        at: ORCH2.hand,
      },
    ],
    hold: 600,
  },
  {
    id: "policy",
    title: "The second specialist",
    caption: "The Policy agent does the same with find_policy.",
    shots: [
      {
        at: 0,
        frame: POLICY_SHOT,
        narrow: ["policy"],
        lit: ["policy", "find_policy", "get_customer_tier", "policies", "model"],
      },
      { at: POLICY.query, narrow: ["policies"] },
      { at: POLICY.beat2, narrow: ["policy"] },
      {
        at: POLICY.report,
        frame: ORCH_SHOT,
        narrow: ["orch"],
        lit: ["policy", "find_policy", "orch"],
      },
    ],
    detail: "policy",
    beats: [
      { agent: "policy", at: POLICY.beat1, given: "the task" },
      {
        agent: "policy",
        at: POLICY.beat2,
        given: "the row",
        yields: "Refund the extra payment",
      },
    ],
    transfers: [
      {
        from: "find_policy",
        to: "policies",
        kind: "task",
        label: "duplicate_payment",
        at: POLICY.query,
      },
      {
        from: "policies",
        to: "find_policy",
        kind: "result",
        label: "1 row",
        at: POLICY.back,
      },
      {
        from: "policy",
        to: "orch",
        kind: "result",
        label: "Refund extra payment",
        at: POLICY.report,
      },
    ],
    hold: 500,
  },
  {
    id: "answer",
    title: "The answer",
    caption: FINAL_ANSWER,
    quote: true,
    lead: "The orchestrator asks the model to write the answer.",
    captionAt: ANSWER.hand + TRAVEL_MS,
    captionThen: CLOSING,
    captionThenAt: ANSWER.pullOut,
    shots: [
      { at: 0, frame: USER_SHOT, narrow: ["you"], lit: ["you", "orch", "model"] },
      {
        at: ANSWER.pullOut,
        frame: [],
        narrow: [],
        lit: [...EVERYONE, "summary"],
      },
    ],
    beats: [
      {
        agent: "orch",
        at: ANSWER.beat,
        given: "both answers",
        yields: "Answer ready",
      },
    ],
    transfers: [
      {
        from: "orch",
        to: "you",
        kind: "result",
        label: "Answer ready",
        at: ANSWER.hand,
        silent: true,
      },
    ],
    hold: 2500,
  },
];

export const LAST = SCENES.length - 1;

/* --------------------------------------------------------- run statistics */

/** Counted from the scenes, so the closing strip cannot drift from the story. */
export const MODEL_CALLS = SCENES.reduce(
  (total, scene) => total + scene.beats.length,
  0,
);

export const TOOL_CALLS = SCENES.reduce(
  (total, scene) =>
    total +
    scene.transfers.filter(
      (transfer) => NODE_BY_ID[transfer.to]?.kind === "table",
    ).length,
  0,
);

export const SESSION_STATS = [
  { value: 3, label: "agents" },
  { value: MODEL_CALLS, label: "model calls" },
  { value: TOOL_CALLS, label: "function calls" },
  { value: 1, label: "session" },
];

/* ------------------------------------------------------ the camera's shots */

/**
 * A node's height in a given scene, which the camera has to agree with.
 *
 * This takes the scene index and not the clock, so a shot is the same
 * rectangle from its first frame to its last. A card that grows inside a scene
 * grows into space the camera already framed, rather than moving the camera
 * while it grows.
 */
export function heightAt(node: StoryNode, index: number): number {
  if (node.kind === "agent") {
    return SCENES[index]?.detail === node.id ? node.h : (node.compactH ?? node.h);
  }
  if (node.collapsedH !== undefined) {
    return index >= MOMENTS.answer.scene ? node.h : node.collapsedH;
  }
  return node.h;
}

/** The rect a node occupies in a given scene. What the camera frames. */
export function rectAt(node: StoryNode, index: number): Rect {
  const h = heightAt(node, index);
  const compact = node.kind === "agent" && h !== node.h;
  return { x: node.x, y: compact ? (node.compactY ?? node.y) : node.y, w: node.w, h };
}

export function rectsFor(ids: string[], index = LAST): Rect[] {
  return ids
    .map((id) => NODE_BY_ID[id])
    .filter(Boolean)
    .map((node) => rectAt(node, index));
}

const OVERVIEW = "overview";

function shotKey(frame: string[], index: number): string {
  if (frame.length === 0) {
    return OVERVIEW;
  }
  const box = boundsOf(rectsFor(frame, index));
  return `${box.x},${box.y},${box.w},${box.h}`;
}

/** Every scene's shots, with inherited fields filled in. */
export const SHOTS: ResolvedShot[][] = (() => {
  const all: ResolvedShot[][] = [];
  let previous: ResolvedShot | undefined;

  SCENES.forEach((scene, index) => {
    const resolved: ResolvedShot[] = [];
    for (const shot of scene.shots) {
      const frame = shot.frame ?? previous?.frame ?? [];
      const key = shotKey(frame, index);
      const next: ResolvedShot = {
        at: shot.at,
        frame,
        narrow: shot.narrow ?? previous?.narrow ?? frame,
        lit: shot.lit ?? previous?.lit ?? [],
        index,
        key,
        moves: previous !== undefined && previous.key !== key,
      };
      resolved.push(next);
      previous = next;
    }
    all.push(resolved);
  });

  return all;
})();

const lastShot = (index: number) => {
  const shots = SHOTS[index];
  return shots[shots.length - 1];
};

/* ------------------------------------------------------------ scene entry */

/**
 * How a scene begins. Three steps, one after the other, so that nothing
 * changes size while the camera is moving:
 *
 * - **leave**: the previous scene's detail fades and its open card folds,
 *   while the camera still shows it;
 * - **move**: the camera pans to the new shot, and nothing else moves;
 * - **arrive**: the new card opens, or the cards unfold after the camera
 *   comes in from the overview.
 *
 * A step that has nothing to do takes no time, so two scenes that share a
 * shot and a card run on without a seam.
 */
export interface Entry {
  leave: number;
  move: number;
  arrive: number;
  total: number;
}

export const ENTRIES: Entry[] = SCENES.map((scene, index) => {
  const previous = SCENES[index - 1];
  if (!previous) {
    return { leave: 0, move: 0, arrive: 0, total: 0 };
  }

  const fromShot = lastShot(index - 1);
  const toShot = SHOTS[index][0];

  const leave =
    previous.detail !== undefined && previous.detail !== scene.detail
      ? LEAVE_MS
      : 0;
  const move = toShot.moves ? CAMERA_MS : 0;
  const opens = scene.detail !== undefined && scene.detail !== previous.detail;
  const unfolds = fromShot.key === OVERVIEW && toShot.key !== OVERVIEW;
  const arrive = opens || unfolds ? ARRIVE_MS : 0;

  return { leave, move, arrive, total: leave + move + arrive };
});

/** True while the previous scene's detail is folding away. */
export function leavingAt(index: number, motion: number): boolean {
  const entry = ENTRIES[index];
  return entry.leave > 0 && motion < -(entry.move + entry.arrive);
}

/**
 * Where the camera is heading, and the shot it last came to rest on.
 *
 * The two differ only while the camera moves. Anything that depends on how
 * far out the camera is, such as the far view's block diagram, follows the
 * shot at rest, so the cards change after the camera arrives and never during
 * the move.
 */
export function cameraAt(
  index: number,
  motion: number,
): { target: ResolvedShot; rest: ResolvedShot } {
  const shots = SHOTS[index];
  const entry = ENTRIES[index];
  const before = index > 0 ? lastShot(index - 1) : shots[0];

  if (leavingAt(index, motion)) {
    return { target: before, rest: before };
  }

  let target = shots[0];
  let rest = entry.move > 0 && motion < -entry.arrive ? before : shots[0];

  for (const shot of shots.slice(1)) {
    if (motion >= shot.at) {
      target = shot;
    }
    if (motion >= shot.at + (shot.moves ? CAMERA_MS : 0)) {
      rest = shot;
    }
  }

  return { target, rest };
}

/** The caption on screen. It never runs ahead of the picture. */
export function captionAt(
  index: number,
  motion: number,
): { text: string; quote: boolean } {
  if (index > 0 && leavingAt(index, motion)) {
    return captionAt(index - 1, Infinity);
  }

  const scene = SCENES[index];
  if (scene.captionThen && motion >= (scene.captionThenAt ?? Infinity)) {
    return { text: scene.captionThen, quote: false };
  }
  if (scene.lead && motion < (scene.captionAt ?? 0)) {
    return { text: scene.lead, quote: false };
  }
  return { text: scene.caption, quote: scene.quote ?? false };
}

/* ----------------------------------------------------------- scene length */

/**
 * Milliseconds from the end of the entry to the last thing on screen settling.
 * A scene must not advance while a chip is still fading out, a beat is still
 * running or the camera is still moving.
 */
export function movementEnd(index: number): number {
  const scene = SCENES[index];
  const lastChip = scene.transfers.reduce(
    (latest, transfer) => Math.max(latest, transfer.at + CHIP_LIFE_MS),
    0,
  );
  const lastBeat = scene.beats.reduce(
    (latest, beat) => Math.max(latest, beat.at + BEAT_MS),
    0,
  );
  const lastCamera = SHOTS[index].reduce(
    (latest, shot) =>
      Math.max(latest, shot.at + (shot.moves && shot.at > 0 ? CAMERA_MS : 0)),
    0,
  );
  const revealDone =
    scene.id === "system" ? LEVEL0_COUNT * REVEAL_STAGGER_MS : 0;
  /*
   * The session strip counts up after the pull-out. Leaving that out stopped
   * the clock one frame before the counters started, so they stood at zero.
   */
  const counted =
    index === MOMENTS.summary.scene ? MOMENTS.summary.at + COUNT_MS : 0;

  return Math.max(lastChip, lastBeat, lastCamera, revealDone, counted);
}

/** Milliseconds the whole scene takes: entry, movement and hold. */
export function durationOf(index: number): number {
  return ENTRIES[index].total + movementEnd(index) + SCENES[index].hold;
}

export const TOTAL_MS = SCENES.reduce(
  (total, _scene, index) => total + durationOf(index),
  0,
);

/* -------------------------------------------------------- derived state */

/** For each agent, the tool its model opens, which grows the card. */
const OPENED_TOOL: Record<string, StoryNode> = Object.fromEntries(
  NODES.filter((node) => node.kind === "tool" && node.sql && node.parent).map(
    (node) => [node.parent as string, node],
  ),
);

/** Whether an agent's card is open right now. */
function agentOpenAt(id: string, index: number, motion: number): boolean {
  const scene = SCENES[index];
  if (scene?.detail !== id) {
    /* A card that is leaving folds at once, while its detail fades. */
    return false;
  }
  if (SCENES[index - 1]?.detail === id) {
    return true;
  }
  return motion >= -ENTRIES[index].arrive;
}

/**
 * A node's rect as it is actually drawn right now.
 *
 * This is the clock-aware twin of `rectAt`. The camera frames the open card
 * from the scene's first frame, so it does not move while the card opens; the
 * card itself waits for the camera, and for the model to open its tool.
 *
 * @param far true when the camera rests far enough out that the canvas reads
 *   as a block diagram. Every card body is hidden there, so a card that kept
 *   its near-view height would stand as a tall empty box.
 */
export function renderRectAt(
  node: StoryNode,
  index: number,
  motion: number,
  far = false,
): Rect {
  const compact = (): Rect => ({
    x: node.x,
    y: node.kind === "agent" ? (node.compactY ?? node.y) : node.y,
    w: node.w,
    h: node.compactH ?? node.h,
  });

  if (far && node.compactH !== undefined) {
    return compact();
  }

  if (node.kind === "agent") {
    if (!agentOpenAt(node.id, index, motion)) {
      return compact();
    }
    const tool = OPENED_TOOL[node.id];
    const shut =
      tool !== undefined && !toolChosenAt(tool.id, index, motion)
        ? tool.h - TOOL_ROW_H
        : 0;
    return { x: node.x, y: node.y, w: node.w, h: node.h - shut };
  }

  if (node.collapsedH !== undefined) {
    const h = reached(MOMENTS.answer, index, motion) ? node.h : node.collapsedH;
    return { x: node.x, y: node.y, w: node.w, h };
  }

  return { x: node.x, y: node.y, w: node.w, h: node.h };
}

/** Where a table first appears. It arrives with the tool that is about to read it. */
const TABLE_SHOWN: Record<string, Moment> = {
  payments: MOMENTS.paymentsShown,
  policies: MOMENTS.policiesShown,
};

/** Where a table's rows land. */
const TABLE_ROWS: Record<string, Moment> = {
  payments: MOMENTS.paymentsRows,
  policies: MOMENTS.policiesRows,
};

/** Where a tool opens with its SQL. */
const TOOL_CHOSEN: Record<string, Moment> = {
  get_payments: MOMENTS.getPayments,
  find_policy: MOMENTS.findPolicy,
};

/**
 * Whether a node is on the canvas at all.
 *
 * Detail exists only where the camera is. A map shows street names when you
 * zoom in; the same rule here is what takes a frame from 35 things to read
 * down to about a dozen.
 *
 * The previous scene's detail stays while it folds away (`leavingAt`), and the
 * new scene's detail appears half way through its card opening, so the rows
 * fade in on a card that is nearly open rather than one that is still growing.
 */
export function visibleAt(
  node: StoryNode,
  index: number,
  motion: number,
): boolean {
  const scene = SCENES[index];

  if (node.kind === "summary") {
    return reached(MOMENTS.summary, index, motion);
  }

  if (!node.detailOf) {
    return true;
  }

  if (scene?.detail === node.detailOf) {
    const continuing = SCENES[index - 1]?.detail === node.detailOf;
    if (!continuing && motion < -ENTRIES[index].arrive / 2) {
      return false;
    }
    const shown = TABLE_SHOWN[node.id];
    return shown === undefined || reached(shown, index, motion);
  }

  return (
    SCENES[index - 1]?.detail === node.detailOf && leavingAt(index, motion)
  );
}

export const planVisibleAt = (index: number, motion: number) =>
  reached(MOMENTS.plan, index, motion);

export const PLAN_ITEMS = [
  { label: "Check the payments", done: MOMENTS.tick1 },
  { label: "Check the refund rule", done: MOMENTS.tick2 },
];

export function planAt(index: number, motion: number) {
  return PLAN_ITEMS.map((item) => ({
    label: item.label,
    done: reached(item.done, index, motion),
    /** True on the scene where the tick appears, so it can pop once. */
    justDone: index === item.done.scene,
  }));
}

/**
 * The last thing the model told this agent, at this point in the run.
 *
 * A chip is a messenger and fades, and a beat does not travel at all, so what
 * the model said has to land somewhere. This is where it lands: one line on
 * the agent's own card, replaced each time the model answers again.
 */
/** Something that has arrived on a card, and when. */
export interface Landed {
  text: string;
  kind: TransferKind | "note";
  moment: Moment;
}

/** True when `a` happened after `b`. */
export const laterThan = (a: Moment, b: Moment) =>
  a.scene !== b.scene ? a.scene > b.scene : a.at > b.at;

export function noteFor(
  agent: string,
  index: number,
  motion: number,
): Landed | undefined {
  let landed: Landed | undefined;

  for (let scene = 0; scene <= index && scene < SCENES.length; scene += 1) {
    for (const beat of SCENES[scene].beats) {
      if (beat.agent !== agent || !beat.yields) {
        continue;
      }
      const moment = { scene, at: beat.at + BEAT_MS };
      if (reached(moment, index, motion)) {
        landed = { text: beat.yields, kind: "note", moment };
      }
    }
  }

  return landed;
}

/**
 * The last thing handed to this card, once its token has landed. Stays until
 * the next one lands, so a card always says what it was last given.
 */
export function messageFor(
  nodeId: string,
  index: number,
  motion: number,
): Landed | undefined {
  let landed: Landed | undefined;

  for (let scene = 0; scene <= index && scene < SCENES.length; scene += 1) {
    for (const transfer of SCENES[scene].transfers) {
      if (transfer.to !== nodeId || transfer.silent) {
        continue;
      }
      const moment = { scene, at: transfer.at + TRAVEL_MS };
      if (reached(moment, index, motion)) {
        landed = { text: transfer.label, kind: transfer.kind, moment };
      }
    }
  }

  return landed;
}

/** The beat running right now, if any. */
export function beatAt(index: number, motion: number): Beat | undefined {
  return SCENES[index]?.beats.find(
    (beat) => motion >= beat.at && motion < beat.at + BEAT_MS,
  );
}

export function toolChosenAt(
  toolId: string,
  index: number,
  motion: number,
): boolean {
  const moment = TOOL_CHOSEN[toolId];
  return moment !== undefined && reached(moment, index, motion);
}

/** A tool the model passed over, once the choice has been made. */
export function toolPassedAt(
  toolId: string,
  index: number,
  motion: number,
): boolean {
  const node = NODE_BY_ID[toolId];
  if (!node?.parent) {
    return false;
  }
  const siblingChosen = NODES.some(
    (other) =>
      other.parent === node.parent &&
      other.id !== toolId &&
      toolChosenAt(other.id, index, motion),
  );
  return siblingChosen && !toolChosenAt(toolId, index, motion);
}

/** How many rows of a table have landed. */
export function rowsShownAt(
  tableId: string,
  index: number,
  motion: number,
  total: number,
): number {
  const moment = TABLE_ROWS[tableId];
  if (!moment) {
    return 0;
  }
  if (index !== moment.scene) {
    return index > moment.scene ? total : 0;
  }
  if (motion < moment.at) {
    return 0;
  }
  return Math.min(total, Math.floor((motion - moment.at) / ROW_STAGGER_MS) + 1);
}

export const answerVisibleAt = (index: number, motion: number) =>
  reached(MOMENTS.answer, index, motion);

export const summaryVisibleAt = (index: number, motion: number) =>
  reached(MOMENTS.summary, index, motion);
