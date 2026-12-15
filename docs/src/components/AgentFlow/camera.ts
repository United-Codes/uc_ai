/**
 * Camera math for the AgentFlow canvas.
 *
 * The canvas is one fixed logical surface. A scene names the nodes it is
 * about, and these functions turn that list into the rectangle the viewport
 * shows. Scenes never hold coordinates, so the layout can move without
 * retuning every scene.
 *
 * Pure functions only. No DOM, no React.
 */

export interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * Logical size of the canvas, in canvas units.
 *
 * Wider than 16:9, so the establishing shot shows an empty band above and
 * below rather than cropping the sides. The width is what the two data tables
 * need to hold a full reason code beside its rule without truncating either.
 */
export const CANVAS: Rect = { x: 0, y: 0, w: 1660, h: 800 };

/** The smallest rectangle that contains all of `rects`. */
export function boundsOf(rects: Rect[]): Rect {
  if (rects.length === 0) {
    return CANVAS;
  }

  let left = Infinity;
  let top = Infinity;
  let right = -Infinity;
  let bottom = -Infinity;

  for (const rect of rects) {
    left = Math.min(left, rect.x);
    top = Math.min(top, rect.y);
    right = Math.max(right, rect.x + rect.w);
    bottom = Math.max(bottom, rect.y + rect.h);
  }

  return { x: left, y: top, w: right - left, h: bottom - top };
}

export function padRect(rect: Rect, pad: number): Rect {
  return {
    x: rect.x - pad,
    y: rect.y - pad,
    w: rect.w + pad * 2,
    h: rect.h + pad * 2,
  };
}

/** Grows the shorter side so the rectangle matches `aspect`, keeping its centre. */
export function fitAspect(rect: Rect, aspect: number): Rect {
  const current = rect.w / rect.h;

  if (Math.abs(current - aspect) < 0.0001) {
    return rect;
  }

  if (current < aspect) {
    const width = rect.h * aspect;
    return {
      x: rect.x - (width - rect.w) / 2,
      y: rect.y,
      w: width,
      h: rect.h,
    };
  }

  const height = rect.w / aspect;
  return {
    x: rect.x,
    y: rect.y - (height - rect.h) / 2,
    w: rect.w,
    h: height,
  };
}

/**
 * Slides the rectangle back inside the canvas so a zoomed scene never shows
 * empty space beside the canvas. A rectangle wider or taller than the canvas
 * stays centred on it instead.
 */
export function clampToCanvas(rect: Rect): Rect {
  const result = { ...rect };

  if (result.w >= CANVAS.w) {
    result.x = CANVAS.x - (result.w - CANVAS.w) / 2;
  } else {
    result.x = Math.min(
      Math.max(result.x, CANVAS.x),
      CANVAS.x + CANVAS.w - result.w,
    );
  }

  if (result.h >= CANVAS.h) {
    result.y = CANVAS.y - (result.h - CANVAS.h) / 2;
  } else {
    result.y = Math.min(
      Math.max(result.y, CANVAS.y),
      CANVAS.y + CANVAS.h - result.h,
    );
  }

  return result;
}

/**
 * Largest scale the camera will use. Without a cap, a two-node scene in the
 * 1400px expanded view reaches 1.7 and the labels become comically large.
 * Expanding should show more context, not bigger letters.
 */
export const MAX_SCALE = 1.15;

/**
 * The camera rectangle for a set of nodes.
 *
 * @param rects          the nodes to frame; an empty list frames the whole canvas
 * @param aspect         the viewport aspect ratio, as width / height
 * @param pad            padding around the nodes, in canvas units
 * @param viewportWidth  used to hold the scale at or below MAX_SCALE
 */
export function cameraFor(
  rects: Rect[],
  aspect: number,
  pad = 70,
  viewportWidth = 0,
): Rect {
  if (rects.length === 0) {
    return fitAspect(CANVAS, aspect);
  }

  let rect = fitAspect(padRect(boundsOf(rects), pad), aspect);

  const minWidth = viewportWidth / MAX_SCALE;
  if (viewportWidth > 0 && rect.w < minWidth) {
    rect = fitAspect(
      {
        x: rect.x - (minWidth - rect.w) / 2,
        y: rect.y,
        w: minWidth,
        h: rect.h,
      },
      aspect,
    );
  }

  return clampToCanvas(rect);
}

/**
 * The width of the working camera: the one zoom every shot except the overview
 * is shown at.
 *
 * It is the widest of the shots once each is padded and fitted to the viewport,
 * so every shot fits and no shot zooms. Before this, each scene fitted its own
 * nodes and the zoom changed on every scene, which made the text pulse and the
 * reader find their place again each time.
 *
 * @param frames         the node rects of every non-overview shot
 * @param aspect         the viewport aspect ratio, as width / height
 * @param viewportWidth  holds the scale at or below MAX_SCALE
 */
export function workWidth(
  frames: Rect[][],
  aspect: number,
  viewportWidth: number,
  pad = 24,
): number {
  let width = viewportWidth > 0 ? viewportWidth / MAX_SCALE : 0;
  for (const rects of frames) {
    if (rects.length > 0) {
      width = Math.max(width, fitAspect(padRect(boundsOf(rects), pad), aspect).w);
    }
  }
  return width;
}

/**
 * The camera rectangle for a shot at the working zoom: `width` wide, centred
 * on the nodes, and kept inside the canvas. An empty list frames the whole
 * canvas.
 */
export function workCamera(rects: Rect[], aspect: number, width: number): Rect {
  if (rects.length === 0) {
    return fitAspect(CANVAS, aspect);
  }
  const box = boundsOf(rects);
  const height = width / aspect;
  return clampToCanvas({
    x: box.x + box.w / 2 - width / 2,
    y: box.y + box.h / 2 - height / 2,
    w: width,
    h: height,
  });
}

/** The canvas transform that puts `camera` in a viewport of `viewportWidth`. */
export function transformFor(camera: Rect, viewportWidth: number): string {
  const scale = viewportWidth / camera.w;
  const tx = -camera.x * scale;
  const ty = -camera.y * scale;
  return `translate(${tx}px, ${ty}px) scale(${scale})`;
}
