# Design quality gate

Read this when the first representative SVG board or static route has rendered. Evaluate it before creating the full page set.

## Representative-page gate

Create and render one representative page first. Choose a page that carries the product's strongest identity. For a responsive static site, check both desktop and mobile before expanding the system.

Judge the rendered page against the observed references and the user's product:

- **Distinctive direction:** a recognizable visual thesis, signature motif, and deliberate type, color, shape, imagery, and spacing choices;
- **Product specificity:** believable domain content, hierarchy, actions, and states;
- **Composition:** intentional focal point, rhythm, density, and negative space;
- **Craft:** coherent alignment, optical balance, typography, icon treatment, borders, radii, and state styling at final preview size;
- **Reference translation:** concrete principles from several observed sources are visible, while no source's identity is copied.

Revise until all five are convincing. Continue autonomously unless the user asked to approve the direction. Only then create the remaining pages, varying composition to suit each page while preserving the same design language.

## Patterns to review

Fail the gate when the design relies on any of these without a product-specific reason:

- the same sidebar, top bar, rounded card grid, and pastel accent on nearly every page;
- generic dashboard or SaaS-kit composition for a product that calls for another visual language;
- placeholder rectangles, decorative blobs, stock line illustrations, or invented icons standing in for real design decisions;
- identical radii, shadows, card spacing, and section proportions everywhere;
- oversized empty areas caused by thin content rather than deliberate emphasis;
- copy that explains the mockup or labels a state instead of sounding like the real product;
- a color-token swap presented as a redesign;
- repeated page shells with only headings and fields changed.

Dashboards, sidebars, cards, and restrained palettes are valid when the product and observed evidence justify them. Check whether each repeated component supports the content and actions on that page.

Record a compact `DesignQualityGate` with representativePage, strengths, rejectedDemoPatterns, revisions, and pass. A failed gate blocks bulk generation and delivery.
