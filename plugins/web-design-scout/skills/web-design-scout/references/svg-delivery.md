# SVG boards

Use independent SVG drawings for pages, device sizes, or distinct UI states. Give each board a clear title. Use `group` for related screens and `variant` for names such as Desktop, Mobile or Search Open. Keep whole screens and their major states as separate boards, with one coordinate system per board.

1. Use `create_design` with `kind: "svg"` to start. Use `select_design` and `start_edit` to revise existing work.
2. Save the first representative board with `save_svg`, `mode: "add"`, `title`, and `svg`. Include an XML-compatible `<svg xmlns="http://www.w3.org/2000/svg">` and positive `viewBox`. Use local SVG definitions and self-contained imagery. Keep text editable where practical. Check font availability, text metrics, line breaks, alignment, contrast, and clipping in the render.
3. Call `open_design_preview` for the board and look at the image. Evaluate [design quality](design-quality.md) and adjust the representative board before expanding the set.
4. In exploration mode, [compare directions](design-synthesis.md) by replacing the same board before choosing. Then add the rest one board at a time. To revise an existing board call `read_svg`, then `save_svg` with `mode: "replace"`. Supply the exact board title and variant or use the attached board. Other boards and their verification remain available when one board changes.
5. Render the changed boards again, check the planned inventory with `check_design`, and follow [visual verification](visual-verification.md) including `review_design` before delivery.

Use `delete_design` with `scope: "board"` only for a board the user requested to remove, and only in a draft. A delivered board can be changed through its draft. Use the browser snapshot to judge the user's individual screen at its intended proportions.
