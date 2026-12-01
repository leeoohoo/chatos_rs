# Page planning

Read this after choosing SVG or static-site delivery and before creating files.

Create PagePlan with expectedPageCount, outputKind, and one entry per independently previewable page:

    {
      "expectedPageCount": 2,
      "outputKind": "svg",
      "pages": [
        {"key":"home","title":"Home","path":"design/home.svg","format":"svg"},
        {"key":"pricing","title":"Pricing","path":"design/pricing.svg","format":"svg"}
      ]
    }

Rules:

- One page entry maps to exactly one project file.
- Never put several complete pages into one SVG, HTML document, PNG, or canvas.
- Keys and paths are unique. Paths are project-relative.
- Page count does not choose format. A 26-page SVG brief produces 26 SVG files.
- Desktop, mobile, and state variants remain independent files. Associate them with pageGroup and viewport.
- Keep contact sheets, montage PNGs, render logs, and regression images under _verification/ and out of pages.
- Do not publish until every planned file exists and generated count equals expectedPageCount.
