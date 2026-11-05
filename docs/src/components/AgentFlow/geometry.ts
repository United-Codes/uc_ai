/**
 * Wire geometry in canvas units.
 *
 * Curved cubic beziers between node edges. A straight dashed line reads like
 * a diagram tool export, so every wire bends.
 *
 * Pure functions. The tokens reuse the same paths through `offset-path`, so a
 * token always travels the wire the reader can see.
 */

import type { Rect } from "./camera";

interface Point {
  x: number;
  y: number;
}

const centre = (r: Rect): Point => ({ x: r.x + r.w / 2, y: r.y + r.h / 2 });

/**
 * A wire that does not take the default curve. Both kinds run straight up into
 * the bottom edge of the card above, at canvas x `x`.
 *
 * - Without `climb`, the wire leaves the top edge of the card below at the same
 *   x, so it is one short vertical line.
 * - With `climb`, it leaves the right edge of the card below, near its head,
 *   turns, and climbs a gap beside the cards in between. This is how a wire
 *   gets past a card that sits between its two ends.
 */
export interface Route {
  x: number;
  climb?: boolean;
}

/** How far below a card's top a climbing wire leaves it: level with the title. */
const CLIMB_FROM = 30;

/** A routed wire from `a` (below) to `b` (above). */
function routedPath(a: Rect, b: Rect, route: Route, shorten: number): string {
  const end = b.y + b.h + shorten;

  if (!route.climb) {
    return `M ${route.x} ${a.y} L ${route.x} ${end}`;
  }

  const x1 = a.x + a.w;
  const y1 = a.y + CLIMB_FROM;
  const turn = Math.min(24, Math.abs(route.x - x1));
  return (
    `M ${x1} ${y1} L ${route.x - turn} ${y1} ` +
    `Q ${route.x} ${y1}, ${route.x} ${y1 - turn} L ${route.x} ${end}`
  );
}

/**
 * The path from `a` to `b`, leaving and entering on whichever sides face each
 * other. Control points are offset along the axis of travel.
 *
 * `shorten` stops the path that many canvas units before the destination edge.
 * A token rides this path, so ending short is what lets it touch the card's
 * border rather than sit on it.
 */
export function wirePath(
  a: Rect,
  b: Rect,
  shorten = 0,
  route?: Route,
): string {
  if (route) {
    return routedPath(a, b, route, shorten);
  }

  const ca = centre(a);
  const cb = centre(b);

  // Side by side: leave the right edge, enter the left edge.
  if (b.x >= a.x + a.w) {
    const x1 = a.x + a.w;
    const x2 = Math.max(x1, b.x - shorten);
    const bend = Math.max(50, (x2 - x1) * 0.55);
    return `M ${x1} ${ca.y} C ${x1 + bend} ${ca.y}, ${x2 - bend} ${cb.y}, ${x2} ${cb.y}`;
  }

  if (a.x >= b.x + b.w) {
    const x1 = a.x;
    const x2 = Math.min(x1, b.x + b.w + shorten);
    const bend = Math.max(50, (x1 - x2) * 0.55);
    return `M ${x1} ${ca.y} C ${x1 - bend} ${ca.y}, ${x2 + bend} ${cb.y}, ${x2} ${cb.y}`;
  }

  // Stacked: leave the top or bottom edge.
  if (b.y + b.h <= a.y) {
    const y1 = a.y;
    const y2 = Math.min(y1, b.y + b.h + shorten);
    const bend = Math.max(50, (y1 - y2) * 0.55);
    return `M ${ca.x} ${y1} C ${ca.x} ${y1 - bend}, ${cb.x} ${y2 + bend}, ${cb.x} ${y2}`;
  }

  const y1 = a.y + a.h;
  const y2 = Math.max(y1, b.y - shorten);
  const bend = Math.max(50, (y2 - y1) * 0.55);
  return `M ${ca.x} ${y1} C ${ca.x} ${y1 + bend}, ${cb.x} ${y2 - bend}, ${cb.x} ${y2}`;
}

/** Straight fall back for browsers without `offset-path`. */
export function straightDelta(a: Rect, b: Rect): { dx: number; dy: number } {
  const ca = centre(a);
  const cb = centre(b);
  return { dx: cb.x - ca.x, dy: cb.y - ca.y };
}

export const centreOf = centre;
