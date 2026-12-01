# SVG delivery

Use SVG for visual concepts and page mockups that do not need real document flow. SVG remains valid for multi-page projects.

- Produce one self-contained UTF-8 SVG file per planned page or viewport.
- Give every document a descriptive title, viewBox, and explicit major dimensions.
- Keep important content inside the viewBox and use readable IDs for major regions.
- Use system fallback fonts. Convert text to paths only when exact outlines are explicitly requested.
- Do not embed scripts or unapproved remote resources.
- Preserve text contrast and legibility at preview size.
- Never arrange multiple complete pages inside one published SVG.

Parse and render every file independently, then follow visual-verification.md.
