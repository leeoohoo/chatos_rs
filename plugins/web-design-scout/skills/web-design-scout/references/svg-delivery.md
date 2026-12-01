# SVG delivery

Use SVG for a visual concept, hero direction, or page mockup that does not need real document flow.

- Produce a self-contained UTF-8 `.svg` with a descriptive title, `viewBox`, and explicit major dimensions.
- Keep important content within the viewBox; use groups and readable IDs for major sections.
- Use system fallback fonts. Convert text to paths only when the user explicitly needs exact shapes and accepts reduced editability/accessibility.
- Do not embed scripts or unapproved remote resources. Use gradients, masks, filters, and inline vectors sparingly.
- Make the concept legible at its intended preview size and preserve text contrast.
- If depicting a full page, show enough structure to communicate hierarchy without pretending it is an interactive website.

Parse or render the saved SVG before delivery and apply `visual-verification.md`.
