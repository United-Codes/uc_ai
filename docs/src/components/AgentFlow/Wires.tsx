/**
 * The wires, as one SVG in canvas coordinates. It sits under the nodes, so a
 * wire only shows in the space between the cards it joins.
 *
 * The parent decides which wires exist and which are lit, because both depend
 * on the scene: a wire to a table exists only while the camera is on its
 * agent, and the wire to the model runs hot for the length of a beat. A hot
 * wire is what a model call looks like when nothing travels.
 *
 * A wire meets each card where the card is actually drawn. The cards open,
 * fold and move through CSS transitions, so after every render the wires are
 * re-measured from the cards themselves for as long as one of those
 * transitions runs. A wire computed from where a card is meant to end up
 * hangs loose for the length of the transition, and in the far view, where
 * cards are drawn compact, it pointed at empty space.
 */
import React, { useLayoutEffect, useRef } from "react";
import { CANVAS, type Rect } from "./camera";
import { NODE_BY_ID, type Wire, renderRectAt, wireKey } from "./story";
import { wirePath } from "./geometry";

interface WiresProps {
  /** The wires on the canvas in this scene. */
  wires: Wire[];
  /** Scene index and clock, for the first guess at where the cards are. */
  index: number;
  motion: number;
  far: boolean;
  /** Keys of the wires drawn at full strength. */
  lit: Set<string>;
  /** Key of the wire carrying the model call happening right now. */
  hot: string | null;
  /**
   * The opening scene draws the wires on. A value below 1 leaves the tail of
   * every wire hidden through `stroke-dashoffset`.
   */
  drawn: number;
}

/** The properties whose transitions move a card's edges. */
const MOVING = new Set(["height", "top"]);

function measured(canvas: Element, id: string): Rect | undefined {
  const element = canvas.querySelector<HTMLElement>(`[data-node="${id}"]`);
  if (!element) {
    return undefined;
  }
  /* Offsets ignore the camera transform, so they are canvas units already. */
  return {
    x: element.offsetLeft,
    y: element.offsetTop,
    w: element.offsetWidth,
    h: element.offsetHeight,
  };
}

function cardsMoving(canvas: Element): boolean {
  return canvas
    .getAnimations({ subtree: true })
    .some(
      (animation) =>
        animation.playState === "running" &&
        "transitionProperty" in animation &&
        MOVING.has((animation as CSSTransition).transitionProperty),
    );
}

export default function Wires({
  wires,
  index,
  motion,
  far,
  lit,
  hot,
  drawn,
}: WiresProps) {
  const svgRef = useRef<SVGSVGElement>(null);

  useLayoutEffect(() => {
    const svg = svgRef.current;
    const canvas = svg?.parentElement;
    if (!svg || !canvas) {
      return;
    }

    const byKey = new Map(wires.map((wire) => [wireKey(wire.from, wire.to), wire]));

    const update = () => {
      for (const path of svg.querySelectorAll<SVGPathElement>("path[data-key]")) {
        const wire = byKey.get(path.dataset.key ?? "");
        const from = wire && measured(canvas, wire.from);
        const to = wire && measured(canvas, wire.to);
        if (wire && from && to) {
          path.setAttribute("d", wirePath(from, to, 0, wire.route));
        }
      }
    };

    /*
     * A transition starts in the frame after the style change that caused it,
     * so the loop always runs for a few frames before it asks whether anything
     * is moving.
     */
    const startedAt = performance.now();
    let frame = 0;
    const loop = (now: number) => {
      update();
      if (now - startedAt < 100 || cardsMoving(canvas)) {
        frame = requestAnimationFrame(loop);
      }
    };

    update();
    frame = requestAnimationFrame(loop);
    return () => cancelAnimationFrame(frame);
  });

  return (
    <svg
      ref={svgRef}
      className="af-wires"
      viewBox={`0 0 ${CANVAS.w} ${CANVAS.h}`}
      width={CANVAS.w}
      height={CANVAS.h}
      aria-hidden="true"
    >
      {wires.map((wire) => {
        const from = NODE_BY_ID[wire.from];
        const to = NODE_BY_ID[wire.to];
        if (!from || !to) {
          return null;
        }

        const key = wireKey(wire.from, wire.to);

        return (
          <path
            key={key}
            data-key={key}
            className={`af-wire${lit.has(key) ? " is-lit" : ""}${
              key === hot ? " is-hot" : ""
            }`}
            /* The server render and the first frame; measured from then on. */
            d={wirePath(
              renderRectAt(from, index, motion, far),
              renderRectAt(to, index, motion, far),
              0,
              wire.route,
            )}
            // A normalised length lets one dashoffset value drive every wire.
            pathLength={1}
            strokeDasharray={1}
            strokeDashoffset={1 - drawn}
          />
        );
      })}
    </svg>
  );
}
