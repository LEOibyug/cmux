// Loaded only in the terminal typesetter's private, offline WebKit page.
window.MathJax = {
  loader: {require: () => { throw new Error("External TeX packages are disabled"); }},
  // Construct a bare HTML handler per renderer, not the interactive page/menu handler.
  startup: {handler: "none", typeset: false},
  tex: {
    packages: ["base", "ams", "newcommand"],
    maxBuffer: 8192,
    maxMacros: 500,
    formatError: (_, error) => { throw new Error(error.message); }
  },
  svg: {fontCache: "none"}
};

(() => {
  const vectorTags = new Set(["g", "path", "rect", "line", "polygon", "polyline", "circle", "ellipse", "text", "svg", "a", "title"]);
  let handler;
  let queue = Promise.resolve();

  async function render(tex, display, pixelsPerEm) {
    const mj = window.MathJax;
    if (!mj.startup.promise) throw new Error("MathJax did not load");
    await mj.startup.promise;
    // Fresh parser, macro definitions, and labels for each equation. The shared
    // SVG output jax owns immutable font paths and is only used by one job at a time.
    handler ??= new mj.startup.constructors.HTMLHandler(mj.startup.adaptor);
    const output = mj.startup.output;
    const doc = handler.create(document, {InputJax: mj.startup.getInputJax(), OutputJax: output});
    const ex = pixelsPerEm * output.font.params.x_height;
    const container = doc.convert(tex, {format: "TeX", display, em: pixelsPerEm, ex, containerWidth: 80 * pixelsPerEm});
    const svg = container.querySelector("svg");
    if (!svg || svg.querySelector('[data-mml-node="merror"]')) throw new Error("Invalid TeX");

    // Keep only passive SVG geometry. TeX can produce references, but this
    // bitmap has no interactive links, externally sourced glyphs, or HTML.
    for (const node of svg.querySelectorAll("*")) {
      if (node.namespaceURI !== "http://www.w3.org/2000/svg" || !vectorTags.has(node.localName)) {
        throw new Error("Non-vector TeX output");
      }
      for (let i = node.attributes.length - 1; i >= 0; i--) {
        const attr = node.attributes[i];
        if (attr.localName === "href" || attr.localName.startsWith("on")) node.removeAttributeNode(attr);
      }
    }
    const sheet = document.createElementNS(svg.namespaceURI, "style");
    sheet.textContent = output.styleSheet(doc).textContent;
    svg.prepend(sheet);

    let width, height;
    if (svg.hasAttribute("viewBox")) {
      // MathJax's TeX path font is 1000 SVG units/em. Measure the painted
      // geometry, not its advance (e.g. italic overhangs and zero-width laps).
      document.body.append(svg);
      let box;
      try { box = svg.getBBox(); } finally { svg.remove(); }
      const scale = pixelsPerEm / 1000;
      const left = Math.floor(box.x * scale) - 2;
      const top = Math.floor(box.y * scale) - 2;
      width = Math.ceil((box.x + box.width) * scale) - left + 2;
      height = Math.ceil((box.y + box.height) * scale) - top + 2;
      svg.setAttribute("viewBox", `${left / scale} ${top / scale} ${width / scale} ${height / scale}`);
    } else {
      // Tagged displays use a percentage viewport and nested SVGs rather than
      // a viewBox. MathJax reports the minimum width and natural height in ex.
      width = Math.ceil(parseFloat(svg.style.minWidth) * ex);
      height = Math.ceil(parseFloat(svg.getAttribute("height")) * ex);
    }
    if (!(width > 0 && height > 0 && width <= 8192 && height <= 2048 && width * height <= 4194304)) {
      throw new Error("TeX exceeds the image size limit");
    }
    svg.removeAttribute("style");
    // The serializer emits the SVG namespace. MathJax's unnamespaced xmlns
    // attribute would otherwise duplicate it on some WebKit versions.
    svg.removeAttribute("xmlns");
    svg.setAttribute("width", width);
    svg.setAttribute("height", height);
    const image = new Image();
    image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(new XMLSerializer().serializeToString(svg));
    await image.decode();
    const canvas = document.createElement("canvas");
    canvas.width = width;
    canvas.height = height;
    const ctx = canvas.getContext("2d", {willReadFrequently: true});
    ctx.drawImage(image, 0, 0);
    ctx.globalCompositeOperation = "source-in";
    ctx.fillStyle = "black";
    ctx.fillRect(0, 0, width, height);
    const bitmap = ctx.getImageData(0, 0, width, height);
    let x0 = width, y0 = height, x1 = -1, y1 = -1;
    for (let y = 0, i = 3; y < height; y++) {
      for (let x = 0; x < width; x++, i += 4) {
        if (!bitmap.data[i]) continue;
        x0 = Math.min(x0, x); x1 = Math.max(x1, x);
        y0 = Math.min(y0, y); y1 = y;
      }
    }
    if (x1 < 0) throw new Error("TeX produced no visible ink");
    if (x0 || y0 || x1 + 1 !== width || y1 + 1 !== height) {
      canvas.width = x1 - x0 + 1;
      canvas.height = y1 - y0 + 1;
      ctx.putImageData(bitmap, -x0, -y0);
    }
    return canvas.toDataURL("image/png").slice("data:image/png;base64,".length);
  }

  window.cmuxTypeset = (tex, display, pixelsPerEm) => {
    const result = queue.then(() => render(tex, display, pixelsPerEm));
    // Release the previous bitmap result and continue after a rejected request.
    queue = result.then(() => undefined, () => undefined);
    return result;
  };
})();
